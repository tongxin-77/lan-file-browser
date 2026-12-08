import 'package:material_ui/material_ui.dart';

import '../api/lfb_client.dart';
import '../models/server.dart';
import '../services/platform.dart';
import '../services/sync_background.dart';
import '../services/sync_controller.dart';
import '../services/sync_db.dart';
import '../services/sync_engine.dart';
import '../services/sync_policy.dart';
import '../theme.dart';
import 'sync_add_page.dart';
import 'sync_log_page.dart';

/// 熔断等需要用户处理的提示色（与主题的 error 色一致）。
const _alert = Color(0xFFD98A7A);

/// 设置 →“同步到电脑”（08 §9.1：P2 前台同步、P3 后台调度、P4 确认后删除）。
class SyncPage extends StatefulWidget {
  const SyncPage({
    super.key,
    required this.server,
    required this.client,
    this.db,
    this.controller,
    this.checkAccess = PlatformService.hasAllFilesAccess,
    this.notificationsAllowed = PlatformService.notificationsAllowed,
    this.batteryUnrestricted = PlatformService.isIgnoringBatteryOptimizations,
    this.storageInfo = PlatformService.storageInfo,
    this.requestAccess = PlatformService.requestAllFilesAccess,
  });

  final SavedServer server;
  final LfbClient client;

  /// 测试注入；默认 [SyncDb.shared]。
  final SyncDb? db;

  /// App 级前台同步控制器（`foregroundSync.controller`），与自动同步共用进度；
  /// null 时本页自建（离开页面即停止）。
  final SyncController? controller;
  final Future<bool> Function() checkAccess;
  final Future<bool> Function() notificationsAllowed;
  final Future<bool> Function() batteryUnrestricted;

  /// 系统 API 级别（引导文字按版本区分）。
  final Future<StorageInfo?> Function() storageInfo;

