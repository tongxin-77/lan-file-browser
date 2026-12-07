import 'package:sqflite/sqflite.dart';

/// 同步文件状态（08 §9.4）。删除模式（P4）只有 [waitingDelete] → [deleted] 一条删除边，
/// 且只能由 `sync_delete.dart` 的 `deleteSyncedFile` 走。
abstract final class SyncState {
  /// 已发现、尚未通过稳定性门槛（R5），还没有 sha256。
  static const observing = 'observing';

  /// 稳定且已算 sha256，等待上传。
  static const pending = 'pending';
  static const uploading = 'uploading';

  /// 收到回执；保留模式下立即转为 [kept]（终态）；删除模式下等待首次 verify。
  static const uploaded = 'uploaded';

  /// 删除模式：首次 verify ok，等待宽限期满（`delete_after`）。
  static const waitingDelete = 'waiting_delete';

  /// 已从手机删除（记录保留，见 `delete_log`）。
  static const deleted = 'deleted';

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
    this.graceDays = 7,
    this.wifiOnly = true,
    this.paused = false,
    this.pauseReason,
    this.breaker = false,
    this.breakerReason,
    this.breakerAt,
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
    graceDays: r['grace_days'] as int? ?? 7,
    wifiOnly: (r['wifi_only'] as int? ?? 1) != 0,
    paused: (r['paused'] as int? ?? 0) != 0,
    pauseReason: r['pause_reason'] as String?,
    breaker: (r['breaker'] as int? ?? 0) != 0,
    breakerReason: r['breaker_reason'] as String?,
    breakerAt: r['breaker_at'] as int?,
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

  /// `keep`（保留）/ `delete`（确认后删除）。
  final String mode;

  /// 删除模式的宽限天数（0 = 确认后立即删）。
  final int graceDays;

  /// 仅在不按流量计费的 Wi-Fi 下同步（08 §9.1，默认开）。
  final bool wifiOnly;
  final bool paused;
  final String? pauseReason;

  /// 熔断（08 §9.6）：只停删除不停上传，需用户手动恢复。
  final bool breaker;
  final String? breakerReason;
  final int? breakerAt;

  bool get deleteMode => mode == 'delete';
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
    this.verifiedAt,
    this.deleteAfter,
    this.delEligible = false,
    this.noDelete = false,
    this.checksumFails = 0,
    this.delRetries = 0,
    this.delRetryAt,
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
    verifiedAt: r['verified_at'] as int?,
    deleteAfter: r['delete_after'] as int?,
    delEligible: (r['del_eligible'] as int? ?? 0) != 0,
    noDelete: (r['no_delete'] as int? ?? 0) != 0,
    checksumFails: r['checksum_fails'] as int? ?? 0,
    delRetries: r['del_retries'] as int? ?? 0,
    delRetryAt: r['del_retry_at'] as int?,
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

  /// 首次 verify ok 的时间 / 宽限到期时间（Unix 毫秒）。
  final int? verifiedAt;
  final int? deleteAfter;

  /// 在删除模式下上传（回执写入时任务为删除模式）：只有它为真的文件才可能被删（08 §9.4）。
  final bool delEligible;

  /// 永不删除（用户“重新上传”、取回的文件、删除前重算哈希不一致等）。
  final bool noDelete;

  /// 本内容 commit 得到 `422 CHECKSUM_MISMATCH` 的次数（与网络错误等的 [errors] 分开，
  /// 第 2 次熔断，08 §9.6）；本地文件变化（新内容）时清零。
  final int checksumFails;

  /// v5：删除流程中“暂时无法确认”（网络、offline、error 等）的连续次数与退避到期时间
  /// （到期前删除阶段跳过该文件，不挡住其他文件，08 §9.4）。
  final int delRetries;
  final int? delRetryAt;
}

