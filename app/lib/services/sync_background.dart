import 'dart:async';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import '../models/server.dart';
import 'discovery.dart';
import 'platform.dart';
import 'server_store.dart';
import 'sync_db.dart';
import 'sync_delete.dart';
import 'sync_engine.dart';
import 'sync_lease.dart';
import 'sync_policy.dart';
import 'sync_scan.dart';

/// 后台运行的宿主（原生 `SyncWorker` 经 `com.lanfilebrowser/sync_bg` 通道提供；测试用假实现）。
abstract class BackgroundHost {
  /// 请求把 Worker 升级为 dataSync 前台服务（常驻通知）；系统不允许（Android 12+ 后台
  /// 启动限制等）返回 false，此时只在普通 Worker 时限内运行。
  Future<bool> promote();

  /// 更新常驻通知：[text] 为当前阶段，[files] / [bytes] 为剩余待传文件数与字节。
  void progress(String text, {required int files, required int bytes});
}

/// 最近一次后台运行（`sync_meta`），同步页显示，方便判断是否被系统杀掉。
abstract final class BackgroundMeta {
  static const startedAt = 'bg_started_at';
  static const finishedAt = 'bg_finished_at';
  static const result = 'bg_result';
}

/// 后台同步一次运行（08 §9.7，P3）：WorkManager 周期任务拉起的后台引擎中执行。
///
/// - 取服务器列表与 token（[loadServers]），按任务所属电脑分组；没有授权 / 连不上 /
///   电脑不符（`reconnect` 校验 serverId）→ 跳过该电脑，下次再试；
/// - 每个任务先取租约（与前台互斥），扫描后有待传文件时请求升级为前台服务；
/// - [stop]（系统停止 Worker、前台服务超时、通知上点“停止”）、租约丢失、播放视频、
///   运行中任务被暂停 / 不再满足“仅 Wi-Fi”（[TaskWatch]）、未升级时超过 [plainLimit]
///   → 在块之间安全停止，`uploading` 与服务端会话保留，下次续传；
/// - 删除模式（P4）的删除阶段在上传之后、持租约执行（`sync_delete.dart`）；本文件不含删除调用。
class BackgroundSync {
  BackgroundSync({
    required this.db,
    required this.loadServers,
    required this.clientFor,
    required this.host,
    this.network,
    ValueListenable<bool>? playback,
    this.hasAccess,
    this.onBreaker,
    this.onDeleted,
    DateTime Function()? clock,
    this.hasher,
    this.stableFor = const Duration(seconds: 60),
    this.chunkSize = 8 << 20,
    this.plainLimit = const Duration(minutes: 9),
    this.maxPauseWait = const Duration(minutes: 30),
    this.progressEvery = const Duration(seconds: 2),
    this.leaseTtl = LeaseHolder.defaultTtl,
    this.heartbeat = const Duration(seconds: 30),
    this.promoteTimeout = const Duration(seconds: 10),
    this.recheckEvery = const Duration(seconds: 5),
  }) : playback = playback ?? ValueNotifier(false),
       clock = clock ?? DateTime.now;

  final SyncDb db;
  final Future<List<(SavedServer, String)>> Function() loadServers;
  final LfbClient Function(SavedServer server, String token) clientFor;
  final BackgroundHost host;
  final NetworkProbe? network;
  final ValueListenable<bool> playback;
  final Future<bool> Function()? hasAccess;

  /// 熔断通知 / 删除后通知媒体库（P4）。
  final BreakerNotice? onBreaker;
  final void Function(String path)? onDeleted;
  final DateTime Function() clock;
  final Hasher? hasher;
  final Duration stableFor;
  final int chunkSize;

  /// 未升级为前台服务时的运行上限（WorkManager 普通 Worker 约 10 分钟）。
  final Duration plainLimit;

  /// 播放视频时最多等待多久，超过则结束本次（下个周期继续）。
  final Duration maxPauseWait;
  final Duration progressEvery;
  final Duration leaseTtl;
  final Duration heartbeat;

