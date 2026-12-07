package api

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"lfb/server/internal/auth"
	"lfb/server/internal/config"
	"lfb/server/internal/store"
	"lfb/server/internal/syncup"
)

// syncEnv：dev1、dev2 设备名都是 "Pixel 8"（设备目录分别为 "Pixel 8" 与 "Pixel 8 (1)"）。共享：
//
//	up     全部设备可见，允许上传
//	noup   全部设备可见，不允许上传
//	only2  仅 dev2 可见，允许上传
//	vlt    加密片库，允许上传
//	gone   路径不存在（离线），允许上传
type syncEnv struct {
	t          *testing.T
	s          *Server
	root       string // up / noup / only2 / vlt 共用
	tok1, tok2 string
	free       uint64
}

func newSyncEnv(t *testing.T) *syncEnv {
	t.Helper()
	e := &syncEnv{t: t, root: t.TempDir(), free: 1 << 50}
	svc, err := auth.New(t.TempDir(), time.Now)
	if err != nil {
		t.Fatal(err)
	}
	e.tok1, _ = svc.Store.Add("dev1", "Pixel 8")
	e.tok2, _ = svc.Store.Add("dev2", "Pixel 8")
	db, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	up := config.Perms{Upload: true}
	cfg, err := config.Load(t.TempDir()) // 需可保存：测试中会经 Config.Update 修改权限
	if err != nil {
		t.Fatal(err)
	}
	cfg.Shares = []config.Share{
		{ID: "up", Name: "备份", Path: e.root, Perms: up},
		{ID: "noup", Name: "只读", Path: e.root},
		{ID: "only2", Name: "仅 2", Path: e.root, Perms: up, Devices: []string{"dev2"}},
		{ID: "vlt", Name: "片库", Path: e.root, Perms: up, Vault: &config.Vault{Enabled: true, PasswordHash: "x"}},
		{ID: "gone", Name: "移动硬盘", Path: filepath.Join(e.root, "no-such-dir"), Perms: up},
	}
	sy := syncup.New(db)
	sy.FreeSpace = func(string) (uint64, uint64, error) { return e.free, 10 << 30, nil } // 预留余量 = 2 GiB
	e.s = &Server{Config: config.NewStore(cfg), Auth: svc, Store: db, Sync: sy}
	return e
}

func sha(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

const phoneMtime = int64(1732252800123)

func (e *syncEnv) do(method, target, tok string, body []byte, hdr ...string) *httptest.ResponseRecorder {
	e.t.Helper()
	r := httptest.NewRequest(method, target, bytes.NewReader(body))
	if tok != "" {
		r.Header.Set("Authorization", "Bearer "+tok)
	}
	if method == "POST" {
		r.Header.Set("Content-Type", "application/json")
	} else if method == "PUT" {
		r.Header.Set("Content-Type", "application/octet-stream")
	}
	for i := 0; i+1 < len(hdr); i += 2 {
		r.Header.Set(hdr[i], hdr[i+1])
	}
	w := httptest.NewRecorder()
	e.s.Handler().ServeHTTP(w, r)
	return w
}

func jsonBody(v any) []byte {
	b, _ := json.Marshal(v)
	return b
}

func (e *syncEnv) init(tok, share, p string, data []byte, hdr ...string) *httptest.ResponseRecorder {
	e.t.Helper()
	return e.do("POST", "/api/sync/init", tok, jsonBody(map[string]any{"share": share, "path": p,
		"src": "/storage/emulated/0/DCIM/" + p, "size": len(data), "sha256": sha(data), "mtime": phoneMtime}), hdr...)
}

type initResp struct {
	Exists   bool
	UploadID string
	Offset   int64
	Receipt  receipt
}

type receipt struct {
	ItemID int64
	Path   string
	Size   int64
	SHA256 string
	Mtime  int64
}

func decodeAs[T any](t *testing.T, w *httptest.ResponseRecorder) T {
	t.Helper()
	var v T
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil {
		t.Fatalf("解析响应 %q: %v", w.Body, err)
	}
	return v
}

// begin 发起 init，要求新建会话。
func (e *syncEnv) begin(tok, p string, data []byte) string {
	e.t.Helper()
	w := e.init(tok, "up", p, data)
	r := decodeAs[initResp](e.t, w)
	if w.Code != 200 || r.Exists || r.UploadID == "" {
		e.t.Fatalf("init %s: %d %s", p, w.Code, w.Body)
	}
	return r.UploadID
}

func (e *syncEnv) put(tok, id string, off int64, data []byte) *httptest.ResponseRecorder {
	e.t.Helper()
	return e.do("PUT", fmt.Sprintf("/api/sync/upload/%s?offset=%d", id, off), tok, data)
}

func (e *syncEnv) commit(tok, id string) *httptest.ResponseRecorder {
	e.t.Helper()
	return e.do("POST", "/api/sync/upload/"+id+"/commit", tok, nil)
}

// upload 完整上传并 commit，返回回执。
func (e *syncEnv) upload(tok, p string, data []byte) receipt {
	e.t.Helper()
	id := e.begin(tok, p, data)
	if len(data) > 0 {
		if w := e.put(tok, id, 0, data); w.Code != 200 {
			e.t.Fatalf("put: %d %s", w.Code, w.Body)
		}
	}
	w := e.commit(tok, id)
	if w.Code != 200 {
		e.t.Fatalf("commit: %d %s", w.Code, w.Body)
	}
	return decodeAs[struct{ Receipt receipt }](e.t, w).Receipt
}

func (e *syncEnv) verify(tok, share string, items ...map[string]any) *httptest.ResponseRecorder {
	e.t.Helper()
	return e.do("POST", "/api/sync/verify", tok, jsonBody(map[string]any{"share": share, "items": items}))
}

func (e *syncEnv) verifyOne(tok string, rc receipt, sha256 string) string {
	e.t.Helper()
	w := e.verify(tok, "up", map[string]any{"itemId": rc.ItemID, "size": rc.Size, "sha256": sha256})
	if w.Code != 200 {
		e.t.Fatalf("verify: %d %s", w.Code, w.Body)
	}
	r := decodeAs[struct {
		Items []struct {
			ItemID int64
			Status string
		}
	}](e.t, w)
	if len(r.Items) != 1 || r.Items[0].ItemID != rc.ItemID {
		e.t.Fatalf("verify 响应 %s", w.Body)
	}
	return r.Items[0].Status
}

func (e *syncEnv) read(rel string) string {
	e.t.Helper()
	b, err := os.ReadFile(filepath.Join(e.root, filepath.FromSlash(rel)))
	if err != nil {
		e.t.Fatalf("读取 %s: %v", rel, err)
	}
	return string(b)
}

// entries 返回 dir 下全部文件与目录（相对路径），用于断言“无文件创建”。
func entries(t *testing.T, dir string) []string {
	t.Helper()
	var out []string
	filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err == nil && p != dir {
			r, _ := filepath.Rel(dir, p)
			out = append(out, r)
		}
		return nil
	})
	return out
}

