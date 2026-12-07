package api

import (
	"cmp"
	"encoding/json"
	"errors"
	"io"
	"log"
	"math"
	"mime"
	"net/http"
	"strconv"
	"time"
	"unicode/utf8"

	"lfb/server/internal/config"
	"lfb/server/internal/syncup"
)

// 手机文件夹同步（08 文档第 6 节）。鉴权仅 Bearer（requireDevice；不在 ?t= 白名单）。
// 检查顺序：片库不存在 / 不可见 / 加密片库 404 → 离线 503 → 路径与参数 400 → 无 upload 权限 403。

const (
	maxVerifyItems  = 100
	maxVerifyBytes  = 2 << 30 // 多条时 size 合计上限
	defaultManifest = 500
	maxManifest     = 1000
)

// syncShare 返回可作为同步目标的片库：不存在、对本设备不可见、加密片库（无论是否带 X-Vault）一律 404，
// 与不存在完全相同；离线 503。已写出错误时返回 nil。
func (s *Server) syncShare(w http.ResponseWriter, r *http.Request, id string) *config.Share {
	dev := DeviceID(r.Context())
	for _, sh := range s.allShares() {
		if sh.ID == id && visible(&sh, dev) && !isVault(&sh) {
			if shareStatus(sh.Path) != "ok" {
				writeError(w, CodeShareOffline, "共享文件夹不可用（硬盘未连接？）")
				return nil
			}
			return &sh
		}
	}
	writeError(w, CodeNotFound, "共享不存在")
	return nil
}

func syncAllowed(w http.ResponseWriter, sh *config.Share) bool {
	if !sh.Perms.Upload {
		writeError(w, CodeForbidden, "电脑已关闭该共享的上传权限")
		return false
	}
	return true
}

// syncReady 确认同步服务可用，并要求 JSON 请求体时校验 Content-Type。
func (s *Server) syncReady(w http.ResponseWriter, r *http.Request, needJSON bool) bool {
	if s.Sync == nil {
		writeError(w, CodeInternal, "同步功能不可用")
		return false
	}
	if needJSON {
		if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/json" {
			writeError(w, CodeBadPath, "参数非法")
			return false
		}
	}
	return true
}

