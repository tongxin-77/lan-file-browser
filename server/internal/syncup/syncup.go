// Package syncup 实现手机文件夹单向同步到电脑的服务端部分（08 文档）：上传会话、分块写入、
// commit（fsync → 全量 sha256 → 不覆盖落地 → 写记录）、删除前确认（verify）、清单与过期清理。
// 原则：只新增不覆盖、不删除任何片库文件（08 文档第 4 节）。
package syncup

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/windows"

	"lfb/server/internal/fsx"
	"lfb/server/internal/organize"
)

const (
	TempPrefix  = ".lfb-upload-" // 与 03 §4.9 普通上传共用，始终隐藏（03 §2.4）
	MaxSessions = 4              // 每设备未过期会话上限（08 文档 7.3）
	SessionTTL  = 24 * time.Hour // 无活动多久后过期（08 文档 7.2）
	chunkSize   = 1 << 20
	minReserve  = 2 << 30 // 预留余量下限 2 GiB（08 文档 7.4）
)

var (
	ErrBadPath  = errors.New("BAD_PATH")
	ErrBadName  = errors.New("BAD_NAME")
	ErrNotFound = errors.New("NOT_FOUND") // 会话 / 记录不存在、他设备的 ID、写入路径经过链接
	ErrOffline  = errors.New("SHARE_OFFLINE")
	ErrChecksum = errors.New("CHECKSUM_MISMATCH")
	ErrTooMany  = errors.New("TOO_MANY_UPLOADS")
	ErrNoSpace  = errors.New("INSUFFICIENT_STORAGE")
)

// OffsetError：请求偏移与服务端已收字节不一致 / 同一会话已有进行中的请求 / commit 时未收全。
type OffsetError struct{ Offset int64 }

func (e *OffsetError) Error() string { return fmt.Sprintf("OFFSET_MISMATCH（已收 %d）", e.Offset) }

// Service 为同步服务。DB 需已执行 store 迁移 500–502。
type Service struct {
	DB        *sql.DB
	Now       func() time.Time
	FreeSpace func(path string) (free, total uint64, err error) // 片库所在卷剩余 / 总容量

	fault func(step string) error // 测试注入：commit 各步（sync、hash、rename、record）之前调用

	mu     sync.Mutex
	busy   map[string]bool // 有进行中 PUT / commit 的会话
	hashMu sync.Mutex      // commit 与 verify 的全量读取全局串行（08 文档 7.3）
	landMu sync.Mutex      // 选名 + 改名串行（进程内目录锁；不覆盖由 RenameNoReplace 保证）
}

func New(db *sql.DB) *Service {
	return &Service{DB: db, Now: time.Now, FreeSpace: freeSpace}
}

// Share 为片库：ID 与配置中的路径。
type Share struct{ ID, Root string }

type Receipt struct {
	ItemID int64  `json:"itemId"`
	Path   string `json:"path"` // 片库内相对路径（含设备目录）
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
	Mtime  int64  `json:"mtime"`
}

type InitReq struct {
	Device, DeviceName string
	Share              Share
	Path               string // 客户端路径（已经 CheckClientPath）
	Src, SHA256        string
	Size, Mtime        int64
}

type InitResult struct {
	Exists   bool
	Receipt  Receipt
	UploadID string
	Offset   int64
}

type Session struct {
	ID, Device, ShareID, Path, TmpPath, Src, SHA256 string
	Size, Mtime, Received, UpdatedAt                int64
}

func (s *Service) now() int64 { return s.Now().UnixMilli() }

func (s *Service) step(name string) error {
	if s.fault != nil {
		return s.fault(name)
	}
	return nil
}

// openRoot 打开片库根（先规范化真实路径，同 fsx）。
func openRoot(shareRoot string) (*os.Root, string, error) {
	real, err := filepath.EvalSymlinks(shareRoot)
	if err != nil {
		return nil, "", ErrOffline
	}
	root, err := os.OpenRoot(real)
	if err != nil {
		return nil, "", ErrOffline
	}
	return root, real, nil
}

