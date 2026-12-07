import 'package:material_ui/material_ui.dart';

import '../api/lfb_client.dart';
import '../models/server.dart';
import '../services/platform.dart';
import '../services/sync_controller.dart';
import '../services/sync_db.dart';
import '../services/sync_engine.dart';
import '../theme.dart';
import 'sync_add_page.dart';

/// 设置 →“同步到电脑”（08 §9.1，P2：前台手动同步，仅保留模式）。
class SyncPage extends StatefulWidget {
  const SyncPage({
    super.key,
    required this.server,
    required this.client,
    this.db,
    this.checkAccess = PlatformService.hasAllFilesAccess,
  });

  final SavedServer server;
  final LfbClient client;

  /// 测试注入；默认 [SyncDb.shared]。
  final SyncDb? db;
  final Future<bool> Function() checkAccess;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  SyncDb? _db;
  SyncController? _ctl;
  bool? _access;
  List<SyncTask> _tasks = const [];
  Map<int, SyncCounts> _counts = const {};
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    // 仅前台运行：退到后台时安全停止（会话保留，下次续传）
    _life = AppLifecycleListener(
      onHide: () => _ctl?.stopAll(),
      onResume: _checkAccess,
    );
    _init();
  }

  Future<void> _init() async {
    final db = widget.db ?? await SyncDb.shared();
    if (!mounted) return;
    final ctl = SyncController(
      db: db,
      engine: SyncEngine(db: db, client: widget.client),
    )..addListener(_onChange);
    setState(() {
      _db = db;
      _ctl = ctl;
    });
    await _checkAccess();
    await _reload();
  }

  Future<void> _checkAccess() async {
    final ok = await widget.checkAccess();
    if (mounted) setState(() => _access = ok);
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
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _counts = counts;
    });
  }

  @override
  void dispose() {
    _life.dispose();
    _ctl
      ?..removeListener(_onChange)
      ..dispose(); // 离开页面：安全停止
    super.dispose();
  }

  void _toast(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _add() async {
    final created = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) =>
            SyncAddPage(server: widget.server, client: widget.client, db: _db!),
      ),
    );
    if (created == true) await _reload();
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
    await _db!.setPaused(t.id, !t.paused, '已暂停');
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
        ),
      ),
    );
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
          ? _AccessGuide(onOpen: PlatformService.requestAllFilesAccess)
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(8, 0, 8, 12),
                  child: Text(
                    '把手机上的文件夹上传到电脑的片库。只在这个页面打开时同步；'
                    '手机上的文件始终保留。',
                    style: TextStyle(color: NightColors.ash, height: 1.5),
                  ),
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
              ],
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
      status = '已暂停：${t.pauseReason ?? ''}';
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
              if (busy)
                Padding(
                  padding: const EdgeInsets.only(top: 6, right: 8),
                  child: LinearProgressIndicator(value: r.fraction),
                ),
              const SizedBox(height: 4),
              Text(
                '待传 ${c.waiting} · 已传 ${c.done} · 错误 ${c.problems}'
                '${c.observing > 0 ? ' · 等待写入完成 ${c.observing}' : ''}',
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

/// 未授予全部文件访问时的引导（08 §9.1）。
class _AccessGuide extends StatelessWidget {
  const _AccessGuide({required this.onOpen});

  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('需要“所有文件访问权限”', style: TextStyle(fontSize: 18)),
        const SizedBox(height: 12),
        const Text(
          '同步要读取你选择的手机文件夹（如相机、下载）。请在系统设置里为 LAN File Browser '
          '打开“允许访问所有文件”，然后返回这里。\n\n本功能只读取并上传文件，不会删除手机上的任何文件。',
          style: TextStyle(color: NightColors.ash, height: 1.6),
        ),
        const SizedBox(height: 24),
        FilledButton(onPressed: onOpen, child: const Text('去开启')),
      ],
    ),
  );
}

/// 任务详情：文件夹、目标片库、处理方式、出错 / 保留的文件及原因。
class SyncTaskPage extends StatefulWidget {
  const SyncTaskPage({
    super.key,
    required this.task,
    required this.db,
    required this.controller,
    required this.ownServer,
  });

  final SyncTask task;
  final SyncDb db;
  final SyncController controller;
  final bool ownServer;

  @override
  State<SyncTaskPage> createState() => _SyncTaskPageState();
}

class _SyncTaskPageState extends State<SyncTaskPage> {
  List<SyncFile>? _problems;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await widget.db.problemFiles(widget.task.id);
    if (mounted) setState(() => _problems = p);
  }

  Future<void> _retry(SyncFile f) async {
    await widget.db.requeue(f.taskId, f.rel);
    await _load();
  }

  Future<void> _remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除这个同步文件夹？'),
        content: const Text('只移除这台手机上的同步设置和记录，手机和电脑上的文件都不会被删除。'),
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
    widget.controller.stop(widget.task.id);
    await widget.db.removeTask(widget.task.id);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.task;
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
          const ListTile(
            title: Text('手机上的文件'),
            subtitle: Text('保留（上传后不删除）', style: faint),
            trailing: Icon(Icons.check, color: NightColors.moss),
          ),
          const ListTile(
            enabled: false,
            title: Text('确认后删除'),
            subtitle: Text('以后的版本提供', style: faint),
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
