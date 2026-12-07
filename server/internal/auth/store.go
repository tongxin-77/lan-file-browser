// Package auth 实现设备配对、token 存储与请求鉴权（01 文档第 3 节）。
package auth

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"
)

const devicesFile = "devices.json"

// lastSeenInterval 内重复访问不更新 lastSeen，避免频繁落盘。
const lastSeenInterval = time.Minute

type Device struct {
	DeviceID   string    `json:"deviceId"`
	DeviceName string    `json:"deviceName"`
	TokenHash  string    `json:"tokenHash"` // "sha256:<hex>"
	CreatedAt  time.Time `json:"createdAt"`
	LastSeen   time.Time `json:"lastSeen"`

	// Fingerprint 是 App 上报的硬件指纹 sha256(ANDROID_ID:serverId)，用于重装后认出同一台手机
	// （01 §3.4）；可选（旧文件与旧版 App 没有）。只存于此，不得出现在任何接口响应与日志中。
	Fingerprint string `json:"fingerprint,omitempty"`
}

// Store 是已配对设备表，持久化在 dir/devices.json，只存 token 哈希。
type Store struct {
	mu      sync.Mutex
	dir     string
	now     func() time.Time
	devices []Device
}

func OpenStore(dir string, now func() time.Time) (*Store, error) {
	s := &Store{dir: dir, now: now, devices: []Device{}}
	data, err := os.ReadFile(filepath.Join(dir, devicesFile))
	switch {
	case errors.Is(err, fs.ErrNotExist):
	case err != nil:
		return nil, err
	default:
		if err := json.Unmarshal(data, &s.devices); err != nil {
			return nil, fmt.Errorf("解析 %s: %w", devicesFile, err)
		}
	}
	return s, nil
}

// Add 等同于不带指纹的 AddDevice。
func (s *Store) Add(deviceID, deviceName string) (string, error) {
	tok, _, err := s.AddDevice(deviceID, deviceName, "")
	return tok, err
}

// AddDevice 为设备生成新 token，返回唯一一次的明文与实际使用的设备 ID（01 §3.4）：
// fingerprint 非空且与已有记录相同 → 沿用该记录的设备 ID；deviceID 的记录有不同的指纹 →
// 服务端生成新设备 ID 新建记录（不覆盖原设备）；否则用 deviceID。
// 该 ID 的旧记录被替换（旧 token 失效），名称与配对时间更新；本次未上报指纹时保留原指纹。
func (s *Store) AddDevice(deviceID, deviceName, fingerprint string) (tok, id string, err error) {
	b := make([]byte, 32)
	rand.Read(b)
	tok = base64.RawURLEncoding.EncodeToString(b)
	now := s.now()

	s.mu.Lock()
	defer s.mu.Unlock()
	id = deviceID
	if fingerprint != "" {
		if i := slices.IndexFunc(s.devices, func(d Device) bool { return d.Fingerprint == fingerprint }); i >= 0 {
			id = s.devices[i].DeviceID
		} else if i := slices.IndexFunc(s.devices, func(d Device) bool { return d.DeviceID == id }); i >= 0 &&
			s.devices[i].Fingerprint != "" {
			// 同 deviceId、双方指纹不同（如备份恢复到另一台手机）：不覆盖原设备，另发新 ID
			id = newDeviceID()
		}
	}
	s.devices = slices.DeleteFunc(s.devices, func(d Device) bool {
		if d.DeviceID != id {
			return false
		}
		if fingerprint == "" {
			fingerprint = d.Fingerprint
		}
		return true
	})
	s.devices = append(s.devices, Device{
		DeviceID: id, DeviceName: deviceName, TokenHash: hashToken(tok), Fingerprint: fingerprint,
		CreatedAt: now, LastSeen: now,
	})
	if err := s.save(); err != nil {
		return "", "", err
	}
	return tok, id, nil
}

// Lookup 用常量时间比较查找 token 对应的设备，并节流更新 lastSeen。
func (s *Store) Lookup(tok string) (string, bool) {
	if tok == "" {
		return "", false
	}
	h := []byte(hashToken(tok))

	s.mu.Lock()
	defer s.mu.Unlock()
	idx := -1
	for i := range s.devices {
		if subtle.ConstantTimeCompare(h, []byte(s.devices[i].TokenHash)) == 1 {
			idx = i
		}
	}
	if idx < 0 {
		return "", false
	}
	d := &s.devices[idx]
	if now := s.now(); now.Sub(d.LastSeen) >= lastSeenInterval {
		d.LastSeen = now
		if err := s.save(); err != nil {
			log.Printf("保存 %s 失败: %v", devicesFile, err)
		}
	}
	return d.DeviceID, true
}

func (s *Store) List() []Device {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.devices)
}

// Revoke 删除设备，其 token 立即失效。设备不存在返回 false。
func (s *Store) Revoke(deviceID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := len(s.devices)
	s.devices = slices.DeleteFunc(s.devices, func(d Device) bool { return d.DeviceID == deviceID })
	if len(s.devices) == n {
		return false, nil
	}
	return true, s.save()
}

// newDeviceID 生成随机 UUID v4（与 App 生成的格式相同）。
func newDeviceID() string {
	b := make([]byte, 16)
	rand.Read(b)
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b)
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}

func hashToken(tok string) string {
	sum := sha256.Sum256([]byte(tok))
	return "sha256:" + hex.EncodeToString(sum[:])
}

// save 原子写入（临时文件 + rename），调用方需持有锁。
func (s *Store) save() error {
	data, err := json.MarshalIndent(s.devices, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(s.dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(s.dir, devicesFile+".tmp-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name()) // rename 成功后为空操作
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return renameRetry(tmp.Name(), filepath.Join(s.dir, devicesFile))
}

// renameRetry 同 config.renameRetry：Windows 上目标文件被杀毒/索引短暂占用时 rename 报拒绝访问，
// 短暂重试（最多约 1 秒）。
func renameRetry(from, to string) error {
	for i := 0; ; i++ {
		err := os.Rename(from, to)
		if err == nil || i == 20 || !errors.Is(err, fs.ErrPermission) {
			return err
		}
		time.Sleep(50 * time.Millisecond)
	}
}