/// 删除日志（08 §9.9），只增；`result` 先记 `pending`，删除后改 `ok` / `failed`。
class DeleteLogEntry {
  const DeleteLogEntry({
    required this.id,
    required this.taskId,
    required this.src,
    required this.shareId,
    required this.shareName,
    required this.serverId,
    required this.remotePath,
    required this.size,
    required this.sha256,
    required this.deletedAt,
    required this.result,
  });

  factory DeleteLogEntry.fromRow(Map<String, Object?> r) => DeleteLogEntry(
    id: r['id']! as int,
    taskId: r['task_id']! as int,
    src: r['src']! as String,
    shareId: r['share_id']! as String,
    shareName: r['share_name'] as String? ?? '',
    serverId: r['server_id']! as String,
    remotePath: r['remote_path'] as String? ?? '',
    size: r['size']! as int,
    sha256: r['sha256']! as String,
    deletedAt: r['deleted_at']! as int,
    result: r['result']! as String,
  );

  final int id;
  final int taskId;

  /// 手机上的原绝对路径。
  final String src;
  final String shareId;
  final String shareName;
  final String serverId;

  /// 片库内落地路径。
  final String remotePath;
  final int size;
  final String sha256;
  final int deletedAt;

  /// `pending`（已写日志、删除结果未知）/ `ok` / `failed` / `cancelled`（写日志后条件变化，未删）。
  final String result;
}

/// 全局熔断（`sync_meta`）。
class GlobalBreaker {
  const GlobalBreaker(this.reason, this.at);
  final String reason;
  final int at;
}

/// 各状态计数。
class SyncCounts {
  const SyncCounts({
    this.waiting = 0,
    this.done = 0,
    this.problems = 0,
    this.observing = 0,
    this.waitingDelete = 0,
    this.deleted = 0,
  });

  /// 待传：pending + uploading。
  final int waiting;

  /// 已传：uploaded + 正常 kept + 等待删除 + 已删除。
  final int done;

  /// 错误：error + 异常 kept。
  final int problems;

  /// 等待文件稳定。
  final int observing;

  /// 删除模式：等待删除 / 已删除。
  final int waitingDelete;
  final int deleted;
}

/// 同步本地库（08 §9.3，sqflite）。
///
/// 前台（Activity 引擎）与后台（WorkManager 拉起的 FlutterEngine）在同一进程内打开同一文件：
/// sqflite Android 端按路径共用一个原生连接（`SqflitePlugin` 的静态表），各引擎只是各自的
/// Dart `Database` 句柄。因此：后台用 [open] 的 `background: true`（不回滚别的引擎的事务）、
/// 永不 close；同步代码只用单条语句（不跨引擎使用事务），互斥靠租约（[acquireLease]）。
class SyncDb {
  SyncDb(this.db);

  final Database db;

  /// 1：P2 初始；2：租约 `sync_leases`、元数据 `sync_meta`（P3）；
  /// 3：删除模式（P4）`sync_files.del_eligible / no_delete`、`delete_log.share_name`、`sync_verify`；
  /// 4：`sync_files.checksum_fails`（422 单独计数）；
  /// 5：内容保护 `sync_protect`、删除确认退避 `sync_files.del_retries / del_retry_at`（第 C 批）。
  static const _version = 5;

  static Future<SyncDb>? _shared;

  /// App 内共用的库（`<databases>/sync.db`）。
  static Future<SyncDb> shared() => _shared ??= open();