  /// “去开启”：返回 false 表示权限框与设置页都没能打开。
  final Future<bool> Function() requestAccess;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  SyncDb? _db;
  SyncController? _ctl;
  bool _ownCtl = false;
  bool? _access;
  bool _notifications = true;
  bool _battery = true;
  int? _sdk;
  String? _lastBackground;
  List<SyncTask> _tasks = const [];
  Map<int, SyncCounts> _counts = const {};
  GlobalBreaker? _global;
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    // 前台运行：退到后台时安全停止（会话保留，下次续传；之后由后台周期任务接手）
    _life = AppLifecycleListener(
      onHide: () => _ctl?.stopAll(),
      onResume: _checkAccess,
    );
    _init();
    // 系统版本只影响引导文字，不挡住权限判定
    widget.storageInfo().then((i) {
      if (mounted) setState(() => _sdk = i?.sdk);
    });
  }

  Future<void> _init() async {
    final db = widget.db ?? widget.controller?.db ?? await SyncDb.shared();
    if (!mounted) return;
    final shared = widget.controller;
    final ctl =
        shared ??
        SyncController(
          db: db,
          engine: SyncEngine(
            db: db,
            client: widget.client,
            hasAccess: PlatformService.hasAllFilesAccess,
            onBreaker: notifySyncBreaker,
            onDeleted: PlatformService.scanMedia,
          ),
          network: PlatformService.networkState,
          playback: playbackActive,
        );
    ctl.addListener(_onChange);
    setState(() {
      _db = db;
      _ctl = ctl;
      _ownCtl = shared == null;
    });
    await _checkAccess();
    await _reload();
  }

  /// 权限、通知、电池优化状态（从系统设置返回时也刷新）。
  Future<void> _checkAccess() async {
    final ok = await widget.checkAccess();
    final n = await widget.notificationsAllowed();
    final b = await widget.batteryUnrestricted();
    if (mounted) {
      setState(() {
        _access = ok;
        _notifications = n;
        _battery = b;
      });
    }
  }

  DateTime _lastReload = DateTime(0);

  /// 运行中进度变化频繁：计数最多每秒刷新一次。
  void _onChange() {
    if (!mounted) return;
    setState(() {});
    final now = DateTime.now();
    if (now.difference(_lastReload) > const Duration(seconds: 1)) {
      _lastReload = now;
      _reload();
    }
  }

  Future<void> _reload() async {
    final db = _db;
    if (db == null) return;
    final tasks = await db.tasks();
    final counts = {for (final t in tasks) t.id: await db.counts(t.id)};
    final last = await _backgroundText(db);
    final global = await db.globalBreaker();
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _counts = counts;
      _lastBackground = last;
      _global = global;
    });
  }

  /// 最近一次后台运行（时间 + 结果），用户据此判断后台是否被系统限制。
  static Future<String> _backgroundText(SyncDb db) async {
    final started = int.tryParse(await db.meta(BackgroundMeta.startedAt) ?? '');
    if (started == null) return '后台还没有运行过';
    final finished = int.tryParse(
      await db.meta(BackgroundMeta.finishedAt) ?? '',
    );
    final at = _timeText(started);
    if (finished == null || finished < started) {
      return '上次后台同步 $at 开始，正在进行或被系统中途停止';
    }
    final result = await db.meta(BackgroundMeta.result) ?? '';
    return '上次后台同步 $at：$result';
  }

  static String _timeText(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.month}月${d.day}日 ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  void dispose() {
    _life.dispose();
    _ctl?.removeListener(_onChange);
    if (_ownCtl) _ctl?.dispose(); // 本页自建的：离开页面即安全停止
    super.dispose();
  }

  void _toast(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  /// “去开启”：权限框与设置页都打不开时提示手动开启（08 §9.1）。
  Future<void> _openAccess() async {
    if (await widget.requestAccess() || !mounted) return;
    final sdk = _sdk;
    _toast(
      '无法打开系统设置，请在系统“设置 → 应用 → LAN File Browser”中手动开启'
      '${sdk != null && sdk < 30 ? '“存储”权限' : '“所有文件访问权限”'}',
    );
  }

  Future<void> _add() async {
    final created = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) =>
            SyncAddPage(server: widget.server, client: widget.client, db: _db!),
      ),
    );
    if (created == true) {
      await refreshSyncSchedule(_db);
      await _reload();
    }
  }

  Future<void> _start(SyncTask t) async {
    final ctl = _ctl!;
    if (ctl.runningCount >= SyncController.maxRunning &&
        !ctl.run(t.id).running) {
      _toast('最多同时同步 ${SyncController.maxRunning} 个文件夹');
      return;
    }
    await ctl.start(t.id);
    await _reload();
  }

  Future<void> _refresh(SyncTask t) async {
    final ctl = _ctl!;
    if (ctl.run(t.id).running) {
      _toast('请先停止同步');
      return;
    }
    await ctl.refreshIndex(t.id);
    await _reload();
  }

  Future<void> _togglePause(SyncTask t) async {
    if (!t.paused) _ctl!.stop(t.id);
    await _db!.setPaused(t.id, !t.paused);
    await refreshSyncSchedule(_db);
    await _reload();
  }

  Future<void> _openTask(SyncTask t) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SyncTaskPage(
          task: t,
          db: _db!,
          controller: _ctl!,
          ownServer: t.serverId == widget.server.serverId,
          client: widget.client,
        ),
      ),
    );
    await refreshSyncSchedule(_db); // 可能移除了任务或改了“仅 Wi-Fi”
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final access = _access;
    return Scaffold(
      appBar: AppBar(title: const Text('同步到电脑')),
      body: _ctl == null || access == null
          ? const Center(child: CircularProgressIndicator())
          : !access
          ? _AccessGuide(sdk: _sdk, onOpen: _openAccess)
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(8, 0, 8, 12),
                  child: Text(
                    '把手机上的文件夹上传到电脑的片库。App 打开时自动同步；'
                    '在后台时约每 15 分钟同步一次（受系统限制）。手机上的文件默认保留，'
                    '也可以按文件夹选择“确认后删除”。',
                    style: TextStyle(color: NightColors.ash, height: 1.5),
                  ),
                ),
                if (!_notifications)
                  _Notice(
                    text: '通知未开启：后台上传时看不到进度通知，也无法从通知里停止。',
                    action: '开启通知',
                    onTap: () async {
                      await PlatformService.requestNotifications();
                      await _checkAccess();
                    },
                  ),
                if (_global case final g?)
                  _Notice(
                    text: '已暂停删除所有手机文件：${g.reason}。上传照常进行。',
                    action: '恢复删除',
                    alert: true,
                    onTap: () async {
                      if (!await confirmResume(context, const [])) return;
                      await _db!.resumeGlobalBreaker(
                        DateTime.now().millisecondsSinceEpoch,
                      );
                      await _reload();
                    },
                  ),
                if (_tasks.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: Text('还没有同步文件夹。'),
                  ),
                for (final t in _tasks) _taskCard(t),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _add,
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: const Text('添加同步文件夹'),
                ),
                // 全部任务（含已移除任务）的删除记录：移除任务后仍可浏览、取回
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  leading: const Icon(Icons.history),
                  title: const Text('删除记录'),
                  subtitle: const Text(
                    '所有文件夹（含已移除的）从手机删除的文件，可从电脑取回',
                    style: TextStyle(color: NightColors.ash, fontSize: 13),
                  ),
                  trailing: const Icon(
                    Icons.chevron_right,
                    color: NightColors.ash,
                  ),
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) =>
                          SyncLogPage(db: _db!, client: widget.client),
                    ),
                  ),
                ),
                if (_tasks.isNotEmpty) _backgroundCard(),
              ],
            ),
    );
  }

  /// 后台同步设置引导（08 §9.7 国产 ROM）：电池优化、自启动说明、最近一次后台运行。
  Widget _backgroundCard() {
    const faint = TextStyle(color: NightColors.ash, fontSize: 13, height: 1.5);
    return Card(
      color: NightColors.pillow,
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('后台同步'),
            const SizedBox(height: 6),
            Text(_lastBackground ?? '', style: faint),
            const SizedBox(height: 6),
            Text(
              _battery ? '已设为不限制电池。' : '系统电池优化可能让后台同步长时间不运行，建议设为“不限制”。',
              style: faint,
            ),
            const Text(
              '小米、华为、荣耀、OPPO、vivo 等手机还需在系统设置中允许本 App '
              '“自启动”并把耗电管理设为“允许后台运行 / 无限制”，'
              '否则后台同步可能长期不运行。上面的时间长时间不更新，通常就是被系统限制了。',
              style: faint,
            ),
            Wrap(
              children: [
                if (!_battery)
                  TextButton(
                    onPressed: () async {
                      await PlatformService.requestIgnoreBatteryOptimizations();
                      await _checkAccess();
                    },
                    child: const Text('不限制电池'),
                  ),
                const TextButton(
                  onPressed: PlatformService.openAppSettings,
                  child: Text('打开应用设置'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskCard(SyncTask t) {
    final ctl = _ctl!;
    final r = ctl.run(t.id);
    final c = _counts[t.id] ?? const SyncCounts();
    final own = t.serverId == widget.server.serverId;
    final busy = r.running || r.refreshing;
    const faint = TextStyle(color: NightColors.ash, fontSize: 13, height: 1.4);
    final String status;
    if (!own) {
      status = '属于另一台电脑，连接那台电脑后才能同步';
    } else if (busy) {
      status = r.phase ?? '';
    } else if (t.paused) {
      final reason = t.pauseReason;
      // 手动暂停没有原因（旧版本记为“已暂停”）
      status = reason == null || reason.isEmpty || reason == '已暂停'
          ? '已暂停'
          : '已暂停：$reason';
    } else {
      status = r.message ?? _lastSync(t);
    }
    return Card(
      key: ValueKey('sync-task-${t.id}'),
      color: NightColors.pillow,
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openTask(t),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.folder_outlined,
                    color: own ? NightColors.wick : NightColors.seam,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(t.folderName, overflow: TextOverflow.ellipsis),
                        Text('到 ${t.shareName}', style: faint),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(status, style: faint),
              if (t.breaker)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '已暂停删除：${t.breakerReason ?? ''}',
                    style: const TextStyle(
                      color: _alert,
                      fontSize: 13,
                      height: 1.4,
                    ),
                  ),
                ),
              if (busy)
                Padding(
                  padding: const EdgeInsets.only(top: 6, right: 8),
                  child: LinearProgressIndicator(value: r.fraction),
                ),
              const SizedBox(height: 4),
              Text(
                '待传 ${c.waiting} · 已传 ${c.done} · 错误 ${c.problems}'
                '${c.observing > 0 ? ' · 等待写入完成 ${c.observing}' : ''}'
                '${t.deleteMode || c.waitingDelete + c.deleted > 0 ? '\n等待删除 ${c.waitingDelete} · 已删除 ${c.deleted}' : ''}',
                style: faint,
              ),
              if (own)
                Row(
                  children: [
                    TextButton(
                      onPressed: t.paused || r.refreshing
                          ? null
                          : r.running
                          ? () => ctl.stop(t.id)
                          : () => _start(t),
                      child: Text(r.running ? '停止' : '立即同步'),
                    ),
                    TextButton(
                      onPressed: busy || t.paused ? null : () => _refresh(t),
                      child: const Text('刷新索引'),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: r.refreshing ? null : () => _togglePause(t),
                      child: Text(t.paused ? '继续' : '暂停'),
                    ),
                  ],
                )
              else
                const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  static String _lastSync(SyncTask t) {
    final at = t.lastSyncAt;
    if (at == null) return '尚未同步';
    final d = DateTime.fromMillisecondsSinceEpoch(at);
    String two(int n) => n.toString().padLeft(2, '0');
    return '上次同步 ${d.month}月${d.day}日 ${two(d.hour)}:${two(d.minute)}';
  }
}

/// 页面顶部的提示条（如通知未开启，08 §9.1）。
class _Notice extends StatelessWidget {
  const _Notice({
    required this.text,
    required this.action,
    required this.onTap,
    this.alert = false,
  });

  final String text;
  final String action;
  final VoidCallback onTap;

  /// 醒目显示（熔断）。
  final bool alert;

  @override
  Widget build(BuildContext context) => Card(
    color: NightColors.pillow,
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            text,
            style: TextStyle(
              color: alert ? _alert : NightColors.ash,
              height: 1.5,
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(onPressed: onTap, child: Text(action)),
          ),
        ],
      ),
    ),
  );
}

/// 未授予全部文件访问时的引导（08 §9.1）：文字按系统版本（[sdk]，null 未知）区分。
class _AccessGuide extends StatelessWidget {
  const _AccessGuide({required this.sdk, required this.onOpen});

  final int? sdk;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final guide = allFilesAccessGuide(sdk);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(guide.title, style: const TextStyle(fontSize: 18)),
          const SizedBox(height: 12),
          Text(
            '${guide.body}\n\n默认只读取并上传文件；只有你为某个文件夹选择'
            '“确认后删除”时，才会在确认电脑上已完整保存后删除手机上的文件。',
            style: const TextStyle(color: NightColors.ash, height: 1.6),
          ),
          const SizedBox(height: 24),
          FilledButton(onPressed: onOpen, child: const Text('去开启')),
        ],
      ),
    );
  }
}

