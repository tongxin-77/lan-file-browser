package api

import (
	"encoding/json"
	"net/http"
)

// 错误码（03 文档第 7 节）。NOT_IMPLEMENTED 为开发期占位。
const (
	CodeUnauthorized = "UNAUTHORIZED"
	CodeNotFound     = "NOT_FOUND"
	CodeForbidden    = "FORBIDDEN"
	CodeBadPath      = "BAD_PATH"
	CodeConflict     = "CONFLICT"
	CodeTooLarge     = "TOO_LARGE"
	CodeShareOffline = "SHARE_OFFLINE"
	CodeInUse        = "IN_USE"         // 删除：文件正在播放或被其他程序占用（03 文档 4.10）
	CodeNoRecycleBin = "NO_RECYCLE_BIN" // 删除：所在盘没有回收站或放不下（03 文档 4.10）
	CodeLocked       = "LOCKED"         // 配对锁定（01 文档 3.2）
	// 手机文件夹同步（08 文档 6.7）
	CodeBadName             = "BAD_NAME"             // 文件名 Windows 不支持或落地后不可见
	CodeOffsetMismatch      = "OFFSET_MISMATCH"      // 上传偏移不一致 / 并发写 / 未收全，响应附 offset
	CodeChecksumMismatch    = "CHECKSUM_MISMATCH"    // commit 时大小或 sha256 不一致
	CodeTooManyUploads      = "TOO_MANY_UPLOADS"     // 本设备未过期会话超过上限
	CodeInsufficientStorage = "INSUFFICIENT_STORAGE" // 片库所在盘剩余空间不足（含预留余量）
	CodeInternal            = "INTERNAL"             // 服务端内部错误
	CodeNotImplemented      = "NOT_IMPLEMENTED"
)

var codeStatus = map[string]int{
	CodeUnauthorized:        http.StatusUnauthorized,
	CodeNotFound:            http.StatusNotFound,
	CodeForbidden:           http.StatusForbidden,
	CodeBadPath:             http.StatusBadRequest,
	CodeConflict:            http.StatusConflict,
	CodeTooLarge:            http.StatusRequestEntityTooLarge,
	CodeShareOffline:        http.StatusServiceUnavailable,
	CodeInUse:               http.StatusConflict,
	CodeNoRecycleBin:        http.StatusConflict,
	CodeLocked:              http.StatusLocked,
	CodeBadName:             http.StatusBadRequest,
	CodeOffsetMismatch:      http.StatusConflict,
	CodeChecksumMismatch:    http.StatusUnprocessableEntity,
	CodeTooManyUploads:      http.StatusTooManyRequests,
	CodeInsufficientStorage: http.StatusInsufficientStorage,
	CodeInternal:            http.StatusInternalServerError,
	CodeNotImplemented:      http.StatusNotImplemented,
}

// writeError 输出 {"error":{"code":"...","message":"..."}}，HTTP 状态由错误码决定。
func writeError(w http.ResponseWriter, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(codeStatus[code])
	json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]string{"code": code, "message": message},
	})
}

func notImplemented(w http.ResponseWriter, _ *http.Request) {
	writeError(w, CodeNotImplemented, "接口尚未实现")
}
