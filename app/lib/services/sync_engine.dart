import 'dart:io';
import 'dart:math';

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import 'sync_db.dart';
import 'sync_delete.dart';
import 'sync_lease.dart';
import 'sync_scan.dart';

/// 一次运行的结束方式。
enum SyncStop {
  /// 正常结束（没有可上传的文件，或被要求停止）。
  none,

  /// 本任务本次停止（电脑不可达、片库离线、并发会话过多等），稍后可再试。
  task,

  /// 任务已暂停（片库不可见、无上传权限、空间不足），需用户点“继续”。
  paused,

  /// 授权失效：所有任务停止。
  all,
}

class SyncRunResult {
  const SyncRunResult({
    this.stop = SyncStop.none,
    this.message,
    this.scan = const ScanStats(),
    this.uploaded = 0,
    this.deleted = 0,
  });

  final SyncStop stop;

  /// 给用户看的原因。
  final String? message;
  final ScanStats scan;
  final int uploaded;

  /// 本次删除的手机文件数（删除模式，P4）。
  final int deleted;
}

/// 刷新索引的对账结果（08 §9.8 第 4 步）。
class ReconcileResult {
  const ReconcileResult({
    this.consistent = 0,
    this.found = 0,
    this.anomalies = 0,
    this.error,
  });

  /// 本地已传且与 manifest 一致。
  final int consistent;

  /// 本地待传 / 出错，电脑上已有同内容记录（不改状态：下次同步由 init 秒传核对落地文件后确认）。
  final int found;

  /// 本地已传但 manifest 中无对应记录或 sha256 不同 → 保留并记原因。
  final int anomalies;
  final String? error;
}

/// 进度回调：[text] 为当前阶段，[fraction] 为当前文件进度（0–1，未知为 null）。
typedef SyncProgress = void Function(String text, double? fraction);

/// 单个文件的处理结果。
sealed class _Outcome {
  const _Outcome();
}

class _Next extends _Outcome {
  const _Next({this.landed = false});
  final bool landed;
}

class _Halt extends _Outcome {
  const _Halt(this.stop, this.message);
  final SyncStop stop;
  final String message;
}

/// 同步引擎（08 §9.2、§9.4）：扫描 → 按 (mtime, 路径) 正序逐个上传
/// （init 秒传 / 续传 → PUT 分块 → commit 回执）→ 保留模式记为 kept；删除模式记为 uploaded，
/// 上传之后由 [deleter] 的删除阶段处理（须持有租约，P4）。
///
/// 本文件不含任何删除手机文件的代码（R1、R8）；唯一的删除点在 `sync_delete.dart`。
class SyncEngine {
  SyncEngine({
    required this.db,
    required this.client,
    DateTime Function()? clock,
    Hasher? hasher,
    Duration stableFor = const Duration(seconds: 60),
    this.chunkSize = 8 << 20,
    this.maxErrors = 5,
    Future<bool> Function()? hasAccess,
    this.onBreaker,
    void Function(String path)? onDeleted,
    Future<void> Function(File file)? unlinkForTest,
  }) : clock = clock ?? DateTime.now,
       scanner = SyncScanner(
         db,
         clock: clock ?? DateTime.now,
         hasher: hasher,
         stableFor: stableFor,
       ),
       deleter = SyncDeleter(
         db: db,
         client: client,
         clock: clock ?? DateTime.now,
         hasher: hasher ?? sha256OfFile,
         hasAccess: hasAccess,
         onBreaker: onBreaker,
         onDeleted: onDeleted,
         unlinkForTest: unlinkForTest,
       );

  final SyncDb db;
  final LfbClient client;
  final DateTime Function() clock;
  final SyncScanner scanner;

  /// 删除模式（P4）：首次确认、到期删除。
  final SyncDeleter deleter;
  final BreakerNotice? onBreaker;

  /// 每次 PUT 的块大小（08 §6.2 建议 8–32 MiB）。
  final int chunkSize;

  /// 连续失败达到此次数转为 error（08 §9.4）。
  final int maxErrors;

  int get _now => clock().millisecondsSinceEpoch;

  /// 网络等临时错误的退避：2、4、8… 秒，最多 5 分钟。
  static int backoffMs(int errors) => min(300, 1 << min(errors, 9)) * 1000;

