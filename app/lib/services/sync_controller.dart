import 'dart:async';

import 'package:flutter/foundation.dart';

import 'sync_db.dart';
import 'sync_engine.dart';
import 'sync_lease.dart';
import 'sync_policy.dart';

/// 任务的运行状态（仅内存，供页面显示）。
class TaskRun {
  bool running = false;
  bool refreshing = false;

  /// 当前阶段文字；未运行时为 null。
  String? phase;

  /// 当前文件进度 0–1。
  double? fraction;

  /// 上次运行结果或停止原因。
  String? message;
}

/// 前台同步（08 §9.7）：App 在前台时运行（手动“立即同步”或 [SyncForeground] 定时触发），
/// App 退到后台即 [stopAll]（在块之间安全停止，服务端会话保留，下次续传）。
/// 全部任务合计最多 2 个同时运行（08 §9.2）。
///
/// P3：每个任务运行前取租约（与后台 Worker 互斥，08 §9.7 单实例）；遵守“仅 Wi-Fi”（[network]）；
/// 本 App 播放视频时（[playback]）在块之间停下，播放结束后由 [SyncForeground] 再触发。
class SyncController extends ChangeNotifier {
  SyncController({
    required this.db,
    required this.engine,
    this.network,
    this.playback,
    String? owner,
    this.leaseTtl = LeaseHolder.defaultTtl,
    this.heartbeat = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : owner = owner ?? newLeaseOwner('ui'),
       clock = clock ?? DateTime.now;

  final SyncDb db;
  final SyncEngine engine;

  /// 当前网络；null 不判断“仅 Wi-Fi”。
  final NetworkProbe? network;

  /// 本 App 是否在播放视频；null 不暂停。
  final ValueListenable<bool>? playback;

  /// 本控制器的租约持有者标识。
  final String owner;
  final Duration leaseTtl;
  final Duration heartbeat;

  /// 租约计时用的时钟（测试注入）。
  final DateTime Function() clock;

  static const maxRunning = 2;

  /// 仍有文件等待稳定或退避时，再次扫描的间隔（08 §9.7 前台每 60 秒轮询）。
  static const poll = Duration(seconds: 60);

  final _runs = <int, TaskRun>{};
  final _stop = <int>{};
  final _wakers = <int, Completer<void>>{};
  bool _disposed = false;

  TaskRun run(int taskId) => _runs.putIfAbsent(taskId, TaskRun.new);

  int get runningCount => _runs.values.where((r) => r.running).length;

  bool get anyBusy => _runs.values.any((r) => r.running || r.refreshing);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 立即同步：扫描、上传，仍有文件等待稳定时每 [poll] 再扫一次，直到没有待传文件或被停止。
  /// 已达并发上限时返回 false。
  Future<bool> start(int taskId) async {
    final r = run(taskId);
    if (r.running || r.refreshing) return true;
    if (runningCount >= maxRunning) return false;
    _stop.remove(taskId);
    r
      ..running = true
      ..message = null
      ..phase = '准备中'
      ..fraction = null;
    _notify();
    LeaseHolder? lease;
    bool playing() => playback?.value ?? false;
    try {
      final first = await db.task(taskId);
      final blocked = first == null ? null : await _blocked(first);
      if (blocked != null) {
        r.message = blocked;
        return true;
      }
      lease = await LeaseHolder.acquire(
        db,
        taskId,
        owner,
        clock: clock,
        ttl: leaseTtl,
        heartbeat: heartbeat,
        maxActive: maxRunning,
      );
      if (lease == null) {
        r.message = '后台或其他文件夹正在同步，稍后再试';
        return true;
      }
      final held = lease;
      while (!_stop.contains(taskId)) {
        final task = await db.task(taskId);
        if (task == null) break;
        final blocked = await _blocked(task);
        if (blocked != null) {
          r.message = blocked;
          break;
        }
        final res = await engine.run(
          task,
          lease: held,
          shouldStop: () => _stop.contains(taskId) || held.lost || playing(),
          onProgress: (text, f) {
            r
              ..phase = text
              ..fraction = f;
            _notify();
          },
        );
        if (held.lost) {
          r.message = '后台正在同步这个文件夹';
          break;
        }
        if (playing()) {
          r.message = playbackPausedText;
          break;
        }
        if (res.stop == SyncStop.all) {
          r.message = res.message;
          stopAll();
          break;
        }
        if (res.stop != SyncStop.none) {
          r.message = res.message;
          break;
        }
        if (_stop.contains(taskId)) break;
        final c = await db.counts(taskId);
        if (c.observing == 0 && c.waiting == 0) {
          r.message = '已同步';
          break;
        }
        var wait = poll;
        final retry = await db.nextRetryAt(taskId);
        if (retry != null) {
          final ms = retry - DateTime.now().millisecondsSinceEpoch;
          wait = Duration(milliseconds: ms.clamp(1000, poll.inMilliseconds));
        }
        r
          ..phase = c.observing > 0
              ? '等待 ${c.observing} 个文件写入完成（最后修改满 1 分钟才上传）'
              : '稍后重试'
          ..fraction = null;
        _notify();
        await _sleep(taskId, wait);
      }
    } on Object catch (e) {
      r.message = '同步出错：$e';
    } finally {
      await lease?.release();
      r
        ..running = false
        ..phase = null
        ..fraction = null;
      _notify();
    }
    return true;
  }

  /// 不能运行的原因（播放中 / 仅 Wi-Fi 不满足）；可运行返回 null。
  Future<String?> _blocked(SyncTask task) async {
    if (playback?.value ?? false) return playbackPausedText;
    if (!task.wifiOnly) return null;
    final probe = network;
    return probe == null ? null : wifiOnlyBlock(task, await probe());
  }

  Future<void> _sleep(int taskId, Duration d) {
    final c = Completer<void>();
    _wakers[taskId] = c;
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future.whenComplete(() {
      t.cancel();
      _wakers.remove(taskId);
    });
  }

  /// 请求停止：当前块传完后停止，会话保留可续传。
  void stop(int taskId) {
    _stop.add(taskId);
    final w = _wakers[taskId];
    if (w != null && !w.isCompleted) w.complete();
  }

  void stopAll() {
    for (final id in _runs.keys.toList()) {
      if (_runs[id]!.running) stop(id);
    }
  }

  /// 刷新索引（08 §9.8）。运行中的任务先停止再对账。
  Future<ReconcileResult?> refreshIndex(int taskId) async {
    final r = run(taskId);
    if (r.running || r.refreshing) return null;
    final task = await db.task(taskId);
    if (task == null) return null;
    r
      ..refreshing = true
      ..message = null;
    _notify();
    LeaseHolder? lease;
    try {
      lease = await LeaseHolder.acquire(
        db,
        taskId,
        owner,
        clock: clock,
        ttl: leaseTtl,
        heartbeat: heartbeat,
        maxActive: maxRunning,
      );
      if (lease == null) {
        r.message = '后台或其他文件夹正在同步，稍后再试';
        return null;
      }
      final res = await engine.refreshIndex(
        task,
        onProgress: (text, f) {
          r.phase = text;
          _notify();
        },
      );
      r.message =
          res.error ??
          '对账完成：一致 ${res.consistent} 个，新发现 ${res.found} 个，异常 ${res.anomalies} 个';
      return res;
    } finally {
      await lease?.release();
      r
        ..refreshing = false
        ..phase = null;
      _notify();
    }
  }

  @override
  void dispose() {
    stopAll();
    _disposed = true;
    super.dispose();
  }
}
