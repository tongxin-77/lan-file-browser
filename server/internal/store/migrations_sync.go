package store

import "database/sql"

// 手机文件夹同步（08 文档 7.5），号段 500–599。
// 路径均为片库内相对路径（/ 分隔）；*_key = Go 侧 strings.ToLower；时间列为 Unix 毫秒；mtime 为 Unix 毫秒。
func init() {
	// 上传会话：先写行再建临时文件（tmp_path），服务端重启后可续传；updated_at 用于 24 小时过期。
	Register(Migration{Version: 500, Name: "sync_uploads", Up: func(tx *sql.Tx) error {
		_, err := tx.Exec(`
CREATE TABLE sync_uploads (
	id         TEXT    PRIMARY KEY,
	device_id  TEXT    NOT NULL,
	share_id   TEXT    NOT NULL,
	path       TEXT    NOT NULL,
	tmp_path   TEXT    NOT NULL,
	src        TEXT    NOT NULL,
	size       INTEGER NOT NULL,
	sha256     TEXT    NOT NULL,
	mtime      INTEGER NOT NULL,
	received   INTEGER NOT NULL DEFAULT 0,
	created_at INTEGER NOT NULL,
	updated_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX sync_uploads_device ON sync_uploads (device_id, updated_at);`)
		return err
	}})
	// 同步记录（回执）：不随落地文件被删而清理，落地文件是否还在以 verify 为准。
	Register(Migration{Version: 501, Name: "sync_items", Up: func(tx *sql.Tx) error {
		_, err := tx.Exec(`
CREATE TABLE sync_items (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	device_id  TEXT    NOT NULL,
	share_id   TEXT    NOT NULL,
	src        TEXT    NOT NULL,
	path       TEXT    NOT NULL,
	path_key   TEXT    NOT NULL,
	size       INTEGER NOT NULL,
	sha256     TEXT    NOT NULL,
	mtime      INTEGER NOT NULL,
	created_at INTEGER NOT NULL
);
CREATE INDEX sync_items_sha ON sync_items (device_id, share_id, sha256);
CREATE INDEX sync_items_page ON sync_items (device_id, share_id, id);`)
		return err
	}})
	// 设备目录（服务端强制的落地前缀，08 文档 5.2）：首次同步时由设备名生成后固定，设备改名不影响。
	Register(Migration{Version: 502, Name: "sync_dirs", Up: func(tx *sql.Tx) error {
		_, err := tx.Exec(`
CREATE TABLE sync_dirs (
	device_id  TEXT    NOT NULL,
	share_id   TEXT    NOT NULL,
	dir        TEXT    NOT NULL,
	dir_key    TEXT    NOT NULL,
	created_at INTEGER NOT NULL,
	PRIMARY KEY (device_id, share_id),
	UNIQUE (share_id, dir_key)
) WITHOUT ROWID;`)
		return err
	}})
}
