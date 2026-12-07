import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/continue_item.dart';
import '../models/file_item.dart';
import '../models/server.dart';
import '../models/share.dart';
import '../models/subtitle.dart';
import 'api_exception.dart';

/// 服务端 HTTP 客户端：Bearer 鉴权、错误 JSON → [ApiException]、
/// 网络错误 → [NetworkException]；带 token 的请求收到 401 时回调 [onUnauthorized]。
class LfbClient {
  LfbClient({
    required this.host,
    required this.port,
    this.token,
    this.serverId,
    http.Client? httpClient,
    this.onUnauthorized,
    this.timeout = const Duration(seconds: 10),
    this.fallbackHosts = const [],
    this.onHostChanged,
    this.rediscover,
  }) : _http = httpClient ?? http.Client();

  /// 当前使用的地址与端口；[reconnect] 成功换到其他地址时改变。
  String host;
  int port;

  /// 除 [host] 外的已知地址（01 §6），[reconnect] 时一并尝试。
  final List<String> fallbackHosts;

  /// [reconnect] 换了地址后回调（用于保存新的 lastIp / port）。
  final void Function(String host, int port)? onHostChanged;

  /// 已知地址都不通时按 serverId 在局域网查找的新地址（01 §2.2、§6）；找不到返回 null。
  final Future<({List<String> hosts, int port})?> Function()? rediscover;
  final String? token;

  /// 已配对服务器的 id；重连时 ping 结果需与之匹配（01 §6）。
  final String? serverId;
  final void Function()? onUnauthorized;
  final Duration timeout;
  final http.Client _http;

  /// 加密片库解锁会话（04 §5，仅内存）：非空时所有请求附 `X-Vault`，
  /// 白名单直链附 `?v=`（见 [mediaUrl]）。由 VaultController 维护。
  VaultAccess? vault;

  /// 已解锁片库内的请求收到 404：会话已失效（04 §8），由 VaultController 上锁回首页。
  void Function()? onVaultLost;

  Uri _uri(String path, [Map<String, String>? query]) => Uri(
    scheme: 'http',
    host: host,
    port: port,
    path: path,
    queryParameters: query,
  );

  /// `GET /api/ping`（免鉴权；带 token 时 needPair 反映 token 是否有效）。
  Future<PingInfo> ping({Duration? timeout}) async {
    final res = await _send('GET', '/api/ping', timeout: timeout);
    return PingInfo.fromJson(_json(res));
  }

  /// ping 并校验：id 与 [serverId] 不符视为 IP 已被其他电脑占用（01 §6）；
  /// 带 token 而 needPair=true 表示 token 已失效，触发 [onUnauthorized]。
  Future<PingInfo> verify({Duration? timeout}) async {
    final p = await ping(timeout: timeout);
    if (serverId != null && p.id != serverId) {
      throw const NetworkException('该地址上已不是原来的电脑');
    }
    if (token != null && p.needPair) {
      onUnauthorized?.call();
      throw const ApiException(401, 'UNAUTHORIZED', '授权已失效，请重新配对');
    }
    return p;
  }