  /// 打开（或创建）库；[factory] 供测试注入 ffi 实现，[path] 默认 `<databases>/sync.db`。
  /// [background] 为真时不回滚其他引擎进行中的事务（sqflite 多 isolate 用法）。
  static Future<SyncDb> open({
    DatabaseFactory? factory,
    String? path,
    bool background = false,
  }) async {
    final f = factory ?? databaseFactory;
    final p = path ?? '${await f.getDatabasesPath()}/sync.db';
    final db = await f.openDatabase(
      p,
      options: OpenDatabaseOptions(
        version: _version,
        rollbackActiveTransactionOnOpen: background ? false : null,
        onCreate: (db, _) async {
          for (final s in [
            ..._schema,
            ..._schemaV2,
            ..._schemaV3,
            ..._schemaV4,
            ..._schemaV5,
          ]) {
            await db.execute(s);
          }
        },
        onUpgrade: (db, from, _) async {
          if (from < 2) {
            for (final s in _schemaV2) {
              await db.execute(s);
            }
          }
          if (from < 3) {
            for (final s in _schemaV3) {
              await db.execute(s);
            }
          }
          if (from < 4) {
            for (final s in _schemaV4) {
              await db.execute(s);
            }
          }
          if (from < 5) {
            for (final s in _schemaV5) {
              await db.execute(s);
            }
            final cols = await db.rawQuery('PRAGMA table_info(sync_files)');
            if (cols.any((c) => c['name'] == 'sha256')) {
              await db.execute(_protectUpgraded);
            }
          }
        },
      ),
    );
    return SyncDb(db);
  }

  static const _schemaV2 = [
    // 每个任务一行：owner 为当前执行者（null = 空闲），expires_at 前有效（08 §9.7 单实例）
    '''CREATE TABLE sync_leases(
      task_id INTEGER PRIMARY KEY,
      owner TEXT,
      expires_at INTEGER NOT NULL DEFAULT 0
    )''',
    'CREATE TABLE sync_meta(k TEXT PRIMARY KEY, v TEXT)',
  ];

  static const _schemaV3 = [
    // 默认 0：P2/P3 已有记录（保留模式已上传的 kept）一律不可删（08 §9.4）
    'ALTER TABLE sync_files ADD COLUMN del_eligible INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE sync_files ADD COLUMN no_delete INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE delete_log ADD COLUMN share_name TEXT',
    // 最近的 verify 结果（熔断失败率，08 §9.6），每任务保留最近 50 条
    '''CREATE TABLE sync_verify(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      task_id INTEGER NOT NULL,
      status TEXT NOT NULL,
      at INTEGER NOT NULL
    )''',
  ];

  static const _schemaV4 = [
    'ALTER TABLE sync_files ADD COLUMN checksum_fails INTEGER NOT NULL DEFAULT 0',
  ];

  static const _schemaV5 = [
    // 内容保护：按 sha256 记住永不删除的内容（取回、重新上传、保留模式时期上传、删除失败），
    // 改名 / 移动后重新秒传得到的新记录也不会被纳入删除（08 §9.4）
    'CREATE TABLE sync_protect(sha256 TEXT PRIMARY KEY, why TEXT NOT NULL)',
    'ALTER TABLE sync_files ADD COLUMN del_retries INTEGER NOT NULL DEFAULT 0',
    'ALTER TABLE sync_files ADD COLUMN del_retry_at INTEGER',
  ];