// DeviceDir 返回设备在片库中的设备目录；没有则由设备名生成并记录（08 文档 5.2）。
func (s *Service) DeviceDir(device, shareID, deviceName string) (string, error) {
	get := func() (string, error) {
		var d string
		err := s.DB.QueryRow(`SELECT dir FROM sync_dirs WHERE device_id = ? AND share_id = ?`, device, shareID).Scan(&d)
		return d, err
	}
	if d, err := get(); !errors.Is(err, sql.ErrNoRows) {
		return d, err
	}
	base := DirName(deviceName)
	for i := 0; i < 1000; i++ {
		cand := base
		if i > 0 {
			cand = fmt.Sprintf("%s (%d)", base, i)
		}
		if _, err := s.DB.Exec(`INSERT INTO sync_dirs (device_id, share_id, dir, dir_key, created_at) VALUES (?, ?, ?, ?, ?)
			ON CONFLICT DO NOTHING`, device, shareID, cand, strings.ToLower(cand), s.now()); err != nil {
			return "", err
		}
		if d, err := get(); !errors.Is(err, sql.ErrNoRows) {
			return d, err
		}
	}
	return "", errors.New("设备目录重名过多")
}

// noLinks 确认 rel（/ 分隔）路径上已存在的各段都是真实目录 / 文件，不是符号链接或目录联接：
// 同步只写真实目录（08 文档 5.2），链接一律 ErrNotFound。
func noLinks(root *os.Root, rel string) error {
	cur := ""
	for _, seg := range strings.Split(rel, "/") {
		cur = path.Join(cur, seg)
		fi, err := root.Lstat(cur)
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if fi.Mode()&(fs.ModeSymlink|fs.ModeIrregular) != 0 {
			return ErrNotFound
		}
	}
	return nil
}

// Init 见 08 文档 6.1。
func (s *Service) Init(req InitReq) (InitResult, error) {
	dir, err := s.DeviceDir(req.Device, req.Share.ID, req.DeviceName)
	if err != nil {
		return InitResult{}, err
	}
	target := dir + "/" + req.Path
	root, real, err := openRoot(req.Share.Root)
	if err != nil {
		return InitResult{}, err
	}
	defer root.Close()
	if err := noLinks(root, target); err != nil {
		return InitResult{}, err
	}
	// 秒传：同设备 + 同片库 + 同 sha256，落地文件仍在且大小、mtime 与记录一致（不读内容）
	if rc, ok, err := s.instant(req); err != nil || ok {
		return InitResult{Exists: ok, Receipt: rc}, err
	}
	// 期望路径上已有同名同内容文件 → 补写记录
	if f, _, err := fsx.OpenFinal(req.Share.Root, target); err == nil {
		fi, err := f.Stat()
		same := false
		if err == nil && fi.Mode().IsRegular() && fi.Size() == req.Size {
			sum, err := s.hashFile(f)
			same = err == nil && sum == req.SHA256
		}
		f.Close()
		if same {
			rc, err := s.addItem(s.DB, req.Device, req.Share.ID, req.Src, target, req.Size, req.SHA256, fi.ModTime().UnixMilli())
			return InitResult{Exists: err == nil, Receipt: rc}, err
		}
	}
	// 复用同 path、同大小、同 sha256 的未过期会话
	var id string
	err = s.DB.QueryRow(`SELECT id FROM sync_uploads WHERE device_id = ? AND share_id = ? AND path = ? AND size = ? AND sha256 = ?
		AND updated_at >= ?`, req.Device, req.Share.ID, target, req.Size, req.SHA256, s.expiredBefore()).Scan(&id)
	if err == nil {
		if sess, err := s.Session(req.Device, id); err == nil {
			if off, _, err := s.Status(sess, req.Share.Root); err == nil {
				return InitResult{UploadID: id, Offset: off}, nil
			}
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return InitResult{}, err
	}
	if err := s.checkSpace(real, req.Size, ""); err != nil {
		return InitResult{}, err
	}
	var n int
	if err := s.DB.QueryRow(`SELECT COUNT(*) FROM sync_uploads WHERE device_id = ? AND updated_at >= ?`,
		req.Device, s.expiredBefore()).Scan(&n); err != nil {
		return InitResult{}, err
	}
	if n >= MaxSessions {
		return InitResult{}, ErrTooMany
	}
	// 先记后建：保证不会出现无记录的临时文件
	b := make([]byte, 16)
	rand.Read(b)
	id = base64.RawURLEncoding.EncodeToString(b)
	tmp := path.Join(path.Dir(target), TempPrefix+hex.EncodeToString(b[:8]))
	now := s.now()
	if _, err := s.DB.Exec(`INSERT INTO sync_uploads (id, device_id, share_id, path, tmp_path, src, size, sha256, mtime, received, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`, id, req.Device, req.Share.ID, target, tmp, req.Src, req.Size, req.SHA256, req.Mtime, now, now); err != nil {
		return InitResult{}, err
	}
	err = root.MkdirAll(path.Dir(target), 0o755)
	if err == nil {
		err = noLinks(root, target) // MkdirAll 期间路径被换成链接
	}
	if err == nil {
		var f *os.File
		if f, err = root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644); err == nil {
			err = f.Close()
		}
	}
	if err != nil {
		root.Remove(tmp)
		s.deleteSession(id)
		return InitResult{}, err
	}
	return InitResult{UploadID: id}, nil
}

