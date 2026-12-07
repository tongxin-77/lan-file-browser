package auth

import (
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

type clock struct{ t time.Time }

func (c *clock) now() time.Time      { return c.t }
func (c *clock) add(d time.Duration) { c.t = c.t.Add(d) }
func newClock() *clock               { return &clock{time.Date(2026, 11, 20, 10, 0, 0, 0, time.UTC)} }
func mustStore(t *testing.T, dir string, c *clock) *Store {
	t.Helper()
	s, err := OpenStore(dir, c.now)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestStoreAddLookupReload(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	tok, err := s.Add("dev1", "Pixel 8")
	if err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`).MatchString(tok) {
		t.Fatalf("token 应为 32 字节 base64url: %q", tok)
	}
	if id, ok := s.Lookup(tok); !ok || id != "dev1" {
		t.Fatalf("Lookup: %q %v", id, ok)
	}
	if _, ok := s.Lookup("bad"); ok {
		t.Fatal("错误 token 不应通过")
	}
	if _, ok := s.Lookup(""); ok {
		t.Fatal("空 token 不应通过")
	}

	data, _ := os.ReadFile(filepath.Join(dir, "devices.json"))
	if strings.Contains(string(data), tok) || !strings.Contains(string(data), `"tokenHash": "sha256:`) {
		t.Fatalf("devices.json 应只存哈希: %s", data)
	}

	s2 := mustStore(t, dir, c)
	if id, ok := s2.Lookup(tok); !ok || id != "dev1" {
		t.Fatal("重载后 token 应仍有效")
	}
}

func TestStoreOverwriteAndRevoke(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	old, _ := s.Add("dev1", "A")
	tok, _ := s.Add("dev1", "B")
	if _, ok := s.Lookup(old); ok {
		t.Fatal("重新配对后旧 token 应失效")
	}
	if l := s.List(); len(l) != 1 || l[0].DeviceName != "B" {
		t.Fatalf("同一 deviceId 应覆盖: %+v", l)
	}
	if ok, err := s.Revoke("dev1"); !ok || err != nil {
		t.Fatalf("Revoke: %v %v", ok, err)
	}
	if _, ok := s.Lookup(tok); ok {
		t.Fatal("吊销后 token 应失效")
	}
	if ok, _ := s.Revoke("dev1"); ok {
		t.Fatal("重复吊销应返回 false")
	}
	if len(mustStore(t, dir, c).List()) != 0 {
		t.Fatal("吊销应落盘")
	}
}

func TestStoreLastSeenThrottle(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	tok, _ := s.Add("dev1", "A")
	start := c.t

	c.add(30 * time.Second)
	s.Lookup(tok)
	if got := mustStore(t, dir, c).List()[0].LastSeen; !got.Equal(start) {
		t.Fatalf("1 分钟内不应更新落盘: %v", got)
	}
	c.add(31 * time.Second)
	s.Lookup(tok)
	if got := mustStore(t, dir, c).List()[0].LastSeen; !got.Equal(c.t) {
		t.Fatalf("超过 1 分钟应更新: %v want %v", got, c.t)
	}
}

func TestCodesExpiry(t *testing.T) {
	c := newClock()
	k := NewCodes(c.now)
	pin, code := k.Current()
	if !regexp.MustCompile(`^\d{6}$`).MatchString(pin) || len(code) < 20 {
		t.Fatalf("pin=%q code=%q", pin, code)
	}
	c.add(5*time.Minute + time.Second)
	if err := k.Verify(pin, ipA); !errors.Is(err, ErrBadCode) {
		t.Fatalf("过期 PIN 应失败: %v", err)
	}
	if err := k.Verify(code, ipA); !errors.Is(err, ErrBadCode) {
		t.Fatalf("过期一次性码应失败: %v", err)
	}
	pin2, code2 := k.Current()
	if code2 == code {
		t.Fatal("过期后应自动刷新")
	}
	_ = pin2 // PIN 可能巧合相同，不断言
}

func TestCodesOneTime(t *testing.T) {
	k := NewCodes(newClock().now)
	pin, code := k.Current()
	if err := k.Verify(code, ipA); err != nil {
		t.Fatal(err)
	}
	if err := k.Verify(code, ipA); !errors.Is(err, ErrBadCode) {
		t.Fatalf("一次性码用后应作废: %v", err)
	}
	if _, c2 := k.Current(); c2 == code {
		t.Fatal("用后应生成新码")
	}
	if err := k.Verify(pin, ipA); err != nil {
		t.Fatalf("PIN 在有效期内可重复使用: %v", err)
	}
}

const ipA, ipB = "192.168.1.9", "192.168.1.10"

func TestCodesLock(t *testing.T) {
	c := newClock()
	k := NewCodes(c.now)
	pin, _ := k.Current()
	for i := 0; i < 4; i++ {
		k.Verify("000000x", ipA)
	}
	if err := k.Verify(pin, ipA); err != nil {
		t.Fatal("成功应清零计数")
	}
	for i := 0; i < 5; i++ {
		if err := k.Verify("bad", ipA); !errors.Is(err, ErrBadCode) {
			t.Fatalf("第 %d 次: %v", i+1, err)
		}
	}
	if err := k.Verify(pin, ipA); !errors.Is(err, ErrLocked) {
		t.Fatalf("连续错 5 次后应锁定该 IP: %v", err)
	}
	k.Refresh()
	pin, _ = k.Current()
	if err := k.Verify(pin, ipA); err != nil {
		t.Fatalf("手动刷新后应解锁: %v", err)
	}
}

func TestCodesLockPerIP(t *testing.T) {
	c := newClock()
	k := NewCodes(c.now)
	for i := 0; i < 5; i++ {
		k.Verify("bad", ipA)
	}
	pin, code := k.Current()
	if err := k.Verify(pin, ipA); !errors.Is(err, ErrLocked) {
		t.Fatalf("IP-A 应锁定: %v", err)
	}
	if err := k.Verify(pin, ipB); err != nil {
		t.Fatalf("IP-A 锁定不应影响 IP-B: %v", err)
	}
	if err := k.Verify(code, ipA); err != nil {
		t.Fatalf("一次性码不受锁定影响: %v", err)
	}
	// 一次性码成功会清零 IP-A，重新锁定后验证时间解锁
	for i := 0; i < 5; i++ {
		k.Verify("bad", ipA)
	}
	c.add(5*time.Minute - time.Second)
	pin, _ = k.Current()
	if err := k.Verify(pin, ipA); !errors.Is(err, ErrLocked) {
		t.Fatalf("5 分钟内仍应锁定: %v", err)
	}
	c.add(time.Second)
	pin, _ = k.Current() // PIN 同时到期刷新
	if err := k.Verify(pin, ipA); err != nil {
		t.Fatalf("5 分钟后应自动解锁: %v", err)
	}
}

func TestCodesGlobalPinLimit(t *testing.T) {
	c := newClock()
	k := NewCodes(c.now)
	pin, code := k.Current()
	for i := 0; i < 29; i++ {
		k.Verify("bad", fmt.Sprintf("10.0.%d.1", i)) // 分布式猜测，每 IP 不足 5 次
	}
	if p, _ := k.Current(); p != pin {
		t.Fatal("未达全局上限不应刷新 PIN")
	}
	k.Verify("bad", "10.1.0.1")
	if err := k.Verify(pin, ipB); !errors.Is(err, ErrBadCode) {
		t.Fatalf("累计 30 次失败后旧 PIN 应作废: %v", err)
	}
	if err := k.Verify(code, ipB); err != nil {
		t.Fatalf("一次性码不受影响: %v", err)
	}
	pin2, _ := k.Current()
	if err := k.Verify(pin2, ipB); err != nil {
		t.Fatalf("新 PIN 应可用: %v", err)
	}

	// 失败分散在超过 5 分钟的窗口中不触发
	k = NewCodes(c.now)
	for i := 0; i < 29; i++ {
		k.Verify("bad", fmt.Sprintf("10.2.%d.1", i))
	}
	c.add(5 * time.Minute)
	k.Verify("bad", "10.3.0.1")
	if k.globalFails != 1 {
		t.Fatalf("窗口过期后应重新计数: %d", k.globalFails)
	}
}

func TestCodesPruneIPs(t *testing.T) {
	c := newClock()
	k := NewCodes(c.now)
	for i := 0; i < 100; i++ {
		k.Verify("bad", fmt.Sprintf("10.0.%d.1", i))
	}
	if len(k.ips) != 100 {
		t.Fatalf("应记录 100 个 IP: %d", len(k.ips))
	}
	c.add(5*time.Minute + time.Second)
	k.Verify("bad", ipA)
	if len(k.ips) != 1 {
		t.Fatalf("过期条目应被清理: %d", len(k.ips))
	}
}

func TestServiceDeviceFromRequest(t *testing.T) {
	c := newClock()
	svc, err := New(t.TempDir(), c.now)
	if err != nil {
		t.Fatal(err)
	}
	pin, _ := svc.Codes.Current()
	tok, _, err := svc.Pair(pin, ipA, "dev1", "Pixel", "")
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "/api/list", nil)
	r.Header.Set("Authorization", "Bearer "+tok)
	if id, ok := svc.DeviceFromRequest(r); !ok || id != "dev1" {
		t.Fatal("Bearer 方式失败")
	}
	r = httptest.NewRequest("GET", "/api/file?t="+tok, nil)
	if id, ok := svc.DeviceFromRequest(r); !ok || id != "dev1" {
		t.Fatal("?t= 方式失败")
	}
	r = httptest.NewRequest("GET", "/api/download?t="+tok, nil)
	if id, ok := svc.DeviceFromRequest(r); !ok || id != "dev1" {
		t.Fatal("download ?t= 方式失败")
	}
	r = httptest.NewRequest("GET", "/api/thumb?t="+tok, nil)
	if id, ok := svc.DeviceFromRequest(r); !ok || id != "dev1" {
		t.Fatal("thumb ?t= 方式失败")
	}
	r = httptest.NewRequest("GET", "/api/app/apk/arm64-v8a?t="+tok, nil)
	if id, ok := svc.DeviceFromRequest(r); !ok || id != "dev1" {
		t.Fatal("app/apk ?t= 方式失败")
	}
	for _, u := range []string{"/api/shares", "/api/list", "/api/ping", "/api/devices", "/api/next", "/api/subtitles",
		"/api/app/latest", "/api/app/apk", "/api/app/apkx"} {
		if _, ok := svc.DeviceFromRequest(httptest.NewRequest("GET", u+"?t="+tok, nil)); ok {
			t.Fatalf("%s 不应接受 ?t=", u)
		}
	}
	if _, ok := svc.DeviceFromRequest(httptest.NewRequest("POST", "/api/file?t="+tok, nil)); ok {
		t.Fatal("POST 不应接受 ?t=")
	}
	r = httptest.NewRequest("GET", "/api/file", nil)
	if _, ok := svc.DeviceFromRequest(r); ok {
		t.Fatal("无 token 应失败")
	}
	if _, _, err := svc.Pair("bad", ipA, "dev2", "X", ""); !errors.Is(err, ErrBadCode) {
		t.Fatalf("错误码: %v", err)
	}
}