func TestSyncUploadFlow(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("hello photo")
	rc := e.upload(e.tok1, "Camera/2026/IMG_0001.jpg", data)
	if rc.Path != "Pixel 8/Camera/2026/IMG_0001.jpg" || rc.Size != int64(len(data)) || rc.SHA256 != sha(data) ||
		rc.Mtime != phoneMtime || rc.ItemID == 0 {
		t.Fatalf("回执 %+v", rc)
	}
	if e.read(rc.Path) != string(data) {
		t.Fatal("落地内容不符")
	}
	// S23：落地文件 mtime 等于手机 mtime
	fi, _ := os.Stat(filepath.Join(e.root, filepath.FromSlash(rc.Path)))
	if fi.ModTime().UnixMilli() != phoneMtime {
		t.Errorf("落地 mtime %d, want %d", fi.ModTime().UnixMilli(), phoneMtime)
	}
	// 0 字节文件：init 后直接 commit
	if rc := e.upload(e.tok1, "Camera/empty.txt", nil); e.read(rc.Path) != "" {
		t.Error("空文件")
	}
	// GET / HEAD 续传位置
	data2 := []byte("second photo")
	id := e.begin(e.tok1, "Camera/b.jpg", data2)
	e.put(e.tok1, id, 0, data2[:3])
	w := e.do("GET", "/api/sync/upload/"+id, e.tok1, nil)
	st := decodeAs[struct {
		Offset, Size int64
		ExpiresAt    string
	}](t, w)
	if w.Code != 200 || st.Offset != 3 || st.Size != int64(len(data2)) || st.ExpiresAt == "" {
		t.Fatalf("GET 状态: %d %s", w.Code, w.Body)
	}
	if w := e.do("HEAD", "/api/sync/upload/"+id, e.tok1, nil); w.Code != 200 || w.Header().Get("Upload-Offset") != "3" {
		t.Fatalf("HEAD: %d %v", w.Code, w.Header())
	}
	// 同 path 同 sha256 的会话复用
	if r := decodeAs[initResp](t, e.init(e.tok1, "up", "Camera/b.jpg", data2)); r.UploadID != id || r.Offset != 3 {
		t.Fatalf("会话复用: %+v", r)
	}
}

