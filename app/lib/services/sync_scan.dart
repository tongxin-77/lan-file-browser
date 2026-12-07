import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import 'sync_db.dart';

/// 计算文件 sha256（小写十六进制）。
typedef Hasher = Future<String> Function(String path);

/// 在后台 isolate 流式计算 sha256，避免卡 UI（08 §9.2）。
Future<String> sha256OfFile(String path) => Isolate.run(
  () async => (await sha256.bind(File(path).openRead()).first).toString(),
);

/// 临时 / 下载中文件的扩展名（08 §9.2，大小写不敏感）。
const tempExtensions = [
  '.tmp',
  '.part',
  '.crdownload',
  '.download',
  '.downloading',
  '.partial',
  '.!qb',
  '.td',
  '.aria2',
];

/// 跳过规则（08 §9.2）：任一路径段以 `.` 开头（含 `.pending-*`、`.trashed-*`、`.thumbnails`）；
/// 临时扩展名；同目录存在 `<文件名>.aria2`。[siblingsLower] 为同目录全部文件名（小写）。
bool shouldSkip(String rel, Set<String> siblingsLower) {
  final segs = rel.split('/');
  if (segs.any((s) => s.startsWith('.'))) return true;
  final name = segs.last.toLowerCase();
  if (tempExtensions.any(name.endsWith)) return true;
  return siblingsLower.contains('$name.aria2');
}

const _alwaysHidden = {
  r'$recycle.bin',
  'system volume information',
  'desktop.ini',
  'thumbs.db',
};

final _reservedName = RegExp(
  r'^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$',
  caseSensitive: false,
);

/// 手机文件夹名合法化（08 §5.2 左栏规则）：`: < > " | ? * \ /` 与控制字符替换为 `_`；
/// 去掉结尾的点与空格、开头的点；设备名前加 `_`；为空或命中始终隐藏名单时用 `手机`。
String legalFolderName(String name) {
  var s = name.replaceAll(RegExp(r'[:<>"|?*\\/\x00-\x1f]'), '_');
  s = s.replaceFirst(RegExp(r'[. ]+$'), '').replaceFirst(RegExp(r'^\.+'), '');
  if (s.isEmpty || _alwaysHidden.contains(s.toLowerCase())) return '手机';
  if (_reservedName.hasMatch(s)) s = '_$s';
  return s;
}

/// 扫描到的本地文件。
class LocalFile {
  const LocalFile(this.rel, this.size, this.mtime);
  final String rel;
  final int size;

  /// Unix 毫秒。
  final int mtime;
}

/// 手机文件夹不存在或不可读。
class SyncFolderException implements Exception {
  const SyncFolderException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 递归列出 [root] 下应同步的文件（不跟随符号链接、跳过隐藏与临时文件）。
/// [failedDirs] 收集列目录失败的相对目录（其下文件不能当作“已从手机消失”）。
Future<List<LocalFile>> listLocalFiles(
  String root, {
  List<String>? failedDirs,
}) async {
  final dir = Directory(root);
  if (!await dir.exists()) {
    throw const SyncFolderException('手机文件夹不存在或无法读取');
  }
  final out = <LocalFile>[];
  Future<void> walk(Directory d, String prefix) async {
    final List<FileSystemEntity> entries;
    try {
      entries = await d.list(followLinks: false).toList();
    } on FileSystemException {
      if (prefix.isEmpty) {
        throw const SyncFolderException('手机文件夹不存在或无法读取');
      }
      failedDirs?.add(prefix);
      return;
    }
    final names = {
      for (final e in entries)
        if (e is File) childName(d.path, e.path).toLowerCase(),
    };
    for (final e in entries) {
      final name = childName(d.path, e.path);
      final rel = prefix.isEmpty ? name : '$prefix/$name';
      if (name.startsWith('.')) continue;
      if (e is Directory) {
        await walk(e, rel);
      } else if (e is File) {
        if (shouldSkip(rel, names)) continue;
        try {
          final st = await e.stat();
          if (st.type != FileSystemEntityType.file) continue;
          out.add(LocalFile(rel, st.size, st.modified.millisecondsSinceEpoch));
        } on FileSystemException {
          // 无读权限或已消失：跳过
        }
      }
      // Link：不跟随
    }
  }

  await walk(dir, '');
  return out;
}

/// 列目录得到的 [path] 在目录 [dir] 下的名字：按前缀截取，不做反斜杠替换
/// （Android 上 `x\b.jpg` 是合法的单段文件名，不能当成 `b.jpg`）。
String childName(String dir, String path) {
  var name = path.substring(dir.length);
  if (name.startsWith('/') ||
      (Platform.isWindows && name.startsWith(Platform.pathSeparator))) {
    name = name.substring(1);
  }
  return name;
}

/// 扫描结果。
class ScanStats {
  const ScanStats({
    this.observing = 0,
    this.queued = 0,
    this.removed = 0,
    this.dropped = const [],
  });

