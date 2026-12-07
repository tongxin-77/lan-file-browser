package syncup

import (
	"errors"
	"io/fs"
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// fileRenameInformation 对应 FILE_RENAME_INFORMATION（ntifs.h），FileName 为变长。
type fileRenameInformation struct {
	ReplaceIfExists uint32 // BOOLEAN/ULONG 联合，0 = 目标已存在时失败
	RootDirectory   windows.Handle
	FileNameLength  uint32
	FileName        [1]uint16
}

// RenameNoReplace 把片库 root 内目录 dir（/ 分隔，空为根）下的 oldName 改名为同目录的 newName，
// 目标已存在（含仅大小写不同）时返回 fs.ErrExist，绝不覆盖（08 文档 7.1）。
//
// os.Root.Rename / os.Rename 在 Windows 上带 REPLACE_IF_EXISTS 语义，会覆盖已存在的目标，不能用于落地。
// 这里用 os.Root 打开目录句柄，再以该句柄为 RootDirectory 调 NtSetInformationFile(FileRenameInformation,
// ReplaceIfExists = FALSE)：由文件系统原子判定目标是否存在，外部程序同时写入同名文件也不会被覆盖；
// 改名不需要硬链接，FAT / exFAT 同样适用。名称均为单段（调用方已校验），不跟随重解析点。
// 杀毒 / 索引 / 网盘短暂占用导致“拒绝访问”“共享冲突”“锁冲突”时重试约 1 秒（同 config.Save）。
func RenameNoReplace(root *os.Root, dir, oldName, newName string) error {
	if dir == "" {
		dir = "."
	}
	d, err := root.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	for i := 0; ; i++ {
		err = renameAt(windows.Handle(d.Fd()), oldName, newName)
		if err == nil || i == 20 || !transient(err) {
			return err
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// transient 报告改名失败是否可能是他人短暂占用。
func transient(err error) bool {
	return errors.Is(err, fs.ErrPermission) || errors.Is(err, windows.ERROR_SHARING_VIOLATION) ||
		errors.Is(err, windows.ERROR_LOCK_VIOLATION)
}

func renameAt(dir windows.Handle, oldName, newName string) error {
	name, err := windows.NewNTUnicodeString(oldName)
	if err != nil {
		return err
	}
	oa := &windows.OBJECT_ATTRIBUTES{RootDirectory: dir, ObjectName: name, Attributes: windows.OBJ_CASE_INSENSITIVE}
	oa.Length = uint32(unsafe.Sizeof(*oa))
	var h windows.Handle
	var iosb windows.IO_STATUS_BLOCK
	err = windows.NtCreateFile(&h, windows.DELETE|windows.SYNCHRONIZE, oa, &iosb, nil, 0,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, windows.FILE_OPEN,
		windows.FILE_NON_DIRECTORY_FILE|windows.FILE_OPEN_REPARSE_POINT|windows.FILE_SYNCHRONOUS_IO_NONALERT, 0, 0)
	if err != nil {
		return ntErr(err)
	}
	defer windows.CloseHandle(h)

	to, err := windows.UTF16FromString(newName)
	if err != nil {
		return err
	}
	to = to[:len(to)-1] // 去掉结尾 0
	var info fileRenameInformation
	size := int(unsafe.Offsetof(info.FileName)) + len(to)*2
	buf := make([]byte, max(size, int(unsafe.Sizeof(info))))
	ri := (*fileRenameInformation)(unsafe.Pointer(&buf[0]))
	ri.ReplaceIfExists = 0
	ri.RootDirectory = dir
	ri.FileNameLength = uint32(len(to) * 2)
	copy(unsafe.Slice(&ri.FileName[0], len(to)), to)
	return ntErr(windows.NtSetInformationFile(h, &iosb, &buf[0], uint32(len(buf)), windows.FileRenameInformation))
}

// ntErr 把 NTSTATUS 转为 Win32 错误码（STATUS_OBJECT_NAME_COLLISION → ERROR_ALREADY_EXISTS，满足 errors.Is(fs.ErrExist)）。
func ntErr(err error) error {
	if st, ok := err.(windows.NTStatus); ok {
		return st.Errno()
	}
	return err
}