  /// error 状态的自动重试间隔。
  static const errorRetry = Duration(minutes: 30);

  /// 扫描一遍并上传所有已就绪的文件；[shouldStop] 为真时在块之间安全停止（会话保留可续传）。
  /// [afterScan] 在扫描后、上传前调用（后台据此决定是否升级为前台服务）。
  /// 持有 [lease]（该任务的租约）时，上传之后执行删除阶段；没有租约不删除。
  Future<SyncRunResult> run(
    SyncTask task, {
    LeaseHolder? lease,
    bool Function()? shouldStop,
    SyncProgress? onProgress,
    Future<void> Function(ScanStats scan)? afterScan,
  }) async {
    bool stopped() => shouldStop?.call() ?? false;
    if (task.paused) {
      return SyncRunResult(
        stop: SyncStop.paused,
        message: task.pauseReason ?? '已暂停',
      );
    }
    if (client.serverId != task.serverId) {
      return const SyncRunResult(
        stop: SyncStop.task,
        message: '当前连接的不是这个任务的电脑',
      );
    }
    onProgress?.call('正在扫描手机文件夹', null);
    final ScanStats scan;
    try {
      scan = await scanner.scan(task, cancelled: stopped);
    } on SyncFolderException catch (e) {
      return SyncRunResult(stop: SyncStop.task, message: e.message);
    }
    for (final id in scan.dropped) {
      await cancelSession(id);
    }
    await db.retryDueErrors(task.id, _now);
    await afterScan?.call(scan);
    var uploaded = 0;
    while (!stopped()) {
      final f = await db.nextToUpload(task.id, _now);
      if (f == null) break;
      final out = await _upload(task, f, stopped, onProgress);
      switch (out) {
        case _Next(:final landed):
          if (landed) uploaded++;
        case _Halt(:final stop, :final message):
          return SyncRunResult(
            stop: stop,
            message: message,
            scan: scan,
            uploaded: uploaded,
          );
      }
    }
    var deleted = 0;
    if (lease != null && !stopped()) {
      deleted = await deleter.runPhase(task, lease, stopped);
    }
    if (!stopped()) await db.updateTask(task.id, {'last_sync_at': _now});
    return SyncRunResult(scan: scan, uploaded: uploaded, deleted: deleted);
  }

