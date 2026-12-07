package api

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func tmpCount(t *testing.T, dir string) int {
	t.Helper()
	n := 0
	for _, p := range entries(t, dir) {
		if strings.HasPrefix(filepath.Base(p), ".lfb-upload-") {
			n++
		}
	}
	return n
}

// 问题 1：App 丢弃 uploadId（文件被改写）后再 init 同一路径 → 清理同路径旧会话：连续改写不触发 429，
// 被弃会话不计入空间预检、临时文件被删。
func TestSyncInitDropsAbandonedSessions(t *testing.T) {
	e := newSyncEnv(t)
	for i := range 6 {
		data := []byte(fmt.Sprint("version-", i))
		id := e.begin(e.tok1, "Camera/a.jpg", data)
		e.put(e.tok1, id, 0, data[:3])
	}
	if n := tmpCount(t, e.root); n != 1 {
		t.Errorf("被弃会话的临时文件应删除，剩 %d 个", n)
	}
	var rows int
	e.s.Store.QueryRow(`SELECT COUNT(*) FROM sync_uploads`).Scan(&rows)
	if rows != 1 {
		t.Errorf("会话行 %d", rows)
	}

	e2 := newSyncEnv(t)
	e2.begin(e2.tok1, "Camera/b.jpg", []byte("0123456789"))
	e2.free = 2<<30 + 15 // 预留 2 GiB 后只剩 15 字节：旧会话剩余 10 + 新的 10 > 15
	if w := e2.init(e2.tok1, "up", "Camera/b.jpg", []byte("abcdefghij")); w.Code != 200 {
		t.Fatalf("被弃会话不应计入空间预检: %d %s", w.Code, w.Body)
	}
}

// 取消会话 DELETE /api/sync/upload/{id}：仅本设备、幂等；删临时文件与会话，释放会话名额。
func TestSyncCancel(t *testing.T) {
	e := newSyncEnv(t)
	id := e.begin(e.tok1, "Camera/a.jpg", []byte("abc"))
	e.put(e.tok1, id, 0, []byte("a"))
	if w := e.do("DELETE", "/api/sync/upload/"+id, e.tok2, nil); w.Code != 204 {
		t.Fatalf("他设备: %d %s", w.Code, w.Body)
	}
	if w := e.do("GET", "/api/sync/upload/"+id, e.tok1, nil); w.Code != 200 {
		t.Fatalf("他设备取消不应影响本设备会话: %d", w.Code)
	}
	if w := e.do("DELETE", "/api/sync/upload/"+id, e.tok1, nil); w.Code != 204 {
		t.Fatalf("取消: %d %s", w.Code, w.Body)
	}
	if n := tmpCount(t, e.root); n != 0 {
		t.Errorf("临时文件应删除: %d", n)
	}
	wantErr(t, e.do("GET", "/api/sync/upload/"+id, e.tok1, nil), 404, CodeNotFound, "取消后")
	for _, target := range []string{id, "nope"} {
		if w := e.do("DELETE", "/api/sync/upload/"+target, e.tok1, nil); w.Code != 204 {
			t.Errorf("幂等 %s: %d", target, w.Code)
		}
	}
	if w := e.do("DELETE", "/api/sync/upload/"+id+"?t="+e.tok1, "", nil); w.Code != 401 {
		t.Errorf("?t=: %d", w.Code)
	}
	// 释放名额
	var ids []string
	for i := range 4 {
		ids = append(ids, e.begin(e.tok1, fmt.Sprintf("Camera/%d.jpg", i), []byte(fmt.Sprint(i))))
	}
	e.do("DELETE", "/api/sync/upload/"+ids[0], e.tok1, nil)
	e.begin(e.tok1, "Camera/5.jpg", []byte("5"))
}

// 问题 2：PUT 在读请求体前出错（偏移不一致 / 会话不存在）时，大请求体也要排空，
// 客户端收到 JSON 错误而不是连接错误。用真实 TCP 服务端与原始 TCP 客户端：
// 像 App（Dart HttpClient）那样先写完整个请求体再读响应，同一连接连续发多次（keep-alive）。
func TestSyncPutEarlyErrorDrainsBody(t *testing.T) {
	e := newSyncEnv(t)
	chunk := bytes.Repeat([]byte("x"), 8<<20)
	id := e.begin(e.tok1, "Camera/v.mp4", bytes.Repeat(chunk, 2))
	ts := httptest.NewServer(e.s.Handler())
	defer ts.Close()
	conn, err := net.Dial("tcp", ts.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	br := bufio.NewReader(conn)
	send := func(target string) (int, []byte) {
		t.Helper()
		conn.SetDeadline(time.Now().Add(20 * time.Second))
		req, _ := http.NewRequest("PUT", ts.URL+target, bytes.NewReader(chunk))
		req.Header.Set("Authorization", "Bearer "+e.tok1)
		req.Header.Set("Content-Type", "application/octet-stream")
		var buf bytes.Buffer
		req.Write(&buf)
		if _, err := conn.Write(buf.Bytes()); err != nil {
			t.Fatalf("%s: 写请求时连接错误 %v", target, err)
		}
		resp, err := http.ReadResponse(br, req)
		if err != nil {
			t.Fatalf("%s: 读响应时连接错误 %v", target, err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, b
	}
	for range 3 {
		code, b := send(fmt.Sprintf("/api/sync/upload/%s?offset=1", id))
		var body struct {
			Error  struct{ Code string }
			Offset *int64
		}
		json.Unmarshal(b, &body)
		if code != 409 || body.Error.Code != CodeOffsetMismatch || body.Offset == nil || *body.Offset != 0 {
			t.Fatalf("偏移错误: %d %s", code, b)
		}
	}
	if code, b := send("/api/sync/upload/nope?offset=0"); code != 404 {
		t.Fatalf("会话不存在: %d %s", code, b)
	}
	if code, b := send(fmt.Sprintf("/api/sync/upload/%s?offset=0", id)); code != 200 {
		t.Fatalf("正常写入: %d %s", code, b)
	}
}

// 问题 10a：verify 的 size 合计不得因溢出绕过 2 GiB 上限。
func TestSyncVerifySizeOverflow(t *testing.T) {
	e := newSyncEnv(t)
	a := map[string]any{"itemId": 1, "size": 1, "sha256": sha(nil)}
	b := map[string]any{"itemId": 2, "size": int64(math.MaxInt64), "sha256": sha(nil)}
	wantErr(t, e.verify(e.tok1, "up", a, b), 400, CodeBadPath, "size 溢出")
}