var (
	fp1 = strings.Repeat("a1", 32)
	fp2 = strings.Repeat("b2", 32)
)

func mustAdd(t *testing.T, s *Store, deviceID, name, fp string) (tok, id string) {
	t.Helper()
	tok, id, err := s.AddDevice(deviceID, name, fp)
	if err != nil {
		t.Fatal(err)
	}
	return tok, id
}

// 同指纹：沿用原设备 ID，旧 token 失效，名称与配对时间更新，落盘并可重载。
func TestStoreFingerprintReuse(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	old, id := mustAdd(t, s, "dev1", "Pixel 8", fp1)
	if id != "dev1" {
		t.Fatalf("首次: %q", id)
	}
	c.add(time.Hour)
	tok, id := mustAdd(t, s, "dev-new", "Pixel 8 新", fp1)
	if id != "dev1" {
		t.Fatalf("同指纹应沿用原 ID: %q", id)
	}
	if _, ok := s.Lookup(old); ok {
		t.Fatal("旧 token 应失效")
	}
	if got, ok := s.Lookup(tok); !ok || got != "dev1" {
		t.Fatalf("新 token: %q %v", got, ok)
	}
	l := mustStore(t, dir, c).List()
	if len(l) != 1 || l[0].DeviceID != "dev1" || l[0].DeviceName != "Pixel 8 新" || l[0].Fingerprint != fp1 || !l[0].CreatedAt.Equal(c.t) {
		t.Fatalf("重载后: %+v", l)
	}
}

