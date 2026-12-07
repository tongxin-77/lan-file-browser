import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../api/api_exception.dart';
import '../api/lfb_client.dart';
import 'sync_db.dart';
import 'sync_scan.dart';

/// 取回结果：[path] 为写入的位置（成功时）。
class RestoreResult {
  const RestoreResult({this.path, required this.message});

  final String? path;
  final String message;

  bool get ok => path != null;
}

/// 从电脑取回已删除的手机文件（08 §9.9）：`/api/download` 下载到同目录的隐藏临时文件
/// （`.lfb-restore-<随机>`，以独占方式新建，扫描会跳过）→ 校验大小与 sha256 →
/// 以独占方式占住目标名（原名已存在就用 ` (1)`、` (2)`…，**绝不覆盖已有文件**）→
/// 临时文件改名到这个自己刚建的空占位上。任何一步失败：只清理自己建的临时文件 / 空占位。
/// 成功后在同步记录中记为保留且永不删除（不会被再次上传后删掉）。
Future<RestoreResult> restoreFromPc({
  required SyncDb db,
  required LfbClient client,
  required DeleteLogEntry log,
  Hasher hasher = sha256OfFile,
  void Function(String path)? onRestored,
}) async {
  final where = '电脑上的 ${log.shareName}/${log.remotePath}';
  if (client.serverId != log.serverId) {
    return RestoreResult(message: '请先连接这个文件所在的电脑（文件在$where）');
  }
  final cut = log.src.lastIndexOf('/');
  if (cut <= 0) return const RestoreResult(message: '原路径无效');
  final dir = log.src.substring(0, cut);
  final name = log.src.substring(cut + 1);

  final http.StreamedResponse res;
  try {
    res = await client.openDownload(log.shareId, log.remotePath);
  } on ApiException catch (e) {
    return RestoreResult(
      message: switch (e.statusCode) {
        404 => '电脑上已没有这个文件（可能已被移入回收站）',
        403 => '没有从这个片库下载的权限。文件在$where',
        _ => '${e.message}（文件在$where）',
      },
    );
  } on NetworkException catch (e) {
    return RestoreResult(message: e.message);
  }

  File? tmp;
  File? slot;
  try {
    await Directory(dir).create(recursive: true);
    tmp = File('$dir/.lfb-restore-${_random()}');
    await tmp.create(exclusive: true);
    final sink = tmp.openWrite();
    try {
      await sink.addStream(res.stream);
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (await tmp.length() != log.size ||
        await hasher(tmp.path) != log.sha256) {
      throw const _Fail('下载的文件校验不一致，已放弃');
    }
    slot = await _reserve(dir, name);
    if (await slot.length() != 0) throw const _Fail('目标位置被占用，已放弃');
    await tmp.rename(slot.path);
    tmp = null;
    final placed = slot;
    slot = null;
    final st = await placed.stat();
    await _markRestored(db, log, placed.path, st);
    onRestored?.call(placed.path);
    return RestoreResult(path: placed.path, message: '已取回到 ${placed.path}');
  } on _Fail catch (e) {
    return RestoreResult(message: e.message);
  } on Object {
    return const RestoreResult(message: '取回失败（下载中断或无法写入手机），请稍后重试');
  } finally {
    // 只清理本函数以独占方式新建的文件；占位文件只在仍为空时清理
    try {
      if (tmp != null && await tmp.exists()) await tmp.delete();
      if (slot != null && await slot.length() == 0) await slot.delete();
    } on Object {
      // 残留的隐藏临时文件 / 空占位不影响任何已有文件
    }
  }
}

class _Fail implements Exception {
  const _Fail(this.message);
  final String message;
}

String _random() {
  final r = Random.secure();
  return List.generate(12, (_) => r.nextInt(36).toRadixString(36)).join();
}

/// 以独占方式新建 `name`、`name (1)`、`name (2)`…中第一个不存在的（空文件，作占位）。
Future<File> _reserve(String dir, String name) async {
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 0; i < 1000; i++) {
    final f = File('$dir/${i == 0 ? name : '$stem ($i)$ext'}');
    if (await FileSystemEntity.type(f.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      continue;
    }
    try {
      await f.create(exclusive: true);
      return f;
    } on FileSystemException {
      continue; // 被抢先创建：换下一个名字
    }
  }
  throw const _Fail('同名文件太多，已放弃');
}

/// 取回的文件若在任务文件夹内：记为保留、永不删除，扫描时不再上传 / 删除。
Future<void> _markRestored(
  SyncDb db,
  DeleteLogEntry log,
  String path,
  FileStat st,
) async {
  final task = await db.task(log.taskId);
  if (task == null || !path.startsWith('${task.folder}/')) return;
  await db.markRestored(
    task.id,
    path.substring(task.folder.length + 1),
    size: st.size,
    mtime: st.modified.millisecondsSinceEpoch,
    sha256: log.sha256,
  );
}