  /// 仍在等待稳定的文件数。
  final int observing;

  /// 本次新进入 pending（已算 sha256）的文件数。
  final int queued;

  /// 手机上已消失而删掉的本地记录数。
  final int removed;

  /// 因本地文件消失或内容变化而丢弃的上传会话（由引擎通知服务端取消，08 §6.4a）。
  final List<String> dropped;
}

/// 扫描任务文件夹并更新 `sync_files`（08 §9.2）：
/// - 新文件 → observing，记下观察值；
/// - observing：本次与上次观察的 size、mtime 都相同、距首次观察 ≥ [stableFor] 且
///   `|now − mtime| ≥ stableFor` → 算 sha256 → pending（R5）；观察值变化则重新观察。
///   mtime 在未来的文件按两次观察的间隔判断，入队时提示“文件时间在未来”；
///   哈希连续失败 [maxHashFailures] 次 → error（[hashRetry] 后重新观察）；
/// - 已有哈希的文件：size、mtime 都没变 → 不重算（增量）；任一变化 → 回到 observing 重新上传。
///
/// 单个条目写库失败（[DatabaseException]）只影响该条目，扫描继续。
class SyncScanner {
  SyncScanner(
    this.db, {
    required this.clock,
    Hasher? hasher,
    this.stableFor = const Duration(seconds: 60),
  }) : hasher = hasher ?? sha256OfFile;

  final SyncDb db;
  final DateTime Function() clock;
  final Hasher hasher;
  final Duration stableFor;

  /// 读取（算哈希）连续失败达到此次数转为 error。
  static const maxHashFailures = 3;

  /// 读取失败转为 error 后，多久重新观察。
  static const hashRetry = Duration(minutes: 30);

  static const futureMtimeText = '文件时间在未来（手机时间可能不准），已按两次扫描之间未变化上传';

  Future<ScanStats> scan(SyncTask task, {bool Function()? cancelled}) async {
    final failed = <String>[];
    final local = await listLocalFiles(task.folder, failedDirs: failed);
    final rows = await db.files(task.id);
    var observing = 0, queued = 0, removed = 0;
    final dropped = <String>[];
    for (final f in local) {
      if (cancelled?.call() ?? false) break;
      final row = rows.remove(f.rel);
      try {
        switch (await _one(task, f, row, dropped)) {
          case _Seen.observing:
            observing++;
          case _Seen.queued:
            queued++;
          case _Seen.none:
        }
      } on DatabaseException {
        await _markDbError(task, f.rel);
      }
    }
    final cancelledNow = cancelled?.call() ?? false;
    if (!cancelledNow) {
      // 手机上已不存在：删本地记录（列目录失败的子目录除外；已删除的记录保留）
      for (final MapEntry(key: rel, value: row) in rows.entries) {
        if (row.state == SyncState.deleted) continue;
        if (failed.any((d) => rel.startsWith('$d/'))) continue;
        try {
          await db.removeFile(task.id, rel);
        } on DatabaseException {
          continue;
        }
        if (row.uploadId case final id?) dropped.add(id);
        removed++;
      }
      await db.updateTask(task.id, {
        'last_scan_at': clock().millisecondsSinceEpoch,
      });
    }
    return ScanStats(
      observing: observing,
      queued: queued,
      removed: removed,
      dropped: dropped,
    );
  }