  Future<_Outcome> _upload(
    SyncTask task,
    SyncFile f,
    bool Function() stopped,
    SyncProgress? onProgress,
  ) async {
    final path = '${task.folder}/${f.rel}';
    final file = File(path);
    final size = f.size!;
    // 入队后本地文件变了：回到 observing，作为新内容重新观察
    final FileStat st;
    try {
      st = await file.stat();
    } on FileSystemException {
      return _readFailed(task, f);
    }
    if (st.type == FileSystemEntityType.notFound) {
      await db.removeFile(task.id, f.rel);
      await cancelSession(f.uploadId);
      return const _Next();
    }
    if (st.size != size || st.modified.millisecondsSinceEpoch != f.mtime) {
      await cancelSession(f.uploadId);
      await db.updateFile(task.id, f.rel, {
        'state': SyncState.observing,
        'seen_size': st.size,
        'seen_mtime': st.modified.millisecondsSinceEpoch,
        'seen_at': _now,
        'sha256': null,
        'upload_id': null,
        'upload_offset': 0,
        'checksum_fails': 0,
      });
      return const _Next();
    }

    await db.updateFile(task.id, f.rel, {'state': SyncState.uploading});
    String? uploadId = f.uploadId;
    var offset = f.uploadOffset;
    var restarted = false;
    var mismatches = 0;
    void progress() =>
        onProgress?.call('正在上传 ${f.rel}', size == 0 ? 1 : offset / size);

    try {
      while (true) {
        try {
          if (uploadId != null) {
            // 续传：以服务端已收字节为准（08 §9.4 App 重启后先查会话）
            offset = await client.syncOffset(uploadId);
          } else {
            final init = await client.syncInit(
              share: task.shareId,
              path: '${task.folderName}/${f.rel}',
              src: path,
              size: size,
              sha256: f.sha256!,
              mtime: f.mtime!,
            );
            if (init.receipt case final r?) return await _landed(task, f, r);
            uploadId = init.uploadId;
            offset = init.offset;
            await db.updateFile(task.id, f.rel, {
              'upload_id': uploadId,
              'upload_offset': offset,
            });
          }
          progress();
          if (offset < size) {
            final raf = await file.open();
            try {
              while (offset < size) {
                if (stopped()) return const _Next(); // 保持 uploading，下次续传
                await raf.setPosition(offset);
                final want = min(chunkSize, size - offset);
                final bytes = await raf.read(want);
                if (bytes.length != want) {
                  throw const FileSystemException('文件长度已变化');
                }
                try {
                  offset = await client.syncPut(uploadId!, offset, bytes);
                } on ApiException catch (e) {
                  if (e.code != 'OFFSET_MISMATCH' || ++mismatches > 3) rethrow;
                  // 偏移不一致：按服务端返回的已收字节继续
                  offset = e.offset ?? await client.syncOffset(uploadId!);
                } on NetworkException {
                  // 连接错误（含服务端提前拒绝后断开）：先 HEAD 取偏移续传，按 409 计次，
                  // 不计入错误次数；HEAD 也失败才按网络错误处理（08 §6.2）
                  if (++mismatches > 3) rethrow;
                  offset = await client.syncOffset(uploadId!);
                }
                await db.updateFile(task.id, f.rel, {'upload_offset': offset});
                progress();
              }
            } finally {
              await raf.close();
            }
          }
          if (stopped()) return const _Next();
          onProgress?.call('电脑正在校验 ${f.rel}', 1);
          try {
            return await _landed(task, f, await client.syncCommit(uploadId!));
          } on ApiException catch (e) {
            if (e.code != 'OFFSET_MISMATCH' || ++mismatches > 3) rethrow;
            offset = e.offset ?? offset; // 未收全：回到 PUT 续传
            await db.updateFile(task.id, f.rel, {'upload_offset': offset});
            continue;
          }
        } on ApiException catch (e) {
          // 会话不存在 / 已过期（或重复 commit）：重新 init 一次，秒传或会话复用兜底；
          // 重新 init 后会话接口仍 404 → 文件回 pending 稍后重试（只有 init 的 404 暂停任务）
          if (e.statusCode == 404 && uploadId != null) {
            uploadId = null;
            offset = 0;
            await db.updateFile(task.id, f.rel, {
              'upload_id': null,
              'upload_offset': 0,
            });
            if (restarted) {
              await _retryLater(task, f, '电脑上的上传会话已失效，稍后重试');
              return const _Next();
            }
            restarted = true;
            continue;
          }
          rethrow;
        }
      }
    } on NetworkException catch (e) {
      return _networkError(task, f, e.message);
    } on ApiException catch (e) {
      return _apiError(task, f, e);
    } on FileSystemException {
      return _readFailed(task, f);
    }
  }

  /// 收到回执（08 §9.4 uploading → uploaded）：大小或 sha256 与本地不一致 → error 并熔断；
  /// 保留模式下 uploaded 立即转为 kept（终态）。删除模式按**此刻**数据库中的任务模式判断
  /// （运行中被改为保留的不纳入删除），标记为可删（`del_eligible`），除非该文件永不删除。
  Future<_Outcome> _landed(SyncTask task, SyncFile f, SyncReceipt r) async {
    if (r.size != f.size || r.sha256 != f.sha256) {
      await db.updateFile(task.id, f.rel, {
        'state': SyncState.error,
        'upload_id': null,
        'upload_offset': 0,
        'last_error': '电脑回执与本地文件不一致',
        'next_retry_at': _now + errorRetry.inMilliseconds,
      });
      await _trip(task, '电脑回执与手机上的文件不一致：${f.rel}');
      return const _Next();
    }
    final eligible =
        (await db.task(task.id))?.deleteMode == true && !f.noDelete;
    await db.updateFile(task.id, f.rel, {
      'state': eligible ? SyncState.uploaded : SyncState.kept,
      'del_eligible': eligible ? 1 : 0,
      'item_id': r.itemId,
      'remote_path': r.path,
      'remote_sha256': r.sha256,
      'upload_id': null,
      'upload_offset': 0,
      'errors': 0,
      'checksum_fails': 0,
      'last_error': null,
      'next_retry_at': null,
      'reason': null,
    });
    return const _Next(landed: true);
  }