/// 恢复删除前的确认（08 §9.6）：展示受影响（等待删除中）的文件。
Future<bool> confirmResume(
  BuildContext context,
  List<SyncFile> affected,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复删除手机文件？'),
        content: SingleChildScrollView(
          child: Text(
            '请先确认电脑上的文件没有问题。恢复后，到期的文件仍会逐个当场确认后才删除。'
            '${affected.isEmpty ? '' : '\n\n等待删除的文件（${affected.length} 个）：\n'
                      '${affected.take(20).map((f) => f.rel).join('\n')}'
                      '${affected.length > 20 ? '\n…' : ''}'}',
            style: const TextStyle(height: 1.5),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('恢复删除'),
          ),
        ],
      ),
    ) ==
    true;

/// 任务详情：文件夹、目标片库、处理方式、熔断、删除记录、出错 / 保留的文件及原因。
class SyncTaskPage extends StatefulWidget {
  const SyncTaskPage({
    super.key,
    required this.task,
    required this.db,
    required this.controller,
    required this.ownServer,
    required this.client,
    this.storageInfo = PlatformService.storageInfo,
  });

  final SyncTask task;
  final SyncDb db;
  final SyncController controller;
  final bool ownServer;

  /// 取回用（`/api/download`）。
  final LfbClient client;

