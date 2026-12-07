package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"lfb/server/internal/auth"
	"lfb/server/internal/config"
)

const phone = "192.168.1.9:5000"

type authEnv struct {
	t   *testing.T
	dir string
	now time.Time
	svc *auth.Service
	h   http.Handler
}

func newAuthEnv(t *testing.T) *authEnv {
	e := &authEnv{t: t, dir: t.TempDir(), now: time.Date(2026, 11, 20, 10, 0, 0, 0, time.UTC)}
	e.reload()
	return e
}

// reload 重新从数据目录加载（模拟重启）。
func (e *authEnv) reload() {
	cfg, err := config.Load(e.dir)
	if err != nil {
		e.t.Fatal(err)
	}
	e.svc, err = auth.New(e.dir, func() time.Time { return e.now })
	if err != nil {
		e.t.Fatal(err)
	}
	e.h = (&Server{Config: config.NewStore(cfg), Auth: e.svc, Version: "test"}).Handler()
}

func (e *authEnv) req(method, url, remote, token string, body any) *httptest.ResponseRecorder {
	e.t.Helper()
	var b bytes.Buffer
	if body != nil {
		json.NewEncoder(&b).Encode(body)
	}
	r := httptest.NewRequest(method, url, &b)
	r.RemoteAddr = remote
	r.Host = "127.0.0.1:8686"        // 本机名，localOnly 另需远端为回环
	r.Header.Set("X-LFB-Admin", "1") // 本机修改类接口的 CSRF 防护要求
	r.Header.Set("Content-Type", "application/json")
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	e.h.ServeHTTP(w, r)
	return w
}

func (e *authEnv) pair(code, deviceID string) *httptest.ResponseRecorder {
	return e.req("POST", "/api/pair", phone, "", map[string]string{"code": code, "deviceName": "Pixel 8", "deviceId": deviceID})
}

func (e *authEnv) pairOK(deviceID string) string {
	e.t.Helper()
	pin, _ := e.svc.Codes.Current()
	w := e.pair(pin, deviceID)
	if w.Code != 200 {
		e.t.Fatalf("pair: %d %s", w.Code, w.Body)
	}
	var resp struct{ Token, ServerID, Name string }
	json.Unmarshal(w.Body.Bytes(), &resp)
	if resp.Token == "" || resp.ServerID == "" {
		e.t.Fatalf("pair 响应缺字段: %s", w.Body)
	}
	return resp.Token
}

func TestPingNeedPair(t *testing.T) {
	e := newAuthEnv(t)
	ping := func(token string) map[string]any {
		w := e.req("GET", "/api/ping", phone, token, nil)
		if w.Code != 200 {
			t.Fatalf("ping: %d %s", w.Code, w.Body)
		}
		var m map[string]any
		json.Unmarshal(w.Body.Bytes(), &m)
		return m
	}
	m := ping("")
	if m["needPair"] != true || m["id"] == "" || m["version"] != "test" {
		t.Fatalf("无 token: %v", m)
	}
	if ping("bad")["needPair"] != true {
		t.Fatal("无效 token 应 needPair=true")
	}
	tok := e.pairOK("dev1")
	if ping(tok)["needPair"] != false {
		t.Fatal("有效 token 应 needPair=false")
	}
}

func TestPairThenAccessProtected(t *testing.T) {
	e := newAuthEnv(t)
	if w := e.req("GET", "/api/shares", phone, "", nil); w.Code != 401 {
		t.Fatalf("未配对: %d", w.Code)
	}
	tok := e.pairOK("dev1")
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code == 401 {
		t.Fatal("配对后 Bearer 应可访问")
	}
	if w := e.req("GET", "/api/file?t="+tok, phone, "", nil); w.Code == 401 {
		t.Fatal("?t= 应可访问")
	}
	if w := e.req("GET", "/api/download?t="+tok, phone, "", nil); w.Code == 401 {
		t.Fatal("download ?t= 应可访问")
	}
	for _, u := range []string{"/api/shares?t=", "/api/list?t="} {
		if w := e.req("GET", u+tok, phone, "", nil); w.Code != 401 {
			t.Fatalf("%s 仅认 Authorization 头: %d", u, w.Code)
		}
	}

	// 重载 devices.json 后 token 仍有效
	e.reload()
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code == 401 {
		t.Fatal("重载后 token 应仍有效")
	}
}