// 不同指纹、空指纹都不合并；空指纹不得匹配无指纹的旧记录。
func TestStoreFingerprintNoFalseMatch(t *testing.T) {
	s := mustStore(t, t.TempDir(), newClock())
	mustAdd(t, s, "dev1", "A", fp1)
	if _, id := mustAdd(t, s, "dev2", "B", fp2); id != "dev2" {
		t.Fatalf("不同指纹: %q", id)
	}
	if _, id := mustAdd(t, s, "dev3", "C", ""); id != "dev3" {
		t.Fatalf("空指纹: %q", id)
	}
	if _, id := mustAdd(t, s, "dev4", "D", ""); id != "dev4" {
		t.Fatalf("空指纹不得匹配其他无指纹记录: %q", id)
	}
	if n := len(s.List()); n != 4 {
		t.Fatalf("应 4 条: %d", n)
	}
	// 指纹优先于 deviceId：上报的 deviceId 属于另一条记录时仍按指纹沿用，另一条不动
	if _, id := mustAdd(t, s, "dev1", "A2", fp2); id != "dev2" {
		t.Fatalf("指纹优先于 deviceId: %q", id)
	}
	if l := s.List(); len(l) != 4 {
		t.Fatalf("不应增删记录: %+v", l)
	}
}

// 删除设备连同其指纹一起删除，之后同指纹配对按新设备处理。
func TestStoreRevokeClearsFingerprint(t *testing.T) {
	s := mustStore(t, t.TempDir(), newClock())
	mustAdd(t, s, "dev1", "A", fp1)
	if ok, err := s.Revoke("dev1"); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if _, id := mustAdd(t, s, "dev2", "A", fp1); id != "dev2" {
		t.Fatalf("已删除设备不应被复活: %q", id)
	}
	if l := s.List(); len(l) != 1 || l[0].DeviceID != "dev2" {
		t.Fatalf("%+v", l)
	}
}

