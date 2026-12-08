package syncup

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// lockFile 以指定共享方式打开文件并占住，模拟杀软 / 网盘 / 其他程序占用。
func lockFile(t *testing.T, p string, share uint32) windows.Handle {
	t.Helper()
	u, err := windows.UTF16PtrFromString(p)
	if err != nil {
		t.Fatal(err)
	}
	h, err := windows.CreateFile(u, windows.GENERIC_READ, share, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		t.Fatalf("占用 %s: %v", p, err)
	}
	return h
}

func abs(root, rel string) string { return filepath.Join(root, filepath.FromSlash(rel)) }

func sessionRows(t *testing.T, s *Service) int {
	t.Helper()
	var n int
	if err := s.DB.QueryRow(`SELECT COUNT(*) FROM sync_uploads`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func initReq(sh Share, p string, data []byte) InitReq {
	return InitReq{Device: "dev1", DeviceName: "Pixel 8", Share: sh, Path: p, Src: "/sdcard/" + p,
		Size: int64(len(data)), SHA256: sum(data), Mtime: mtime}
}

// 问题 3：内容不一致丢弃会话时，临时文件删不掉（被占用）→ 会话行保留，交给过期清理重试；不留无记录的孤儿临时文件。
func TestCommitChecksumKeepsRowWhenTmpLocked(t *testing.T) {
	s, c := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	res, err := s.Init(t.Context(), initReq(sh, "Camera/a.jpg", []byte("expected")))
	if err != nil {
		t.Fatal(err)
	}
	sess, _ := s.Session("dev1", res.UploadID)
	if _, err := s.Put(sess, sh.Root, 0, 8, bytes.NewReader([]byte("tampered")), nil); err != nil {
		t.Fatal(err)
	}
	h := lockFile(t, abs(sh.Root, sess.TmpPath), windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE)
	if _, _, err := s.Commit(t.Context(), sess, sh.Root); !errors.Is(err, ErrChecksum) {
		t.Fatalf("应 ErrChecksum: %v", err)
	}
	windows.CloseHandle(h)
	if tf := tmpFiles(t, sh.Root); len(tf) != 1 || sessionRows(t, s) != 1 {
		t.Fatalf("临时文件删不掉时会话行应保留: tmp=%v rows=%d", tf, sessionRows(t, s))
	}
	c.add(25 * time.Hour)
	s.Cleanup(map[string]string{"s1": sh.Root})
	if tf := tmpFiles(t, sh.Root); len(tf) != 0 || sessionRows(t, s) != 0 {
		t.Fatalf("过期清理应删临时文件与行: tmp=%v rows=%d", tf, sessionRows(t, s))
	}
}

// 问题 3：同名同内容（duplicate）时临时文件删不掉 → 照常给回执，但会话行保留到临时文件删掉为止。
func TestCommitDupKeepsRowWhenTmpLocked(t *testing.T) {
	s, c := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	data := []byte("same")
	sess := begin(t, s, sh, "dev1", "Camera/b.jpg", data)
	os.WriteFile(abs(sh.Root, "Pixel 8/Camera/b.jpg"), data, 0o644)
	h := lockFile(t, abs(sh.Root, sess.TmpPath), windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE)
	rc, dup, err := s.Commit(t.Context(), sess, sh.Root)
	windows.CloseHandle(h)
	if err != nil || !dup || rc.Path != "Pixel 8/Camera/b.jpg" {
		t.Fatalf("duplicate: %+v %v %v", rc, dup, err)
	}
	if tf := tmpFiles(t, sh.Root); len(tf) != 1 || sessionRows(t, s) != 1 {
		t.Fatalf("临时文件删不掉时会话行应保留: tmp=%v rows=%d", tf, sessionRows(t, s))
	}
	c.add(25 * time.Hour)
	s.Cleanup(map[string]string{"s1": sh.Root})
	if tf := tmpFiles(t, sh.Root); len(tf) != 0 || sessionRows(t, s) != 0 {
		t.Fatalf("过期清理: tmp=%v rows=%d", tf, sessionRows(t, s))
	}
}

// 问题 4：落地文件被其他程序以不共享方式独占打开 → verify 为 error（稍后重试），不是 missing。
func TestVerifyLockedFileIsError(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	data := []byte("photo")
	rc, _, err := s.Commit(t.Context(), begin(t, s, sh, "dev1", "Camera/a.jpg", data), sh.Root)
	if err != nil {
		t.Fatal(err)
	}
	item := []VerifyItem{{ItemID: rc.ItemID, Size: rc.Size, SHA256: rc.SHA256}}
	// 打开失败时的分类不依赖环境：文件仍在 → error（稍后重试），不是 missing。
	if got := openFailure(sh.Root, rc.Path); got != "error" {
		t.Errorf("打开失败但文件仍在: %s, want error", got)
	}
	h := lockFile(t, abs(sh.Root, rc.Path), 0)
	// 部分环境（CI 的 windows-latest）不拦截对独占文件的读取：此时 verify 能完整读到并核对内容，
	// 返回 ok 是正确的，只跳过“占用 → error”这一断言。
	if f, err := os.Open(abs(sh.Root, rc.Path)); err == nil {
		f.Close()
		t.Log("本环境不拦截对独占打开文件的读取，跳过占用断言")
	} else if got := s.Verify(t.Context(), "dev1", sh, item)[0].Status; got != "error" {
		t.Errorf("独占占用: %s, want error", got)
	}
	windows.CloseHandle(h)
	if got := s.Verify(t.Context(), "dev1", sh, item)[0].Status; got != "ok" {
		t.Errorf("释放后: %s", got)
	}
	os.Remove(abs(sh.Root, rc.Path))
	if got := s.Verify(t.Context(), "dev1", sh, item)[0].Status; got != "missing" {
		t.Errorf("删除后: %s", got)
	}
	os.RemoveAll(abs(sh.Root, "Pixel 8/Camera"))
	if got := s.Verify(t.Context(), "dev1", sh, item)[0].Status; got != "missing" {
		t.Errorf("目录被删: %s", got)
	}
}

// 问题 5：Chtimes 失败（如 FAT 拒绝的时间）不致命，回执 mtime 为落地后实际读到的值。
func TestCommitChtimesFailureNotFatal(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	sess := begin(t, s, sh, "dev1", "Camera/a.jpg", []byte("photo"))
	s.fault = func(step string) error {
		if step == "chtimes" {
			return errors.New("注入：参数错误")
		}
		return nil
	}
	rc, _, err := s.Commit(t.Context(), sess, sh.Root)
	if err != nil {
		t.Fatalf("Chtimes 失败不应导致 commit 失败: %v", err)
	}
	fi, _ := os.Stat(abs(sh.Root, rc.Path))
	if rc.Mtime != fi.ModTime().UnixMilli() || rc.Mtime == mtime {
		t.Errorf("回执 mtime %d，实际 %d", rc.Mtime, fi.ModTime().UnixMilli())
	}
}

// 问题 5：手机 mtime 明显越界（FAT 不支持 / UnixNano 溢出）→ init 时钳到合理范围，commit 成功。
func TestInitClampsMtime(t *testing.T) {
	for _, mt := range []int64{math.MaxInt64, math.MinInt64, -1, 1 << 62} {
		s, _ := newSvc(t, nil)
		sh := Share{ID: "s1", Root: t.TempDir()}
		data := []byte("photo")
		req := initReq(sh, "Camera/a.jpg", data)
		req.Mtime = mt
		res, err := s.Init(t.Context(), req)
		if err != nil {
			t.Fatal(err)
		}
		sess, _ := s.Session("dev1", res.UploadID)
		s.Put(sess, sh.Root, 0, int64(len(data)), bytes.NewReader(data), nil)
		rc, _, err := s.Commit(t.Context(), sess, sh.Root)
		if err != nil {
			t.Fatalf("mtime %d: %v", mt, err)
		}
		got := time.UnixMilli(rc.Mtime)
		if got.Year() < 1980 || got.Year() > 2107 {
			t.Errorf("mtime %d 落地为 %v", mt, got)
		}
	}
}

// 问题 6：可复用会话先于目标处同名同大小文件的全量哈希。
func TestInitReusesSessionBeforeHashing(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	os.MkdirAll(abs(sh.Root, "Pixel 8/Camera"), 0o755)
	os.WriteFile(abs(sh.Root, "Pixel 8/Camera/a.jpg"), []byte("PC-VERSION"), 0o644) // 同大小不同内容
	data := []byte("phone-vers")
	hashes := 0
	s.fault = func(step string) error {
		if step == "init-hash" {
			hashes++
		}
		return nil
	}
	r1, err := s.Init(t.Context(), initReq(sh, "Camera/a.jpg", data))
	if err != nil || hashes != 1 {
		t.Fatalf("首次 init: %+v %v hashes=%d", r1, err, hashes)
	}
	r2, err := s.Init(t.Context(), initReq(sh, "Camera/a.jpg", data))
	if err != nil || r2.UploadID != r1.UploadID {
		t.Fatalf("应复用会话: %+v %v", r2, err)
	}
	if hashes != 1 {
		t.Errorf("复用会话前不应再哈希目标文件: hashes=%d", hashes)
	}
}

// 问题 6：客户端断开（ctx 取消）→ init 的全量哈希中止，返回错误、不建会话。
func TestInitHashHonorsContext(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	os.MkdirAll(abs(sh.Root, "Pixel 8/Camera"), 0o755)
	os.WriteFile(abs(sh.Root, "Pixel 8/Camera/a.jpg"), []byte("PC-VERSION"), 0o644)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	_, err := s.Init(ctx, initReq(sh, "Camera/a.jpg", []byte("phone-vers")))
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("应返回 context.Canceled: %v", err)
	}
	if n := sessionRows(t, s); n != 0 {
		t.Errorf("不应建会话: %d", n)
	}
}

// 问题 6：同一落地文件、同一内容不产生重复 sync_items（init 补记录与 commit duplicate 都复用已有记录）。
func TestNoDuplicateItems(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	data := []byte("photo")
	rc, _, err := s.Commit(t.Context(), begin(t, s, sh, "dev1", "Camera/a.jpg", data), sh.Root)
	if err != nil {
		t.Fatal(err)
	}
	// 落地文件 mtime 被改（秒传的廉价检查不过）→ init 第 4 步补记录
	other := time.Date(2025, 1, 1, 0, 0, 0, 0, time.UTC)
	os.Chtimes(abs(sh.Root, rc.Path), other, other)
	res, err := s.Init(t.Context(), initReq(sh, "Camera/a.jpg", data))
	if err != nil || !res.Exists {
		t.Fatalf("init: %+v %v", res, err)
	}
	if res.Receipt.ItemID != rc.ItemID || res.Receipt.Mtime != other.UnixMilli() {
		t.Errorf("应复用记录并更新 mtime: %+v（原 %d）", res.Receipt, rc.ItemID)
	}
	if n := countItems(t, s); n != 1 {
		t.Errorf("sync_items %d 行", n)
	}
}

// 问题 7：ctx 取消后哈希在一个块内返回。
func TestHashFileHonorsContext(t *testing.T) {
	s, _ := newSvc(t, nil)
	p := filepath.Join(t.TempDir(), "big")
	os.WriteFile(p, make([]byte, 8*chunkSize), 0o644)
	f, err := os.Open(p)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := s.hashFile(ctx, f); !errors.Is(err, context.Canceled) {
		t.Fatalf("应返回 context.Canceled: %v", err)
	}
	if pos, _ := f.Seek(0, io.SeekCurrent); pos > chunkSize {
		t.Errorf("取消后仍读了 %d 字节", pos)
	}
}

// 问题 7：verify 时客户端已断开 → error（不是 mismatch / missing）。
func TestVerifyCanceledIsError(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	rc, _, err := s.Commit(t.Context(), begin(t, s, sh, "dev1", "Camera/a.jpg", []byte("photo")), sh.Root)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if got := s.Verify(ctx, "dev1", sh, []VerifyItem{{ItemID: rc.ItemID, Size: rc.Size, SHA256: rc.SHA256}})[0].Status; got != "error" {
		t.Errorf("ctx 取消: %s, want error", got)
	}
}

// 问题 8：临时文件被其他句柄以不共享删除方式占住 300ms（杀软 / 网盘）→ 重试后改名成功。
func TestRenameNoReplaceRetriesSharingViolation(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "tmp"), []byte("NEW"), 0o644)
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	h := lockFile(t, filepath.Join(dir, "tmp"), windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE)
	done := make(chan struct{})
	go func() {
		time.Sleep(300 * time.Millisecond)
		windows.CloseHandle(h)
		close(done)
	}()
	err = RenameNoReplace(root, "", "tmp", "final.jpg")
	<-done
	if err != nil {
		t.Fatalf("占用释放后应改名成功: %v", err)
	}
	if got := readFile(t, dir, "final.jpg"); got != "NEW" {
		t.Fatalf("内容 %q", got)
	}
}

