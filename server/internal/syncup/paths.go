package syncup

import (
	"fmt"
	"strings"
	"unicode/utf16"
	"unicode/utf8"

	"lfb/server/internal/fsx"
)

const (
	maxPathBytes  = 4096 // 同 fsx：落地后的复查与浏览都要过这一限制
	maxSegUnits   = 255  // NTFS / exFAT 单段上限（UTF-16 码元）
	maxCandidates = 10000
)

// numberMargin 为落地重名时最长的编号后缀 " (9999)"（land 最多试到 maxCandidates-1）。
var numberMargin = len(fmt.Sprintf(" (%d)", maxCandidates-1))

// checkTarget 校验期望落地路径（设备目录 + 客户端路径）在加上编号余量后仍可落地（08 文档 5.2）：
// 各段 UTF-16 长度 ≤ 255（文件名段另加编号余量），总长加编号余量 ≤ 4096 字节；否则 ErrBadName，
// 避免 init 成功而 commit 选名 / 复查时才失败（500、无限重传）。
func checkTarget(target string) error {
	if len(target)+numberMargin > maxPathBytes {
		return ErrBadName
	}
	segs := strings.Split(target, "/")
	for i, s := range segs {
		n := 0
		for _, r := range s {
			n += utf16.RuneLen(r)
		}
		if i == len(segs)-1 {
			n += numberMargin
		}
		if n > maxSegUnits {
			return ErrBadName
		}
	}
	return nil
}

// CheckClientPath 校验客户端路径 "<手机文件夹名>/<相对路径>"（08 文档 5.2）：
// 结构问题（空、绝对路径、空段、. 与 ..（按 / 与 \ 分段）、非法 UTF-8、过长、少于 2 段）→ ErrBadPath；
// 某段是 Windows 不支持或落地后不可见的文件名（含 \、不过 fsx.ValidRel、以 . 开头、始终隐藏）→ ErrBadName。
// 服务端在其前面强制加设备目录，因此合法的客户端路径不可能落到设备目录之外。
func CheckClientPath(p string) error {
	if p == "" || !utf8.ValidString(p) || len(p) > maxPathBytes || strings.HasPrefix(p, "/") || strings.HasPrefix(p, `\`) {
		return ErrBadPath
	}
	for _, s := range strings.FieldsFunc(p, func(r rune) bool { return r == '/' || r == '\\' }) {
		if s == "." || s == ".." {
			return ErrBadPath
		}
	}
	segs := strings.Split(p, "/")
	if len(segs) < 2 {
		return ErrBadPath
	}
	for _, s := range segs {
		if s == "" {
			return ErrBadPath
		}
	}
	for _, s := range segs {
		if strings.Contains(s, `\`) || !fsx.ValidRel(s) || strings.HasPrefix(s, ".") || fsx.IsAlwaysHidden(s) {
			return ErrBadName
		}
	}
	return nil
}

// DirName 把设备名合法化为设备目录名（08 文档 5.2）：非法字符替换为 _，去掉结尾的点与空格、开头的点；
// 仍不合法（如保留设备名）时前面加 _；为空或命中始终隐藏名单时用“手机”。
func DirName(name string) string {
	name = strings.Map(func(r rune) rune {
		if r < 0x20 || strings.ContainsRune(`:<>"|?*\/`, r) || r == utf8.RuneError {
			return '_'
		}
		return r
	}, name)
	name = strings.TrimLeft(strings.TrimRight(name, ". "), ".")
	if r := []rune(name); len(r) > 100 {
		name = strings.TrimRight(string(r[:100]), ". ")
	}
	if name != "" && !fsx.ValidRel(name) {
		name = "_" + name
	}
	if name == "" || !fsx.ValidRel(name) || fsx.IsAlwaysHidden(name) {
		return "手机"
	}
	return name
}