  /// 临时失败：回到 pending（保留会话以便续传），退避后重试；连续 [maxErrors] 次转 error。
  Future<void> _retryLater(SyncTask task, SyncFile f, String message) async {
    final errors = f.errors + 1;
    final give = errors >= maxErrors;
    await db.updateFile(task.id, f.rel, {
      'state': give ? SyncState.error : SyncState.pending,
      'errors': errors,
      'last_error': message,
      'next_retry_at':
          _now + (give ? errorRetry.inMilliseconds : backoffMs(errors)),
    });
  }

  Future<_Outcome> _networkError(
    SyncTask task,
    SyncFile f,
    String message,
  ) async {
    await _retryLater(task, f, message);
    try {
      await client.reconnect();
      return const _Next();
    } on ApiException catch (e) {
      if (e.isUnauthorized) return const _Halt(SyncStop.all, '授权已失效，请重新配对');
      return _Halt(SyncStop.task, e.message);
    } on NetworkException catch (e) {
      return _Halt(SyncStop.task, e.message);
    }
  }

  Future<_Outcome> _readFailed(SyncTask task, SyncFile f) async {
    await cancelSession(f.uploadId);
    await db.updateFile(task.id, f.rel, {
      'state': SyncState.error,
      'upload_id': null,
      'upload_offset': 0,
      'last_error': '读取手机文件失败',
      'next_retry_at': _now + errorRetry.inMilliseconds,
    });
    return const _Next();
  }

