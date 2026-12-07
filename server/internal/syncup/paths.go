package syncup

import (
	"strings"
	"unicode/utf8"

	"lfb/server/internal/fsx"
)

const maxPathBytes = 4096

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