func TestPairErrors(t *testing.T) {
	e := newAuthEnv(t)
	if w := e.req("POST", "/api/pair", phone, "", map[string]string{"code": "1"}); w.Code != 400 {
		t.Fatalf("缺 deviceId: %d", w.Code)
	}

	// 过期码
	pin, code := e.svc.Codes.Current()
	e.now = e.now.Add(5*time.Minute + time.Second)
	for _, c := range []string{pin, code} {
		if w := e.pair(c, "dev1"); w.Code != 401 || errCode(t, w) != CodeUnauthorized {
			t.Fatalf("过期码: %d %s", w.Code, w.Body)
		}
	}

	// 一次性码用后失效
	_, code = e.svc.Codes.Current()
	if w := e.pair(code, "dev1"); w.Code != 200 {
		t.Fatalf("一次性码: %d %s", w.Code, w.Body)
	}
	if w := e.pair(code, "dev2"); w.Code != 401 {
		t.Fatalf("一次性码重复使用: %d", w.Code)
	}
}

func TestPairLock(t *testing.T) {
	e := newAuthEnv(t)
	for i := 0; i < 5; i++ {
		e.pair("wrong", "dev1")
	}
	pin, _ := e.svc.Codes.Current()
	w := e.pair(pin, "dev1")
	if w.Code != 423 || errCode(t, w) != CodeLocked {
		t.Fatalf("锁定: %d %s", w.Code, w.Body)
	}
	if w := e.req("POST", "/api/pair", "192.168.1.10:6000", "", map[string]string{"code": pin, "deviceId": "dev2"}); w.Code != 200 {
		t.Fatalf("其他 IP 不受锁定影响: %d %s", w.Code, w.Body)
	}
	e.reload() // 重启解除锁定
	pin, _ = e.svc.Codes.Current()
	if w := e.pair(pin, "dev1"); w.Code != 200 {
		t.Fatalf("重启后: %d", w.Code)
	}
}

// 日志注入：设备名中的换行等控制字符不得原样写入日志。
func TestPairLogEscapesControlChars(t *testing.T) {
	var buf bytes.Buffer
	log.SetOutput(&buf)
	defer log.SetOutput(os.Stderr)
	e := newAuthEnv(t)
	pin, _ := e.svc.Codes.Current()
	w := e.req("POST", "/api/pair", phone, "", map[string]string{
		"code": pin, "deviceName": "Pixel\n2026/11/20 10:00:00 伪造日志\r", "deviceId": "dev\x1b[31m1",
	})
	if w.Code != 200 {
		t.Fatalf("pair: %d %s", w.Code, w.Body)
	}
	out := strings.TrimSuffix(buf.String(), "\n")
	if strings.ContainsAny(out, "\n\r\x1b") {
		t.Fatalf("日志含控制字符: %q", buf.String())
	}
}

func TestDevicesListAndRevoke(t *testing.T) {
	e := newAuthEnv(t)
	tok := e.pairOK("dev1")

	w := e.req("GET", "/api/devices", "127.0.0.1:1", "", nil)
	var list []map[string]any
	json.Unmarshal(w.Body.Bytes(), &list)
	if w.Code != 200 || len(list) != 1 || list[0]["deviceId"] != "dev1" || list[0]["deviceName"] != "Pixel 8" {
		t.Fatalf("devices: %d %s", w.Code, w.Body)
	}
	if _, leaked := list[0]["tokenHash"]; leaked {
		t.Fatal("不应返回 tokenHash")
	}
	if w := e.req("DELETE", "/api/devices/dev1", phone, "", nil); w.Code != 403 {
		t.Fatalf("非本机吊销: %d", w.Code)
	}
	if w := e.req("DELETE", "/api/devices/dev1", "127.0.0.1:1", "", nil); w.Code != 204 {
		t.Fatalf("吊销: %d %s", w.Code, w.Body)
	}
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code != 401 {
		t.Fatalf("吊销后应 401: %d", w.Code)
	}
	if w := e.req("DELETE", "/api/devices/dev1", "127.0.0.1:1", "", nil); w.Code != 404 {
		t.Fatalf("吊销不存在设备: %d", w.Code)
	}
}

// 硬件指纹（01 §3.4）：App 上报的 sha256(ANDROID_ID:serverId)，64 位小写十六进制。
var (
	fpA = strings.Repeat("a1", 32)
	fpB = strings.Repeat("b2", 32)
)

