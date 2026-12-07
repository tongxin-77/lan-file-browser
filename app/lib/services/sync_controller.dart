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
    this.recheckEvery = const Duration(seconds: 5),
    DateTime Function()? clock,
  }) : owner = owner ?? newLeaseOwner('ui'),
       clock = clock ?? DateTime.now;

  final SyncDb db;
  final SyncEngine engine;

  /// 当前网络；null 不判断“仅 Wi-Fi”。
  final NetworkProbe? network;

  /// 本 App 是否在播放视频；null 不暂停。
  final ValueListenable<bool>? playback;

  /// 本控制器的租约持有者前缀；每次执行另加序号（[_execOwner]）。
  final String owner;
  final Duration leaseTtl;
  final Duration heartbeat;

  /// 运行中重读任务“暂停 / 仅 Wi-Fi”并复核网络的间隔（[TaskWatch]）。
  final Duration recheckEvery;

  /// 租约计时用的时钟（测试注入）。
  final DateTime Function() clock;

  static const maxRunning = 2;

  final _runs = <int, TaskRun>{};
  final _stop = <int>{};

  /// 用户点了“停止”的任务：定时触发（`auto`）不再自动启动，直到用户“立即同步”
  /// 或 App 回到前台（[clearUserStops]）。
  final _userStopped = <int>{};
  var _seq = 0;
  bool _disposed = false;

  TaskRun run(int taskId) => _runs.putIfAbsent(taskId, TaskRun.new);

  int get runningCount => _runs.values.where((r) => r.running).length;

  bool get anyBusy => _runs.values.any((r) => r.running || r.refreshing);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 每次执行（一次上传运行 / 一次刷新索引）独立的租约持有者：同一控制器的两次执行
  /// 不会重入同一租约，先结束的一方也不会释放另一方的租约。
  String _execOwner() => '$owner-${++_seq}';

  /// 立即同步：扫描、上传本轮已就绪的文件后结束；仍在等待稳定 / 退避的文件由下一次
  /// 定时触发（[SyncForeground]，每 60 秒）再处理，不在这里循环等待（不占住并发名额）。
  /// [auto] 为定时触发：用户已停止的任务跳过。已达并发上限时返回 false。
  Future<bool> start(int taskId, {bool auto = false}) async {
    final r = run(taskId);
    if (r.running || r.refreshing) return true;
    if (auto && _userStopped.contains(taskId)) return true;
    if (runningCount >= maxRunning) return false;
    _stop.remove(taskId);
    _userStopped.remove(taskId);
    r
      ..running = true
      ..message = null
      ..phase = '准备中'
      ..fraction = null;
    _notify();
    LeaseHolder? lease;
    TaskWatch? watch;
    bool playing() => playback?.value ?? false;
    try {
      final task = await db.task(taskId);
      if (task == null) return true;
      final blocked = await _blocked(task);
      if (blocked != null) {
        r.message = blocked;
        return true;
      }
      lease = await LeaseHolder.acquire(
        db,
        taskId,
        _execOwner(),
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
      if (_stop.contains(taskId)) return true;
      final w = watch = TaskWatch(
        db,
        taskId,
        network: network,
        every: recheckEvery,
      );
      final res = await engine.run(
        task,
        lease: held,
        shouldStop: () =>
            _stop.contains(taskId) || held.lost || playing() || w.blocked,
        onProgress: (text, f) {
          r
            ..phase = text
            ..fraction = f;
          _notify();
        },
      );
      if (held.lost) {
        r.message = '后台正在同步这个文件夹';
      } else if (w.reason case final why?) {
        r.message = why; // 运行中被暂停 / 不再满足“仅 Wi-Fi”
      } else if (playing()) {
        r.message = playbackPausedText;
      } else if (res.stop == SyncStop.all) {
        r.message = res.message;
        stopAll();
      } else if (res.stop != SyncStop.none) {
        r.message = res.message;
      } else if (!_stop.contains(taskId)) {
        final c = await db.counts(taskId);
        r.message = c.observing > 0
            ? '等待 ${c.observing} 个文件写入完成（最后修改满 1 分钟才上传）'
            : c.waiting > 0
            ? '有 ${c.waiting} 个文件稍后重试'
            : '已同步';
      }
    } on Object catch (e) {
      r.message = '同步出错：$e';
    } finally {
      watch?.cancel();
      await lease?.release();
      r
        ..running = false
        ..phase = null
        ..fraction = null;
      _notify();
    }
    return true;
  }

  /// 定时触发（[SyncForeground]）：对 [tasks] 中未暂停、未运行的任务各 [start]（`auto`），
  /// 满 [maxRunning] 即止。按 id 轮转：从上次自动启动的任务之后开始，满额时没轮到的
  /// 任务下次排在前面（否则第 3 个及以后的任务永远轮不到）。
  void autoStartAll(Iterable<SyncTask> tasks) {
    final list = [...tasks]..sort((a, b) => a.id.compareTo(b.id));
    final last = _lastAuto;
    final i = last == null ? -1 : list.indexWhere((t) => t.id > last);
    final order = i <= 0 ? list : [...list.sublist(i), ...list.sublist(0, i)];
    for (final t in order) {
      final r = run(t.id);
      if (t.paused || r.running || r.refreshing) continue;
      if (runningCount >= maxRunning) break;
      unawaited(start(t.id, auto: true));
      if (r.running) _lastAuto = t.id; // start 在第一个 await 之前置 running
    }
  }

  int? _lastAuto;

  /// 不能运行的原因（播放中 / 仅 Wi-Fi 不满足）；可运行返回 null。
  Future<String?> _blocked(SyncTask task) async {
    if (playback?.value ?? false) return playbackPausedText;
    if (!task.wifiOnly) return null;
    final probe = network;
    return probe == null ? null : wifiOnlyBlock(task, await probe());
  }

  /// 用户点“停止”：当前块传完后停止，会话保留可续传；之后定时触发不再自动启动该任务。
  void stop(int taskId) {
    _userStopped.add(taskId);
    _stop.add(taskId);
  }

  /// App 回到前台：用户停止的任务恢复定时触发。
  void clearUserStops() => _userStopped.clear();

  /// 系统停止（退到后台、播放、授权失效）：停止全部运行与刷新，不影响之后的定时触发。
  void stopAll() {
    for (final MapEntry(key: id, value: r) in _runs.entries) {
      if (r.running || r.refreshing) _stop.add(id);
    }
  }

  /// 移除任务：先停止（等本控制器的运行在块之间停下，最多 [removeWait]），取该任务的租约
  /// （后台或其他执行者仍在运行 → 返回 false，不移除），取消服务端仍在的上传会话
  /// （08 §6.4a，失败不影响），再逐条删本地记录（[SyncDb.removeTask]）。不碰手机与电脑上的任何文件。
  Future<bool> removeTask(int taskId) async {
    stop(taskId);
    final r = run(taskId);
    final until = DateTime.now().add(removeWait);
    while ((r.running || r.refreshing) && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final lease = await LeaseHolder.acquire(
      db,
      taskId,
      _execOwner(),
      clock: clock,
      ttl: leaseTtl,
      heartbeat: heartbeat,
      maxActive: 1 << 30, // 移除不占上传的并发名额
    );
    if (lease == null) return false;
    try {
      final ids = await db.uploadIds(taskId);
      await db.removeTask(taskId);
      for (final id in ids) {
        await engine.cancelSession(id);
      }
    } finally {
      await lease.release();
    }
    return true;
  }

  /// 移除任务时等待本控制器的运行停下的最长时间。
  static const removeWait = Duration(seconds: 10);

  /// 用户“重试 / 重新上传”：从头上传，旧会话通知服务端取消。
  Future<void> requeue(int taskId, String rel) async {
    final old = (await db.file(taskId, rel))?.uploadId;
    await db.requeue(taskId, rel);
    await engine.cancelSession(old);
  }

  /// 刷新索引（08 §9.8）。与同一任务的上传互斥（运行中返回 null）；[stopAll] 也会停止它。
  Future<ReconcileResult?> refreshIndex(int taskId) async {
    final r = run(taskId);
    if (r.running || r.refreshing) return null;
    // 第一个 await 之前置位：紧接着的 start() 能看到
    r
      ..refreshing = true
      ..message = null;
    _stop.remove(taskId);
    _notify();
    LeaseHolder? lease;
    try {
      final task = await db.task(taskId);
      if (task == null) return null;
      lease = await LeaseHolder.acquire(
        db,
        taskId,
        _execOwner(),
        clock: clock,
        ttl: leaseTtl,
        heartbeat: heartbeat,
        maxActive: maxRunning,
      );
      if (lease == null) {
        r.message = '后台或其他文件夹正在同步，稍后再试';
        return null;
      }
      final held = lease;
      final res = await engine.refreshIndex(
        task,
        shouldStop: () => _stop.contains(taskId) || held.lost,
        onProgress: (text, f) {
          r.phase = text;
          _notify();
        },
      );
      r.message =
          res.error ??
          '对账完成：一致 ${res.consistent} 个，电脑上已有待确认 ${res.found} 个，异常 ${res.anomalies} 个';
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