func validSHA256(s string) bool {
	if len(s) != 64 {
		return false
	}
	for _, c := range s {
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

// writeSyncError 把 syncup 的错误映射为统一错误格式；message 不含真实路径，详情只进日志。
func writeSyncError(w http.ResponseWriter, err error) {
	var oe *syncup.OffsetError
	switch {
	case errors.As(err, &oe):
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(http.StatusConflict)
		json.NewEncoder(w).Encode(map[string]any{
			"error":  map[string]string{"code": CodeOffsetMismatch, "message": "上传位置不一致，请按 offset 续传"},
			"offset": oe.Offset,
		})
	case errors.Is(err, syncup.ErrBadPath):
		writeError(w, CodeBadPath, "参数非法")
	case errors.Is(err, syncup.ErrBadName):
		writeError(w, CodeBadName, "电脑不支持的文件名")
	case errors.Is(err, syncup.ErrNotFound):
		writeError(w, CodeNotFound, "上传会话或目标不存在")
	case errors.Is(err, syncup.ErrOffline):
		writeError(w, CodeShareOffline, "共享文件夹不可用（硬盘未连接？）")
	case errors.Is(err, syncup.ErrChecksum):
		writeError(w, CodeChecksumMismatch, "文件校验不一致，请重新上传")
	case errors.Is(err, syncup.ErrTooMany):
		writeError(w, CodeTooManyUploads, "同时上传的文件过多")
	case errors.Is(err, syncup.ErrNoSpace):
		writeError(w, CodeInsufficientStorage, "电脑硬盘空间不足")
	default:
		log.Printf("同步失败: %v", err)
		writeError(w, CodeInternal, "服务器内部错误")
	}
}

// POST /api/sync/init {share, path, src, size, sha256, mtime}（08 文档 6.1）
func (s *Server) handleSyncInit(w http.ResponseWriter, r *http.Request) {
	if !s.syncReady(w, r, true) {
		return
	}
	var in struct {
		Share  string `json:"share"`
		Path   string `json:"path"`
		Src    string `json:"src"`
		Size   *int64 `json:"size"`
		SHA256 string `json:"sha256"`
		Mtime  *int64 `json:"mtime"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	sh := s.syncShare(w, r, in.Share)
	if sh == nil {
		return
	}
	if err := syncup.CheckClientPath(in.Path); err != nil {
		writeSyncError(w, err)
		return
	}
	if in.Size == nil || *in.Size < 0 || in.Mtime == nil || !validSHA256(in.SHA256) ||
		len(in.Src) > 4096 || !utf8.ValidString(in.Src) {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	if !syncAllowed(w, sh) {
		return
	}
	dev := DeviceID(r.Context())
	res, err := s.Sync.Init(r.Context(), syncup.InitReq{Device: dev, DeviceName: s.deviceNames()[dev], Share: syncup.Share{ID: sh.ID, Root: sh.Path},
		Path: in.Path, Src: in.Src, SHA256: in.SHA256, Size: *in.Size, Mtime: *in.Mtime})
	if err != nil {
		writeSyncError(w, err)
		return
	}
	if res.Exists {
		writeJSON(w, map[string]any{"exists": true, "receipt": res.Receipt})
		return
	}
	writeJSON(w, map[string]any{"exists": false, "uploadId": res.UploadID, "offset": res.Offset})
}

// syncSession 取本设备的会话及其片库并做 404 / 503 / 403 检查；已写出错误时返回 nil。
func (s *Server) syncSession(w http.ResponseWriter, r *http.Request) (*syncup.Session, *config.Share) {
	if !s.syncReady(w, r, false) {
		return nil, nil
	}
	sess, err := s.Sync.Session(DeviceID(r.Context()), r.PathValue("id"))
	if err != nil {
		writeSyncError(w, err)
		return nil, nil
	}
	sh := s.syncShare(w, r, sess.ShareID)
	if sh == nil || !syncAllowed(w, sh) {
		return nil, nil
	}
	return sess, sh
}

// PUT /api/sync/upload/{id}?offset=n，请求体为原始字节（08 文档 6.2）。
// 每读 1 MiB 前续期读超时 30 秒（无进展 30 秒即断），不改全局 ReadTimeout。
// 未读完请求体就返回错误时先排空剩余部分（≤ maxPutDrain），客户端才能收到错误码而不是连接被重置。
func (s *Server) handleSyncPut(w http.ResponseWriter, r *http.Request) {
	rc := http.NewResponseController(w)
	extend := func() { rc.SetReadDeadline(time.Now().Add(streamIdle)) }
	body := &countingReader{r: r.Body}
	w = &drainingWriter{ResponseWriter: w, req: r, body: body, extend: extend}
	sess, sh := s.syncSession(w, r)
	if sess == nil {
		return
	}
	off, err := strconv.ParseInt(r.URL.Query().Get("offset"), 10, 64)
	if err != nil || r.ContentLength < 1 {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	n, err := s.Sync.Put(sess, sh.Path, off, r.ContentLength, body, extend)
	if err != nil {
		writeSyncError(w, err)
		return
	}
	writeJSON(w, map[string]any{"offset": n})
}

// GET / HEAD /api/sync/upload/{id}（08 文档 6.3）
func (s *Server) handleSyncStatus(w http.ResponseWriter, r *http.Request) {
	sess, sh := s.syncSession(w, r)
	if sess == nil {
		return
	}
	off, exp, err := s.Sync.Status(sess, sh.Path)
	if err != nil {
		writeSyncError(w, err)
		return
	}
	if r.Method == http.MethodHead {
		w.Header().Set("Upload-Offset", strconv.FormatInt(off, 10))
		w.WriteHeader(http.StatusOK)
		return
	}
	writeJSON(w, map[string]any{"offset": off, "size": sess.Size, "expiresAt": exp.Format(time.RFC3339)})
}

// maxPutDrain：PUT 提前出错时最多代为读掉的请求体剩余字节（App 每块 8 MiB，08 建议 8–32 MiB）；更大的照常断开连接。
const maxPutDrain = 32 << 20

type countingReader struct {
	r io.Reader
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

// drainingWriter 在写出响应之前排空请求体未读的部分：net/http 在处理函数返回时只代为丢弃 256 KiB，
// 更大的未读请求体会直接关连接，App 先写完整块再读响应，只会看到连接被重置（08 文档 6.2）。
type drainingWriter struct {
	http.ResponseWriter
	req    *http.Request
	body   *countingReader
	extend func()
	done   bool
}

func (d *drainingWriter) drain() {
	if d.done {
		return
	}
	d.done = true
	left := d.req.ContentLength - d.body.n
	if left <= 0 || left > maxPutDrain {
		return
	}
	for left > 0 {
		d.extend()
		n, err := io.CopyN(io.Discard, d.body, min(left, 1<<20))
		left -= n
		if err != nil {
			return
		}
	}
}

func (d *drainingWriter) WriteHeader(code int) {
	d.drain()
	d.ResponseWriter.WriteHeader(code)
}

func (d *drainingWriter) Write(b []byte) (int, error) {
	d.drain()
	return d.ResponseWriter.Write(b)
}

func (d *drainingWriter) Unwrap() http.ResponseWriter { return d.ResponseWriter }

// DELETE /api/sync/upload/{id}：取消会话（App 放弃该文件：被改写 / 删除 / 任务移除），删临时文件与会话。
// 仅本设备、幂等：会话不存在 / 已过期 / 属于他设备一律 204（与成功相同）。正在 PUT / commit → 409。
func (s *Server) handleSyncCancel(w http.ResponseWriter, r *http.Request) {
	if !s.syncReady(w, r, false) {
		return
	}
	sess, err := s.Sync.Session(DeviceID(r.Context()), r.PathValue("id"))
	if err == nil {
		sh := s.syncShare(w, r, sess.ShareID)
		if sh == nil || !syncAllowed(w, sh) {
			return
		}
		err = s.Sync.Cancel(sess, sh.Path)
	}
	if err != nil && !errors.Is(err, syncup.ErrNotFound) {
		writeSyncError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// POST /api/sync/upload/{id}/commit（08 文档 6.4、7.1）
func (s *Server) handleSyncCommit(w http.ResponseWriter, r *http.Request) {
	sess, sh := s.syncSession(w, r)
	if sess == nil {
		return
	}
	rc, dup, err := s.Sync.Commit(r.Context(), sess, sh.Path)
	if err != nil {
		writeSyncError(w, err)
		return
	}
	log.Printf("设备 %s 同步落地：共享 %s %s（%d 字节，重复 %v）", sess.Device, sh.ID, rc.Path, rc.Size, dup)
	writeJSON(w, map[string]any{"receipt": rc, "duplicate": dup})
}

// POST /api/sync/verify {share, items:[{itemId, size, sha256}]}（08 文档 6.5）
func (s *Server) handleSyncVerify(w http.ResponseWriter, r *http.Request) {
	if !s.syncReady(w, r, true) {
		return
	}
	var in struct {
		Share string              `json:"share"`
		Items []syncup.VerifyItem `json:"items"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&in); err != nil {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	sh := s.syncShare(w, r, in.Share)
	if sh == nil {
		return
	}
	ok := len(in.Items) >= 1 && len(in.Items) <= maxVerifyItems
	var total int64
	for _, it := range in.Items {
		ok = ok && it.Size >= 0 && it.Size <= math.MaxInt64-total && validSHA256(it.SHA256) // 防溢出绕过合计上限
		if ok {
			total += it.Size
		}
	}
	if !ok || (len(in.Items) > 1 && total > maxVerifyBytes) {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	if !syncAllowed(w, sh) {
		return
	}
	dev := DeviceID(r.Context())
	writeJSON(w, map[string]any{"items": s.Sync.Verify(r.Context(), dev, syncup.Share{ID: sh.ID, Root: sh.Path}, in.Items)})
}

// GET /api/sync/manifest?share=&src=&after=&limit=（08 文档 6.6）
func (s *Server) handleSyncManifest(w http.ResponseWriter, r *http.Request) {
	if !s.syncReady(w, r, false) {
		return
	}
	q := r.URL.Query()
	sh := s.syncShare(w, r, q.Get("share"))
	if sh == nil {
		return
	}
	after, err1 := strconv.ParseInt(cmp.Or(q.Get("after"), "0"), 10, 64)
	limit, err2 := intParam(q.Get("limit"), defaultManifest)
	if err1 != nil || err2 != nil || after < 0 || limit < 1 {
		writeError(w, CodeBadPath, "参数非法")
		return
	}
	if !syncAllowed(w, sh) {
		return
	}
	items, next, err := s.Sync.Manifest(DeviceID(r.Context()), sh.ID, q.Get("src"), after, min(limit, maxManifest))
	if err != nil {
		writeSyncError(w, err)
		return
	}
	writeJSON(w, map[string]any{"items": items, "next": next})
}