func (e *authEnv) pairFP(deviceID, name, fp string) *httptest.ResponseRecorder {
	e.t.Helper()
	pin, _ := e.svc.Codes.Current()
	body := map[string]string{"code": pin, "deviceName": name, "deviceId": deviceID}
	if fp != "" {
		body["fingerprint"] = fp
	}
	return e.req("POST", "/api/pair", phone, "", body)
}

// pairFPOK 配对成功，返回 token 与服务端确定的设备 ID。
func (e *authEnv) pairFPOK(deviceID, name, fp string) (tok, id string) {
	e.t.Helper()
	w := e.pairFP(deviceID, name, fp)
	if w.Code != 200 {
		e.t.Fatalf("pair: %d %s", w.Code, w.Body)
	}
	if fp != "" && strings.Contains(w.Body.String(), fp) {
		e.t.Fatalf("配对响应不得含指纹: %s", w.Body)
	}
	var resp struct{ Token, DeviceID string }
	json.Unmarshal(w.Body.Bytes(), &resp)
	if resp.Token == "" || resp.DeviceID == "" {
		e.t.Fatalf("pair 响应缺字段: %s", w.Body)
	}
	return resp.Token, resp.DeviceID
}

func (e *authEnv) devices() []map[string]any {
	e.t.Helper()
	w := e.req("GET", "/api/devices", "127.0.0.1:1", "", nil)
	if w.Code != 200 {
		e.t.Fatalf("devices: %d %s", w.Code, w.Body)
	}
	for _, fp := range []string{fpA, fpB} {
		if strings.Contains(w.Body.String(), fp) || strings.Contains(w.Body.String(), "ingerprint") {
			e.t.Fatalf("管理页设备列表不得含指纹: %s", w.Body)
		}
	}
	var list []map[string]any
	json.Unmarshal(w.Body.Bytes(), &list)
	return list
}

// 重装 App（新 deviceId）+ 同指纹重新配对：沿用原设备 ID，旧 token 全部失效，新 token 可用，
// 名称更新为新上报的名称；不产生重复记录；指纹不出现在响应、管理页与日志中。
func TestPairFingerprintReusesDevice(t *testing.T) {
	var buf bytes.Buffer
	log.SetOutput(&buf)
	defer log.SetOutput(os.Stderr)
	e := newAuthEnv(t)
	old, id := e.pairFPOK("dev1", "Pixel 8", fpA)
	if id != "dev1" {
		t.Fatalf("首次配对应沿用 App 上报的 deviceId: %q", id)
	}
	tok, id := e.pairFPOK("dev-reinstalled", "Pixel 8 新", fpA)
	if id != "dev1" {
		t.Fatalf("同指纹应沿用原设备 ID: %q", id)
	}
	if w := e.req("GET", "/api/shares", phone, old, nil); w.Code != 401 {
		t.Fatalf("旧 token 应失效: %d", w.Code)
	}
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code == 401 {
		t.Fatal("新 token 应可用")
	}
	// 再配对几次（含沿用后的 ID 本身）也只有一条记录
	_, id = e.pairFPOK("dev1", "Pixel 8 新", fpA)
	tok, id2 := e.pairFPOK("dev-again", "Pixel 8 新", fpA)
	if id != "dev1" || id2 != "dev1" {
		t.Fatalf("多次配对设备 ID: %q %q", id, id2)
	}
	list := e.devices()
	if len(list) != 1 || list[0]["deviceId"] != "dev1" || list[0]["deviceName"] != "Pixel 8 新" {
		t.Fatalf("应只有一条原设备记录且名称已更新: %v", list)
	}
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code == 401 {
		t.Fatal("最后一次的 token 应可用")
	}
	e.reload()
	if w := e.req("GET", "/api/shares", phone, tok, nil); w.Code == 401 {
		t.Fatal("重启后 token 应仍可用")
	}
	if _, id := e.pairFPOK("dev-x", "Pixel 8 新", fpA); id != "dev1" {
		t.Fatalf("重启后指纹应仍能识别: %q", id)
	}
	if strings.Contains(buf.String(), fpA) {
		t.Fatalf("日志不得含指纹: %s", buf.String())
	}
}