// S1 + 强制前缀：非法 / 逃逸路径一律 400，片库内不创建任何文件或目录。
func TestSyncInitBadPaths(t *testing.T) {
	e := newSyncEnv(t)
	before := entries(t, e.root)
	bad := map[string]string{
		"../x/a.jpg":           CodeBadPath,
		"Camera/../../x.jpg":   CodeBadPath,
		"Camera/../../../a":    CodeBadPath,
		"a/../../b":            CodeBadPath,
		"/abs/a.jpg":           CodeBadPath,
		`\\?\C:\x.jpg`:         CodeBadPath,
		`..\..\x.jpg`:          CodeBadPath,
		"a.jpg":                CodeBadPath,
		"":                     CodeBadPath,
		"C:/Windows/x.jpg":     CodeBadName,
		"Camera/C:x":           CodeBadName,
		"Camera/CON.jpg":       CodeBadName,
		"Camera/a.jpg.":        CodeBadName,
		"Camera/a.jpg ":        CodeBadName,
		"Camera/a\x01.jpg":     CodeBadName,
		"Camera/.hidden":       CodeBadName,
		"Camera/.lfb-upload-x": CodeBadName,
		"Camera/a?.jpg":        CodeBadName,
	}
	for p, code := range bad {
		wantErr(t, e.init(e.tok1, "up", p, []byte("x")), 400, code, p)
	}
	// 合法路径但 sha256 / size 非法
	wantErr(t, e.do("POST", "/api/sync/init", e.tok1, jsonBody(map[string]any{"share": "up", "path": "C/a.jpg",
		"size": 1, "sha256": strings.Repeat("A", 64), "mtime": 1})), 400, CodeBadPath, "大写 sha256")
	wantErr(t, e.do("POST", "/api/sync/init", e.tok1, jsonBody(map[string]any{"share": "up", "path": "C/a.jpg",
		"size": -1, "sha256": sha(nil), "mtime": 1})), 400, CodeBadPath, "负 size")
	wantErr(t, e.do("POST", "/api/sync/init", e.tok1, []byte("{")), 400, CodeBadPath, "非 JSON")
	if after := entries(t, e.root); len(after) != len(before) {
		t.Fatalf("不应创建任何文件: %v", after)
	}
}

// S2：设备目录或其下是指向片库外的目录联接 → 不在片库外写入。
func TestSyncJunctionEscape(t *testing.T) {
	e := newSyncEnv(t)
	outside := t.TempDir()
	mklinkJ(t, filepath.Join(e.root, "Pixel 8"), outside)
	wantErr(t, e.init(e.tok1, "up", "Camera/a.jpg", []byte("x")), 404, CodeNotFound, "设备目录为联接")
	os.Remove(filepath.Join(e.root, "Pixel 8"))
	os.Mkdir(filepath.Join(e.root, "Pixel 8"), 0o755)
	mklinkJ(t, filepath.Join(e.root, "Pixel 8", "Camera"), outside)
	wantErr(t, e.init(e.tok1, "up", "Camera/a.jpg", []byte("x")), 404, CodeNotFound, "文件夹为联接")
	if got := entries(t, outside); len(got) != 0 {
		t.Fatalf("片库外被写入: %v", got)
	}
}

// S3：无 upload 权限 → 所有同步接口 403（路径合法时）。
func TestSyncNoUploadPerm(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("abc")
	rc := e.upload(e.tok1, "Camera/a.jpg", data)
	id := e.begin(e.tok1, "Camera/b.jpg", []byte("bbb"))
	wantErr(t, e.init(e.tok1, "noup", "Camera/c.jpg", data), 403, CodeForbidden, "init")
	wantErr(t, e.verify(e.tok1, "noup", map[string]any{"itemId": rc.ItemID, "size": 3, "sha256": sha(data)}), 403, CodeForbidden, "verify")
	wantErr(t, e.do("GET", "/api/sync/manifest?share=noup", e.tok1, nil), 403, CodeForbidden, "manifest")
	// 会话建立后关闭上传权限
	e.s.Config.Update(func(c *config.Config) error { c.Shares[0].Perms.Upload = false; return nil })
	wantErr(t, e.put(e.tok1, id, 0, data), 403, CodeForbidden, "put")
	wantErr(t, e.do("GET", "/api/sync/upload/"+id, e.tok1, nil), 403, CodeForbidden, "get")
	wantErr(t, e.commit(e.tok1, id), 403, CodeForbidden, "commit")
	if w := e.do("HEAD", "/api/sync/upload/"+id, e.tok1, nil); w.Code != 403 {
		t.Errorf("head: %d", w.Code)
	}
}

