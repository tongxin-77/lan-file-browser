import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import '../models/server.dart';
import '../models/share.dart';
import '../services/platform.dart';
import '../services/sync_db.dart';
import '../services/sync_policy.dart';
import '../services/sync_scan.dart';
import '../theme.dart';

/// 删除模式可选的宽限天数（08 §9.1，默认 7）。
const graceChoices = [0, 1, 3, 7, 14, 30];

String graceText(int days) => days == 0 ? '确认后立即删除' : '确认后过 $days 天删除';

/// 选择“确认后删除”时的二次确认（08 §9.1）：哪些文件会被删、删除前做哪些确认、可以取回。
Future<bool> confirmDeleteMode(BuildContext context, int graceDays) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('上传后删除手机上的文件？'),
        content: SingleChildScrollView(
          child: Text(
            '之后上传的文件，确认电脑上已完整保存后，'
            '${graceDays == 0 ? '立即' : '过 $graceDays 天'}删除手机上的这个文件。'
            '之前已经上传的文件不受影响，仍然保留。\n\n'
            '每个文件删除前都会当场确认：手机上的文件与上传时完全一致（重新计算校验值）；'
            '电脑从硬盘重新读取它保存的那一份并校验一致。电脑连不上、文件在电脑上被移走或改动、'
            '手机上的文件被改动时，都不会删除。只删除文件，不删除文件夹。\n\n'
            '删除的文件都有记录，可在任务的“删除记录”里从电脑取回。',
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
            child: const Text('确认后删除'),
          ),
        ],
      ),
    ) ==
    true;

/// 处理方式选择（新建任务与任务详情共用）：保留 / 确认后删除 + 宽限天数。
class SyncModePicker extends StatelessWidget {
  const SyncModePicker({
    super.key,
    required this.mode,
    required this.graceDays,
    required this.onMode,
    required this.onGrace,
    this.deleteBlocked,
  });

  final String mode;
  final int graceDays;
  final ValueChanged<String> onMode;
  final ValueChanged<int> onGrace;

  /// 非 null 时“确认后删除”置灰并显示此原因（如 SD 卡）。
  final String? deleteBlocked;

