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
      final same = items.where((i) => i.sha256 == sha && i.size == size);
      if (same.isNotEmpty) {
        return json({'exists': true, 'receipt': same.first.receipt});
      }
      final id = 'u${_next++}';
      sessions[id] = FakeSession(
        path: '$deviceDir/${j['path']}',
        src: j['src'] as String,
        size: size,
        sha256: sha,
      );
      return json({'exists': false, 'uploadId': id, 'offset': 0});
    }
    final m = RegExp(r'^/api/sync/upload/([^/]+)(/commit)?$').firstMatch(p);
    if (m != null) {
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
  });
  final int itemId;
  final String src;
  final String path;
  final List<int> bytes;
  final String sha256;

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