  /// 断线重连：并发 [verify] [host] 与 [fallbackHosts]，第一个成功的地址设为 [host]；
  /// 都不通时用 [rediscover] 在局域网按 serverId 查找新地址再试（01 §6）。
  /// 只有 id 匹配的电脑明确表示 token 无效时才触发 [onUnauthorized] 并抛 401；
  /// 其余失败（超时、不可达、id 不符、5xx）一律抛 [NetworkException]。
  Future<PingInfo> reconnect({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    var r = await _tryHosts({host, ...fallbackHosts}.toList(), port, timeout);
    if (r.ok == null && !r.unauthorized) {
      final found = await rediscover?.call();
      if (found != null) r = await _tryHosts(found.hosts, found.port, timeout);
    }
    if (r.ok case (final h, final pt, final p)) {
      if (h != host || pt != port) {
        host = h;
        port = pt;
        onHostChanged?.call(h, pt);
      }
      return p;
    }
    if (r.unauthorized) {
      onUnauthorized?.call();
      throw const ApiException(401, 'UNAUTHORIZED', '授权已失效，请重新配对');
    }
    throw const NetworkException();
  }

  /// 并发 verify：[ok] 为第一个成功的 (地址, 端口, ping)；都失败时
  /// [unauthorized] 表示是否有 id 匹配的电脑说 token 无效。
  Future<({(String, int, PingInfo)? ok, bool unauthorized})> _tryHosts(
    List<String> hosts,
    int port,
    Duration timeout,
  ) async {
    if (hosts.isEmpty) return (ok: null, unauthorized: false);
    final done =
        Completer<({(String, int, PingInfo)? ok, bool unauthorized})>();
    var pending = hosts.length;
    var unauthorized = false;
    for (final h in hosts) {
      LfbClient(
            host: h,
            port: port,
            token: token,
            serverId: serverId,
            httpClient: _http,
          )
          .verify(timeout: timeout)
          .then((p) {
            if (!done.isCompleted) {
              done.complete((ok: (h, port, p), unauthorized: false));
            }
          })
          .catchError((Object e) {
            if (e is ApiException && e.isUnauthorized) unauthorized = true;
          })
          .whenComplete(() {
            if (--pending == 0 && !done.isCompleted) {
              done.complete((ok: null, unauthorized: unauthorized));
            }
          });
    }
    return done.future;
  }

  /// `POST /api/pair`：code 为 6 位 PIN 或二维码一次性码；[fingerprint] 为硬件指纹
  /// （01 §3.4，取不到时不发）。
  Future<PairResult> pair({
    required String code,
    required String deviceName,
    required String deviceId,
    String? fingerprint,
  }) async {
    final res = await _send(
      'POST',
      '/api/pair',
      body: {
        'code': code,
        'deviceName': deviceName,
        'deviceId': deviceId,
        'fingerprint': ?fingerprint,
      },
    );
    return PairResult.fromJson(_json(res));
  }

  /// `GET /api/shares`
  Future<List<Share>> shares() async {
    final res = await _send('GET', '/api/shares');
    final items = (_json(res)['items'] as List?) ?? const [];
    return items
        .map((e) => Share.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// `GET /api/list`；传 [etag] 且服务端返回 304 时结果为 null（列表未变）。
  Future<ListPage?> list(
    String share,
    String path, {
    int offset = 0,
    int limit = 200,
    String? etag,
  }) async {
    final res = await _send(
      'GET',
      '/api/list',
      query: {
        'share': share,
        'path': path,
        'offset': '$offset',
        'limit': '$limit',
      },
      headers: {'If-None-Match': ?etag},
    );
    if (res.statusCode == 304) return null;
    return ListPage.fromJson(_json(res), etag: res.headers['etag']);
  }

  /// 播放器直接使用的文件 URL（`?t=` 仅 /api/file 等白名单接口有效，01 §3.3）。
  Uri fileUrl(String share, String path) =>
      mediaUrl('/api/file', {'share': share, 'path': path});

  /// 缩略图 / 预览图 URL（`?t=` 白名单接口）；[width] 为 160/320/640（预览 1280/1920/2560）。
  /// [ver] 为缓存版本（[FileItem.thumbVer]，03 §4.5），null 时不带。
  Uri thumbUrl(String share, String path, int width, {String? ver}) => mediaUrl(
    '/api/thumb',
    {'share': share, 'path': path, 'w': '$width', 'ver': ?ver},
  );

  /// `GET /api/next`：下一集，无则 null（03 §4.6）。
  Future<PathItem?> next(String share, String path) async {
    final res = await _send(
      'GET',
      '/api/next',
      query: {'share': share, 'path': path},
    );
    final item = _json(res)['item'];
    return item is Map ? PathItem.fromJson(item.cast<String, dynamic>()) : null;
  }

  /// `GET /api/subtitles`：同目录外挂字幕，按 exact/episode/season 排列（03 §4.7）。
  Future<List<SubtitleInfo>> subtitles(String share, String path) async {
    final res = await _send(
      'GET',
      '/api/subtitles',
      query: {'share': share, 'path': path},
    );
    final items = (_json(res)['items'] as List?) ?? const [];
    return items
        .map((e) => SubtitleInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// `POST /api/progress`（秒）。
  Future<void> reportProgress(
    String share,
    String path, {
    required Duration position,
    required Duration duration,
  }) async {
    await _send(
      'POST',
      '/api/progress',
      body: {
        'share': share,
        'path': path,
        'position': position.inMilliseconds / 1000,
        'duration': duration.inMilliseconds / 1000,
      },
    );
  }

  /// `GET /api/continue`：继续观看（家庭共享进度，03 §4.8）。
  Future<List<ContinueItem>> continueWatching() async {
    final res = await _send('GET', '/api/continue');
    final items = (_json(res)['items'] as List?) ?? const [];
    return items
        .map((e) => ContinueItem.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// `DELETE /api/continue?share=&path=`：从本设备继续观看列表移除一条。
  Future<void> removeContinue(String share, String path) async {
    await _send(
      'DELETE',
      '/api/continue',
      query: {'share': share, 'path': path},
    );
  }

  /// `DELETE /api/continue`：清空本设备继续观看列表。
  Future<void> clearContinue() async {
    await _send('DELETE', '/api/continue');
  }

  /// `POST /api/delete`：移入电脑回收站（需 modify 权限，03 §4.10）。
  /// 全部成功返回空列表；部分失败返回失败条目。
  Future<List<({String path, String code, String message})>> deleteFiles(
    String share,
    List<String> paths,
  ) async {
    final res = await _send(
      'POST',
      '/api/delete',
      body: {'share': share, 'paths': paths},
    );
    if (res.statusCode == 204 || res.bodyBytes.isEmpty) return const [];
    final failed = (_json(res)['failed'] as List?) ?? const [];
    return [
      for (final f in failed.cast<Map>())
        (
          path: f['path'] as String? ?? '',
          code: f['code'] as String? ?? '',
          message: f['message'] as String? ?? '删除失败',
        ),
    ];
  }

  /// `GET /api/download` 整文件读入内存（用于保存图片；需共享的下载权限）。
  Future<Uint8List> download(String share, String path) async {
    final res = await _send(
      'GET',
      '/api/download',
      query: {'share': share, 'path': path},
      timeout: const Duration(seconds: 60),
    );
    return res.bodyBytes;
  }

  /// 预取文件开头 [bytes] 字节并丢弃（05 §4.4：唤醒电脑硬盘、进系统缓存）。失败静默。
  Future<void> prefetch(
    String share,
    String path, {
    int bytes = 8 * 1024 * 1024,
  }) async {
    final req = http.Request(
      'GET',
      _uri('/api/file', {'share': share, 'path': path}),
    );
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    final v = vault;
    if (v != null) req.headers['X-Vault'] = v.session;
    req.headers['Range'] = 'bytes=0-${bytes - 1}';
    try {
      final res = await _http.send(req).timeout(timeout);
      await res.stream.drain<void>().timeout(const Duration(seconds: 60));
    } on Object {
      // 预取只是优化
    }
  }

  /// [idle] 非空时（仅用于 [bytes] 上传）为空闲超时：请求体分段发送，
  /// 超过 [idle] 没有发出新的一段、也没收到响应才算超时（低速链路不因整块耗时长而失败）。
  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Object? body,
    List<int>? bytes,
    Duration? timeout,
    Duration? idle,
  }) async {
    final url = _uri(path, query);
    final http.BaseRequest req;
    _Watchdog? dog;
    if (bytes != null && idle != null) {
      final w = dog = _Watchdog(idle);
      req = _ChunkedRequest(method, url, bytes, w.kick, w.expired);
    } else {
      final r = http.Request(method, url);
      if (bytes != null) {
        r.bodyBytes = bytes;
      } else if (body != null) {
        r.headers['Content-Type'] = 'application/json';
        r.body = jsonEncode(body);
      }
      req = r;
    }
    if (bytes != null) req.headers['Content-Type'] = 'application/octet-stream';
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    final v = vault;
    if (v != null) req.headers['X-Vault'] = v.session;
    if (headers != null) req.headers.addAll(headers);
    final http.Response res;
    try {
      if (dog != null) {
        res = await dog.guard(() async {
          final streamed = await _http.send(req);
          dog!.kick();
          return http.Response.fromStream(streamed);
        });
      } else {
        final streamed = await _http.send(req).timeout(timeout ?? this.timeout);
        res = await http.Response.fromStream(streamed)
            .timeout(timeout ?? this.timeout);
      }
    } on TimeoutException {
      throw const NetworkException('连接超时，请确认电脑已开机且在同一网络');
    } on SocketException {
      throw const NetworkException();
    } on http.ClientException {
      throw const NetworkException();
    }
    if (res.statusCode >= 400) {
      final e = parseError(res);
      if (e.isUnauthorized && token != null) onUnauthorized?.call();
      if (res.statusCode == 404 && isVaultShare(query?['share'])) {
        onVaultLost?.call();
      }
      throw e;
    }
    return res;
  }

  static Map<String, dynamic> _json(http.Response res) {
    try {
      return (jsonDecode(utf8.decode(res.bodyBytes)) as Map)
          .cast<String, dynamic>();
    } on Object {
      throw ApiException(res.statusCode, 'BAD_RESPONSE', '服务器返回了无法识别的数据');
    }
  }

  /// 把错误响应转为 [ApiException]；非统一格式时用通用文案。
  static ApiException parseError(http.Response res) {
    try {
      final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map;
      final err = body['error'];
      if (err is Map && err['code'] is String) {
        return ApiException(
          res.statusCode,
          err['code'] as String,
          (err['message'] as String?) ?? '请求失败（${res.statusCode}）',
          offset: (body['offset'] as num?)?.toInt(),
        );
      }
    } on Object {
      // 落到下方通用错误
    }
    return ApiException(
      res.statusCode,
      'HTTP_${res.statusCode}',
      '请求失败（${res.statusCode}）',
    );
  }

  void close() => _http.close();

  /// 需直链的媒体 URL：附 `?t=`；仅对已解锁片库内的 file/download/thumb 附 `?v=`（04 §5），
  /// 普通共享的直链不带会话。
  Uri mediaUrl(String apiPath, Map<String, String> query) => _uri(apiPath, {
    ...query,
    't': ?token,
    if (vaultUrlPaths.contains(apiPath) && isVaultShare(query['share']))
      'v': ?vault?.session,
  });

  /// 允许 `?v=` 的接口（与服务端白名单一致，不含 APK 下载）。
  static const vaultUrlPaths = {'/api/file', '/api/download', '/api/thumb'};

  /// [shareId] 是否为当前已解锁的加密片库：其内容不得写入任何本地持久缓存（04 §8）。
  bool isVaultShare(String? shareId) =>
      shareId != null && (vault?.shareIds.contains(shareId) ?? false);

  /// `POST /api/vault/unlock`：始终 200；密码不对时 session 为 null。
  Future<({String? session, List<Share> shares})> unlockVault(
    String password,
  ) async {
    final res = await _send(
      'POST',
      '/api/vault/unlock',
      body: {'password': password},
    );
    final j = _json(res);
    final items = (j['shares'] as List?) ?? const [];
    return (
      session: j['session'] as String?,
      shares: items
          .map((e) => Share.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
    );
  }

  /// `POST /api/vault/lock`：销毁服务端会话。
  Future<void> lockVault(String session) async {
    await _send('POST', '/api/vault/lock', headers: {'X-Vault': session});
  }

  // ---- 手机文件夹同步（08 §6；仅 Bearer，不走 ?t=） ----

  /// 服务端要全量读文件算 sha256 的同步请求（init / commit / verify）的超时。
  static const syncHashTimeout = Duration(minutes: 10);

  /// `POST /api/sync/init`：秒传时 [SyncInit.receipt] 非空，否则返回会话与偏移。
  Future<SyncInit> syncInit({
    required String share,
    required String path,
    required String src,
    required int size,
    required String sha256,
    required int mtime,
  }) async {
    final res = await _send(
      'POST',
      '/api/sync/init',
      // 服务端可能要全量读取同名文件算 sha256（08 §6.1 第 5 步），与 commit / verify 一致
      timeout: syncHashTimeout,
      body: {
        'share': share,
        'path': path,
        'src': src,
        'size': size,
        'sha256': sha256,
        'mtime': mtime,
      },
    );
    return SyncInit.fromJson(_json(res));
  }

  /// `PUT /api/sync/upload/{id}?offset=n`，返回服务端新的已收字节。
  /// 偏移不一致时抛 `409 OFFSET_MISMATCH`（[ApiException.offset] 为服务端已收字节）。
  /// 超时按“空闲”计：[idle] 内没有发送进展才算超时（08 §6.2）。
  Future<int> syncPut(
    String uploadId,
    int offset,
    List<int> bytes, {
    Duration idle = const Duration(seconds: 60),
  }) async {
    final res = await _send(
      'PUT',
      '/api/sync/upload/${Uri.encodeComponent(uploadId)}',
      query: {'offset': '$offset'},
      bytes: bytes,
      idle: idle,
    );
    return (_json(res)['offset'] as num).toInt();
  }

  /// `HEAD /api/sync/upload/{id}`：续传位置（响应头 `Upload-Offset`）；会话不存在 404。
  Future<int> syncOffset(String uploadId) async {
    final res = await _send(
      'HEAD',
      '/api/sync/upload/${Uri.encodeComponent(uploadId)}',
    );
    final v = int.tryParse(res.headers['upload-offset'] ?? '');
    if (v == null) {
      throw ApiException(res.statusCode, 'BAD_RESPONSE', '服务器返回了无法识别的数据');
    }
    return v;
  }

  /// `DELETE /api/sync/upload/{id}`（08 §6.4a）：放弃该会话，释放服务端名额与空间占用。
  /// 会话不存在也成功（幂等）；失败抛出，调用方可忽略（服务端会过期清理）。
  Future<void> syncCancel(String uploadId) async {
    await _send('DELETE', '/api/sync/upload/${Uri.encodeComponent(uploadId)}');
  }

  /// `POST /api/sync/upload/{id}/commit`：服务端全量校验后落地，返回回执。
  Future<SyncReceipt> syncCommit(String uploadId) async {
    final res = await _send(
      'POST',
      '/api/sync/upload/${Uri.encodeComponent(uploadId)}/commit',
      timeout: syncHashTimeout, // 服务端全量 sha256，大文件较慢
    );
    final r = _json(res)['receipt'];
    if (r is! Map) {
      throw ApiException(res.statusCode, 'BAD_RESPONSE', '服务器返回了无法识别的数据');
    }
    return SyncReceipt.fromJson(r.cast<String, dynamic>());
  }

  /// `POST /api/sync/verify`（08 §6.5）：服务端从磁盘全量重读计算 sha256，与记录及请求的
  /// [size] / [sha256] 三方比较。返回各条 `(itemId, status)`；服务端不回传哈希，`ok` 即表示
  /// 电脑磁盘上的内容与本次请求的大小、哈希一致。
  Future<List<({int itemId, String status})>> syncVerify(
    String share,
    List<({int itemId, int size, String sha256})> items,
  ) async {
    final res = await _send(
      'POST',
      '/api/sync/verify',
      body: {
        'share': share,
        'items': [
          for (final i in items)
            {'itemId': i.itemId, 'size': i.size, 'sha256': i.sha256},
        ],
      },
      timeout: syncHashTimeout, // 服务端全量 sha256，大文件较慢
    );
    final list = _json(res)['items'];
    if (list is! List) {
      throw ApiException(res.statusCode, 'BAD_RESPONSE', '服务器返回了无法识别的数据');
    }
    return [
      for (final e in list)
        if (e is Map && e['itemId'] is num && e['status'] is String)
          (itemId: (e['itemId'] as num).toInt(), status: e['status'] as String),
    ];
  }

  /// `GET /api/download` 的流式响应（取回大文件用，不整文件读入内存）。
  /// 状态码 ≥ 400 抛 [ApiException]（401 先回调 [onUnauthorized]）；连接、读取错误抛 [NetworkException]。
  /// 正文有空闲超时：超过 [idle] 没有收到数据（且读取方未暂停）→ 断开连接，流以 [NetworkException] 结束。
  Future<http.StreamedResponse> openDownload(
    String share,
    String path, {
    Duration idle = const Duration(seconds: 60),
  }) async {
    final req = http.Request(
      'GET',
      _uri('/api/download', {'share': share, 'path': path}),
    );
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    final http.StreamedResponse res;
    try {
      res = await _http.send(req).timeout(timeout);
    } on TimeoutException {
      throw const NetworkException('连接超时，请确认电脑已开机且在同一网络');
    } on SocketException {
      throw const NetworkException();
    } on http.ClientException {
      throw const NetworkException();
    }
    final body = _idleGuard(res.stream, idle);
    if (res.statusCode >= 400) {
      final List<int> bytes;
      try {
        bytes = await http.ByteStream(body).toBytes();
      } on NetworkException {
        rethrow;
      } on Object {
        throw const NetworkException();
      }
      final e = parseError(
        http.Response.bytes(bytes, res.statusCode, headers: res.headers),
      );
      if (e.isUnauthorized && token != null) onUnauthorized?.call();
      throw e;
    }
    return http.StreamedResponse(
      http.ByteStream(body),
      res.statusCode,
      contentLength: res.contentLength,
      request: res.request,
      headers: res.headers,
      isRedirect: res.isRedirect,
      persistentConnection: res.persistentConnection,
      reasonPhrase: res.reasonPhrase,
    );
  }

  /// 给响应正文加空闲超时，并把读取错误统一为 [NetworkException]；超时或出错时取消原始流（断开连接）。
  static Stream<List<int>> _idleGuard(Stream<List<int>> src, Duration idle) {
    late final StreamController<List<int>> out;
    StreamSubscription<List<int>>? sub;
    Timer? timer;
    void fail(Object e) {
      timer?.cancel();
      final s = sub;
      sub = null;
      s?.cancel();
      if (!out.isClosed) {
        out
          ..addError(e)
          ..close();
      }
    }

    void arm() {
      timer?.cancel();
      timer = Timer(
        idle,
        () => fail(const NetworkException('下载长时间没有收到数据，已中断')),
      );
    }

    out = StreamController<List<int>>(
      onListen: () {
        arm();
        sub = src.listen(
          (data) {
            arm();
            out.add(data);
          },
          onError: (Object e) =>
              fail(e is NetworkException ? e : const NetworkException()),
          onDone: () {
            timer?.cancel();
            sub = null;
            out.close();
          },
          cancelOnError: true,
        );
      },
      onPause: () {
        timer?.cancel(); // 读取方（写手机存储）暂停时不计空闲
        sub?.pause();
      },
      onResume: () {
        arm();
        sub?.resume();
      },
      onCancel: () {
        timer?.cancel();
        final s = sub;
        sub = null;
        return s?.cancel();
      },
    );
    return out.stream;
  }

  /// `GET /api/sync/manifest`：本设备在该片库的同步记录（按 itemId 升序分页）。
  Future<({List<SyncManifestItem> items, int? next})> syncManifest(
    String share, {
    String? src,
    int after = 0,
    int limit = 500,
  }) async {
    final res = await _send(
      'GET',
      '/api/sync/manifest',
      query: {
        'share': share,
        'src': ?src,
        'after': '$after',
        'limit': '$limit',
      },
    );
    final j = _json(res);
    return (
      items: [
        for (final e in (j['items'] as List?) ?? const [])
          SyncManifestItem.fromJson((e as Map).cast<String, dynamic>()),
      ],
      next: (j['next'] as num?)?.toInt(),
    );
  }
}

/// commit 回执（08 §2）：[path] 为片库内落地路径（含设备目录）。
class SyncReceipt {
  const SyncReceipt({
    required this.itemId,
    required this.path,
    required this.size,
    required this.sha256,
  });

  factory SyncReceipt.fromJson(Map<String, dynamic> j) => SyncReceipt(
    itemId: (j['itemId'] as num).toInt(),
    path: j['path'] as String? ?? '',
    size: (j['size'] as num).toInt(),
    sha256: j['sha256'] as String? ?? '',
  );

  final int itemId;
  final String path;
  final int size;
  final String sha256;
}

/// `POST /api/sync/init` 结果：[receipt] 非空为秒传，否则 [uploadId] + [offset]。
class SyncInit {
  const SyncInit({this.receipt, this.uploadId, this.offset = 0});

  factory SyncInit.fromJson(Map<String, dynamic> j) {
    final r = j['receipt'];
    return SyncInit(
      receipt: j['exists'] == true && r is Map
          ? SyncReceipt.fromJson(r.cast<String, dynamic>())
          : null,
      uploadId: j['uploadId'] as String?,
      offset: (j['offset'] as num?)?.toInt() ?? 0,
    );
  }

  final SyncReceipt? receipt;
  final String? uploadId;
  final int offset;
}

/// manifest 条目（08 §6.6）。
class SyncManifestItem {
  const SyncManifestItem({
    required this.itemId,
    required this.src,
    required this.path,
    required this.size,
    required this.sha256,
  });

  factory SyncManifestItem.fromJson(Map<String, dynamic> j) => SyncManifestItem(
    itemId: (j['itemId'] as num).toInt(),
    src: j['src'] as String? ?? '',
    path: j['path'] as String? ?? '',
    size: (j['size'] as num).toInt(),
    sha256: j['sha256'] as String? ?? '',
  );

  final int itemId;
  final String src;
  final String path;
  final int size;
  final String sha256;
}

/// 加密片库解锁会话与其解锁的 shareId。
class VaultAccess {
  const VaultAccess(this.session, this.shareIds);
  final String session;
  final Set<String> shareIds;
}

/// 空闲超时：[kick] 表示有进展；超过 [idle] 没有进展时 [guard] 以 [TimeoutException] 结束。
class _Watchdog {
  _Watchdog(this.idle);

  final Duration idle;
  final _expired = Completer<void>();
  Timer? _timer;

  /// 超时或 [guard] 结束时完成（用作请求的中止信号）。
  Future<void> get expired => _expired.future;

  void kick() {
    _timer?.cancel();
    if (_expired.isCompleted) return;
    _timer = Timer(idle, () {
      if (!_expired.isCompleted) _expired.complete();
    });
  }

  Future<T> guard<T>(Future<T> Function() body) async {
    kick();
    try {
      final run = body();
      final done = await Future.any<Object?>([
        run.then((v) => (v,)),
        _expired.future,
      ]);
      if (done is (T,)) return done.$1;
      run.ignore(); // 请求已由 abortTrigger 中止，结果丢弃
      throw TimeoutException('上传无进展', idle);
    } finally {
      _timer?.cancel();
      if (!_expired.isCompleted) _expired.complete();
    }
  }
}

/// 请求体按 64 KiB 分段按需产出（受连接背压），每产出一段回调 [onProgress]；
/// [abortTrigger] 完成时中止请求（空闲超时）。
class _ChunkedRequest extends http.BaseRequest with http.Abortable {
  _ChunkedRequest(
    super.method,
    super.url,
    this._bytes,
    this._onProgress,
    this.abortTrigger,
  ) {
    contentLength = _bytes.length;
  }

  final List<int> _bytes;
  final void Function() _onProgress;

  @override
  final Future<void>? abortTrigger;

  static const _piece = 64 << 10;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_pieces());
  }

  Stream<List<int>> _pieces() async* {
    for (var i = 0; i < _bytes.length; i += _piece) {
      _onProgress();
      yield _bytes.sublist(i, min(i + _piece, _bytes.length));
    }
    _onProgress();
  }
}