// 问题 9：加编号余量后单段超 255（UTF-16）或总长超限 → init 即 BAD_NAME，不等到 commit 才 500。
func TestInitRejectsNamesTooLongForNumbering(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	data := []byte("photo")
	long := strings.Repeat("a", 248) + ".jpg" // 252 字符
	os.MkdirAll(abs(sh.Root, "Pixel 8/Camera"), 0o755)
	os.WriteFile(abs(sh.Root, "Pixel 8/Camera/"+long), []byte("other"), 0o644)
	if _, err := s.Init(t.Context(), initReq(sh, "Camera/"+long, data)); !errors.Is(err, ErrBadName) {
		t.Errorf("252 字符: %v, want ErrBadName", err)
	}
	ok := strings.Repeat("a", 244) + ".jpg" // 248 + " (9999)" = 255
	if _, err := s.Init(t.Context(), initReq(sh, "Camera/"+ok, data)); err != nil {
		t.Errorf("248 字符应可以: %v", err)
	}
	emoji := strings.Repeat("😀", 130) // 130 个字符，但 UTF-16 为 260
	if _, err := s.Init(t.Context(), initReq(sh, "Camera/"+emoji, data)); !errors.Is(err, ErrBadName) {
		t.Errorf("UTF-16 超长: %v", err)
	}
	if _, err := s.Init(t.Context(), initReq(sh, emoji+"/a.jpg", data)); !errors.Is(err, ErrBadName) {
		t.Errorf("目录段 UTF-16 超长: %v", err)
	}
	deep := strings.Repeat(strings.Repeat("d", 100)+"/", 40) + strings.Repeat("a", 46) + ".jpg" // 4090 字节，加设备目录与编号后超 4096
	if CheckClientPath(deep) != nil {
		t.Fatal("前提：客户端路径本身合法")
	}
	if _, err := s.Init(t.Context(), initReq(sh, deep, data)); !errors.Is(err, ErrBadName) {
		t.Errorf("总长超限: %v", err)
	}
	if n := sessionRows(t, s); n != 1 {
		t.Errorf("只应有 248 字符那一个会话: %d", n)
	}
}

