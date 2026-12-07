import 'dart:io';

import 'package:flutter/foundation.dart';

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import 'platform.dart';
import 'sync_db.dart';
import 'sync_lease.dart';
import 'sync_policy.dart';
import 'sync_scan.dart';

/// [SyncDeleter.deleteSyncedFile] 的结果。
enum DeleteOutcome {
  /// 已删除（`waiting_delete → deleted`，唯一的删除边）。
  deleted,

  /// 前置条件不满足（未到期、暂停、熔断、无权限、无租约、条件在途中变化等）：未删，状态不变。
  refused,

  /// 本地文件已变化 → `observing`，作为新内容重新上传（R4）。
  requeued,

  /// 转为保留（verify 非 ok、路径不安全、删除失败）。
  kept,

  /// 该文件暂时无法确认（offline、error、请求失败、读取失败）：未删，原地等待；
  /// 删除阶段给它记退避后继续处理其他文件。
  retry,

  /// 电脑连不上（网络错误、超时）：未删，原地等待；删除阶段记退避后结束本次。
  unreachable,
}

/// 熔断通知：[task] 为 null 表示全局熔断。
typedef BreakerNotice = void Function(SyncTask? task, String reason);

/// 删除模式（08 §9.4–9.6，P4）。文件很重要：宁可不删，绝不误删。
///
/// - [runPhase]：上传之后执行。首次确认（`uploaded` 且在删除模式下上传 → verify ok →
///   `waiting_delete`，记宽限到期时间）；对到期的文件逐个调用 [deleteSyncedFile]，文件之间可安全停止。
/// - [deleteSyncedFile]：**全 App 唯一**删除手机文件的函数（测试静态检查）。入口自行完成全部检查，
///   不依赖调用方，任一不通过都不删。
class SyncDeleter {
  SyncDeleter({
    required this.db,
    required this.client,
    required this.clock,
    required this.hasher,
    this.hasAccess,
    Future<StorageInfo?> Function()? storageInfo,
    this.onBreaker,
    this.onDeleted,
    this.unlinkForTest,
  }) : storageInfo = storageInfo ?? PlatformService.storageInfo;

  final SyncDb db;
  final LfbClient client;
  final DateTime Function() clock;
  final Hasher hasher;

  /// 全部文件访问权限；null 视为没有（不删）。
  final Future<bool> Function()? hasAccess;

  /// 系统 API 级别与主存储根（R16）；取不到（null）不删。
  final Future<StorageInfo?> Function() storageInfo;
  final BreakerNotice? onBreaker;

  /// 删除成功后（通知媒体库刷新）。
  final void Function(String path)? onDeleted;

  /// 测试替身：代替真实删除调用（模拟删除失败、记录删除前字节）。
  @visibleForTesting
  final Future<void> Function(File file)? unlinkForTest;

  /// 最近 50 次 verify 中非 ok（offline、error 除外）超过此数 → 熔断（08 §9.6）。
  static const maxVerifyFailures = 5;

  /// 手机时间相比记录的最高时间倒退超过此值 → 全局熔断（宽限期计时不可信）。
  static const clockBackLimit = Duration(hours: 1);

  static const _clockHigh = SyncDb.clockHighKey;

  int get _now => clock().millisecondsSinceEpoch;