// 不同指纹 / 无指纹（旧版 App）→ 按原逻辑：按 App 上报的 deviceId 建设备或覆盖。
func TestPairFingerprintDifferentOrMissing(t *testing.T) {
	e := newAuthEnv(t)
	e.pairFPOK("dev1", "Pixel 8", fpA)
	if _, id := e.pairFPOK("dev2", "Pixel 9", fpB); id != "dev2" {
		t.Fatalf("不同指纹应新建设备: %q", id)
	}
	if _, id := e.pairFPOK("dev3", "旧版 App", ""); id != "dev3" {
		t.Fatalf("无指纹应新建设备: %q", id)
	}
	if _, id := e.pairFPOK("dev4", "旧版 App", ""); id != "dev4" {
		t.Fatalf("两个无指纹的设备不得互相合并: %q", id)
	}
	if n := len(e.devices()); n != 4 {
		t.Fatalf("应有 4 台设备: %d", n)
	}
	// 无指纹的重新配对仍按 deviceId 覆盖（原逻辑），且不清掉已存的指纹以外的设备
	if _, id := e.pairFPOK("dev1", "Pixel 8", ""); id != "dev1" || len(e.devices()) != 4 {
		t.Fatalf("同 deviceId 无指纹重配: %q %d", id, len(e.devices()))
	}
}

// 指纹格式非法 → 400，不配对。
func TestPairFingerprintInvalid(t *testing.T) {
	e := newAuthEnv(t)
	for _, fp := range []string{"xyz", strings.Repeat("A1", 32), strings.Repeat("a", 63), strings.Repeat("a", 65), strings.Repeat("g", 64)} {
		if w := e.pairFP("dev1", "Pixel 8", fp); w.Code != 400 || errCode(t, w) != CodeBadPath {
			t.Fatalf("非法指纹 %q: %d %s", fp, w.Code, w.Body)
		}
	}
	if n := len(e.devices()); n != 0 {
		t.Fatalf("非法请求不应建设备: %d", n)
	}
}

// 管理页删除设备后，同指纹重新配对不复活原设备：按新设备处理。
func TestPairFingerprintNotRevivedAfterRevoke(t *testing.T) {
	e := newAuthEnv(t)
	e.pairFPOK("dev1", "Pixel 8", fpA)
	if w := e.req("DELETE", "/api/devices/dev1", "127.0.0.1:1", "", nil); w.Code != 204 {
		t.Fatalf("吊销: %d %s", w.Code, w.Body)
	}
	if _, id := e.pairFPOK("dev-reinstalled", "Pixel 8", fpA); id != "dev-reinstalled" {
		t.Fatalf("已删除设备不应被指纹复活: %q", id)
	}
	if list := e.devices(); len(list) != 1 || list[0]["deviceId"] != "dev-reinstalled" {
		t.Fatalf("devices: %v", list)
	}
}

// 并发配对同一指纹：只留一条记录，各响应的设备 ID 一致，最终恰有一个 token 有效。
func TestPairFingerprintConcurrent(t *testing.T) {
	e := newAuthEnv(t)
	pin, _ := e.svc.Codes.Current()
	const n = 16
	type res struct{ tok, id string }
	out := make(chan res, n)
	for i := range n {
		go func() {
			r := httptest.NewRequest("POST", "/api/pair", strings.NewReader(fmt.Sprintf(
				`{"code":%q,"deviceName":"Pixel 8","deviceId":"dev%d","fingerprint":%q}`, pin, i, fpA)))
			r.RemoteAddr = phone
			w := httptest.NewRecorder()
			e.h.ServeHTTP(w, r)
			var resp struct{ Token, DeviceID string }
			json.Unmarshal(w.Body.Bytes(), &resp)
			out <- res{resp.Token, resp.DeviceID}
		}()
	}
	var all []res
	for range n {
		all = append(all, <-out)
	}
	var ids []string
	valid := 0
	for _, x := range all {
		ids = append(ids, x.id)
		if w := e.req("GET", "/api/shares", phone, x.tok, nil); x.tok != "" && w.Code != 401 {
			valid++
		}
	}
	for _, id := range ids {
		if id == "" || id != ids[0] {
			t.Fatalf("并发配对的设备 ID 应一致: %v", ids)
		}
	}
	if list := e.devices(); len(list) != 1 || list[0]["deviceId"] != ids[0] {
		t.Fatalf("应只有一条记录: %v", list)
	}
	if valid != 1 {
		t.Fatalf("应恰有一个 token 有效: %d", valid)
	}
}