  /// 升级到 v5：已有的保留 / 永不删除记录的内容进入保护（之前保留模式上传的、取回的、重新上传的）。
  static const _protectUpgraded =
      "INSERT OR IGNORE INTO sync_protect(sha256, why) SELECT DISTINCT sha256, 'upgrade' "
      "FROM sync_files WHERE sha256 IS NOT NULL AND (state = 'kept' OR no_delete = 1)";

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
    bool wifiOnly = true,
    String mode = 'keep',
    int graceDays = 7,
  }) => db.insert('sync_tasks', {
    'server_id': serverId,
    'share_id': shareId,
    'share_name': shareName,
    'folder': folder,
    'folder_name': folderName,
    'mode': mode == 'delete' ? 'delete' : 'keep',
    'grace_days': graceDays,
    'wifi_only': wifiOnly ? 1 : 0,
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

  /// 改处理方式（08 §9.4）。改为保留：先改任务，再保护已上传的内容（[protect]），把所有尚未删除的
  /// uploaded / waiting_delete 转为 kept 并清除可删标记（之后不再删除）。改为删除：只对之后上传的文件生效（已有记录不动）；
  /// 宽限天数变化时等待删除的文件按新天数重算到期时间。
  Future<void> setMode(int id, String mode, {required int graceDays}) async {
    final del = mode == 'delete';
    await updateTask(id, {
      'mode': del ? 'delete' : 'keep',
      'grace_days': graceDays,
    });
    if (!del) {
      // 先保护内容：之后改名 / 移动再秒传也不会因任务又改回删除而被删
      await db.rawInsert(
        "INSERT OR IGNORE INTO sync_protect(sha256, why) SELECT DISTINCT sha256, 'keep' "
        "FROM sync_files WHERE task_id = ? AND sha256 IS NOT NULL "
        "AND state IN ('uploaded', 'waiting_delete', 'kept')",
        [id],
      );
      await db.rawUpdate(
        "UPDATE sync_files SET state = 'kept', reason = NULL, verified_at = NULL, "
        "delete_after = NULL WHERE task_id = ? AND state IN ('uploaded', 'waiting_delete')",
        [id],
      );
      await db.rawUpdate(
        'UPDATE sync_files SET del_eligible = 0 WHERE task_id = ?',
        [id],
      );
    } else {
      await db.rawUpdate(
        'UPDATE sync_files SET delete_after = verified_at + ? '
        "WHERE task_id = ? AND state = 'waiting_delete' AND verified_at IS NOT NULL",
        [graceDays * Duration.millisecondsPerDay, id],
      );
    }
  }

  // ---- 熔断（08 §9.6）----

  /// 任务熔断；已在熔断中返回 false（不覆盖最早的原因）。
  Future<bool> tripBreaker(int id, String reason, int now) async =>
      await db.rawUpdate(
        'UPDATE sync_tasks SET breaker = 1, breaker_reason = ?, breaker_at = ? '
        'WHERE id = ? AND breaker = 0',
        [reason, now, id],
      ) ==
      1;

  /// 用户“恢复删除”。
  Future<void> resumeDeletes(int id) => updateTask(id, {
    'breaker': 0,
    'breaker_reason': null,
    'breaker_at': null,
  });

  /// 熔断影响的文件（等待删除中的），恢复前展示。
  Future<List<SyncFile>> affectedByBreaker(int taskId) async => [
    for (final r in await db.query(
      'sync_files',
      where: 'task_id = ? AND state = ?',
      whereArgs: [taskId, SyncState.waitingDelete],
      orderBy: 'rel',
    ))
      SyncFile.fromRow(r),
  ];

  static const _globalReason = 'breaker_global';
  static const _globalAt = 'breaker_global_at';

  Future<GlobalBreaker?> globalBreaker() async {
    final reason = await meta(_globalReason);
    if (reason == null || reason.isEmpty) return null;
    return GlobalBreaker(
      reason,
      int.tryParse(await meta(_globalAt) ?? '') ?? 0,
    );
  }

  /// 全局熔断（全部任务停止删除）；已在熔断中返回 false。
  Future<bool> tripGlobalBreaker(String reason, int now) async {
    if (await globalBreaker() != null) return false;
    await setMeta(_globalAt, '$now');
    await setMeta(_globalReason, reason);
    return true;
  }

  /// 用户确认恢复全局熔断：手机时间高水位重置为 [now]（否则时间倒退引起的熔断会立即再次触发），
  /// 再清除熔断。
  Future<void> resumeGlobalBreaker(int now) async {
    await setMeta(clockHighKey, '$now');
    await setMeta(_globalReason, null);
  }

  /// 手机时间高水位（`sync_meta`，9.6）。
  static const clockHighKey = 'clock_high';

  // ---- 内容保护（v5）----

  /// 记住内容 [sha256] 永不删除（[why] 只用于排查）。
  Future<void> protect(String sha256, String why) => db.rawInsert(
    'INSERT OR IGNORE INTO sync_protect(sha256, why) VALUES(?, ?)',
    [sha256, why],
  );

  Future<bool> isProtected(String sha256) async => (await db.rawQuery(
    'SELECT 1 FROM sync_protect WHERE sha256 = ?',
    [sha256],
  )).isNotEmpty;

  /// 记一次 verify 结果，返回最近 50 次中非 ok（offline、error 及请求失败除外）的次数。
  Future<int> recordVerify(int taskId, String status, int now) async {
    await db.insert('sync_verify', {
      'task_id': taskId,
      'status': status,
      'at': now,
    });
    await db.rawDelete(
      'DELETE FROM sync_verify WHERE task_id = ? AND id NOT IN '
      '(SELECT id FROM sync_verify WHERE task_id = ? ORDER BY id DESC LIMIT 50)',
      [taskId, taskId],
    );
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM sync_verify WHERE task_id = ? '
      "AND status IN ('mismatch', 'missing', 'unknown')",
      [taskId],
    );
    return rows.first['n'] as int? ?? 0;
  }

  // ---- 删除日志（08 §9.9）----

  /// 删除前先写（R11）；失败抛出，调用方不得删除。
  Future<int> insertDeleteLog({
    required SyncTask task,
    required String src,
    required String remotePath,
    required int size,
    required String sha256,
    required int now,
  }) => db.insert('delete_log', {
    'task_id': task.id,
    'src': src,
    'share_id': task.shareId,
    'share_name': task.shareName,
    'server_id': task.serverId,
    'remote_path': remotePath,
    'size': size,
    'sha256': sha256,
    'deleted_at': now,
    'result': 'pending',
  });

  Future<void> finishDeleteLog(int id, String result) => db.update(
    'delete_log',
    {'result': result},
    where: 'id = ?',
    whereArgs: [id],
  );

  /// 删除日志（新的在前）；[taskId] 为 null 时全部。
  Future<List<DeleteLogEntry>> deleteLogs([int? taskId]) async => [
    for (final r in await db.query(
      'delete_log',
      where: taskId == null ? null : 'task_id = ?',
      whereArgs: taskId == null ? null : [taskId],
      orderBy: 'id DESC',
    ))
      DeleteLogEntry.fromRow(r),
  ];

  /// 删除模式下按状态取文件（[dueBy] 非空时只取 `delete_after <= dueBy` 的；[readyAt] 非空时
  /// 跳过退避未到期的）。
  Future<List<SyncFile>> filesIn(
    int taskId,
    String state, {
    int? dueBy,
    int? readyAt,
  }) async => [
    for (final r in await db.query(
      'sync_files',
      where:
          'task_id = ? AND state = ?${dueBy == null ? '' : ' AND delete_after <= ?'}'
          '${readyAt == null ? '' : ' AND (del_retry_at IS NULL OR del_retry_at <= ?)'}',
      whereArgs: [taskId, state, ?dueBy, ?readyAt],
      orderBy: 'mtime, rel',
    ))
      SyncFile.fromRow(r),
  ];

  /// 取回后的文件：记为正常保留且永不删除（本地内容即电脑上的内容）。
  Future<void> markRestored(
    int taskId,
    String rel, {
    required int size,
    required int mtime,
    required String sha256,
  }) async {
    final values = <String, Object?>{
      'state': SyncState.kept,
      'size': size,
      'mtime': mtime,
      'sha256': sha256,
      'seen_size': size,
      'seen_mtime': mtime,
      'upload_id': null,
      'upload_offset': 0,
      'item_id': null,
      'remote_path': null,
      'remote_sha256': null,
      'verified_at': null,
      'delete_after': null,
      'reason': null,
      'del_eligible': 0,
      'no_delete': 1,
    };
    // 先占住记录（已有则忽略，不会主键冲突），再按主键更新为取回后的内容
    await db.insert('sync_files', {
      'task_id': taskId,
      'rel': rel,
      ...values,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.update(
      'sync_files',
      values,
      where: 'task_id = ? AND rel = ?',
      whereArgs: [taskId, rel],
    );
  }

  /// 移除任务：只删本地记录，不碰手机与电脑上的任何文件。调用方须持有该任务的租约。
  /// 逐条执行（不跨引擎使用事务）：先改为保留（保护已上传的内容，中途被杀也不会再删），
  /// 再删 sync_files、sync_verify，最后删 sync_tasks；删除日志保留。
  Future<void> removeTask(int id) async {
    final t = await task(id);
    if (t == null) return;
    await setMode(id, 'keep', graceDays: t.graceDays);
    await db.delete('sync_files', where: 'task_id = ?', whereArgs: [id]);
    await db.rawDelete('DELETE FROM sync_verify WHERE task_id = ?', [id]);
    await db.delete('sync_tasks', where: 'id = ?', whereArgs: [id]);
  }

  // ---- 删除流程的记录更新（08 §9.4、§9.5）----

  /// 首次确认 ok → waiting_delete；到期时间按**此刻**数据库中的宽限天数计算（任务已不在则不会到期）。
  Future<void> markVerified(int taskId, String rel, int now) => db.rawUpdate(
    "UPDATE sync_files SET state = 'waiting_delete', verified_at = ?, "
    'delete_after = ? + (SELECT grace_days FROM sync_tasks WHERE id = ?) * ?, '
    'del_retries = 0, del_retry_at = NULL '
    "WHERE task_id = ? AND rel = ? AND state = 'uploaded'",
    [now, now, taskId, Duration.millisecondsPerDay, taskId, rel],
  );

  /// 删除流程中暂时无法确认：指数退避（1 分钟起，上限 [maxDeleteBackoff]）。
  Future<void> backoffDelete(int taskId, String rel, String state, int now) =>
      db.rawUpdate(
        'UPDATE sync_files SET del_retries = del_retries + 1, '
        'del_retry_at = ? + MIN(?, ? << MIN(del_retries, 20)) '
        'WHERE task_id = ? AND rel = ? AND state = ?',
        [
          now,
          maxDeleteBackoff.inMilliseconds,
          const Duration(minutes: 1).inMilliseconds,
          taskId,
          rel,
          state,
        ],
      );

  static const maxDeleteBackoff = Duration(hours: 6);

  /// 写回执（uploading → uploaded / kept）。是否可删在同一条 UPDATE 中按**此刻**数据库判断：
  /// 任务为删除模式、该记录未标记永不删除、内容未受保护（08 §9.4）；保留下来的内容记入保护。
  Future<void> landReceipt(
    int taskId,
    String rel, {
    required String sha256,
    required int itemId,
    required String remotePath,
    required String remoteSha256,
  }) async {
    // 任务此刻不是删除模式：先保护内容（保留模式时期上传，08 §9.4）
    await db.rawInsert(
      "INSERT OR IGNORE INTO sync_protect(sha256, why) SELECT ?, 'keep' "
      "WHERE COALESCE((SELECT mode FROM sync_tasks WHERE id = ?), 'keep') != 'delete'",
      [sha256, taskId],
    );
    const eligible =
        "((SELECT mode FROM sync_tasks WHERE id = ?) = 'delete' AND no_delete = 0 "
        'AND sha256 = ? AND NOT EXISTS (SELECT 1 FROM sync_protect WHERE sha256 = ?))';
    await db.rawUpdate(
      "UPDATE sync_files SET state = CASE WHEN $eligible THEN 'uploaded' ELSE 'kept' END, "
      'del_eligible = CASE WHEN $eligible THEN 1 ELSE 0 END, '
      'item_id = ?, remote_path = ?, remote_sha256 = ?, upload_id = NULL, upload_offset = 0, '
      'errors = 0, checksum_fails = 0, last_error = NULL, next_retry_at = NULL, reason = NULL, '
      'del_retries = 0, del_retry_at = NULL '
      'WHERE task_id = ? AND rel = ?',
      [
        ...[taskId, sha256, sha256],
        ...[taskId, sha256, sha256],
        itemId,
        remotePath,
        remoteSha256,
        taskId,
        rel,
      ],
    );
    // 判为保留的（运行中被改为保留等）同样保护
    await db.rawInsert(
      "INSERT OR IGNORE INTO sync_protect(sha256, why) SELECT sha256, 'keep' "
      "FROM sync_files WHERE task_id = ? AND rel = ? AND state = 'kept' AND sha256 = ?",
      [taskId, rel, sha256],
    );
  }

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

  /// 手机上已不存在的文件：删除本地记录（`deleted` 记录由扫描保留，08 §9.8）。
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

  /// 退避到期的 error 回到 pending（08 §9.4 error → pending）；还没算出 sha256 的
  /// （读取失败）回到 observing 重新观察，错误次数清零。
  Future<void> retryDueErrors(int taskId, int now) => db.rawUpdate(
    "UPDATE sync_files SET state = CASE WHEN sha256 IS NULL THEN 'observing' "
    "ELSE 'pending' END, errors = CASE WHEN sha256 IS NULL THEN 0 ELSE errors END "
    "WHERE task_id = ? AND state = 'error' AND next_retry_at <= ?",
    [taskId, now],
  );

  /// 用户“重试 / 重新上传”：error 或 kept 回到 pending（还没算出 sha256 的回到 observing）。
  /// kept 的文件重新上传后永不删除（08 §9.4 “不会自动重回删除”）。
  Future<void> requeue(int taskId, String rel) async {
    // 内容保护：改名 / 移动后重新秒传的新记录同样不删
    await db.rawInsert(
      "INSERT OR IGNORE INTO sync_protect(sha256, why) SELECT sha256, 'requeue' "
      "FROM sync_files WHERE task_id = ? AND rel = ? AND state = 'kept' AND sha256 IS NOT NULL",
      [taskId, rel],
    );
    await db.rawUpdate(
      "UPDATE sync_files SET no_delete = CASE WHEN state = 'kept' THEN 1 ELSE no_delete END, "
      "state = CASE WHEN sha256 IS NULL THEN 'observing' ELSE 'pending' END, "
      'errors = 0, last_error = NULL, next_retry_at = NULL, '
      'reason = NULL, upload_id = NULL, upload_offset = 0 '
      'WHERE task_id = ? AND rel = ? AND state IN (?, ?)',
      [taskId, rel, SyncState.error, SyncState.kept],
    );
  }

  /// 任务中仍有上传会话的 `upload_id`（移除任务前取消用）。
  Future<List<String>> uploadIds(int taskId) async => [
    for (final r in await db.query(
      'sync_files',
      columns: ['upload_id'],
      where: 'task_id = ? AND upload_id IS NOT NULL',
      whereArgs: [taskId],
    ))
      r['upload_id']! as String,
  ];

  Future<SyncCounts> counts(int taskId) async {
    final rows = await db.rawQuery(
      'SELECT state, reason IS NOT NULL AS bad, COUNT(*) AS n FROM sync_files '
      'WHERE task_id = ? GROUP BY state, bad',
      [taskId],
    );
    var waiting = 0, done = 0, problems = 0, observing = 0;
    var waitingDelete = 0, deleted = 0;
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
        case SyncState.waitingDelete:
          waitingDelete += n;
          done += n;
        case SyncState.deleted:
          deleted += n;
          done += n;
      }
    }
    return SyncCounts(
      waiting: waiting,
      done: done,
      problems: problems,
      observing: observing,
      waitingDelete: waitingDelete,
      deleted: deleted,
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

  /// 待传文件数与剩余字节（pending + uploading，已扣除已上传偏移），供进度通知。
  Future<({int files, int bytes})> remaining(Iterable<int> taskIds) async {
    final ids = taskIds.toList();
    if (ids.isEmpty) return (files: 0, bytes: 0);
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n, SUM(COALESCE(size, 0) - upload_offset) AS b '
      "FROM sync_files WHERE state IN ('pending', 'uploading') "
      'AND task_id IN (${List.filled(ids.length, '?').join(',')})',
      ids,
    );
    final r = rows.first;
    return (files: r['n'] as int? ?? 0, bytes: r['b'] as int? ?? 0);
  }

  // ---- 租约（08 §9.7 单实例）----
  //
  // 前台 UI、后台 Worker（含升级后的前台服务）可能同时想跑同一任务。每个任务一行租约，
  // 获取 / 续期 / 释放都是**单条** UPDATE（SQLite 语句级原子，跨引擎共用同一原生连接
  // 或分别连接都成立；不用 UPSERT，minSdk 24 的系统 SQLite 为 3.9）。
  // 执行者须在 [ttl] 内续期，否则视为已死，其他执行者可接管；续期失败的执行者须立即安全停止。

  /// 为 [owner] 获取任务 [taskId] 的租约，有效期到 `now + ttl`。
  /// 成功条件：空闲、已过期或本来就是 [owner]，且其他任务的有效租约数 < [maxActive]
  /// （全部执行者合计的并发上限，08 §9.2）。
  Future<bool> acquireLease(
    int taskId,
    String owner, {
    required int now,
    required Duration ttl,
    int maxActive = 2,
  }) async {
    await db.rawInsert(
      'INSERT OR IGNORE INTO sync_leases(task_id, owner, expires_at) VALUES(?, NULL, 0)',
      [taskId],
    );
    final n = await db.rawUpdate(
      'UPDATE sync_leases SET owner = ?, expires_at = ? '
      'WHERE task_id = ? AND (owner IS NULL OR owner = ? OR expires_at <= ?) '
      'AND (SELECT COUNT(*) FROM sync_leases WHERE task_id != ? '
      'AND owner IS NOT NULL AND expires_at > ?) < ?',
      [
        owner,
        now + ttl.inMilliseconds,
        taskId,
        owner,
        now,
        taskId,
        now,
        maxActive,
      ],
    );
    return n == 1;
  }

  /// 续期；租约已被他人接管时返回 false（调用方须安全停止）。
  Future<bool> renewLease(
    int taskId,
    String owner, {
    required int now,
    required Duration ttl,
  }) async =>
      await db.rawUpdate(
        'UPDATE sync_leases SET expires_at = ? WHERE task_id = ? AND owner = ?',
        [now + ttl.inMilliseconds, taskId, owner],
      ) ==
      1;

  /// 释放（只释放自己持有的）。
  Future<void> releaseLease(int taskId, String owner) => db.rawUpdate(
    'UPDATE sync_leases SET owner = NULL, expires_at = 0 '
    'WHERE task_id = ? AND owner = ?',
    [taskId, owner],
  );

  /// 当前有效租约的持有者（没有则 null）。
  Future<String?> leaseOwner(int taskId, int now) async {
    final rows = await db.rawQuery(
      'SELECT owner FROM sync_leases WHERE task_id = ? AND owner IS NOT NULL '
      'AND expires_at > ?',
      [taskId, now],
    );
    return rows.isEmpty ? null : rows.first['owner'] as String?;
  }

  // ---- 元数据（最近一次后台运行等）----

  Future<String?> meta(String key) async {
    final rows = await db.query('sync_meta', where: 'k = ?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.first['v'] as String?;
  }

  Future<void> setMeta(String key, String? value) => db.rawInsert(
    'INSERT OR REPLACE INTO sync_meta(k, v) VALUES(?, ?)',
    [key, value],
  );
}
