import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/lfb_client.dart';
import '../models/server.dart';
import 'platform.dart';
import 'sync_background.dart';
import 'sync_controller.dart';
import 'sync_db.dart';
import 'sync_engine.dart';
import 'sync_policy.dart';

/// 前台近实时同步（08 §9.7，P3）：连接到电脑后（`openHome`）在 App 可见期间，每 [poll]
/// 对该电脑的全部同步任务触发一次 [SyncController.start]（扫描 → 有就绪文件就上传）。
///
/// 选型：定时轻量扫描，不用 FileObserver。稳定性门槛（R5，最后修改满 60 秒且两次扫描间隔
/// ≥ 60 秒）决定了新文件最早约 1–2 分钟才能上传，FileObserver 只能把“首次发现”提前不到
/// 一分钟；而它不递归（每个子目录单独注册、数量有上限）、需要原生 + 跨引擎通道，
/// 部分 ROM / FUSE 下事件不可靠。扫描只取 size / mtime（不读内容），只在 App 可见时进行。
///
/// App 退到后台 → 全部安全停止（会话保留），之后由 WorkManager 周期任务接手；
/// 播放视频时不触发，播放结束立即触发一次。
class SyncForeground {
  SyncForeground({
    this.poll = const Duration(seconds: 60),
    Future<SyncDb> Function()? openDb,
    Future<bool> Function()? hasAccess,
  }) : _openDb = openDb ?? SyncDb.shared,
       _hasAccess = hasAccess ?? PlatformService.hasAllFilesAccess;

  final Duration poll;
  final Future<SyncDb> Function() _openDb;
  final Future<bool> Function() _hasAccess;
  SyncController? _ctl;
  String? _serverId;
  Timer? _timer;
  AppLifecycleListener? _life;
  bool _visible = true;

  /// 当前电脑的前台同步控制器（同步页共用，进度一致）；未连接为 null。
  SyncController? get controller => _ctl;

  /// 连接到 [server] 后调用；重复调用会先 [detach]。
  Future<void> attach(SavedServer server, LfbClient client) async {
    detach();
    final db = await _openDb();
    _serverId = server.serverId;
    _ctl = SyncController(
      db: db,
      engine: SyncEngine(
        db: db,
        client: client,
        hasAccess: _hasAccess,
        onBreaker: notifySyncBreaker,
        onDeleted: PlatformService.scanMedia,
      ),
      network: PlatformService.networkState,
      playback: playbackActive,
    );
    _life = AppLifecycleListener(onHide: _onHide, onShow: _onShow);
    playbackActive.addListener(_onPlayback);
    // 可能在 App 不可见时被调用（启动页自动重试连上）：监听器不会为已隐藏的 App 补发
    // onHide，因此按当前状态初始化；不可见时等 onShow 再启动
    _visible = appVisible(WidgetsBinding.instance.lifecycleState);
    if (_visible) _restart();
  }

  /// App 是否可见：resumed / inactive，或尚未收到任何生命周期事件（启动中）。
  static bool appVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  /// 断开（回连接页）：安全停止全部。
  void detach() {
    _timer?.cancel();
    _timer = null;
    _life?.dispose();
    _life = null;
    playbackActive.removeListener(_onPlayback);
    _ctl?.dispose(); // dispose 会 stopAll
    _ctl = null;
    _serverId = null;
  }

  void _restart() {
    _timer?.cancel();
    _timer = Timer.periodic(poll, (_) => tick());
    tick();
  }

  void _onHide() {
    _visible = false;
    _timer?.cancel();
    _timer = null;
    _ctl?.stopAll();
  }

  void _onShow() {
    _visible = true;
    _ctl?.clearUserStops(); // 回到前台：用户停止的任务恢复定时触发
    if (_ctl != null) _restart();
  }

  void _onPlayback() {
    if (playbackActive.value) {
      _ctl?.stopAll();
    } else if (_visible) {
      tick();
    }
  }

  /// 对本电脑未暂停、未在运行的任务各触发一次（已达并发上限的等下次）。
  Future<void> tick() async {
    final ctl = _ctl;
    if (ctl == null || !_visible || playbackActive.value) return;
    if (!await _hasAccess()) return;
    final List<SyncTask> tasks;
    try {
      tasks = await ctl.db.tasks();
    } on Object {
      return;
    }
    if (_ctl != ctl) return;
    // 用户停止的任务跳过（start auto）
    ctl.autoStartAll([
      for (final t in tasks)
        if (t.serverId == _serverId) t,
    ]);
  }
}