  /// 错误码处理（08 §5.1、§6、§9.4）。文件一律留在手机上；异常只把文件推向 pending / error / kept。
  Future<_Outcome> _apiError(SyncTask task, SyncFile f, ApiException e) async {
    Future<void> back([String? msg]) => db.updateFile(task.id, f.rel, {
      'state': SyncState.pending,
      'last_error': msg,
    });
    Future<_Outcome> pause(String reason) async {
      await back();
      await db.setPaused(task.id, true, reason);
      return _Halt(SyncStop.paused, reason);
    }

    switch ((e.statusCode, e.code)) {
      case (401, _):
        await back();
        return const _Halt(SyncStop.all, '授权已失效，请重新配对');
      case (404, _):
        return pause('电脑上的片库不可用');
      case (403, _):
        return pause('电脑已关闭上传权限');
      case (507, _):
        await _trip(task, '电脑硬盘空间不足');
        return pause('电脑硬盘空间不足');
      case (503, _):
        await back();
        return _Halt(SyncStop.task, e.message);
      // 含反斜杠的名字：服务端按 \ 分段可能判为 BAD_PATH（如 `x\..`），同样是电脑不支持的文件名
      case (400, 'BAD_NAME'):
      case (400, 'BAD_PATH') when f.rel.contains(r'\'):
        await db.updateFile(task.id, f.rel, {
          'state': SyncState.kept,
          'upload_id': null,
          'upload_offset': 0,
          'reason': '电脑不支持的文件名',
        });
        return const _Next();
      case (422, _) || (400, _):
        // 同一文件（同一内容）第 2 次 422 才熔断（08 §9.6），与网络错误等的计数分开
        final checksum = e.code == 'CHECKSUM_MISMATCH';
        final fails = f.checksumFails + (checksum ? 1 : 0);
        if (checksum && fails >= 2) {
          await _trip(task, '上传校验连续不一致：${f.rel}');
        }
        await db.updateFile(task.id, f.rel, {
          'state': SyncState.error,
          'upload_id': null,
          'upload_offset': 0,
          'errors': f.errors + 1,
          'checksum_fails': fails,
          'last_error': e.code == 'CHECKSUM_MISMATCH' ? '文件校验不一致' : e.message,
          'next_retry_at': _now + errorRetry.inMilliseconds,
        });
        return const _Next();
      case (429, _):
        await _retryLater(task, f, e.message);
        return _Halt(SyncStop.task, e.message);
      default: // 5xx、409 反复不一致、无法识别的响应：退避重试
        await _retryLater(task, f, e.message);
        return const _Next();
    }
  }

  /// 放弃上传会话时通知服务端取消（08 §6.4a），释放会话名额与空间占用。
  /// 失败不影响流程：服务端 init 会清理同 src 的旧会话，其余 24 小时后过期。
  Future<void> cancelSession(String? uploadId) async {
    if (uploadId == null) return;
    try {
      await client.syncCancel(uploadId);
    } on ApiException {
      // 409 会话忙 / 500 删不掉 / 404 片库不可见等：不重试
    } on NetworkException {
      // 连不上：交给服务端清理
    }
  }

  Future<void> _trip(SyncTask task, String reason) async {
    if (await db.tripBreaker(task.id, reason, _now)) {
      onBreaker?.call(task, reason);
    }
  }

  /// 刷新索引（08 §9.8）：全量扫描 + 分页拉取 manifest 对账，修正本地状态。
  ///
  /// manifest 不按 src 过滤：服务端秒传会复用本设备同片库同 sha256 的任意旧记录（src 可能在
  /// 别的文件夹），按 itemId 对账必须看全部记录。manifest 不检查落地文件是否还在，因此本地
  /// 待传 / 出错的文件即使命中也保持原状，交给 init（服务端会核对落地文件）秒传确认。
  /// [shouldStop] 为真时尽快停止（不再对账）。
  Future<ReconcileResult> refreshIndex(
    SyncTask task, {
    SyncProgress? onProgress,
    bool Function()? shouldStop,
  }) async {
    bool stopped() => shouldStop?.call() ?? false;
    const halted = ReconcileResult(error: '已停止');
    onProgress?.call('正在扫描手机文件夹', null);
    try {
      final scan = await scanner.scan(task, cancelled: stopped);
      for (final id in scan.dropped) {
        await cancelSession(id);
      }
    } on SyncFolderException catch (e) {
      return ReconcileResult(error: e.message);
    }
    if (stopped()) return halted;
    onProgress?.call('正在读取电脑上的同步记录', null);
    final items = <SyncManifestItem>[];
    try {
      var after = 0;
      while (true) {
        final page = await client.syncManifest(task.shareId, after: after);
        if (stopped()) return halted;
        items.addAll(page.items);
        final next = page.next;
        if (next == null || page.items.isEmpty) break;
        after = next;
      }
    } on ApiException catch (e) {
      switch (e.statusCode) {
        case 404:
          await db.setPaused(task.id, true, '电脑上的片库不可用');
          return const ReconcileResult(error: '电脑上的片库不可用');
        case 403:
          await db.setPaused(task.id, true, '电脑已关闭上传权限');
          return const ReconcileResult(error: '电脑已关闭上传权限');
      }
      return ReconcileResult(error: e.message);
    } on NetworkException catch (e) {
      return ReconcileResult(error: e.message);
    }

    final byId = {for (final m in items) m.itemId: m};
    final shas = {for (final m in items) (m.sha256, m.size)};
    var consistent = 0, found = 0, anomalies = 0;
    for (final f in (await db.files(task.id)).values) {
      if (stopped()) return halted;
      final sha = f.sha256;
      if (sha == null) continue;
      switch (f.state) {
        case SyncState.pending || SyncState.error:
          // 只计数：是否真的已在电脑上由 init 秒传（检查落地文件）确认
          if (shas.contains((sha, f.size))) found++;
        case SyncState.uploaded || SyncState.kept || SyncState.waitingDelete
            when f.itemId != null:
          if (f.reason != null) continue;
          final m = byId[f.itemId];
          if (m != null && m.sha256 == sha && m.size == f.size) {
            consistent++;
          } else {
            await db.updateFile(task.id, f.rel, {
              'state': SyncState.kept,
              'reason': '电脑上没有对应的同步记录',
            });
            anomalies++;
            // 正在删除流程中的文件对不上账：停止该任务的删除（08 §9.6）
            if (f.state != SyncState.kept) {
              await _trip(task, '刷新索引时电脑上的同步记录对不上：${f.rel}');
            }
          }
      }
    }
    return ReconcileResult(
      consistent: consistent,
      found: found,
      anomalies: anomalies,
    );
  }
}