  /// 删除阶段，返回本次删除的文件数。须持有该任务的租约；[stopped] 为真时在文件之间停止。
  /// 某个文件暂时无法确认（[DeleteOutcome.retry]）→ 给它记退避、继续后面的文件；
  /// 电脑连不上（[DeleteOutcome.unreachable]）→ 记退避并结束本次。
  Future<int> runPhase(
    SyncTask task,
    LeaseHolder lease,
    bool Function() stopped,
  ) async {
    if (lease.taskId != task.id) return 0;
    try {
      await _settlePendingLogs(task.id);
    } on Object {
      // 只影响日志展示
    }
    final t = await db.task(task.id);
    if (t == null || !t.deleteMode || t.paused || !await _clockOk()) return 0;
    for (final f in await db.filesIn(t.id, SyncState.uploaded, readyAt: _now)) {
      if (stopped() || lease.lost) return 0;
      final out = await _firstVerify(t, f);
      if (out == DeleteOutcome.retry || out == DeleteOutcome.unreachable) {
        await db.backoffDelete(t.id, f.rel, SyncState.uploaded, _now);
      }
      if (out == DeleteOutcome.unreachable || out == DeleteOutcome.refused) {
        return 0;
      }
    }
    var deleted = 0;
    for (final f in await db.filesIn(
      t.id,
      SyncState.waitingDelete,
      dueBy: _now,
      readyAt: _now,
    )) {
      if (stopped() || lease.lost) break;
      final out = await deleteSyncedFile(t.id, f.rel, lease);
      if (out == DeleteOutcome.deleted) deleted++;
      if (out == DeleteOutcome.retry || out == DeleteOutcome.unreachable) {
        await db.backoffDelete(t.id, f.rel, SyncState.waitingDelete, _now);
      }
      if (out == DeleteOutcome.unreachable) break; // 电脑连不上：下次再试
      final cur = await db.task(t.id);
      if (cur == null || !cur.deleteMode || cur.breaker) break;
      if (await db.globalBreaker() != null) break;
    }
    return deleted;
  }

  /// 首次确认（08 §9.4 uploaded → waiting_delete）。返回 null 表示已处理（含转保留 / 重新观察 /
  /// 进入等待删除）；[DeleteOutcome.retry] / [DeleteOutcome.unreachable] 为暂时无法确认；
  /// [DeleteOutcome.refused] 为应停止本阶段（授权失效）。
  Future<DeleteOutcome?> _firstVerify(SyncTask t, SyncFile f) async {
    if (!f.delEligible ||
        f.noDelete ||
        f.itemId == null ||
        f.size == null ||
        f.sha256 == null ||
        f.remoteSha256 != f.sha256 ||
        await db.isProtected(f.sha256!)) {
      await _set(f, {'state': SyncState.kept, 'del_eligible': 0});
      return null;
    }
    final path = '${t.folder}/${f.rel}';
    if (!await _same(path, f.size!, f.mtime)) {
      await _requeue(f, path);
      return null;
    }
    final status = await _verify(t, f.itemId!, f.size!, f.sha256!);
    final out = await _onVerify(t, f, status);
    if (out == DeleteOutcome.kept) return null;
    if (out != null) return out;
    // 到期时间按此刻数据库中的宽限天数（期间用户可能改了）
    await db.markVerified(t.id, f.rel, _now);
    return null;
  }