  /// 测试注入（R16 SD 卡判断）。
  final Future<StorageInfo?> Function() storageInfo;

  @override
  State<SyncTaskPage> createState() => _SyncTaskPageState();
}

class _SyncTaskPageState extends State<SyncTaskPage> {
  List<SyncFile>? _problems;
  late bool _wifiOnly = widget.task.wifiOnly;
  late SyncTask _task = widget.task;

  /// 该文件夹不能使用删除模式的原因（R16）。
  String? _deleteBlocked;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _setWifiOnly(bool v) async {
    setState(() => _wifiOnly = v);
    await widget.db.updateTask(widget.task.id, {'wifi_only': v ? 1 : 0});
  }

  Future<void> _load() async {
    final p = await widget.db.problemFiles(widget.task.id);
    final t = await widget.db.task(widget.task.id);
    final block = sdDeleteBlock(widget.task.folder, await widget.storageInfo());
    if (mounted) {
      setState(() {
        _problems = p;
        if (t != null) _task = t;
        _deleteBlocked = block;
      });
    }
  }

  /// 改处理方式（08 §9.4）：改为删除需二次确认、只对之后上传的文件生效；
  /// 改为保留立即生效，所有尚未删除的等待项转为保留。
  Future<void> _setMode(String mode, int grace) async {
    final t = _task;
    if (mode == 'delete' && !t.deleteMode) {
      // R15 / R16：与其他任务的文件夹重叠、SD 卡（Android 10 及以下）→ 不允许改为删除
      final conflict = deleteModeConflict(
        await widget.db.tasks(),
        folder: t.folder,
        deleteMode: true,
        exceptId: t.id,
      );
      final block = sdDeleteBlock(t.folder, await widget.storageInfo());
      if (!mounted) return;
      if (conflict != null || block != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              block ?? '${overlapText(conflict!)}，“确认后删除”的文件夹不能与其他同步文件夹嵌套或重复',
            ),
          ),
        );
        return;
      }
      if (!await confirmDeleteMode(context, grace)) return;
    }
    await widget.db.setMode(t.id, mode, graceDays: grace);
    await _load();
    if (mounted && mode == 'keep' && t.deleteMode) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已改为保留：等待删除的文件不会再被删除')));
    }
  }

  Future<void> _resume() async {
    final affected = await widget.db.affectedByBreaker(_task.id);
    if (!mounted || !await confirmResume(context, affected)) return;
    await widget.db.resumeDeletes(_task.id);
    await _load();
  }

  Future<void> _retry(SyncFile f) async {
    await widget.controller.requeue(f.taskId, f.rel);
    await _load();
  }

  Future<void> _remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除这个同步文件夹？'),
        content: const Text(
          '只移除这台手机上的同步设置和记录（删除记录保留），手机和电脑上的文件都不会被删除，'
          '等待删除的文件也不会再被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final removed = await widget.controller.removeTask(widget.task.id);
    if (!mounted) return;
    if (removed) {
      Navigator.of(context).pop();
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('这个文件夹正在后台同步，请稍后再移除')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _task;
    const faint = TextStyle(color: NightColors.ash, height: 1.4);
    final problems = _problems;
    return Scaffold(
      appBar: AppBar(title: Text(t.folderName)),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          ListTile(
            title: const Text('手机文件夹'),
            subtitle: Text(t.folder, style: faint),
          ),
          ListTile(
            title: const Text('上传到'),
            subtitle: Text(
              '${t.shareName} / <这台手机>/${t.folderName}/…',
              style: faint,
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text('手机上的文件', style: faint),
          ),
          SyncModePicker(
            mode: t.mode,
            graceDays: t.graceDays,
            deleteBlocked: _deleteBlocked,
            onMode: (m) => _setMode(m, t.graceDays),
            onGrace: (d) => _setMode(t.mode, d),
          ),
          if (t.breaker)
            ListTile(
              leading: const Icon(Icons.warning_amber, color: _alert),
              title: const Text('已暂停删除', style: TextStyle(color: _alert)),
              subtitle: Text(
                '${t.breakerReason ?? ''}\n上传照常进行；确认电脑上的文件没有问题后再恢复。',
                style: faint,
              ),
              trailing: TextButton(
                onPressed: _resume,
                child: const Text('恢复删除'),
              ),
            ),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('删除记录'),
            subtitle: const Text('这个文件夹已从手机删除的文件，可从电脑取回', style: faint),
            trailing: const Icon(Icons.chevron_right, color: NightColors.ash),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) =>
                    SyncLogPage(task: t, db: widget.db, client: widget.client),
              ),
            ),
          ),
          SwitchListTile(
            title: const Text('仅 Wi-Fi'),
            subtitle: const Text(
              '只在不按流量计费的 Wi-Fi 下同步（手机热点不算）。电脑在局域网内，移动数据下通常连不上。',
              style: faint,
            ),
            value: _wifiOnly,
            onChanged: _setWifiOnly,
          ),
          const Divider(),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text('出错或未上传的文件', style: faint),
          ),
          if (problems == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (problems.isEmpty)
            const ListTile(title: Text('没有'))
          else
            for (final f in problems)
              ListTile(
                title: Text(f.rel, overflow: TextOverflow.ellipsis),
                subtitle: Text(f.reason ?? f.lastError ?? '上传失败', style: faint),
                trailing: f.state == SyncState.pending
                    ? null
                    : TextButton(
                        onPressed: () => _retry(f),
                        child: Text(f.state == SyncState.kept ? '重新上传' : '重试'),
                      ),
              ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.link_off),
            title: const Text('移除这个同步文件夹'),
            subtitle: const Text('不会删除任何文件', style: faint),
            onTap: _remove,
          ),
        ],
      ),
    );
  }
}