// S4：片库不存在 / 不可见 / 加密片库（带与不带 X-Vault）→ 404，响应与不存在完全相同；离线 → 503。
func TestSyncShareHidden(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("abc")
	ref := e.init(e.tok1, "nope", "Camera/a.jpg", data)
	wantErr(t, ref, 404, CodeNotFound, "不存在")
	for _, c := range []struct {
		share string
		hdr   []string
	}{{"only2", nil}, {"vlt", nil}, {"vlt", []string{"X-Vault", "anything"}}} {
		w := e.init(e.tok1, c.share, "Camera/a.jpg", data, c.hdr...)
		if w.Code != 404 || w.Body.String() != ref.Body.String() {
			t.Errorf("%s %v: %d %s", c.share, c.hdr, w.Code, w.Body)
		}
		w = e.verify(e.tok1, c.share, map[string]any{"itemId": 1, "size": 3, "sha256": sha(data)})
		if w.Code != 404 || w.Body.String() != ref.Body.String() {
			t.Errorf("verify %s: %d %s", c.share, w.Code, w.Body)
		}
		w = e.do("GET", "/api/sync/manifest?share="+c.share, e.tok1, nil, c.hdr...)
		if w.Code != 404 || w.Body.String() != ref.Body.String() {
			t.Errorf("manifest %s: %d %s", c.share, w.Code, w.Body)
		}
	}
	// 不可见优先于路径校验
	wantErr(t, e.init(e.tok1, "vlt", "../x", data), 404, CodeNotFound, "加密片库 + 非法路径")
	wantErr(t, e.init(e.tok1, "gone", "Camera/a.jpg", data), 503, CodeShareOffline, "离线")
	// 会话建立后片库被设为加密片库 → 会话接口 404
	id := e.begin(e.tok1, "Camera/a.jpg", data)
	e.s.Config.Update(func(c *config.Config) error { c.Shares[0].Vault = &config.Vault{Enabled: true}; return nil })
	wantErr(t, e.put(e.tok1, id, 0, data), 404, CodeNotFound, "put 加密片库")
	wantErr(t, e.commit(e.tok1, id), 404, CodeNotFound, "commit 加密片库")
}

// S5：?t= 访问任一同步接口 → 401。
func TestSyncRejectsQueryToken(t *testing.T) {
	e := newSyncEnv(t)
	id := e.begin(e.tok1, "Camera/a.jpg", []byte("abc"))
	for _, c := range []struct{ method, target string }{
		{"POST", "/api/sync/init"},
		{"PUT", "/api/sync/upload/" + id + "?offset=0"},
		{"GET", "/api/sync/upload/" + id},
		{"HEAD", "/api/sync/upload/" + id},
		{"POST", "/api/sync/upload/" + id + "/commit"},
		{"POST", "/api/sync/verify"},
		{"GET", "/api/sync/manifest?share=up"},
	} {
		sep := "?"
		if strings.Contains(c.target, "?") {
			sep = "&"
		}
		w := e.do(c.method, c.target+sep+"t="+e.tok1, "", []byte("abc"))
		if w.Code != 401 {
			t.Errorf("%s %s ?t=: %d", c.method, c.target, w.Code)
		}
	}
}

// S6：他设备的 uploadId → 404；他设备的 itemId → verify unknown、manifest 不含。
func TestSyncOtherDevice(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("abc")
	id := e.begin(e.tok1, "Camera/a.jpg", data)
	wantErr(t, e.put(e.tok2, id, 0, data), 404, CodeNotFound, "put")
	wantErr(t, e.do("GET", "/api/sync/upload/"+id, e.tok2, nil), 404, CodeNotFound, "get")
	wantErr(t, e.commit(e.tok2, id), 404, CodeNotFound, "commit")
	wantErr(t, e.do("GET", "/api/sync/upload/nope", e.tok1, nil), 404, CodeNotFound, "不存在")
	e.put(e.tok1, id, 0, data)
	rc := decodeAs[struct{ Receipt receipt }](t, e.commit(e.tok1, id)).Receipt
	if st := e.verifyOne(e.tok2, rc, sha(data)); st != "unknown" {
		t.Errorf("他设备 verify: %s", st)
	}
	// 他设备落地到自己的设备目录
	rc2 := e.upload(e.tok2, "Camera/a.jpg", []byte("other"))
	if rc2.Path != "Pixel 8 (1)/Camera/a.jpg" {
		t.Errorf("dev2 设备目录: %q", rc2.Path)
	}
}

// S7、S8：偏移错位 409 附正确 offset，文件字节不变；超出声明大小 400 不写入；续传后 commit 成功。
func TestSyncOffsets(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("0123456789")
	id := e.begin(e.tok1, "Camera/v.mp4", data)
	if w := e.put(e.tok1, id, 0, data[:4]); w.Code != 200 || decodeAs[struct{ Offset int64 }](t, w).Offset != 4 {
		t.Fatalf("put: %d %s", w.Code, w.Body)
	}
	w := e.put(e.tok1, id, 2, data[2:6])
	wantErr(t, w, 409, CodeOffsetMismatch, "错位")
	if decodeAs[struct{ Offset int64 }](t, w).Offset != 4 {
		t.Errorf("409 应附 offset=4: %s", w.Body)
	}
	wantErr(t, e.put(e.tok1, id, 4, []byte("456789X")), 400, CodeBadPath, "超出大小")
	wantErr(t, e.put(e.tok1, id, 4, nil), 400, CodeBadPath, "空块")
	wantErr(t, e.put(e.tok1, id, -1, data), 400, CodeBadPath, "负偏移")
	// 未收全就 commit → 409，会话保留
	w = e.commit(e.tok1, id)
	wantErr(t, w, 409, CodeOffsetMismatch, "未收全 commit")
	if st := decodeAs[struct{ Offset int64 }](t, e.do("GET", "/api/sync/upload/"+id, e.tok1, nil)); st.Offset != 4 {
		t.Fatalf("字节应不变: %+v", st)
	}
	e.put(e.tok1, id, 4, data[4:])
	w = e.commit(e.tok1, id)
	if w.Code != 200 {
		t.Fatalf("续传后 commit: %d %s", w.Code, w.Body)
	}
	if rc := decodeAs[struct{ Receipt receipt }](t, w).Receipt; e.read(rc.Path) != string(data) {
		t.Fatal("续传内容")
	}
	// 重复 commit → 404；重新 init 命中秒传
	wantErr(t, e.commit(e.tok1, id), 404, CodeNotFound, "重复 commit")
	if r := decodeAs[initResp](t, e.init(e.tok1, "up", "Camera/v.mp4", data)); !r.Exists {
		t.Error("重新 init 应秒传")
	}
}