  /// 等原生回复 promote 的上限；超时视为未升级。
  final Duration promoteTimeout;

  /// 运行中重读任务“暂停 / 仅 Wi-Fi”并复核网络的间隔（[TaskWatch]）。
  final Duration recheckEvery;

  final String owner = newLeaseOwner('bg');
  bool _stop = false;
  bool _promoted = false;
  bool _promoteTried = false;
  late DateTime _started;
  String _phase = '准备中';
  final _wake = <Completer<void>>[];
  Timer? _ticker;

  /// 是否已升级为前台服务。
  bool get promoted => _promoted;

  bool get _overTime =>
      !_promoted && clock().difference(_started) >= plainLimit;

  bool get _halt => _stop || _overTime;

  /// 请求安全停止（当前块传完后停，会话保留）。
  void stop() {
    _stop = true;
    // 停止后不再上报进度：原生收到 progress 会重新发出常驻通知（残留“正在同步”）
    _ticker?.cancel();
    _ticker = null;
    for (final c in _wake) {
      if (!c.isCompleted) c.complete();
    }
  }

  /// 运行一次，返回结果文字（同时写入 [BackgroundMeta]）。
  Future<String> run() async {
    _started = clock();
    await db.setMeta(
      BackgroundMeta.startedAt,
      '${_started.millisecondsSinceEpoch}',
    );
    String result;
    try {
      result = await _run();
    } on Object catch (e) {
      result = '后台同步出错：$e';
    }
    await db.setMeta(
      BackgroundMeta.finishedAt,
      '${clock().millisecondsSinceEpoch}',
    );
    await db.setMeta(BackgroundMeta.result, result);
    return result;
  }

  Future<String> _run() async {
    final tasks = [
      for (final t in await db.tasks())
        if (!t.paused) t,
    ];
    if (tasks.isEmpty) return '没有需要同步的文件夹';
    if (hasAccess != null && !await hasAccess!()) {
      return '未授予“所有文件访问权限”';
    }
    final net = await network?.call();
    // 周期任务无网络约束（08 §9.7）：完全没有网络时直接结束，不连电脑
    if (net != null && !net.connected) return '没有网络连接，下次再试';
    final creds = {for (final c in await loadServers()) c.$1.serverId: c};
    final byServer = <String, List<SyncTask>>{};
    for (final t in tasks) {
      (byServer[t.serverId] ??= []).add(t);
    }
    final notes = <String>[];
    var uploaded = 0, deleted = 0;
    if (!_stop) {
      _ticker = Timer.periodic(progressEvery, (_) => _report(tasks));
    }
    try {
      for (final MapEntry(key: serverId, value: list) in byServer.entries) {
        if (_halt) break;
        final ready = [
          for (final t in list)
            if (wifiOnlyBlock(t, net) == null) t,
        ];
        if (ready.isEmpty) {
          notes.add(wifiOnlyBlock(list.first, net)!);
          continue;
        }
        final cred = creds[serverId];
        if (cred == null) {
          notes.add('没有这台电脑的授权，请在 App 中重新连接');
          continue;
        }
        final client = clientFor(cred.$1, cred.$2);
        try {
          try {
            await client.reconnect();
          } on ApiException catch (e) {
            notes.add(e.isUnauthorized ? '授权已失效，请在 App 中重新配对' : e.message);
            continue;
          } on NetworkException {
            notes.add('连不上电脑（${cred.$1.name}），下次再试');
            continue;
          }
          final engine = SyncEngine(
            db: db,
            client: client,
            clock: clock,
            hasher: hasher,
            stableFor: stableFor,
            chunkSize: chunkSize,
            hasAccess: hasAccess,
            onBreaker: onBreaker,
            onDeleted: onDeleted,
          );
          for (final t in ready) {
            if (_halt) break;
            final r = await _runTask(engine, t);
            uploaded += r.uploaded;
            deleted += r.deleted;
            if (r.note case final n?) notes.add(n);
            if (r.all) break;
          }
        } finally {
          client.close();
        }
      }
    } finally {
      _ticker?.cancel();
      _ticker = null;
    }
    if (_stop) notes.add('已停止，下次继续');
    if (_overTime) notes.add('后台时间用完，下次继续');
    return [
      uploaded > 0 ? '已上传 $uploaded 个文件' : '没有新上传的文件',
      if (deleted > 0) '已删除 $deleted 个手机文件',
      ...notes,
    ].join('；');
  }