func (s *Service) instant(req InitReq) (Receipt, bool, error) {
	rows, err := s.DB.Query(`SELECT id, path, mtime FROM sync_items WHERE device_id = ? AND share_id = ? AND sha256 = ? AND size = ?
		ORDER BY id`, req.Device, req.Share.ID, req.SHA256, req.Size)
	if err != nil {
		return Receipt{}, false, err
	}
	defer rows.Close()
	for rows.Next() {
		rc := Receipt{Size: req.Size, SHA256: req.SHA256}
		if err := rows.Scan(&rc.ItemID, &rc.Path, &rc.Mtime); err != nil {
			return Receipt{}, false, err
		}
		f, _, err := fsx.OpenFinal(req.Share.Root, rc.Path)
		if err != nil {
			continue
		}
		fi, err := f.Stat()
		f.Close()
		if err == nil && fi.Mode().IsRegular() && fi.Size() == rc.Size && fi.ModTime().UnixMilli() == rc.Mtime {
			return rc, true, nil
		}
	}
	return Receipt{}, false, rows.Err()
}

type execer interface {
	Exec(query string, args ...any) (sql.Result, error)
}

func (s *Service) addItem(db execer, device, shareID, src, p string, size int64, sum string, mtime int64) (Receipt, error) {
	res, err := db.Exec(`INSERT INTO sync_items (device_id, share_id, src, path, path_key, size, sha256, mtime, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`, device, shareID, src, p, strings.ToLower(p), size, sum, mtime, s.now())
	if err != nil {
		return Receipt{}, err
	}
	id, err := res.LastInsertId()
	return Receipt{ItemID: id, Path: p, Size: size, SHA256: sum, Mtime: mtime}, err
}

func (s *Service) expiredBefore() int64 { return s.Now().Add(-SessionTTL).UnixMilli() }

// Session 按 ID 取本设备的未过期会话；不存在、他设备的、已过期的都返回 ErrNotFound。
func (s *Service) Session(device, id string) (*Session, error) {
	x := &Session{}
	err := s.DB.QueryRow(`SELECT id, device_id, share_id, path, tmp_path, src, sha256, size, mtime, received, updated_at
		FROM sync_uploads WHERE id = ? AND device_id = ?`, id, device).Scan(
		&x.ID, &x.Device, &x.ShareID, &x.Path, &x.TmpPath, &x.Src, &x.SHA256, &x.Size, &x.Mtime, &x.Received, &x.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && x.UpdatedAt < s.expiredBefore()) {
		return nil, ErrNotFound
	}
	return x, err
}