// S9：声明 sha256 与内容不符 → 422，无落地文件、无临时文件、无记录。
func TestSyncChecksumMismatch(t *testing.T) {
	e := newSyncEnv(t)
	id := e.begin(e.tok1, "Camera/a.jpg", []byte("expected"))
	e.put(e.tok1, id, 0, []byte("tampered"))
	wantErr(t, e.commit(e.tok1, id), 422, CodeChecksumMismatch, "sha256 不符")
	if got := entries(t, filepath.Join(e.root, "Pixel 8", "Camera")); len(got) != 0 {
		t.Fatalf("应无落地与临时文件: %v", got)
	}
	var n int
	e.s.Store.QueryRow(`SELECT COUNT(*) FROM sync_items`).Scan(&n)
	if n != 0 {
		t.Fatalf("sync_items %d 行", n)
	}
	wantErr(t, e.do("GET", "/api/sync/upload/"+id, e.tok1, nil), 404, CodeNotFound, "会话应已删除")
}

// S11：同名不同内容 → (1)，原文件字节与 mtime 不变；同名同内容 → duplicate，不产生第二份。
func TestSyncNameConflicts(t *testing.T) {
	e := newSyncEnv(t)
	dir := filepath.Join(e.root, "Pixel 8", "Camera")
	os.MkdirAll(dir, 0o755)
	orig := filepath.Join(dir, "a.jpg")
	os.WriteFile(orig, []byte("ORIGINAL"), 0o644)
	old := time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC)
	os.Chtimes(orig, old, old)

	rc := e.upload(e.tok1, "Camera/a.jpg", []byte("phone version"))
	if rc.Path != "Pixel 8/Camera/a (1).jpg" {
		t.Fatalf("应落地为 (1): %q", rc.Path)
	}
	fi, _ := os.Stat(orig)
	if e.read("Pixel 8/Camera/a.jpg") != "ORIGINAL" || !fi.ModTime().Equal(old) {
		t.Fatal("原文件被改动")
	}
	// 同名同内容：电脑上已有 b.jpg 与手机内容相同，但 init 时大小不同无法命中（先放别的内容），commit 前换成相同内容
	os.WriteFile(filepath.Join(dir, "b.jpg"), []byte("other size!!"), 0o644)
	data := []byte("same")
	id := e.begin(e.tok1, "Camera/b.jpg", data)
	e.put(e.tok1, id, 0, data)
	os.WriteFile(filepath.Join(dir, "b.jpg"), data, 0o644)
	w := e.commit(e.tok1, id)
	r := decodeAs[struct {
		Receipt   receipt
		Duplicate bool
	}](t, w)
	if w.Code != 200 || !r.Duplicate || r.Receipt.Path != "Pixel 8/Camera/b.jpg" || r.Receipt.ItemID == 0 {
		t.Fatalf("duplicate: %d %s", w.Code, w.Body)
	}
	if got := entries(t, dir); len(got) != 3 {
		t.Fatalf("不应产生第二份或残留临时文件: %v", got)
	}
	// init 时期望路径已有同名同内容 → exists 并补记录
	os.WriteFile(filepath.Join(dir, "c.jpg"), []byte("pc copy"), 0o644)
	if r := decodeAs[initResp](t, e.init(e.tok1, "up", "Camera/c.jpg", []byte("pc copy"))); !r.Exists || r.Receipt.Path != "Pixel 8/Camera/c.jpg" {
		t.Fatalf("已有同内容同名: %+v", r)
	}
}

// S13：秒传（同设备同片库同 sha256，路径不同也复用）；落地文件被删后不再秒传。
func TestSyncInstant(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("photo")
	rc := e.upload(e.tok1, "Camera/a.jpg", data)
	r := decodeAs[initResp](t, e.init(e.tok1, "up", "Moved/sub/renamed.jpg", data))
	if !r.Exists || r.Receipt.ItemID != rc.ItemID || r.Receipt.Path != rc.Path {
		t.Fatalf("秒传: %+v", r)
	}
	// 他设备不复用
	if r := decodeAs[initResp](t, e.init(e.tok2, "up", "Camera/a.jpg", data)); r.Exists {
		t.Fatal("他设备不应秒传")
	}
	os.Remove(filepath.Join(e.root, filepath.FromSlash(rc.Path)))
	if r := decodeAs[initResp](t, e.init(e.tok1, "up", "Camera/a.jpg", data)); r.Exists || r.UploadID == "" {
		t.Fatalf("落地文件被删后不应秒传: %+v", r)
	}
}