  Future<({int uploaded, int deleted, String? note, bool all})> _runTask(
    SyncEngine engine,
    SyncTask task,
  ) async {
    final lease = await LeaseHolder.acquire(
      db,
      task.id,
      owner,
      clock: clock,
      ttl: leaseTtl,
      heartbeat: heartbeat,
    );
    if (lease == null) {
      return (
        uploaded: 0,
        deleted: 0,
        note: '${task.folderName} 正在前台同步',
        all: false,
      );
    }
    var uploaded = 0, deleted = 0;
    // 运行中用户在 App 里暂停、打开“仅 Wi-Fi”或 Wi-Fi 断开 → 块之间停下
    final watch = TaskWatch(db, task.id, network: network, every: recheckEvery);
    try {
      while (!_halt) {
        final current = await db.task(task.id);
        if (current == null || current.paused) break;
        final res = await engine.run(
          current,
          lease: lease,
          shouldStop: () =>
              _halt || lease.lost || playback.value || watch.blocked,
          onProgress: (text, _) => _phase = text,
          afterScan: (_) => _maybePromote(task.id),
        );
        uploaded += res.uploaded;
        deleted += res.deleted;
        if (lease.lost) {
          return (
            uploaded: uploaded,
            deleted: deleted,
            note: '前台接管了同步',
            all: false,
          );
        }
        if (watch.reason case final why?) {
          return (
            uploaded: uploaded,
            deleted: deleted,
            note: '${task.folderName}：$why',
            all: false,
          );
        }
        if (res.stop != SyncStop.none) {
          return (
            uploaded: uploaded,
            deleted: deleted,
            note: res.message,
            all: res.stop == SyncStop.all,
          );
        }
        if (playback.value && !_halt) {
          if (await _waitPlaybackEnd()) continue;
          return (
            uploaded: uploaded,
            deleted: deleted,
            note: '播放时间较长，下次继续',
            all: false,
          );
        }
        break;
      }
    } finally {
      watch.cancel();
      await lease.release();
    }
    return (uploaded: uploaded, deleted: deleted, note: null, all: false);
  }

  /// 扫描后有待传文件 → 请求升级为前台服务（每次运行只试一次）。
  Future<void> _maybePromote(int taskId) async {
    if (_promoteTried || _halt) return;
    final left = await db.remaining([taskId]);
    if (left.files == 0) return;
    _promoteTried = true;
    try {
      // 原生回复可能永远不来（Worker 已取消等）：超时视为未升级，按普通 Worker 时限运行
      _promoted = await host.promote().timeout(promoteTimeout);
    } on Object {
      _promoted = false;
    }
  }

  /// 等播放结束；被停止或等待超过上限返回 false。上限为 [maxPauseWait]，未升级为前台
  /// 服务时不超过普通 Worker 时限的剩余时间（[plainLimit]）。
  Future<bool> _waitPlaybackEnd() async {
    var wait = maxPauseWait;
    if (!_promoted) {
      final left = plainLimit - clock().difference(_started);
      if (left < wait) wait = left;
    }
    if (wait <= Duration.zero) return false;
    _phase = playbackPausedText;
    final c = Completer<void>();
    void onChange() {
      if (!playback.value && !c.isCompleted) c.complete();
    }

    playback.addListener(onChange);
    _wake.add(c);
    final t = Timer(wait, () {
      if (!c.isCompleted) c.complete();
    });
    try {
      await c.future;
    } finally {
      t.cancel();
      _wake.remove(c);
      playback.removeListener(onChange);
    }
    return !_halt && !playback.value;
  }