func (s *Service) deleteSession(id string) error {
	_, err := s.DB.Exec(`DELETE FROM sync_uploads WHERE id = ?`, id)
	return err
}

func (s *Service) acquire(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.busy == nil {
		s.busy = map[string]bool{}
	}
	if s.busy[id] {
		return false
	}
	s.busy[id] = true
	return true
}

func (s *Service) release(id string) {
	s.mu.Lock()
	delete(s.busy, id)
	s.mu.Unlock()
}

// received 取临时文件当前实际大小；临时文件不在时删除会话并返回 ErrNotFound。
func (s *Service) received(root *os.Root, sess *Session) (int64, error) {
	fi, err := root.Lstat(sess.TmpPath)
	if errors.Is(err, fs.ErrNotExist) {
		s.deleteSession(sess.ID)
		return 0, ErrNotFound
	}
	if err != nil {
		return 0, err
	}
	return fi.Size(), nil
}

func (s *Service) touch(id string, received int64) error {
	_, err := s.DB.Exec(`UPDATE sync_uploads SET received = ?, updated_at = ? WHERE id = ?`, received, s.now(), id)
	return err
}

// Status 返回已收字节与过期时间，并刷新活动时间（08 文档 6.3）。
func (s *Service) Status(sess *Session, shareRoot string) (int64, time.Time, error) {
	root, _, err := openRoot(shareRoot)
	if err != nil {
		return 0, time.Time{}, err
	}
	defer root.Close()
	off, err := s.received(root, sess)
	if err != nil {
		return 0, time.Time{}, err
	}
	if err := s.touch(sess.ID, off); err != nil {
		return 0, time.Time{}, err
	}
	return off, s.Now().Add(SessionTTL), nil
}