  Future<_Seen> _one(
    SyncTask task,
    LocalFile f,
    SyncFile? row,
    List<String> dropped,
  ) async {
    final now = clock().millisecondsSinceEpoch;
    final stable = stableFor.inMilliseconds;
    Future<_Seen> observe() async {
      if (row?.uploadId case final id?) dropped.add(id);
      await db.updateFile(task.id, f.rel, _observe(f, now));
      return _Seen.observing;
    }

    if (row == null) {
      await db.insertFile(task.id, f.rel, _observe(f, now));
      return _Seen.observing;
    }
    // 删除后原路径又出现同名文件：按新文件处理（08 §9.4）
    if (row.state == SyncState.deleted) return observe();
    if (row.state != SyncState.observing) {
      if (row.sha256 == null) {
        // 读取失败转入的 error：观察值没变就等退避到期（retryDueErrors 回到 observing）
        if (row.seenSize == f.size && row.seenMtime == f.mtime) {
          return _Seen.none;
        }
        return observe();
      }
      if (row.size == f.size && row.mtime == f.mtime) {
        return _Seen.none; // 增量：不重算
      }
      // 内容已变：重新观察，稳定后作为新内容重新上传（旧落地文件不动）
      return observe();
    }
    if (row.seenSize != f.size || row.seenMtime != f.mtime) return observe();
    // 两次观察间隔满 stable；mtime 在未来时用绝对差（否则永远不满足）
    if (now - (row.seenAt ?? now) < stable || (now - f.mtime).abs() < stable) {
      return _Seen.observing;
    }
    final String sha;
    try {
      sha = await hasher('${task.folder}/${f.rel}');
    } on Object {
      final errors = row.errors + 1;
      final give = errors >= maxHashFailures;
      await db.updateFile(task.id, f.rel, {
        if (give) 'state': SyncState.error,
        'errors': errors,
        'last_error': give ? '读取手机文件失败（已连续 $errors 次）' : '读取手机文件失败',
        if (give) 'next_retry_at': now + hashRetry.inMilliseconds,
      });
      return give ? _Seen.none : _Seen.observing;
    }
    await db.updateFile(task.id, f.rel, {
      'state': SyncState.pending,
      'size': f.size,
      'mtime': f.mtime,
      'sha256': sha,
      'errors': 0,
      'last_error': f.mtime > now ? futureMtimeText : null,
    });
    return _Seen.queued;
  }

  /// 单条记录写库失败：尽量记到该文件上，不中断扫描。
  Future<void> _markDbError(SyncTask task, String rel) async {
    try {
      await db.updateFile(task.id, rel, {'last_error': '记录同步状态失败'});
    } on DatabaseException {
      // 记不上：下次扫描再试
    }
  }

  /// 回到 observing：清空哈希、会话、回执与删除标记（新内容；之后按上传时的模式重新判断）。
  /// 内容保护（`sync_protect`）按 sha256 记录，不随记录清除：改名 / 移动后同一内容仍受保护。
  static Map<String, Object?> _observe(LocalFile f, int now) => {
    'state': SyncState.observing,
    'seen_size': f.size,
    'seen_mtime': f.mtime,
    'seen_at': now,
    'size': null,
    'mtime': null,
    'sha256': null,
    'upload_id': null,
    'upload_offset': 0,
    'item_id': null,
    'remote_path': null,
    'remote_sha256': null,
    'verified_at': null,
    'delete_after': null,
    'del_eligible': 0,
    'no_delete': 0,
    'errors': 0,
    'checksum_fails': 0,
    'last_error': null,
    'next_retry_at': null,
    'reason': null,
    'del_retries': 0,
    'del_retry_at': null,
  };
}

enum _Seen { none, observing, queued }