  /// **唯一**删除手机文件的地方（08 §9.5、R3、R4、R7、R8、R11、R13、R15、R16）。检查顺序：
  /// ① 持有租约（数据库中续期成功）→ ② 任务仍为删除模式、未暂停、未熔断（含全局）、连接的是任务的电脑、
  /// 手机时间可信 → ③ 记录为 `waiting_delete`、在删除模式下上传、未标记永不删除、回执 sha256 与本地一致、
  /// 首次确认时间 + **当前**宽限天数已到、内容未受保护 → ④ 没有其他任务的文件夹覆盖该文件（R15）、
  /// 不是 Android 10 及以下的 SD 卡（R16）→ ⑤ 全部文件访问权限 → ⑥ 路径在任务文件夹内且是普通文件
  /// （规范化后比对，不是目录 / 链接）→ ⑦ 本地 size、mtime 与上传时一致，全量重算 sha256 一致，
  /// 重算后再比一次 size、mtime → ⑧ 当场 verify（电脑从磁盘全量重读）返回 ok → 复核 ①–⑦
  /// （verify 期间可能变化）→ ⑨ 先写删除日志（失败不删）→ 再查一次任务、记录、内容保护与覆盖 →
  /// 删除单个文件 → 确认文件已不在 → 更新日志与状态。
  Future<DeleteOutcome> deleteSyncedFile(
    int taskId,
    String rel,
    LeaseHolder lease,
  ) async {
    // ① 租约
    if (lease.taskId != taskId || !await lease.renew()) {
      return DeleteOutcome.refused;
    }
    // ② 任务
    var task = await db.task(taskId);
    if (task == null || !await _taskReady(task)) return DeleteOutcome.refused;
    // ③ 记录
    var f = await db.file(taskId, rel);
    if (f == null || !await _fileReady(f, task)) return DeleteOutcome.refused;
    final size = f.size!, mtime = f.mtime!, sha = f.sha256!, itemId = f.itemId!;
    // ④ 覆盖与存储位置
    final scope = await _scope(task, rel);
    if (scope == _Scope.unknown) return DeleteOutcome.refused;
    if (scope case _Scope(:final reason?)) return _keep(f, reason);
    // ⑤ 权限
    if (!await _accessOk()) return DeleteOutcome.refused;
    // ⑥ 路径
    final (path, missing) = await _localPath(task.folder, rel);
    if (missing) return DeleteOutcome.refused; // 已不在手机上：扫描时清理记录
    if (path == null) return _keep(f, '手机上的路径不是同步文件夹内的普通文件');
    // ⑦ 本地复核 + 全量重算
    if (!await _same(path, size, mtime)) return _requeue(f, path);
    final String local;
    try {
      local = await hasher(path);
    } on Object {
      return DeleteOutcome.retry;
    }
    if (local != sha) {
      await _trip(task, '手机上的文件内容与上传时不一致（大小和修改时间未变）：$rel');
      return _requeue(f, path, noDelete: true);
    }
    if (!await _same(path, size, mtime)) return _requeue(f, path);
    // ⑧ 当场 verify（请求带本地重算的 sha256 与 size；ok = 电脑磁盘上的内容与之一致）
    final status = await _verify(task, itemId, size, local);
    final bad = await _onVerify(task, f, status);
    if (bad != null) return bad;
    // 复核：verify 可能很久，期间任何变化都不删
    if (!await lease.renew()) return DeleteOutcome.refused;
    task = await db.task(taskId);
    if (task == null || !await _taskReady(task)) return DeleteOutcome.refused;
    f = await db.file(taskId, rel);
    if (f == null ||
        !await _fileReady(f, task) ||
        await _scope(task, rel) != _Scope.ok ||
        f.sha256 != local ||
        f.size != size ||
        f.mtime != mtime ||
        f.itemId != itemId) {
      return DeleteOutcome.refused;
    }
    if (!await _accessOk()) return DeleteOutcome.refused;
    if ((await _localPath(task.folder, rel)).$1 != path) {
      return DeleteOutcome.refused;
    }
    if (!await _same(path, size, mtime)) return _requeue(f, path);
    // ⑨ 先写删除日志（R11）
    final int logId;
    try {
      logId = await db.insertDeleteLog(
        task: task,
        src: path,
        remotePath: f.remotePath ?? '',
        size: size,
        sha256: local,
        now: _now,
      );
    } on Object {
      return DeleteOutcome.refused;
    }
    // 写日志期间可能被改为保留 / 熔断
    final last = await db.task(taskId);
    final row = await db.file(taskId, rel);
    if (last == null ||
        !await _taskReady(last) ||
        row == null ||
        !await _fileReady(row, last) ||
        await _scope(last, rel) != _Scope.ok) {
      await _finishLog(logId, 'cancelled');
      return DeleteOutcome.refused;
    }
    // 只删这一个普通文件（不递归、不碰目录）；R13：失败只记录，不做其他任何文件操作
    final file = File(path);
    var ok = true;
    try {
      final unlink = unlinkForTest;
      if (unlink != null) {
        await unlink(file);
      } else {
        await file.delete();
      }
    } on Object {
      ok = false;
    }
    if (ok) {
      ok =
          await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.notFound;
    }
    await _finishLog(logId, ok ? 'ok' : 'failed');
    if (!ok) {
      await _set(f, {
        'state': SyncState.kept,
        'reason': '删除失败',
        'no_delete': 1,
      });
      await _protect(local, 'delete_failed');
      return DeleteOutcome.kept;
    }
    await _set(f, {'state': SyncState.deleted});
    onDeleted?.call(path);
    return DeleteOutcome.deleted;
  }

  // ---- 检查 ----

  Future<bool> _taskReady(SyncTask t) async =>
      t.deleteMode &&
      !t.paused &&
      !t.breaker &&
      client.serverId == t.serverId &&
      await db.globalBreaker() == null &&
      await _clockOk();