// Put 把 body 的 n 字节写到临时文件 offset 处（08 文档 6.2）。每读 1 MiB 前调用 extend（续期读超时）。
// 返回新的已收字节；中断时已写入部分保留，返回 *OffsetError 附当前已收字节。
func (s *Service) Put(sess *Session, shareRoot string, offset, n int64, body io.Reader, extend func()) (int64, error) {
	if offset < 0 || n < 1 || offset+n > sess.Size {
		return 0, ErrBadPath
	}
	root, real, err := openRoot(shareRoot)
	if err != nil {
		return 0, err
	}
	defer root.Close()
	cur, err := s.received(root, sess)
	if err != nil {
		return 0, err
	}
	if !s.acquire(sess.ID) {
		return 0, &OffsetError{cur}
	}
	defer s.release(sess.ID)
	if cur, err = s.received(root, sess); err != nil {
		return 0, err
	}
	if offset != cur {
		return 0, &OffsetError{cur}
	}
	if err := s.checkSpace(real, sess.Size-cur, sess.ID); err != nil {
		return 0, err
	}
	f, err := root.OpenFile(sess.TmpPath, os.O_WRONLY, 0)
	if err != nil {
		return 0, err
	}
	_, err = f.Seek(cur, io.SeekStart)
	buf := make([]byte, chunkSize)
	for left := n; err == nil && left > 0; {
		if extend != nil {
			extend()
		}
		var k int
		k, err = io.ReadFull(body, buf[:min(int64(len(buf)), left)])
		if k > 0 {
			if _, werr := f.Write(buf[:k]); werr != nil && err == nil {
				err = werr
			}
			left -= int64(k)
		}
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	now, serr := s.received(root, sess)
	if serr != nil {
		return 0, serr
	}
	if terr := s.touch(sess.ID, now); err == nil {
		err = terr
	}
	if err != nil {
		return now, &OffsetError{now}
	}
	return now, nil
}

// Commit 见 08 文档 6.4、7.1：fsync → 全量 sha256 与大小 → 不覆盖落地 → 复查 → 写 sync_items，全部成功才返回回执。
// 落地前任一步失败：删除临时文件与会话；落地后失败：保留落地文件（已是片库内普通文件），不给回执。
func (s *Service) Commit(sess *Session, shareRoot string) (Receipt, bool, error) {
	root, _, err := openRoot(shareRoot)
	if err != nil {
		return Receipt{}, false, err
	}
	defer root.Close()
	cur, err := s.received(root, sess)
	if err != nil {
		return Receipt{}, false, err
	}
	if !s.acquire(sess.ID) {
		return Receipt{}, false, &OffsetError{cur}
	}
	defer s.release(sess.ID)
	if cur, err = s.received(root, sess); err != nil {
		return Receipt{}, false, err
	}
	if cur < sess.Size {
		return Receipt{}, false, &OffsetError{cur}
	}
	discard := func(err error) (Receipt, bool, error) {
		root.Remove(sess.TmpPath)
		s.deleteSession(sess.ID)
		return Receipt{}, false, err
	}
	if err := s.syncFile(root, sess.TmpPath); err != nil {
		return discard(err)
	}
	if err := s.step("hash"); err != nil {
		return discard(err)
	}
	f, err := root.Open(sess.TmpPath)
	if err != nil {
		return discard(err)
	}
	fi, err := f.Stat()
	var sum string
	if err == nil {
		sum, err = s.hashFile(f)
	}
	f.Close()
	if err != nil {
		return discard(err)
	}
	if fi.Size() != sess.Size || sum != sess.SHA256 {
		return discard(ErrChecksum)
	}
	mt := time.UnixMilli(sess.Mtime)
	if err := root.Chtimes(sess.TmpPath, mt, mt); err != nil {
		return discard(err)
	}

	if err := noLinks(root, sess.Path); err != nil { // 上传期间目标路径被换成链接
		return discard(err)
	}
	s.landMu.Lock()
	final, dup, err := s.land(root, sess.TmpPath, sess.Path, sess.Size, sum)
	s.landMu.Unlock()
	if err != nil {
		return discard(err)
	}
	if dup {
		root.Remove(sess.TmpPath)
	}
	// 复查：经 fsx 三层校验打开落地文件，确认在片库内、是普通文件且大小一致
	lf, _, err := fsx.OpenFinal(shareRoot, final)
	if err != nil {
		s.deleteSession(sess.ID)
		return Receipt{}, false, fmt.Errorf("落地后复查失败: %w", err)
	}
	lfi, err := lf.Stat()
	lf.Close()
	if err != nil || !lfi.Mode().IsRegular() || lfi.Size() != sess.Size {
		s.deleteSession(sess.ID)
		return Receipt{}, false, errors.New("落地后复查：文件不一致")
	}
	if err := s.step("record"); err != nil {
		s.deleteSession(sess.ID)
		return Receipt{}, false, err
	}
	tx, err := s.DB.Begin()
	if err != nil {
		s.deleteSession(sess.ID)
		return Receipt{}, false, err
	}
	defer tx.Rollback()
	rc, err := s.addItem(tx, sess.Device, sess.ShareID, sess.Src, final, sess.Size, sum, lfi.ModTime().UnixMilli())
	if err == nil {
		_, err = tx.Exec(`DELETE FROM sync_uploads WHERE id = ?`, sess.ID)
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil {
		s.deleteSession(sess.ID)
		return Receipt{}, false, err
	}
	return rc, dup, nil
}

func (s *Service) syncFile(root *os.Root, name string) error {
	if err := s.step("sync"); err != nil {
		return err
	}
	f, err := root.OpenFile(name, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	err = f.Sync()
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// land 为 target 选最终名并把 tmp 不覆盖地改名过去（同 organize.chooseName 的 (1)、(2)… 规则，
// 但同名比较用全量 sha256）。同名同内容 → dup（不改名，调用方删除临时文件）。
// 候选名在选中后被外部程序抢先创建时，RenameNoReplace 返回 ErrExist，继续下一个候选，绝不覆盖。
func (s *Service) land(root *os.Root, tmp, target string, size int64, sum string) (string, bool, error) {
	dir, name := path.Split(target)
	dir = strings.TrimSuffix(dir, "/")
	for i := 0; i < 10000; i++ {
		cand := path.Join(dir, organize.Numbered(name, i))
		fi, err := root.Lstat(cand)
		if errors.Is(err, fs.ErrNotExist) {
			if err := s.step("rename"); err != nil {
				return "", false, err
			}
			err := RenameNoReplace(root, dir, path.Base(tmp), path.Base(cand))
			if errors.Is(err, fs.ErrExist) {
				continue // 选中后被抢先创建：换下一个候选
			}
			return cand, false, err
		}
		if err != nil {
			return "", false, err
		}
		if fi.Mode().IsRegular() && fi.Size() == size {
			f, err := root.Open(cand)
			if err != nil {
				continue
			}
			got, err := s.hashFile(f)
			f.Close()
			if err == nil && got == sum {
				return cand, true, nil
			}
		}
	}
	return "", false, errors.New("重名过多")
}

// hashFile 全量读取计算 sha256（全局串行，08 文档 7.3），不用任何缓存。
func (s *Service) hashFile(f *os.File) (string, error) {
	s.hashMu.Lock()
	defer s.hashMu.Unlock()
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	h := sha256.New()
	if _, err := io.CopyBuffer(h, f, make([]byte, chunkSize)); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// checkSpace：剩余 − 未完成会话的剩余字节（保守按全部会话计，不区分卷）− need ≥ 预留余量
// max(2 GiB, 卷容量 2%)（08 文档 7.4）。exclude 为当前会话（其剩余字节即 need）。取不到容量时不拦截。
func (s *Service) checkSpace(realRoot string, need int64, exclude string) error {
	free, total, err := s.FreeSpace(realRoot)
	if err != nil {
		return nil
	}
	var pending int64
	if err := s.DB.QueryRow(`SELECT COALESCE(SUM(size - received), 0) FROM sync_uploads WHERE id != ? AND updated_at >= ?`,
		exclude, s.expiredBefore()).Scan(&pending); err != nil {
		return err
	}
	reserve := max(int64(minReserve), int64(total/50))
	if int64(free)-pending-need < reserve {
		return ErrNoSpace
	}
	return nil
}

func freeSpace(p string) (free, total uint64, err error) {
	u, err := windows.UTF16PtrFromString(p)
	if err != nil {
		return 0, 0, err
	}
	var all uint64
	err = windows.GetDiskFreeSpaceEx(u, &free, &total, &all)
	return free, total, err
}

type VerifyItem struct {
	ItemID int64  `json:"itemId"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

type VerifyResult struct {
	ItemID     int64  `json:"itemId"`
	Status     string `json:"status"` // ok / mismatch / missing / unknown / offline / error
	VerifiedAt string `json:"verifiedAt"`
}

// Verify 删除前确认（08 文档 6.5、R3）：每条都从磁盘全量重读计算 sha256，与记录及请求的大小、哈希比对。
// 不缓存、不用 mtime / 大小短路。
func (s *Service) Verify(device string, sh Share, items []VerifyItem) []VerifyResult {
	out := make([]VerifyResult, len(items))
	for i, it := range items {
		out[i] = VerifyResult{ItemID: it.ItemID, Status: s.verifyOne(device, sh, it), VerifiedAt: s.Now().Format(time.RFC3339)}
	}
	return out
}

func (s *Service) verifyOne(device string, sh Share, it VerifyItem) string {
	var p, sum string
	var size int64
	err := s.DB.QueryRow(`SELECT path, size, sha256 FROM sync_items WHERE id = ? AND device_id = ? AND share_id = ?`,
		it.ItemID, device, sh.ID).Scan(&p, &size, &sum)
	if errors.Is(err, sql.ErrNoRows) {
		return "unknown"
	}
	if err != nil {
		return "error"
	}
	if it.SHA256 != sum || it.Size != size {
		return "mismatch"
	}
	f, _, err := fsx.OpenFinal(sh.Root, p)
	if errors.Is(err, fsx.ErrShareOffline) {
		return "offline"
	}
	if err != nil {
		return "missing"
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return "error"
	}
	if !fi.Mode().IsRegular() {
		return "missing"
	}
	if fi.Size() != size {
		return "mismatch"
	}
	got, err := s.hashFile(f)
	if err != nil {
		return "error"
	}
	if got != sum {
		return "mismatch"
	}
	return "ok"
}

type ManifestItem struct {
	ItemID    int64  `json:"itemId"`
	Src       string `json:"src"`
	Path      string `json:"path"`
	Size      int64  `json:"size"`
	SHA256    string `json:"sha256"`
	Mtime     int64  `json:"mtime"`
	CreatedAt string `json:"createdAt"`
}

// Manifest 返回本设备在该片库的同步记录（itemId 升序，after 为游标），src 为源路径前缀过滤（08 文档 6.6）。
func (s *Service) Manifest(device, shareID, src string, after int64, limit int) ([]ManifestItem, *int64, error) {
	rows, err := s.DB.Query(`SELECT id, src, path, size, sha256, mtime, created_at FROM sync_items
		WHERE device_id = ? AND share_id = ? AND id > ? AND substr(src, 1, length(?)) = ? ORDER BY id LIMIT ?`,
		device, shareID, after, src, src, limit+1)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	items := []ManifestItem{}
	for rows.Next() {
		var it ManifestItem
		var created int64
		if err := rows.Scan(&it.ItemID, &it.Src, &it.Path, &it.Size, &it.SHA256, &it.Mtime, &created); err != nil {
			return nil, nil, err
		}
		it.CreatedAt = time.UnixMilli(created).Format(time.RFC3339)
		items = append(items, it)
	}
	if err := rows.Err(); err != nil {
		return nil, nil, err
	}
	if len(items) > limit {
		items = items[:limit]
		next := items[limit-1].ItemID
		return items, &next, nil
	}
	return items, nil, nil
}

// Cleanup 按 sync_uploads 逐条检查（不扫描片库，08 文档 7.2）：已过期的删临时文件与行；
// 临时文件已不在的删行；片库已不在配置中的只删行；片库离线时过期的只删行，未过期的保留。
// 未过期且临时文件仍在的会话（可续传）一律不动。roots 为 shareID → 配置路径。
func (s *Service) Cleanup(roots map[string]string) {
	type row struct {
		id, share, tmp string
		updated        int64
	}
	rs, err := s.DB.Query(`SELECT id, share_id, tmp_path, updated_at FROM sync_uploads`)
	if err != nil {
		return
	}
	var all []row
	for rs.Next() {
		var r row
		if rs.Scan(&r.id, &r.share, &r.tmp, &r.updated) == nil {
			all = append(all, r)
		}
	}
	rs.Close()
	expiredBefore := s.expiredBefore()
	for _, r := range all {
		if !s.acquire(r.id) {
			continue // 正在写入
		}
		expired := r.updated < expiredBefore
		shareRoot, ok := roots[r.share]
		switch root, _, err := openRoot(shareRoot); {
		case !ok:
			s.deleteSession(r.id)
		case err != nil:
			if expired {
				s.deleteSession(r.id)
			}
		default:
			if expired {
				if err := root.Remove(r.tmp); err == nil || errors.Is(err, fs.ErrNotExist) {
					s.deleteSession(r.id)
				}
			} else if _, err := root.Lstat(r.tmp); errors.Is(err, fs.ErrNotExist) {
				s.deleteSession(r.id)
			}
			root.Close()
		}
		s.release(r.id)
	}
}

// Run 启动时清理一次，之后每小时一次，直到 ctx 取消。
func (s *Service) Run(ctx context.Context, roots func() map[string]string) {
	t := time.NewTicker(time.Hour)
	defer t.Stop()
	for {
		s.Cleanup(roots())
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