// S14：剩余空间不足 → init / PUT 507，init 不建临时文件。
func TestSyncInsufficientStorage(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("0123456789")
	id := e.begin(e.tok1, "Camera/a.jpg", data)
	e.free = 2<<30 + 5 // 预留 2 GiB 后只剩 5 字节
	before := entries(t, e.root)
	wantErr(t, e.init(e.tok1, "up", "Camera/b.jpg", data), 507, CodeInsufficientStorage, "init")
	if after := entries(t, e.root); len(after) != len(before) {
		t.Fatalf("init 507 不应建文件: %v", after)
	}
	wantErr(t, e.put(e.tok1, id, 0, data), 507, CodeInsufficientStorage, "put")
	e.free = 1 << 50
	if w := e.put(e.tok1, id, 0, data); w.Code != 200 {
		t.Fatalf("空间恢复后 put: %d", w.Code)
	}
}

// S15、S16：verify 全量重读比对，不用缓存。
func TestSyncVerify(t *testing.T) {
	e := newSyncEnv(t)
	data := []byte("ABCDEFGH")
	rc := e.upload(e.tok1, "Camera/a.jpg", data)
	abs := filepath.Join(e.root, filepath.FromSlash(rc.Path))
	if st := e.verifyOne(e.tok1, rc, sha(data)); st != "ok" {
		t.Fatalf("正常: %s", st)
	}
	// 改一个字节，大小与 mtime 都还原
	fi, _ := os.Stat(abs)
	os.WriteFile(abs, []byte("ABCDEFGX"), 0o644)
	os.Chtimes(abs, fi.ModTime(), fi.ModTime())
	if st := e.verifyOne(e.tok1, rc, sha(data)); st != "mismatch" {
		t.Errorf("改一个字节: %s", st)
	}
	os.WriteFile(abs, data, 0o644)
	if st := e.verifyOne(e.tok1, rc, sha(data)); st != "ok" {
		t.Errorf("还原后: %s", st)
	}
	if st := e.verifyOne(e.tok1, rc, sha([]byte("other"))); st != "mismatch" {
		t.Errorf("请求 sha256 与记录不同: %s", st)
	}
	os.Rename(abs, abs+".moved")
	if st := e.verifyOne(e.tok1, rc, sha(data)); st != "missing" {
		t.Errorf("改名: %s", st)
	}
	os.Rename(abs+".moved", abs)
	os.Remove(abs)
	if st := e.verifyOne(e.tok1, rc, sha(data)); st != "missing" {
		t.Errorf("删除: %s", st)
	}
	if st := e.verifyOne(e.tok1, receipt{ItemID: 99999, Size: 1}, sha(data)); st != "unknown" {
		t.Errorf("无记录: %s", st)
	}
	// S16：连续两次 verify，中间修改内容 → 第二次 mismatch
	rc2 := e.upload(e.tok1, "Camera/b.jpg", data)
	if st := e.verifyOne(e.tok1, rc2, sha(data)); st != "ok" {
		t.Fatal(st)
	}
	abs2 := filepath.Join(e.root, filepath.FromSlash(rc2.Path))
	fi, _ = os.Stat(abs2)
	os.WriteFile(abs2, []byte("abcdefgh"), 0o644)
	os.Chtimes(abs2, fi.ModTime(), fi.ModTime())
	if st := e.verifyOne(e.tok1, rc2, sha(data)); st != "mismatch" {
		t.Errorf("不得缓存: %s", st)
	}
	// verifiedAt
	w := e.verify(e.tok1, "up", map[string]any{"itemId": rc.ItemID, "size": rc.Size, "sha256": rc.SHA256})
	if !strings.Contains(w.Body.String(), "verifiedAt") {
		t.Errorf("缺 verifiedAt: %s", w.Body)
	}
}

// S17：verify 批量超限 → 400。
func TestSyncVerifyLimits(t *testing.T) {
	e := newSyncEnv(t)
	item := map[string]any{"itemId": 1, "size": 1, "sha256": sha(nil)}
	wantErr(t, e.verify(e.tok1, "up"), 400, CodeBadPath, "0 条")
	many := make([]map[string]any, 101)
	for i := range many {
		many[i] = item
	}
	wantErr(t, e.verify(e.tok1, "up", many...), 400, CodeBadPath, "101 条")
	big := map[string]any{"itemId": 1, "size": int64(1) << 30, "sha256": sha(nil)}
	big2 := map[string]any{"itemId": 2, "size": int64(1)<<30 + 1, "sha256": sha(nil)}
	wantErr(t, e.verify(e.tok1, "up", big, big2), 400, CodeBadPath, "合计超 2 GiB")
	huge := map[string]any{"itemId": 1, "size": int64(5) << 30, "sha256": sha(nil)}
	if w := e.verify(e.tok1, "up", huge); w.Code != 200 {
		t.Errorf("单条不限大小: %d %s", w.Code, w.Body)
	}
}