  /// 记录可删：到期时间取记录的 `delete_after` 与“首次确认时间 + 任务**当前**宽限天数”中较晚的；
  /// 内容未受保护。
  Future<bool> _fileReady(SyncFile f, SyncTask t) async =>
      f.state == SyncState.waitingDelete &&
      f.delEligible &&
      !f.noDelete &&
      f.size != null &&
      f.mtime != null &&
      f.sha256 != null &&
      f.itemId != null &&
      f.remoteSha256 == f.sha256 &&
      f.verifiedAt != null &&
      f.deleteAfter != null &&
      _now >= f.deleteAfter! &&
      _now >= f.verifiedAt! + t.graceDays * Duration.millisecondsPerDay &&
      !await db.isProtected(f.sha256!);

  /// ④ 覆盖与存储位置：其他任务的文件夹覆盖该文件（R15）、Android 10 及以下的 SD 卡（R16）
  /// → 带原因（转保留）；存储信息取不到 → [_Scope.unknown]（不删，原地等待）。
  Future<_Scope> _scope(SyncTask t, String rel) async {
    final path = '${t.folder}/$rel';
    for (final o in await db.tasks()) {
      if (o.id != t.id && pathWithin(path, o.folder)) {
        return _Scope('${overlapText(o)}，不删除');
      }
    }
    final StorageInfo? info;
    try {
      info = await storageInfo();
    } on Object {
      return _Scope.unknown;
    }
    if (info == null) return _Scope.unknown;
    final block = sdDeleteBlock(t.folder, info);
    return block == null ? _Scope.ok : _Scope(block);
  }

  Future<void> _protect(String sha, String why) async {
    try {
      await db.protect(sha, why);
    } on Object {
      // 记录本身已是 kept + no_delete
    }
  }

  Future<bool> _accessOk() async {
    try {
      return await hasAccess?.call() ?? false;
    } on Object {
      return false;
    }
  }

  /// 手机时间倒退超过 [clockBackLimit] → 全局熔断；否则记下最高时间。
  Future<bool> _clockOk() async {
    final now = _now;
    final high = int.tryParse(await db.meta(_clockHigh) ?? '') ?? 0;
    if (now < high - clockBackLimit.inMilliseconds) {
      await _tripGlobal('手机时间比上次运行时倒退了，宽限期计时不可信');
      return false;
    }
    if (now > high) await db.setMeta(_clockHigh, '$now');
    return true;
  }

  /// 规范化后的本地路径：`(路径, 不存在)`。不安全（越出任务文件夹、经过链接、不是普通文件）返回 `(null, false)`。
  static Future<(String?, bool)> _localPath(String folder, String rel) async {
    final segs = rel.split('/');
    if (rel.isEmpty ||
        rel.contains('\\') ||
        segs.any((s) => s.isEmpty || s == '.' || s == '..')) {
      return (null, false);
    }
    final path = '$folder/$rel';
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return (null, true);
    if (type != FileSystemEntityType.file) return (null, false);
    try {
      final real = _norm(await File(path).resolveSymbolicLinks());
      final base = _norm(await Directory(folder).resolveSymbolicLinks());
      // 逐段一致：路径上任何一段是链接都会使两者不同
      return (real == '$base/$rel' ? path : null, false);
    } on FileSystemException {
      return (null, false);
    }
  }

  static String _norm(String p) =>
      Platform.isWindows ? p.replaceAll('\\', '/') : p;

  /// 本地文件仍是普通文件且 size、mtime 与记录一致。
  static Future<bool> _same(String path, int size, int? mtime) async {
    try {
      final st = await File(path).stat();
      return st.type == FileSystemEntityType.file &&
          st.size == size &&
          st.modified.millisecondsSinceEpoch == mtime;
    } on FileSystemException {
      return false;
    }
  }

  // ---- verify ----

  /// 单条 verify；返回服务端给出的状态，或 [_unreachable]（网络错误、超时）、[_unauthorized]（401，
  /// 另行全局熔断）、[_failed]（其他错误响应、结果无法识别或与请求不符）。
  Future<String> _verify(SyncTask t, int itemId, int size, String sha) async {
    try {
      final r = await client.syncVerify(t.shareId, [
        (itemId: itemId, size: size, sha256: sha),
      ]);
      if (r.length != 1 || r.single.itemId != itemId) return _failed;
      return r.single.status;
    } on ApiException catch (e) {
      if (!e.isUnauthorized) return _failed;
      await _tripGlobal('电脑拒绝了本机的授权');
      return _unauthorized;
    } on NetworkException {
      return _unreachable;
    }
  }