  @override
  Widget build(BuildContext context) {
    const faint = TextStyle(color: NightColors.ash, height: 1.5);
    return RadioGroup<String>(
      groupValue: mode,
      onChanged: (v) {
        if (v == null || v == mode) return;
        if (v == 'delete' && deleteBlocked != null) return;
        onMode(v);
      },
      child: Column(
        children: [
          const RadioListTile<String>(
            value: 'keep',
            title: Text('保留手机上的文件'),
            subtitle: Text('上传后不删除', style: faint),
          ),
          RadioListTile<String>(
            value: 'delete',
            enabled: deleteBlocked == null || mode == 'delete',
            title: const Text('确认后删除手机上的文件'),
            subtitle: Text(
              deleteBlocked ?? '确认电脑上已完整保存后删除，可从电脑取回',
              style: faint,
            ),
          ),
          if (mode == 'delete')
            ListTile(
              contentPadding: const EdgeInsets.fromLTRB(72, 0, 16, 0),
              title: const Text('删除时间'),
              trailing: DropdownButton<int>(
                value: graceChoices.contains(graceDays) ? graceDays : null,
                items: [
                  for (final d in graceChoices)
                    DropdownMenuItem(value: d, child: Text(graceText(d))),
                ],
                onChanged: (d) {
                  if (d != null) onGrace(d);
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// 新建同步任务（08 §9.1）：选片库（`perms.upload` 为真且在线；`/api/shares` 不含加密片库）
/// → 选手机文件夹 → 文件夹名（客户端路径第一段，设备目录由电脑决定）→ 处理方式（保留 / 确认后删除 +
/// 宽限天数）→ 仅 Wi-Fi。创建成功 pop(true)。
class SyncAddPage extends StatefulWidget {
  const SyncAddPage({
    super.key,
    required this.server,
    required this.client,
    required this.db,
    this.storageInfo = PlatformService.storageInfo,
  });

  final SavedServer server;
  final LfbClient client;
  final SyncDb db;

  /// 测试注入（R16 SD 卡判断）。
  final Future<StorageInfo?> Function() storageInfo;

  @override
  State<SyncAddPage> createState() => _SyncAddPageState();
}

class _SyncAddPageState extends State<SyncAddPage> {
  List<Share>? _shares;
  String? _error;
  Share? _share;
  String? _folder;
  final _name = TextEditingController();
  bool _wifiOnly = true;
  String _mode = 'keep';
  int _grace = 7;
  bool _saving = false;

  /// 所选文件夹不能使用删除模式的原因（R16）。
  String? _deleteBlocked;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final all = await widget.client.shares();
      if (!mounted) return;
      final ok = [
        for (final s in all)
          if (s.perms.upload && s.online) s,
      ];
      setState(() {
        _shares = ok;
        _share = ok.length == 1 ? ok.first : null;
      });
    } on LfbException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _pickFolder() async {
    final path = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const FolderPickerPage()));
    if (path == null || !mounted) return;
    final block = sdDeleteBlock(path, await widget.storageInfo());
    if (!mounted) return;
    setState(() {
      _folder = path;
      _name.text = legalFolderName(path.substring(path.lastIndexOf('/') + 1));
      _deleteBlocked = block;
      if (block != null) _mode = 'keep';
    });
  }

  Future<void> _create() async {
    final share = _share, folder = _folder;
    final name = legalFolderName(_name.text.trim());
    if (share == null || folder == null) return;
    setState(() => _saving = true);
    final tasks = await widget.db.tasks();
    final dup = tasks.any(
      (t) =>
          t.serverId == widget.server.serverId &&
          t.shareId == share.id &&
          t.folder == folder,
    );
    if (dup) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('这个文件夹已经在同步到该片库')));
      return;
    }
    // R15：与已有任务的文件夹重叠且任一方为删除模式 → 不允许
    final conflict = deleteModeConflict(
      tasks,
      folder: folder,
      deleteMode: _mode == 'delete',
    );
    final block = _mode == 'delete'
        ? sdDeleteBlock(folder, await widget.storageInfo())
        : null;
    if (conflict != null || block != null) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            block ??
                '${overlapText(conflict!)}，其中有“确认后删除”的文件夹不能嵌套或重复。'
                    '请换一个文件夹，或都改为保留',
          ),
        ),
      );
      return;
    }
    await widget.db.addTask(
      serverId: widget.server.serverId,
      shareId: share.id,
      shareName: share.name,
      folder: folder,
      folderName: name,
      now: DateTime.now().millisecondsSinceEpoch,
      wifiOnly: _wifiOnly,
      mode: _mode,
      graceDays: _grace,
    );
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    const faint = TextStyle(color: NightColors.ash, height: 1.5);
    final shares = _shares;
    return Scaffold(
      appBar: AppBar(title: const Text('添加同步文件夹')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text('上传到电脑上的片库', style: faint),
          ),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
          else if (shares == null)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (shares.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('电脑上没有可以上传的片库。请在电脑管理页的片库设置里打开“从手机上传”。', style: faint),
            )
          else
            RadioGroup<String>(
              groupValue: _share?.id,
              onChanged: (id) =>
                  setState(() => _share = shares.firstWhere((s) => s.id == id)),
              child: Column(
                children: [
                  for (final s in shares)
                    RadioListTile<String>(value: s.id, title: Text(s.name)),
                ],
              ),
            ),
          const Divider(),
          ListTile(
            title: const Text('手机文件夹'),
            subtitle: Text(_folder ?? '未选择', style: faint),
            trailing: const Icon(Icons.chevron_right, color: NightColors.ash),
            onTap: _pickFolder,
          ),
          if (_folder != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: TextField(
                controller: _name,
                decoration: const InputDecoration(
                  labelText: '在电脑上的文件夹名',
                  helperText: '电脑上的位置：片库 / <这台手机> / 这个名字 / …',
                ),
              ),
            ),
          const Divider(),
          SyncModePicker(
            mode: _mode,
            graceDays: _grace,
            deleteBlocked: _deleteBlocked,
            onMode: (m) async {
              if (m == 'delete' && !await confirmDeleteMode(context, _grace)) {
                return;
              }
              if (mounted) setState(() => _mode = m);
            },
            onGrace: (d) => setState(() => _grace = d),
          ),
          SwitchListTile(
            title: const Text('仅 Wi-Fi'),
            subtitle: const Text('只在不按流量计费的 Wi-Fi 下同步', style: faint),
            value: _wifiOnly,
            onChanged: (v) => setState(() => _wifiOnly = v),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: FilledButton(
              onPressed: _share == null || _folder == null || _saving
                  ? null
                  : _create,
              child: const Text('添加'),
            ),
          ),
        ],
      ),
    );
  }
}