// 旧版 devices.json（无 fingerprint 字段）照常加载；新字段为可选，无指纹的记录不写该字段。
func TestStoreLegacyFile(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	tok, _ := s.Add("dev1", "A")
	data, _ := os.ReadFile(filepath.Join(dir, "devices.json"))
	if strings.Contains(string(data), "fingerprint") {
		t.Fatalf("无指纹不应写字段: %s", data)
	}
	legacy := `[{"deviceId":"old","deviceName":"旧","tokenHash":"` + hashToken("legacy") + `","lastSeen":"2026-11-20T10:00:00Z"}]`
	os.WriteFile(filepath.Join(dir, "devices.json"), []byte(legacy), 0o600)
	s = mustStore(t, dir, c)
	if id, ok := s.Lookup("legacy"); !ok || id != "old" {
		t.Fatalf("旧文件: %q %v", id, ok)
	}
	if _, ok := s.Lookup(tok); ok {
		t.Fatal("已被替换的文件中不应有 tok")
	}
	if _, id := mustAdd(t, s, "old", "旧", fp1); id != "old" {
		t.Fatalf("旧记录补上指纹: %q", id)
	}
	if _, id := mustAdd(t, s, "reinstalled", "旧", fp1); id != "old" {
		t.Fatalf("补上指纹后应可识别: %q", id)
	}
}

