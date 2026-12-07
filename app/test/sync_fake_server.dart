import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 内存中的同步服务端（08 §6.1–6.4、6.6 的行为子集），供 App 端测试。
class FakeSyncServer {
  FakeSyncServer({this.deviceDir = '测试手机'});

  final String deviceDir;
  final sessions = <String, FakeSession>{};
  final items = <FakeItem>[];

  /// 请求日志：`方法 路径`。
  final log = <String>[];

  /// 返回非 null 时替代正常处理（注入错误）；抛出 [http.ClientException] 模拟断网。
  http.Response? Function(http.Request req)? intercept;

  /// verify 时注入某条的状态（返回 null 走正常比对）。
  String? Function(int itemId)? verifyStatus;

  /// 每次 verify 的结果与当时“磁盘”上的字节（属性测试用）。
  final verifies = <({int itemId, String status, List<int>? disk})>[];
  var _next = 0;

  late final client = MockClient((req) async {
    log.add('${req.method} ${req.url.path}');
    final hit = intercept?.call(req);
    if (hit != null) return hit;
    return _handle(req);
  });

  /// 某路径的落地内容。
  List<int>? landed(String path) =>
      items.where((i) => i.path == path).firstOrNull?.bytes;

  List<String> get initPaths => [
    for (final l in initBodies) l['path'] as String,
  ];
  final initBodies = <Map<String, dynamic>>[];

