package syncup

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"lfb/server/internal/store"
)

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *clock) add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func newSvc(t *testing.T, db *sql.DB) (*Service, *clock) {
	t.Helper()
	if db == nil {
		var err error
		db, err = store.Open(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { db.Close() })
	}
	c := &clock{t: time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)}
	s := New(db)
	s.Now = c.now
	s.FreeSpace = func(string) (uint64, uint64, error) { return 1 << 50, 1 << 50, nil }
	return s, c
}

func sum(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

const mtime = int64(1732252800123)

// begin 建会话并上传全部内容（不 commit）。
func begin(t *testing.T, s *Service, sh Share, dev, p string, data []byte) *Session {
	t.Helper()
	res, err := s.Init(t.Context(), InitReq{Device: dev, DeviceName: "Pixel 8", Share: sh, Path: p, Src: "/sdcard/" + p,
		Size: int64(len(data)), SHA256: sum(data), Mtime: mtime})
	if err != nil || res.Exists {
		t.Fatalf("Init(%s): %+v %v", p, res, err)
	}
	sess, err := s.Session(dev, res.UploadID)
	if err != nil {
		t.Fatal(err)
	}
	if len(data) > 0 {
		if _, err := s.Put(sess, sh.Root, 0, int64(len(data)), bytes.NewReader(data), nil); err != nil {
			t.Fatalf("Put: %v", err)
		}
	}
	return sess
}

func readFile(t *testing.T, root, rel string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(rel)))
	if err != nil {
		t.Fatalf("读取 %s: %v", rel, err)
	}
	return string(b)
}

// tmpFiles 返回 root 下全部 .lfb-upload-* 文件（相对路径）。
func tmpFiles(t *testing.T, root string) []string {
	t.Helper()
	var out []string
	filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err == nil && strings.HasPrefix(d.Name(), TempPrefix) {
			r, _ := filepath.Rel(root, p)
			out = append(out, filepath.ToSlash(r))
		}
		return nil
	})
	return out
}