// S20：每设备未过期会话上限 4 → 429。
func TestSyncTooManyUploads(t *testing.T) {
	e := newSyncEnv(t)
	for i := range 4 {
		e.begin(e.tok1, fmt.Sprintf("Camera/%d.jpg", i), []byte(fmt.Sprint(i)))
	}
	wantErr(t, e.init(e.tok1, "up", "Camera/5.jpg", []byte("5")), 429, CodeTooManyUploads, "第 5 个")
	e.begin(e.tok2, "Camera/x.jpg", []byte("x")) // 他设备不受影响
}

// S21：manifest 只含本设备、分页正确、src 前缀过滤。
func TestSyncManifest(t *testing.T) {
	e := newSyncEnv(t)
	for i := range 5 {
		e.upload(e.tok1, fmt.Sprintf("Camera/%d.jpg", i), []byte(fmt.Sprint("c", i)))
	}
	e.upload(e.tok1, "Download/d.pdf", []byte("pdf"))
	e.upload(e.tok2, "Camera/other.jpg", []byte("other"))
	type page struct {
		Items []struct {
			ItemID            int64
			Src, Path, SHA256 string
			Size, Mtime       int64
			CreatedAt         string
		}
		Next *int64
	}
	var all []string
	after := int64(0)
	for {
		w := e.do("GET", fmt.Sprintf("/api/sync/manifest?share=up&limit=2&after=%d", after), e.tok1, nil)
		p := decodeAs[page](t, w)
		if w.Code != 200 {
			t.Fatalf("manifest: %d %s", w.Code, w.Body)
		}
		for _, it := range p.Items {
			all = append(all, it.Path)
			if it.CreatedAt == "" || it.SHA256 == "" || it.Src == "" {
				t.Errorf("字段缺失: %+v", it)
			}
		}
		if p.Next == nil {
			break
		}
		after = *p.Next
	}
	if len(all) != 6 || all[0] != "Pixel 8/Camera/0.jpg" || all[5] != "Pixel 8/Download/d.pdf" {
		t.Fatalf("分页结果: %v", all)
	}
	w := e.do("GET", "/api/sync/manifest?share=up&src="+"%2Fstorage%2Femulated%2F0%2FDCIM%2FDownload%2F", e.tok1, nil)
	if p := decodeAs[page](t, w); len(p.Items) != 1 || p.Items[0].Path != "Pixel 8/Download/d.pdf" || p.Next != nil {
		t.Fatalf("src 过滤: %s", w.Body)
	}
	wantErr(t, e.do("GET", "/api/sync/manifest?share=up&limit=0", e.tok1, nil), 400, CodeBadPath, "limit=0")
}