  http.Response _handle(http.Request req) {
    final p = req.url.path;
    if (req.method == 'POST' && p == '/api/sync/init') {
      final j = jsonDecode(req.body) as Map<String, dynamic>;
      initBodies.add(j);
      final size = j['size'] as int, sha = j['sha256'] as String;
      final src = j['src'] as String, path = '$deviceDir/${j['path']}';
      // 5.2：按 / 与 \ 分段有 . / .. → BAD_PATH；段内含反斜杠、过长（加编号余量）→ BAD_NAME
      if ((j['path'] as String)
          .split(RegExp(r'[/\\]'))
          .any((s) => s == '.' || s == '..')) {
        return error(400, 'BAD_PATH');
      }
      final segs = path.split('/');
      if (segs.any((s) => s.contains(r'\') || s.length + 7 > 255)) {
        return error(400, 'BAD_NAME');
      }
      // 6.1 第 2 步：同 src、同期望路径但内容不同的旧会话已被 App 丢弃 → 清理
      sessions.removeWhere(
        (_, s) =>
            s.src == src &&
            s.path == path &&
            (s.size != size || s.sha256 != sha),
      );
      // 6.1 第 3 步：秒传须落地文件仍在且大小一致（廉价检查）
      final same = items.where(
        (i) => i.sha256 == sha && i.size == size && i.disk?.length == size,
      );
      if (same.isNotEmpty) {
        return json({'exists': true, 'receipt': same.first.receipt});
      }
      // 6.1 第 4 步：同 path / size / sha256 的会话复用
      for (final MapEntry(key: id, value: s) in sessions.entries) {
        if (s.path == path && s.size == size && s.sha256 == sha) {
          return json({
            'exists': false,
            'uploadId': id,
            'offset': s.received.length,
          });
        }
      }
      final id = 'u${_next++}';
      sessions[id] = FakeSession(path: path, src: src, size: size, sha256: sha);
      return json({'exists': false, 'uploadId': id, 'offset': 0});
    }
    final m = RegExp(r'^/api/sync/upload/([^/]+)(/commit)?$').firstMatch(p);
    if (m != null) {
      // 6.4a：取消会话，不存在也 204（幂等）
      if (req.method == 'DELETE' && m[2] == null) {
        sessions.remove(m[1]);
        return http.Response('', 204);
      }
      final s = sessions[m[1]];
      if (s == null) return error(404, 'NOT_FOUND');
      if (m[2] != null) {
        if (s.received.length < s.size) {
          return offsetMismatch(s.received.length);
        }
        final digest = sha256.convert(s.received).toString();
        sessions.remove(m[1]);
        if (digest != s.sha256) return error(422, 'CHECKSUM_MISMATCH');
        final item = FakeItem(
          itemId: items.length + 1,
          src: s.src,
          path: s.path,
          bytes: s.received,
          sha256: digest,
        );
        items.add(item);
        return json({'receipt': item.receipt, 'duplicate': false});
      }
      if (req.method == 'HEAD') {
        return http.Response(
          '',
          200,
          headers: {'upload-offset': '${s.received.length}'},
        );
      }
      if (req.method == 'PUT') {
        final off = int.parse(req.url.queryParameters['offset']!);
        if (off != s.received.length) {
          return offsetMismatch(s.received.length);
        }
        if (off + req.bodyBytes.length > s.size) return error(400, 'BAD_PATH');
        s.received.addAll(req.bodyBytes);
        return json({'offset': s.received.length});
      }
    }
    if (req.method == 'POST' && p == '/api/sync/verify') {
      final j = jsonDecode(req.body) as Map<String, dynamic>;
      final out = <Map<String, Object?>>[];
      for (final e in j['items'] as List) {
        final it = (e as Map).cast<String, dynamic>();
        final id = it['itemId'] as int;
        final status = verifyStatus?.call(id) ?? _verifyOne(it);
        final item = items.where((i) => i.itemId == id).firstOrNull;
        verifies.add((
          itemId: id,
          status: status,
          disk: item?.disk == null ? null : List.of(item!.disk!),
        ));
        out.add({
          'itemId': id,
          'status': status,
          'verifiedAt': '2026-12-07T10:00:00+08:00',
        });
      }
      return json({'items': out});
    }
    if (req.method == 'GET' && p == '/api/download') {
      final path = req.url.queryParameters['path'];
      final item = items.where((i) => i.path == path).firstOrNull;
      final disk = item?.disk;
      if (disk == null) return error(404, 'NOT_FOUND');
      return http.Response.bytes(disk, 200);
    }
    if (req.method == 'GET' && p == '/api/sync/manifest') {
      final q = req.url.queryParameters;
      final after = int.parse(q['after'] ?? '0');
      final limit = int.parse(q['limit'] ?? '500');
      final src = q['src'] ?? '';
      final page = [
        for (final i in items)
          if (i.itemId > after && i.src.startsWith(src)) i,
      ].take(limit).toList();
      return json({
        'items': [for (final i in page) i.manifest],
        'next': page.length == limit ? page.last.itemId : null,
      });
    }
    if (p == '/api/ping') {
      return json({
        'id': 'srv',
        'name': 'PC',
        'version': '1',
        'needPair': false,
      });
    }
    return error(404, 'NOT_FOUND');
  }

  /// 08 §6.5：无记录 unknown → 请求与记录不同 mismatch → 文件不在 missing → 全量比对。
  String _verifyOne(Map<String, dynamic> it) {
    final item = items.where((i) => i.itemId == it['itemId']).firstOrNull;
    if (item == null) return 'unknown';
    if (it['size'] != item.size || it['sha256'] != item.sha256) {
      return 'mismatch';
    }
    final disk = item.disk;
    if (disk == null) return 'missing';
    if (disk.length != item.size) return 'mismatch';
    return sha256.convert(disk).toString() == item.sha256 ? 'ok' : 'mismatch';
  }

  static http.Response json(Object body, [int status = 200]) =>
      http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  static http.Response error(int status, String code) => json({
    'error': {'code': code, 'message': code},
  }, status);

  static http.Response offsetMismatch(int offset) => json({
    'error': {'code': 'OFFSET_MISMATCH', 'message': 'x'},
    'offset': offset,
  }, 409);
}

class FakeSession {
  FakeSession({
    required this.path,
    required this.src,
    required this.size,
    required this.sha256,
  });
  final String path;
  final String src;
  final int size;
  final String sha256;
  final received = <int>[];
}

class FakeItem {
  FakeItem({
    required this.itemId,
    required this.src,
    required this.path,
    required this.bytes,
    required this.sha256,
  }) : disk = List.of(bytes);
  final int itemId;
  final String src;
  final String path;

  /// 记录（落地时）的内容。
  final List<int> bytes;
  final String sha256;

  /// 电脑磁盘上当前的内容；null = 已被移走 / 删除。
  List<int>? disk;

  int get size => bytes.length;

  Map<String, Object?> get receipt => {
    'itemId': itemId,
    'path': path,
    'size': size,
    'sha256': sha256,
    'mtime': 0,
  };

  Map<String, Object?> get manifest => {
    'itemId': itemId,
    'src': src,
    'path': path,
    'size': size,
    'sha256': sha256,
    'mtime': 0,
    'createdAt': '2026-12-07T10:00:00+08:00',
  };
}