// 并发同指纹：只留一条记录，所有返回 ID 一致，恰一个 token 有效。
func TestStoreFingerprintConcurrent(t *testing.T) {
	s := mustStore(t, t.TempDir(), newClock())
	const n = 20
	toks, ids := make([]string, n), make([]string, n)
	var wg sync.WaitGroup
	for i := range n {
		wg.Go(func() {
			toks[i], ids[i], _ = s.AddDevice(fmt.Sprintf("dev%d", i), "A", fp1)
		})
	}
	wg.Wait()
	valid := 0
	for i := range n {
		if ids[i] != ids[0] {
			t.Fatalf("ID 不一致: %v", ids)
		}
		if _, ok := s.Lookup(toks[i]); ok {
			valid++
		}
	}
	if len(s.List()) != 1 || valid != 1 {
		t.Fatalf("记录 %d，有效 token %d", len(s.List()), valid)
	}
}

// 同 deviceId 重新配对但本次未上报指纹（如取不到 ANDROID_ID）：保留原指纹，之后仍可识别。
func TestStoreKeepsFingerprintWhenMissing(t *testing.T) {
	s := mustStore(t, t.TempDir(), newClock())
	mustAdd(t, s, "dev1", "A", fp1)
	mustAdd(t, s, "dev1", "A", "")
	if _, id := mustAdd(t, s, "dev2", "A", fp1); id != "dev1" {
		t.Fatalf("原指纹应保留: %q", id)
	}
}

// 上报的 deviceId 已存在、双方都有指纹且不同（如 Google 备份恢复到另一台手机）：
// 不覆盖原记录，服务端生成新设备 ID 新建记录；原设备 token 仍有效。任一方无指纹仍按原逻辑覆盖。
func TestStoreSameDeviceIDDifferentFingerprint(t *testing.T) {
	dir, c := t.TempDir(), newClock()
	s := mustStore(t, dir, c)
	orig, _ := mustAdd(t, s, "dev1", "A", fp1)
	tok, id := mustAdd(t, s, "dev1", "B", fp2)
	if id == "dev1" || !regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`).MatchString(id) {
		t.Fatalf("应生成新的 UUID 设备 ID: %q", id)
	}
	if got, ok := s.Lookup(orig); !ok || got != "dev1" {
		t.Fatal("原设备 token 应仍有效")
	}
	if got, ok := s.Lookup(tok); !ok || got != id {
		t.Fatal("新设备 token 应可用")
	}
	l := mustStore(t, dir, c).List()
	if len(l) != 2 {
		t.Fatalf("应两条记录: %+v", l)
	}
	if _, again := mustAdd(t, s, "dev1", "B", fp2); again != id {
		t.Fatalf("新设备再配对应按指纹沿用新 ID: %q", again)
	}
	// 任一方无指纹：原逻辑覆盖
	mustAdd(t, s, "dev3", "C", "")
	if _, id := mustAdd(t, s, "dev3", "C", strings.Repeat("c3", 32)); id != "dev3" {
		t.Fatalf("原记录无指纹应覆盖: %q", id)
	}
	if _, id := mustAdd(t, s, "dev1", "A", ""); id != "dev1" {
		t.Fatalf("本次无指纹应覆盖: %q", id)
	}
}