func countItems(t *testing.T, s *Service) int {
	t.Helper()
	var n int
	if err := s.DB.QueryRow(`SELECT COUNT(*) FROM sync_items`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestCheckClientPath(t *testing.T) {
	cases := map[string]error{
		"Camera/a.jpg":                       nil,
		"Camera/2026/中文 名.mp4":               nil,
		"":                                   ErrBadPath,
		"a.jpg":                              ErrBadPath, // 必须“文件夹名/文件”
		"../x/a.jpg":                         ErrBadPath,
		"Camera/../../x.jpg":                 ErrBadPath,
		"Camera/./a.jpg":                     ErrBadPath,
		"/abs/a.jpg":                         ErrBadPath,
		`\abs\a.jpg`:                         ErrBadPath,
		`..\..\x`:                            ErrBadPath,
		`Camera\..\..\x.jpg`:                 ErrBadPath,
		`\\?\C:\x`:                           ErrBadPath,
		`\\server\share\x`:                   ErrBadPath,
		"Camera//a.jpg":                      ErrBadPath,
		"Camera/":                            ErrBadPath,
		"\xff/a.jpg":                         ErrBadPath,
		strings.Repeat("a/", 2049) + "b":     ErrBadPath,
		"C:/x/a.jpg":                         ErrBadName,
		"Camera/C:x":                         ErrBadName,
		"Camera/a.txt::$DATA":                ErrBadName,
		"Camera/CON.jpg":                     ErrBadName,
		"Camera/a.jpg.":                      ErrBadName,
		"Camera/a.jpg ":                      ErrBadName,
		"Camera/a\x01.jpg":                   ErrBadName,
		"Camera/a?.jpg":                      ErrBadName,
		`Camera/a\b.jpg`:                     ErrBadName,
		"Camera/.hidden.jpg":                 ErrBadName,
		".Camera/a.jpg":                      ErrBadName,
		"Camera/.lfb-upload-x":               ErrBadName,
		"Camera/desktop.ini":                 ErrBadName,
		"Camera/" + strings.Repeat("长", 256): ErrBadName,
	}
	for p, want := range cases {
		if got := CheckClientPath(p); !errors.Is(got, want) || (want == nil) != (got == nil) {
			t.Errorf("CheckClientPath(%q) = %v, want %v", p, got, want)
		}
	}
}

func TestDirName(t *testing.T) {
	cases := map[string]string{
		"Pixel 8":       "Pixel 8",
		"小米 14":         "小米 14",
		"a:b?c*d":       "a_b_c_d",
		`a/b\c`:         "a_b_c",
		"..hi.. ":       "hi",
		"x\x01y":        "x_y",
		"CON":           "_CON",
		"nul.phone":     "_nul.phone",
		"":              "手机",
		"...":           "手机",
		"desktop.ini":   "手机",
		".lfb-upload-x": "lfb-upload-x",
	}
	for in, want := range cases {
		if got := DirName(in); got != want {
			t.Errorf("DirName(%q) = %q, want %q", in, got, want)
		}
	}
}

// 设备目录首次生成后固定（改名不影响）；同一片库内不同设备不重名（大小写不敏感）。
func TestDeviceDirFixedAndUnique(t *testing.T) {
	s, _ := newSvc(t, nil)
	get := func(dev, share, name string) string {
		t.Helper()
		d, err := s.DeviceDir(dev, share, name)
		if err != nil {
			t.Fatal(err)
		}
		return d
	}
	if d := get("dev1", "s1", "Pixel"); d != "Pixel" {
		t.Fatalf("首次: %q", d)
	}
	if d := get("dev1", "s1", "改名后"); d != "Pixel" {
		t.Errorf("设备改名后目录应不变: %q", d)
	}
	if d := get("dev2", "s1", "pixel"); d != "pixel (1)" {
		t.Errorf("他设备同名应加序号: %q", d)
	}
	if d := get("dev2", "s2", "pixel"); d != "pixel" {
		t.Errorf("不同片库互不影响: %q", d)
	}
}

// RenameNoReplace：目标已存在时失败（fs.ErrExist），目标字节与临时文件都不变。
// 对照：os.Root.Rename 在 Windows 上会覆盖已存在的目标，因此不能用于落地。
func TestRenameNoReplace(t *testing.T) {
	dir := t.TempDir()
	os.MkdirAll(filepath.Join(dir, "sub"), 0o755)
	os.WriteFile(filepath.Join(dir, "sub", "tmp"), []byte("NEW"), 0o644)
	os.WriteFile(filepath.Join(dir, "sub", "target.jpg"), []byte("OLD"), 0o644)
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()

	err = RenameNoReplace(root, "sub", "tmp", "target.jpg")
	if !errors.Is(err, fs.ErrExist) {
		t.Fatalf("目标已存在应返回 ErrExist: %v", err)
	}
	if err := RenameNoReplace(root, "sub", "tmp", "TARGET.JPG"); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("大小写不同的已存在目标同样不得覆盖: %v", err)
	}
	if got := readFile(t, dir, "sub/target.jpg"); got != "OLD" {
		t.Fatalf("目标被覆盖: %q", got)
	}
	if got := readFile(t, dir, "sub/tmp"); got != "NEW" {
		t.Fatalf("临时文件应原样保留: %q", got)
	}
	if err := RenameNoReplace(root, "sub", "tmp", "new.jpg"); err != nil {
		t.Fatal(err)
	}
	if got := readFile(t, dir, "sub/new.jpg"); got != "NEW" {
		t.Fatalf("改名后内容: %q", got)
	}
	if _, err := os.Stat(filepath.Join(dir, "sub", "tmp")); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal("改名后临时文件应不在")
	}
	// 目录为片库根
	os.WriteFile(filepath.Join(dir, "t2"), []byte("x"), 0o644)
	if err := RenameNoReplace(root, "", "t2", "t3"); err != nil {
		t.Fatal(err)
	}
}

