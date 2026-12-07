import 'package:sqflite/sqflite.dart';

/// 同步文件状态（08 §9.4）。P2 只有保留模式：没有 verified / waiting_delete / deleted。
abstract final class SyncState {
  /// 已发现、尚未通过稳定性门槛（R5），还没有 sha256。
  static const observing = 'observing';

  /// 稳定且已算 sha256，等待上传。
  static const pending = 'pending';
  static const uploading = 'uploading';

  /// 收到回执；保留模式下立即转为 [kept]（终态）。
  static const uploaded = 'uploaded';

  /// 保留：[SyncFile.reason] 为 null 表示正常（保留模式已上传），非 null 为异常原因
  /// （电脑不支持的文件名、对账异常等），不自动重传，只在本地文件变化或用户“重新上传”时回到 pending。
  static const kept = 'kept';

  /// 失败（422 / BAD_PATH / 连续失败 ≥ 5 次等），退避到期或用户“重试”后回到 pending。
  static const error = 'error';
}

class SyncTask {
  const SyncTask({
    required this.id,
    required this.serverId,
    required this.shareId,
    required this.shareName,
    required this.folder,
    required this.folderName,
    this.mode = 'keep',
    this.paused = false,
    this.pauseReason,
    this.lastScanAt,
    this.lastSyncAt,
  });

  factory SyncTask.fromRow(Map<String, Object?> r) => SyncTask(
    id: r['id']! as int,
    serverId: r['server_id']! as String,
    shareId: r['share_id']! as String,
    shareName: r['share_name'] as String? ?? '',
    folder: r['folder']! as String,
    folderName: r['folder_name']! as String,
    mode: r['mode'] as String? ?? 'keep',
    paused: (r['paused'] as int? ?? 0) != 0,
    pauseReason: r['pause_reason'] as String?,
    lastScanAt: r['last_scan_at'] as int?,
    lastSyncAt: r['last_sync_at'] as int?,
  );

  final int id;
  final String serverId;
  final String shareId;
  final String shareName;

  /// 手机文件夹绝对路径。
  final String folder;

  /// 客户端路径第一段（08 §5.2，已合法化）。
  final String folderName;
  final String mode;
  final bool paused;
  final String? pauseReason;
  final int? lastScanAt;
  final int? lastSyncAt;
}

class SyncFile {
  const SyncFile({
    required this.taskId,
    required this.rel,
    required this.state,
    this.size,
    this.mtime,
    this.sha256,
    this.seenSize,
    this.seenMtime,
    this.seenAt,
    this.uploadId,
    this.uploadOffset = 0,
    this.itemId,
    this.remotePath,
    this.remoteSha256,
    this.errors = 0,
    this.lastError,
    this.nextRetryAt,
    this.reason,
  });

  factory SyncFile.fromRow(Map<String, Object?> r) => SyncFile(
    taskId: r['task_id']! as int,
    rel: r['rel']! as String,
    state: r['state']! as String,
    size: r['size'] as int?,
    mtime: r['mtime'] as int?,
    sha256: r['sha256'] as String?,
    seenSize: r['seen_size'] as int?,
    seenMtime: r['seen_mtime'] as int?,
    seenAt: r['seen_at'] as int?,
    uploadId: r['upload_id'] as String?,
    uploadOffset: r['upload_offset'] as int? ?? 0,
    itemId: r['item_id'] as int?,
    remotePath: r['remote_path'] as String?,
    remoteSha256: r['remote_sha256'] as String?,
    errors: r['errors'] as int? ?? 0,
    lastError: r['last_error'] as String?,
    nextRetryAt: r['next_retry_at'] as int?,
    reason: r['reason'] as String?,
  );

  final int taskId;

  /// 相对任务文件夹的路径，`/` 分隔。
  final String rel;
  final String state;

  /// 计算 sha256 时的大小与 mtime（Unix 毫秒）。
  final int? size;
  final int? mtime;
  final String? sha256;

  /// 稳定性观察（R5）。
  final int? seenSize;
  final int? seenMtime;
  final int? seenAt;
  final String? uploadId;
  final int uploadOffset;
  final int? itemId;
  final String? remotePath;
  final String? remoteSha256;
  final int errors;
  final String? lastError;
  final int? nextRetryAt;
  final String? reason;
}

/// 各状态计数。
class SyncCounts {
  const SyncCounts({
    this.waiting = 0,
    this.done = 0,
    this.problems = 0,
    this.observing = 0,
  });

  /// 待传：pending + uploading。
  final int waiting;

  /// 已传：uploaded + 正常 kept。
  final int done;

  /// 错误：error + 异常 kept。
  final int problems;

