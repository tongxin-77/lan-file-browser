import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import '../models/server.dart';
import '../models/share.dart';
import '../services/platform.dart';
import '../services/sync_db.dart';
import '../services/sync_scan.dart';
import '../theme.dart';

/// 新建同步任务（08 §9.1）：选片库（`perms.upload` 为真且在线；`/api/shares` 不含加密片库）
/// → 选手机文件夹 → 文件夹名（客户端路径第一段，设备目录由电脑决定）→ 处理方式（本期仅保留）。
/// 创建成功 pop(true)。
class SyncAddPage extends StatefulWidget {
  const SyncAddPage({
    super.key,
    required this.server,
    required this.client,
    required this.db,
  });

  final SavedServer server;
  final LfbClient client;
  final SyncDb db;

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
  bool _saving = false;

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
    setState(() {
      _folder = path;
      _name.text = legalFolderName(path.substring(path.lastIndexOf('/') + 1));
    });
  }

  Future<void> _create() async {
    final share = _share, folder = _folder;
    final name = legalFolderName(_name.text.trim());
    if (share == null || folder == null) return;
    setState(() => _saving = true);
    final dup = (await widget.db.tasks()).any(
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
    await widget.db.addTask(
      serverId: widget.server.serverId,
      shareId: share.id,
      shareName: share.name,
      folder: folder,
      folderName: name,
      now: DateTime.now().millisecondsSinceEpoch,
      wifiOnly: _wifiOnly,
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
            dir == null ? '选择手机文件夹' : dir.substring(dir.lastIndexOf('/') + 1),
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