// commit 时选名与改名之间，外部程序在目标处写入同名文件：不得覆盖，落地为下一个序号（S12、R6）。
func TestCommitDoesNotOverwriteFileCreatedDuringCommit(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	sess := begin(t, s, sh, "dev1", "Camera/a.jpg", []byte("phone"))
	s.fault = func(step string) error {
		if step == "rename" {
			os.WriteFile(filepath.Join(sh.Root, "Pixel 8", "Camera", "a.jpg"), []byte("EXTERNAL"), 0o644)
		}
		return nil
	}
	rc, dup, err := s.Commit(t.Context(), sess, sh.Root)
	if err != nil || dup {
		t.Fatalf("Commit: %+v %v %v", rc, dup, err)
	}
	if rc.Path != "Pixel 8/Camera/a (1).jpg" {
		t.Errorf("落地路径 %q", rc.Path)
	}
	if got := readFile(t, sh.Root, "Pixel 8/Camera/a.jpg"); got != "EXTERNAL" {
		t.Fatalf("外部文件被覆盖: %q", got)
	}
	if got := readFile(t, sh.Root, rc.Path); got != "phone" {
		t.Fatalf("落地内容 %q", got)
	}
}

// 两个会话并发 commit 同名不同内容 → 各自不同名字，无覆盖（S12）。
// 不同手机文件映射到同一目标路径（如内部存储与 SD 卡各有一个 Camera 文件夹）。
func TestConcurrentCommitSameName(t *testing.T) {
	s, _ := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	const n = 4
	var sessions []*Session
	for i := range n {
		data := []byte(fmt.Sprint("content-", i))
		res, err := s.Init(t.Context(), InitReq{Device: "dev1", DeviceName: "Pixel 8", Share: sh, Path: "Camera/a.jpg",
			Src: fmt.Sprintf("/storage/%d/Camera/a.jpg", i), Size: int64(len(data)), SHA256: sum(data), Mtime: mtime})
		if err != nil {
			t.Fatal(err)
		}
		sess, _ := s.Session("dev1", res.UploadID)
		if _, err := s.Put(sess, sh.Root, 0, int64(len(data)), bytes.NewReader(data), nil); err != nil {
			t.Fatal(err)
		}
		sessions = append(sessions, sess)
	}
	var wg sync.WaitGroup
	paths := make([]string, n)
	errs := make([]error, n)
	for i := range n {
		wg.Go(func() {
			rc, _, err := s.Commit(t.Context(), sessions[i], sh.Root)
			paths[i], errs[i] = rc.Path, err
		})
	}
	wg.Wait()
	seen := map[string]bool{}
	for i := range n {
		if errs[i] != nil {
			t.Fatalf("commit %d: %v", i, errs[i])
		}
		if seen[strings.ToLower(paths[i])] {
			t.Fatalf("重复落地名 %q", paths[i])
		}
		seen[strings.ToLower(paths[i])] = true
		if got := readFile(t, sh.Root, paths[i]); got != fmt.Sprint("content-", i) {
			t.Errorf("%s 内容 %q", paths[i], got)
		}
	}
}

// commit 各步注入失败 → 无回执、无记录、无落地文件；改名前的失败（临时 I/O 错误）保留临时文件与会话，
// 故障消除后重试 commit 成功；写记录失败时落地文件保留，再 init 补记录（S10、R2）。
func TestCommitFaults(t *testing.T) {
	for _, step := range []string{"sync", "hash", "rename", "record"} {
		t.Run(step, func(t *testing.T) {
			s, _ := newSvc(t, nil)
			sh := Share{ID: "s1", Root: t.TempDir()}
			data := []byte("photo-bytes")
			sess := begin(t, s, sh, "dev1", "Camera/a.jpg", data)
			boom := errors.New("注入失败")
			s.fault = func(st string) error {
				if st == step {
					return boom
				}
				return nil
			}
			rc, _, err := s.Commit(t.Context(), sess, sh.Root)
			if err == nil || rc.ItemID != 0 {
				t.Fatalf("应失败且无回执: %+v %v", rc, err)
			}
			if n := countItems(t, s); n != 0 {
				t.Errorf("sync_items 有 %d 行", n)
			}
			_, statErr := os.Stat(filepath.Join(sh.Root, "Pixel 8", "Camera", "a.jpg"))
			if step != "record" {
				if statErr == nil {
					t.Fatal("失败后不应有落地文件")
				}
				if tf := tmpFiles(t, sh.Root); len(tf) != 1 {
					t.Errorf("临时 I/O 失败应保留已收全的临时文件: %v", tf)
				}
				again, err := s.Session("dev1", sess.ID)
				if err != nil {
					t.Fatalf("会话应保留: %v", err)
				}
				s.fault = nil
				rc, _, err := s.Commit(t.Context(), again, sh.Root)
				if err != nil || rc.Path != "Pixel 8/Camera/a.jpg" || readFile(t, sh.Root, rc.Path) != string(data) {
					t.Fatalf("重试 commit: %+v %v", rc, err)
				}
				return
			}
			if tf := tmpFiles(t, sh.Root); len(tf) != 0 {
				t.Errorf("临时文件残留: %v", tf)
			}
			if _, err := s.Session("dev1", sess.ID); !errors.Is(err, ErrNotFound) {
				t.Errorf("会话应已删除: %v", err)
			}
			if statErr != nil {
				t.Fatal("写记录失败时落地文件应保留")
			}
			s.fault = nil
			res, err := s.Init(t.Context(), InitReq{Device: "dev1", DeviceName: "Pixel 8", Share: sh, Path: "Camera/a.jpg",
				Size: int64(len(data)), SHA256: sum(data), Mtime: mtime})
			if err != nil || !res.Exists || res.Receipt.Path != "Pixel 8/Camera/a.jpg" || res.Receipt.ItemID == 0 {
				t.Fatalf("再 init 应补记录: %+v %v", res, err)
			}
		})
	}
}