  static const _unreachable = '#unreachable';
  static const _unauthorized = '#unauthorized';
  static const _failed = '#failed';

  /// 按 08 §6.5 处理 verify 结果；ok 返回 null，其他返回该文件的去向。记失败率，必要时熔断。
  Future<DeleteOutcome?> _onVerify(
    SyncTask t,
    SyncFile f,
    String status,
  ) async {
    switch (status) {
      case _unreachable:
        return DeleteOutcome.unreachable;
      case _unauthorized:
        return DeleteOutcome.refused;
      case _failed:
        return DeleteOutcome.retry;
    }
    final bad = await db.recordVerify(t.id, status, _now);
    switch (status) {
      case 'ok':
        return null;
      case 'mismatch':
        await _keep(f, '电脑上的文件与手机上的不一致');
        await _trip(t, '电脑上的文件与手机上的不一致：${f.rel}');
      case 'missing':
        await _keep(f, '电脑上的文件已被移走或删除');
      case 'unknown':
        await _keep(f, '电脑上没有对应的同步记录');
      default: // offline / error / 无法识别：状态不变，稍后重试
        return DeleteOutcome.retry;
    }
    if (bad > maxVerifyFailures) {
      await _trip(t, '最近确认失败过多（$bad 次），电脑上的文件可能被大量移动或修改');
    }
    return DeleteOutcome.kept;
  }

  // ---- 状态（只往保留方向）----

  /// 只在记录仍处于读取时的状态时更新（避免覆盖并发变化）。
  Future<void> _set(SyncFile f, Map<String, Object?> values) => db.db.update(
    'sync_files',
    values,
    where: 'task_id = ? AND rel = ? AND state = ?',
    whereArgs: [f.taskId, f.rel, f.state],
  );

  Future<DeleteOutcome> _keep(SyncFile f, String reason) async {
    await _set(f, {'state': SyncState.kept, 'reason': reason});
    return DeleteOutcome.kept;
  }

  /// 本地文件已变 → observing（清空哈希与回执），稳定后作为新内容重新上传。
  Future<DeleteOutcome> _requeue(
    SyncFile f,
    String path, {
    bool noDelete = false,
  }) async {
    FileStat? st;
    try {
      st = await File(path).stat();
    } on FileSystemException {
      st = null;
    }
    await _set(f, {
      'state': SyncState.observing,
      'seen_size': st?.size,
      'seen_mtime': st?.modified.millisecondsSinceEpoch,
      'seen_at': _now,
      'size': null,
      'mtime': null,
      'sha256': null,
      'upload_id': null,
      'upload_offset': 0,
      'item_id': null,
      'remote_path': null,
      'remote_sha256': null,
      'verified_at': null,
      'delete_after': null,
      'del_eligible': 0,
      'del_retries': 0,
      'del_retry_at': null,
      if (noDelete) 'no_delete': 1,
    });
    return DeleteOutcome.requeued;
  }

  Future<void> _trip(SyncTask t, String reason) async {
    if (await db.tripBreaker(t.id, reason, _now)) onBreaker?.call(t, reason);
  }

  Future<void> _tripGlobal(String reason) async {
    if (await db.tripGlobalBreaker(reason, _now)) onBreaker?.call(null, reason);
  }

  Future<void> _finishLog(int id, String result) async {
    try {
      await db.finishDeleteLog(id, result);
    } on Object {
      // 日志结果只用于展示
    }
  }

  /// 上次在“写日志后、删除结果写回前”被杀：按文件是否仍在补记结果。
  Future<void> _settlePendingLogs(int taskId) async {
    for (final g in await db.deleteLogs(taskId)) {
      if (g.result != 'pending') continue;
      final gone =
          await FileSystemEntity.type(g.src, followLinks: false) ==
          FileSystemEntityType.notFound;
      await _finishLog(g.id, gone ? 'ok' : 'cancelled');
    }
  }
}

/// [SyncDeleter._scope] 的结果：[reason] 非 null 为不能删除的原因（转保留）。
class _Scope {
  const _Scope(this.reason);
  final String? reason;

  static const ok = _Scope(null);

  /// 存储信息取不到：不删，原地等待。
  static const unknown = _Scope('');
}