// S22：错误 message 不含真实路径；日志不含 token。
func TestSyncNoLeaks(t *testing.T) {
	e := newSyncEnv(t)
	var logBuf bytes.Buffer
	log.SetOutput(&logBuf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	data := []byte("abc")
	var bodies []string
	rec := func(w *httptest.ResponseRecorder) { bodies = append(bodies, w.Body.String()) }
	rc := e.upload(e.tok1, "Camera/a.jpg", data)
	rec(e.init(e.tok1, "up", "../x", data))
	rec(e.init(e.tok1, "up", "Camera/CON", data))
	rec(e.init(e.tok1, "gone", "Camera/a.jpg", data))
	id := e.begin(e.tok1, "Camera/b.jpg", []byte("expected"))
	rec(e.put(e.tok1, id, 3, []byte("x")))
	e.put(e.tok1, id, 0, []byte("tampered"))
	rec(e.commit(e.tok1, id))
	os.Remove(filepath.Join(e.root, filepath.FromSlash(rc.Path)))
	rec(e.verify(e.tok1, "up", map[string]any{"itemId": rc.ItemID, "size": rc.Size, "sha256": rc.SHA256}))
	e.free = 0
	rec(e.init(e.tok1, "up", "Camera/c.jpg", data))
	rec(e.do("GET", "/api/sync/upload/x?t="+e.tok1, "", nil))

	rootFwd := filepath.ToSlash(e.root)
	for _, b := range bodies {
		if strings.Contains(b, e.root) || strings.Contains(b, rootFwd) || strings.Contains(b, strings.ReplaceAll(e.root, `\`, `\\`)) {
			t.Errorf("响应含真实路径: %s", b)
		}
	}
	if strings.Contains(logBuf.String(), e.tok1) {
		t.Errorf("日志含 token: %s", logBuf.String())
	}
}

// 重装 App 后同指纹重新配对（01 §3.4、08 §9.8）：沿用原设备 ID，init 仍落在原设备目录、
// 秒传与续传会话可复用，manifest 可见原记录；旧 token 失效。
func TestSyncReinstallSameFingerprint(t *testing.T) {
	e := newSyncEnv(t)
	svc := e.s.Auth.(*auth.Service)
	fp := strings.Repeat("c3", 32)
	pair := func(deviceID string) (tok, id string) {
		t.Helper()
		pin, _ := svc.Codes.Current()
		w := e.do("POST", "/api/pair", "", jsonBody(map[string]string{
			"code": pin, "deviceName": "Mi 14", "deviceId": deviceID, "fingerprint": fp}))
		if w.Code != 200 {
			t.Fatalf("pair: %d %s", w.Code, w.Body)
		}
		r := decodeAs[struct{ Token, DeviceID string }](t, w)
		return r.Token, r.DeviceID
	}
	old, oldID := pair("install-1")
	rc := e.upload(old, "Camera/a.jpg", []byte("aaa"))
	if rc.Path != "Mi 14/Camera/a.jpg" {
		t.Fatalf("首次落地: %q", rc.Path)
	}
	half := []byte("bbbbbbbb")
	id := e.begin(old, "Camera/b.jpg", half)
	if w := e.put(old, id, 0, half[:4]); w.Code != 200 {
		t.Fatalf("put: %d %s", w.Code, w.Body)
	}

	tok, newID := pair("install-2") // 重装：App 生成了新的 deviceId
	if newID != oldID {
		t.Fatalf("应沿用原设备 ID: %q want %q", newID, oldID)
	}
	if w := e.init(old, "up", "Camera/a.jpg", []byte("aaa")); w.Code != 401 {
		t.Fatalf("旧 token 应失效: %d", w.Code)
	}
	w := e.init(tok, "up", "Camera/a.jpg", []byte("aaa"))
	if r := decodeAs[initResp](t, w); w.Code != 200 || !r.Exists || r.Receipt.ItemID != rc.ItemID || r.Receipt.Path != rc.Path {
		t.Fatalf("应秒传到原记录: %d %s", w.Code, w.Body)
	}
	w = e.init(tok, "up", "Camera/b.jpg", half)
	if r := decodeAs[initResp](t, w); w.Code != 200 || r.UploadID != id || r.Offset != 4 {
		t.Fatalf("应复用原上传会话: %d %s", w.Code, w.Body)
	}
	if rc2 := e.upload(tok, "Camera/c.jpg", []byte("ccc")); rc2.Path != "Mi 14/Camera/c.jpg" {
		t.Fatalf("新文件应落在原设备目录: %q", rc2.Path)
	}
	w = e.do("GET", "/api/sync/manifest?share=up", tok, nil)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"Mi 14/Camera/a.jpg"`) || strings.Contains(w.Body.String(), "(1)") {
		t.Fatalf("manifest 应可见原记录: %d %s", w.Code, w.Body)
	}
}

// 备份恢复到另一台手机（同 deviceId、不同指纹）：新设备拿到服务端生成的新 ID，
// 原设备 token 仍有效，两台设备的同步目录互不影响（01 §3.4）。
func TestSyncRestoredToOtherPhone(t *testing.T) {
	e := newSyncEnv(t)
	svc := e.s.Auth.(*auth.Service)
	pair := func(name, fp string) (tok, id string) {
		t.Helper()
		pin, _ := svc.Codes.Current()
		w := e.do("POST", "/api/pair", "", jsonBody(map[string]string{
			"code": pin, "deviceName": name, "deviceId": "cloned", "fingerprint": fp}))
		if w.Code != 200 {
			t.Fatalf("pair: %d %s", w.Code, w.Body)
		}
		r := decodeAs[struct{ Token, DeviceID string }](t, w)
		return r.Token, r.DeviceID
	}
	tokA, idA := pair("Mi 14", strings.Repeat("d4", 32))
	rcA := e.upload(tokA, "Camera/a.jpg", []byte("aaa"))
	tokB, idB := pair("Mi 15", strings.Repeat("e5", 32))
	if idA != "cloned" || idB == idA || idB == "" {
		t.Fatalf("设备 ID: %q %q", idA, idB)
	}
	if n := len(svc.Store.List()); n != 4 { // dev1、dev2 + 两台
		t.Fatalf("应新增两条记录: %d", n)
	}
	if w := e.init(tokA, "up", "Camera/a.jpg", []byte("aaa")); w.Code != 200 || !decodeAs[initResp](t, w).Exists {
		t.Fatalf("原设备 token 应仍有效并秒传: %d %s", w.Code, w.Body)
	}
	if rcB := e.upload(tokB, "Camera/a.jpg", []byte("aaa")); rcB.Path != "Mi 15/Camera/a.jpg" || rcB.ItemID == rcA.ItemID {
		t.Fatalf("新设备应落在自己的设备目录: %+v", rcB)
	}
	if w := e.do("GET", "/api/sync/manifest?share=up", tokB, nil); strings.Contains(w.Body.String(), "Mi 14/") {
		t.Fatalf("新设备 manifest 不应含原设备记录: %s", w.Body)
	}
}