  /// 等待文件稳定。
  final int observing;
}

/// 同步本地库（08 §9.3，sqflite）。删除模式用的 `delete_log` 本期只建表不使用。
class SyncDb {
  SyncDb(this.db);

  final Database db;

  static const _version = 1;

  static Future<SyncDb>? _shared;

  /// App 内共用的库（`<databases>/sync.db`）。
  static Future<SyncDb> shared() => _shared ??= open();

  /// 打开（或创建）库；[factory] 供测试注入 ffi 实现，[path] 默认 `<databases>/sync.db`。
  static Future<SyncDb> open({DatabaseFactory? factory, String? path}) async {
    final f = factory ?? databaseFactory;
    final p = path ?? '${await f.getDatabasesPath()}/sync.db';
    final db = await f.openDatabase(
      p,
      options: OpenDatabaseOptions(
        version: _version,
        onCreate: (db, _) async {
          for (final s in _schema) {
            await db.execute(s);
          }
        },
      ),
    );
    return SyncDb(db);
  }

  static const _schema = [
    '''CREATE TABLE sync_tasks(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      server_id TEXT NOT NULL,
      share_id TEXT NOT NULL,
      share_name TEXT NOT NULL DEFAULT '',
      folder TEXT NOT NULL,
      folder_name TEXT NOT NULL,
      mode TEXT NOT NULL DEFAULT 'keep',
      grace_days INTEGER NOT NULL DEFAULT 7,
      wifi_only INTEGER NOT NULL DEFAULT 1,
      paused INTEGER NOT NULL DEFAULT 0,
      pause_reason TEXT,
      breaker INTEGER NOT NULL DEFAULT 0,
      breaker_reason TEXT,
      breaker_at INTEGER,
      last_scan_at INTEGER,
      last_sync_at INTEGER,
      created_at INTEGER NOT NULL
    )''',
    '''CREATE TABLE sync_files(
      task_id INTEGER NOT NULL,
      rel TEXT NOT NULL,
      size INTEGER,
      mtime INTEGER,
      sha256 TEXT,
      seen_size INTEGER,
      seen_mtime INTEGER,
      seen_at INTEGER,
      state TEXT NOT NULL,
      upload_id TEXT,
      upload_offset INTEGER NOT NULL DEFAULT 0,
      item_id INTEGER,
      remote_path TEXT,
      remote_sha256 TEXT,
      verified_at INTEGER,
      delete_after INTEGER,
      errors INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      next_retry_at INTEGER,
      reason TEXT,
      PRIMARY KEY(task_id, rel)
    )''',
    'CREATE INDEX sync_files_queue ON sync_files(task_id, state, mtime, rel)',
    '''CREATE TABLE delete_log(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      task_id INTEGER NOT NULL,
      src TEXT NOT NULL,
      share_id TEXT NOT NULL,
      server_id TEXT NOT NULL,
      remote_path TEXT,
      size INTEGER NOT NULL,
      sha256 TEXT NOT NULL,
      deleted_at INTEGER NOT NULL,
      result TEXT NOT NULL
    )''',
  ];

  Future<void> close() => db.close();

  // ---- 任务 ----

  Future<int> addTask({
    required String serverId,
    required String shareId,
    required String shareName,
    required String folder,
    required String folderName,
    required int now,
  }) => db.insert('sync_tasks', {
    'server_id': serverId,
    'share_id': shareId,
    'share_name': shareName,
    'folder': folder,
    'folder_name': folderName,
    'mode': 'keep',
    'created_at': now,
  });

  Future<List<SyncTask>> tasks() async => (await db.query(
    'sync_tasks',
    orderBy: 'id',
  )).map(SyncTask.fromRow).toList();