  Future<void> _report(List<SyncTask> tasks) async {
    if (!_promoted || _stop) return;
    try {
      final left = await db.remaining(tasks.map((t) => t.id));
      if (_stop) return; // 查询期间被停止
      host.progress(_phase, files: left.files, bytes: left.bytes);
    } on Object {
      // 进度只是展示
    }
  }
}

/// 按当前任务排 / 取消后台周期任务（App 启动、增删任务、改“仅 Wi-Fi”或暂停时调用）。
/// WorkManager 自身在重启、App 升级后保留并恢复调度；这里重复调用无副作用（UPDATE 策略）。
Future<void> refreshSyncSchedule([SyncDb? db]) async {
  try {
    final d = db ?? await SyncDb.shared();
    if (scheduleFor(await d.tasks())) {
      await PlatformService.scheduleSync();
    } else {
      await PlatformService.cancelSync();
    }
  } on Object {
    // 调度失败不影响前台使用
  }
}

/// 熔断通知（08 §9.6）：[task] 为 null 是全局熔断。
void notifySyncBreaker(SyncTask? task, String reason) {
  PlatformService.notifySyncAlert(
    '已暂停删除手机文件',
    task == null ? reason : '${task.folderName}：$reason',
  );
}

/// 原生通道实现的宿主。
class _ChannelHost implements BackgroundHost {
  _ChannelHost(this.channel);

  final MethodChannel channel;

  @override
  Future<bool> promote() async =>
      await channel.invokeMethod<bool>('promote') ?? false;

  @override
  void progress(String text, {required int files, required int bytes}) {
    channel
        .invokeMethod<void>('progress', {
          'text': text,
          'files': files,
          'bytes': bytes,
        })
        .catchError((Object _) {});
  }
}

/// 后台引擎的入口（`main.dart` 的 `syncBackgroundMain` 调用；原生 `SyncWorker` 启动）。
/// 结束时一定回调原生 `finished`，Worker 据此结束并销毁引擎。
Future<void> backgroundSyncMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  const channel = MethodChannel('com.lanfilebrowser/sync_bg');
  BackgroundSync? job;
  var stopRequested = false;
  final playing = ValueNotifier<bool>(false);
  channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'stop':
        stopRequested = true;
        job?.stop();
      case 'playback':
        playing.value = call.arguments == true;
    }
    return null;
  });
  // 原生播放标志带心跳：定时重读，过期（播放页没能清除的残留）视为未播放（08 §9.7）
  final playbackPoll = Timer.periodic(playbackHeartbeat, (_) async {
    playing.value = await PlatformService.isPlaybackActive();
  });
  try {
    playing.value = await PlatformService.isPlaybackActive();
    final db = await SyncDb.open(background: true); // 不 close：原生连接与前台共用
    final store = ServerStore();
    final discovery = LanDiscovery();
    job = BackgroundSync(
      db: db,
      loadServers: store.paired,
      clientFor: (server, token) => LfbClient(
        host: server.lastIp,
        port: server.port,
        token: token,
        serverId: server.serverId,
        fallbackHosts: server.ips,
        // 后台不清 token、不改已保存地址（前台下次连接时处理）
        rediscover: () async {
          final s = await discovery.find(server.serverId);
          return s == null ? null : (hosts: s.candidates, port: s.port);
        },
      ),
      host: _ChannelHost(channel),
      network: PlatformService.networkState,
      playback: playing,
      hasAccess: PlatformService.hasAllFilesAccess,
      onBreaker: notifySyncBreaker,
      onDeleted: PlatformService.scanMedia,
    );
    if (stopRequested) job.stop();
    await job.run();
  } on Object {
    // 结果已尽量写入 sync_meta；这里只保证回调 finished
  } finally {
    playbackPoll.cancel();
    try {
      await channel.invokeMethod<void>('finished');
    } on Object {
      // 引擎已在销毁
    }
  }
}