/// 简单的手机文件夹选择器：需已授予全部文件访问，用 dart:io 列目录。
/// 不显示以 `.` 开头的文件夹，`Android/data`、`Android/obb` 不可选（08 §9.1）。
/// 选中后 pop(绝对路径)。
class FolderPickerPage extends StatefulWidget {
  const FolderPickerPage({super.key, this.roots});

  /// 测试注入；默认 [PlatformService.storageRoots]。
  final List<String>? roots;

  @override
  State<FolderPickerPage> createState() => _FolderPickerPageState();
}

class _FolderPickerPageState extends State<FolderPickerPage> {
  List<String> _roots = const [];

  /// 当前目录；null 表示在根列表（内部存储 / SD 卡）。
  String? _dir;
  List<String>? _subdirs;
  String? _error;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final roots = widget.roots ?? await PlatformService.storageRoots();
    if (!mounted) return;
    setState(() => _roots = roots);
    if (roots.length == 1) await _open(roots.first);
  }

  static bool _blocked(String path) {
    final p = path.toLowerCase();
    return p.endsWith('/android/data') || p.endsWith('/android/obb');
  }

  Future<void> _open(String? dir) async {
    setState(() {
      _dir = dir;
      _subdirs = null;
      _error = null;
    });
    if (dir == null) return;
    try {
      final list = await Directory(dir).list(followLinks: false).toList();
      final names =
          [
              for (final e in list)
                if (e is Directory)
                  e.path.substring(
                    e.path.replaceAll('\\', '/').lastIndexOf('/') + 1,
                  ),
            ].where((n) => !n.startsWith('.') && !_blocked('$dir/$n')).toList()
            ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      if (mounted && _dir == dir) setState(() => _subdirs = names);
    } on FileSystemException {
      if (mounted && _dir == dir) {
        setState(() {
          _subdirs = const [];
          _error = '无法读取这个文件夹';
        });
      }
    }
  }

  /// 返回上一级；在某个根目录时回到根列表（只有一个根时直接退出）。
  void _up() {
    final dir = _dir;
    if (dir == null || (_roots.contains(dir) && _roots.length == 1)) {
      Navigator.of(context).pop();
    } else if (_roots.contains(dir)) {
      _open(null);
    } else {
      _open(dir.substring(0, dir.lastIndexOf('/')));
    }
  }

  String _rootLabel(String r) =>
      r == _roots.firstOrNull ? '手机存储' : 'SD 卡（${r.split('/').last}）';

  @override
  Widget build(BuildContext context) {
    final dir = _dir;
    final subs = _subdirs;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            dir == null
                ? '选择手机文件夹'
                : _roots.contains(dir)
                ? _rootLabel(dir)
                : dir.substring(dir.lastIndexOf('/') + 1),
          ),
        ),
        body: Column(
          children: [
            Expanded(
              child: dir == null
                  ? ListView(
                      children: [
                        for (final r in _roots)
                          ListTile(
                            leading: const Icon(Icons.sd_storage_outlined),
                            title: Text(_rootLabel(r)),
                            onTap: () => _open(r),
                          ),
                      ],
                    )
                  : subs == null
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                          child: Text(
                            _error ?? dir,
                            style: const TextStyle(color: NightColors.ash),
                          ),
                        ),
                        for (final n in subs)
                          ListTile(
                            leading: const Icon(
                              Icons.folder_outlined,
                              color: NightColors.wick,
                            ),
                            title: Text(n),
                            onTap: () => _open('$dir/$n'),
                          ),
                      ],
                    ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: dir == null || _roots.contains(dir)
                        ? null
                        : () => Navigator.of(context).pop(dir),
                    child: const Text('选择这个文件夹'),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