// 问题 10c：init 建临时文件期间（行已写、文件未建）清理运行 → 不得删行，会话可用、无孤儿。
func TestInitSessionSurvivesCleanupDuringCreate(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	roots := map[string]string{"s1": sh.Root}
	var other *Session
	s.fault = func(step string) error {
		if step == "init-create" {
			s.Cleanup(roots)
			var id string
			s.DB.QueryRow(`SELECT id FROM sync_uploads`).Scan(&id)
			if x, err := s.Session("dev1", id); err == nil {
				other = x
				s.Status(x, sh.Root) // 并发 init 的会话复用会调 Status → received
			}
		}
		return nil
	}
	data := []byte("photo")
	res, err := s.Init(t.Context(), initReq(sh, "Camera/a.jpg", data))
	s.fault = nil
	if err != nil || other == nil {
		t.Fatalf("init: %+v %v", res, err)
	}
	sess, err := s.Session("dev1", res.UploadID)
	if err != nil {
		t.Fatalf("会话被清理掉: %v（临时文件 %v）", err, tmpFiles(t, sh.Root))
	}
	if off, _, err := s.Status(sess, sh.Root); err != nil || off != 0 {
		t.Fatalf("Status: %d %v", off, err)
	}
}

// 问题 10d：Cleanup 取快照后会话被续期（PUT 结束时 touch）→ 不得按快照里的旧 updated_at 删除。
func TestCleanupRechecksExpiry(t *testing.T) {
	s, c := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	sess := begin(t, s, sh, "dev1", "Camera/a.jpg", nil)
	c.add(25 * time.Hour)
	s.fault = func(step string) error {
		if step == "cleanup" {
			s.touch(sess.ID, 0)
		}
		return nil
	}
	s.Cleanup(map[string]string{"s1": sh.Root})
	if _, err := s.Session("dev1", sess.ID); err != nil {
		t.Fatalf("续期后的会话被删: %v", err)
	}
	if tf := tmpFiles(t, sh.Root); len(tf) != 1 {
		t.Fatalf("临时文件: %v", tf)
	}
}
