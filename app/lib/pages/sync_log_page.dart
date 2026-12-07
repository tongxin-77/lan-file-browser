import 'package:material_ui/material_ui.dart';

import '../api/lfb_client.dart';
import '../services/platform.dart';
import '../services/sync_db.dart';
import '../services/sync_restore.dart';
import '../theme.dart';

/// 删除记录（08 §9.9）：按时间列出已从手机删除的文件（原路径、电脑上的位置、大小、时间）；
/// [SyncLogPage.task] 为 null 时列出全部任务（含已移除任务）的记录。
/// 单条“从电脑取回”：下载回原路径，原路径已有文件时另存为带序号的名字（绝不覆盖），校验后才放到位。
class SyncLogPage extends StatefulWidget {
  const SyncLogPage({
    super.key,
    this.task,
    required this.db,
    required this.client,
  });

  /// null：全部任务（含已移除任务）的删除记录。
  final SyncTask? task;
  final SyncDb db;
  final LfbClient client;

  @override
  State<SyncLogPage> createState() => _SyncLogPageState();
}

class _SyncLogPageState extends State<SyncLogPage> {
  List<DeleteLogEntry>? _logs;
  final _busy = <int>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final logs = [
      for (final g in await widget.db.deleteLogs(widget.task?.id))
        if (g.result != 'cancelled') g,
    ];
    if (mounted) setState(() => _logs = logs);
  }

  Future<void> _restore(DeleteLogEntry g) async {
    setState(() => _busy.add(g.id));
    RestoreResult r;
    try {
      r = await restoreFromPc(
        db: widget.db,
        client: widget.client,
        log: g,
        onRestored: PlatformService.scanMedia,
      );
    } on Object {
      r = const RestoreResult(message: '取回失败，请稍后重试');
    }
    if (!mounted) return;
    setState(() => _busy.remove(g.id));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(r.message)));
  }

  static String _size(int b) => b >= 1 << 30
      ? '${(b / (1 << 30)).toStringAsFixed(1)} GB'
      : b >= 1 << 20
      ? '${(b / (1 << 20)).toStringAsFixed(1)} MB'
      : '${(b + 1023) ~/ 1024} KB';

  static String _time(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  static String _result(String r) => switch (r) {
    'ok' => '已删除',
    'failed' => '删除失败，文件仍在手机上',
    _ => '删除时中断',
  };

  @override
  Widget build(BuildContext context) {
    const faint = TextStyle(color: NightColors.ash, fontSize: 13, height: 1.4);
    final logs = _logs;
    return Scaffold(
      appBar: AppBar(title: const Text('删除记录')),
      body: logs == null
          ? const Center(child: CircularProgressIndicator())
          : logs.isEmpty
          ? const Padding(
              padding: EdgeInsets.all(24),
              child: Text('还没有从手机删除过文件。'),
            )
          : ListView.separated(
              itemCount: logs.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final g = logs[i];
                return ListTile(
                  title: Text(
                    g.src.substring(g.src.lastIndexOf('/') + 1),
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${_result(g.result)} · ${_time(g.deletedAt)} · ${_size(g.size)}\n'
                    '手机：${g.src}\n电脑：${g.shareName}/${g.remotePath}',
                    style: faint,
                  ),
                  isThreeLine: true,
                  trailing: g.result == 'failed'
                      ? null
                      : _busy.contains(g.id)
                      ? const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : TextButton(
                          onPressed: () => _restore(g),
                          child: const Text('从电脑取回'),
                        ),
                );
              },
            ),
    );
  }
}