// 会话 24 小时无活动 → 清理临时文件与会话；未过期会话在服务端重启后可续传（S18、S19）。
func TestCleanupAndResumeAfterRestart(t *testing.T) {
	s, c := newSvc(t, nil)
	sh := Share{ID: "s1", Root: t.TempDir()}
	data := []byte("0123456789")
	old := begin(t, s, sh, "dev1", "Camera/old.jpg", nil)
	c.add(20 * time.Hour)
	res, err := s.Init(t.Context(), InitReq{Device: "dev1", DeviceName: "Pixel 8", Share: sh, Path: "Camera/new.jpg",
		Size: int64(len(data)), SHA256: sum(data), Mtime: mtime})
	if err != nil {
		t.Fatal(err)
	}
	fresh, _ := s.Session("dev1", res.UploadID)
	if _, err := s.Put(fresh, sh.Root, 0, 4, bytes.NewReader(data[:4]), nil); err != nil {
		t.Fatal(err)
	}
	c.add(5 * time.Hour) // old 已 25 小时无活动，fresh 5 小时
	if _, err := s.Session("dev1", old.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("过期会话应视为不存在: %v", err)
	}
	s.Cleanup(map[string]string{"s1": sh.Root})
	tf := tmpFiles(t, sh.Root)
	if len(tf) != 1 || !strings.HasSuffix(tf[0], filepath.Base(fresh.TmpPath)) {
		t.Fatalf("应只保留未过期会话的临时文件: %v", tf)
	}
	var n int
	s.DB.QueryRow(`SELECT COUNT(*) FROM sync_uploads`).Scan(&n)
	if n != 1 {
		t.Fatalf("会话行 %d", n)
	}

	// 模拟重启：新 Service、同一数据库
	s2, c2 := newSvc(t, s.DB)
	c2.t = c.now()
	s2.Cleanup(map[string]string{"s1": sh.Root})
	sess, err := s2.Session("dev1", fresh.ID)
	if err != nil || sess.Received != 4 {
		t.Fatalf("重启后会话: %+v %v", sess, err)
	}
	if _, err := s2.Put(sess, sh.Root, 4, 6, bytes.NewReader(data[4:]), nil); err != nil {
		t.Fatal(err)
	}
	rc, _, err := s2.Commit(t.Context(), sess, sh.Root)
	if err != nil || readFile(t, sh.Root, rc.Path) != string(data) {
		t.Fatalf("续传后 commit: %+v %v", rc, err)
	}

	// 片库已从配置中移除：只删行
	gone := begin(t, s2, sh, "dev1", "Camera/g.jpg", nil)
	s2.Cleanup(map[string]string{})
	if _, err := s2.Session("dev1", gone.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("片库移除后会话应删除: %v", err)
	}
}