  Future<SyncTask?> task(int id) async {
    final rows = await db.query('sync_tasks', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : SyncTask.fromRow(rows.first);
  }

  Future<void> updateTask(int id, Map<String, Object?> values) =>
      db.update('sync_tasks', values, where: 'id = ?', whereArgs: [id]);

  Future<void> setPaused(int id, bool paused, [String? reason]) => updateTask(
    id,
    {'paused': paused ? 1 : 0, 'pause_reason': paused ? reason : null},
  );

  /// 移除任务：只删本地记录，不碰手机与电脑上的任何文件。
  Future<void> removeTask(int id) => db.transaction((tx) async {
    await tx.delete('sync_files', where: 'task_id = ?', whereArgs: [id]);
    await tx.delete('sync_tasks', where: 'id = ?', whereArgs: [id]);
  });

  // ---- 文件 ----

  Future<Map<String, SyncFile>> files(int taskId) async => {
    for (final r in await db.query(
      'sync_files',
      where: 'task_id = ?',
      whereArgs: [taskId],
    ))
      r['rel']! as String: SyncFile.fromRow(r),
  };

  Future<SyncFile?> file(int taskId, String rel) async {
    final rows = await db.query(
      'sync_files',
      where: 'task_id = ? AND rel = ?',
      whereArgs: [taskId, rel],
    );
    return rows.isEmpty ? null : SyncFile.fromRow(rows.first);
  }

  Future<void> insertFile(
    int taskId,
    String rel,
    Map<String, Object?> values,
  ) => db.insert('sync_files', {'task_id': taskId, 'rel': rel, ...values});

  Future<void> updateFile(
    int taskId,
    String rel,
    Map<String, Object?> values,
  ) => db.update(
    'sync_files',
    values,
    where: 'task_id = ? AND rel = ?',
    whereArgs: [taskId, rel],
  );

  /// 手机上已不存在的文件：删除本地记录（P2 没有 deleted 状态需要保留）。
  Future<void> removeFile(int taskId, String rel) => db.delete(
    'sync_files',
    where: 'task_id = ? AND rel = ?',
    whereArgs: [taskId, rel],
  );

  /// 上传队列的下一个文件（08 §9.2）：先续传上次中断的（有会话的），
  /// 再按 (mtime 升序, 路径) 取已到重试时间的 pending —— 最旧的先传。
  Future<SyncFile?> nextToUpload(int taskId, int now) async {
    final rows = await db.query(
      'sync_files',
      where:
          "task_id = ? AND (state = 'uploading' OR (state = 'pending' "
          'AND (next_retry_at IS NULL OR next_retry_at <= ?)))',
      whereArgs: [taskId, now],
      orderBy: "state = 'uploading' DESC, mtime, rel",
      limit: 1,
    );
    return rows.isEmpty ? null : SyncFile.fromRow(rows.first);
  }

  /// 最早的退避到期时间（没有则 null）。
  Future<int?> nextRetryAt(int taskId) async {
    final rows = await db.rawQuery(
      "SELECT MIN(next_retry_at) AS t FROM sync_files WHERE task_id = ? AND state = 'pending'",
      [taskId],
    );
    return rows.first['t'] as int?;
  }

  /// 退避到期的 error 回到 pending（08 §9.4 error → pending）。
  Future<void> retryDueErrors(int taskId, int now) => db.update(
    'sync_files',
    {'state': SyncState.pending},
    where: 'task_id = ? AND state = ? AND next_retry_at <= ?',
    whereArgs: [taskId, SyncState.error, now],
  );

  /// 用户“重试 / 重新上传”：error 或 kept 回到 pending（不会进入任何删除流程）。
  Future<void> requeue(int taskId, String rel) => db.update(
    'sync_files',
    {
      'state': SyncState.pending,
      'errors': 0,
      'last_error': null,
      'next_retry_at': null,
      'reason': null,
      'upload_id': null,
      'upload_offset': 0,
    },
    where: 'task_id = ? AND rel = ? AND sha256 IS NOT NULL AND state IN (?, ?)',
    whereArgs: [taskId, rel, SyncState.error, SyncState.kept],
  );

  Future<SyncCounts> counts(int taskId) async {
    final rows = await db.rawQuery(
      'SELECT state, reason IS NOT NULL AS bad, COUNT(*) AS n FROM sync_files '
      'WHERE task_id = ? GROUP BY state, bad',
      [taskId],
    );
    var waiting = 0, done = 0, problems = 0, observing = 0;
    for (final r in rows) {
      final n = r['n']! as int;
      final bad = (r['bad'] as int? ?? 0) != 0;
      switch (r['state']) {
        case SyncState.pending || SyncState.uploading:
          waiting += n;
        case SyncState.uploaded:
          done += n;
        case SyncState.kept:
          bad ? problems += n : done += n;
        case SyncState.error:
          problems += n;
        case SyncState.observing:
          observing += n;
      }
    }
    return SyncCounts(
      waiting: waiting,
      done: done,
      problems: problems,
      observing: observing,
    );
  }

  /// 任务详情：出错与异常保留的文件。
  Future<List<SyncFile>> problemFiles(int taskId) async => [
    for (final r in await db.query(
      'sync_files',
      where:
          "task_id = ? AND (state = 'error' OR (state = 'kept' AND reason IS NOT NULL) "
          "OR (state = 'pending' AND last_error IS NOT NULL))",
      whereArgs: [taskId],
      orderBy: 'rel',
    ))
      SyncFile.fromRow(r),
  ];
}
