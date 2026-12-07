import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_scan.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 手机文件夹同步 P2（08 §11.2 A2、A8–A12 与 P2 范围内的上传 / 错误码 / 对账）。
void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late Directory folder;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;
  late List<String> hashed;

  /// 文件 mtime 统一设为 [t0]，时钟从 t0 + 1 小时开始（已满足“最后修改超过 60 秒”）。
  final t0 = DateTime(2026, 1, 1);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_');
    folder = Directory('${tmp.path}/Camera')..createSync();
    db = await SyncDb.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    srv = FakeSyncServer();
    client = LfbClient(
      host: 'h',
      port: 1,
      token: 't',
      serverId: 'srv',
      httpClient: srv.client,
    );
    now = t0.add(const Duration(hours: 1));
    hashed = [];
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  File write(String rel, List<int> bytes, {DateTime? mtime}) {
    final f = File('${folder.path}/$rel')..createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    f.setLastModifiedSync(mtime ?? t0);
    return f;
  }

  Future<String> hasher(String path) async {
    hashed.add(path.substring(folder.path.length + 1));
    return sha256.convert(await File(path).readAsBytes()).toString();
  }

  SyncEngine engine({int chunk = 4}) => SyncEngine(
    db: db,
    client: client,
    clock: () => now,
    hasher: hasher,
    chunkSize: chunk,
  );

  Future<SyncTask> addTask() async {
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: folder.path,
      folderName: 'Camera',
      now: 0,
    );
    return (await db.task(id))!;
  }

  /// 两次扫描间隔 61 秒：稳定的文件进入 pending。
  Future<void> settle(SyncEngine e, SyncTask t) async {
    await e.scanner.scan(t);
    now = now.add(const Duration(seconds: 61));
    await e.scanner.scan(t);
  }

  Future<SyncFile> fileOf(SyncTask t, String rel) async =>
      (await db.file(t.id, rel))!;

  group('扫描（08 §9.2）', () {
    test('A8 跳过规则：隐藏段、临时扩展名、.aria2 伴随文件', () {
      bool skip(String rel, [Set<String> sib = const {}]) =>
          shouldSkip(rel, sib);
      expect(skip('.pending-123-IMG.jpg'), isTrue);
      expect(skip('.trashed-1700000000-IMG.jpg'), isTrue);
      expect(skip('.thumbnails/a.jpg'), isTrue);
      expect(skip('a/.hidden/b.jpg'), isTrue);
      expect(skip('.nomedia'), isTrue);
      for (final ext in [
        'tmp',
        'PART',
        'crdownload',
        'download',
        'downloading',
        'partial',
        '!qB',
        'td',
        'aria2',
      ]) {
        expect(skip('x.$ext'), isTrue, reason: ext);
      }
      expect(skip('movie.mp4', {'movie.mp4', 'movie.mp4.aria2'}), isTrue);
      expect(skip('IMG_0001.jpg', {'img_0001.jpg'}), isFalse);
      expect(skip('2026/IMG_0001.jpg'), isFalse);
    });

    test('A8 遍历：.nomedia 不影响同目录其他文件，空目录不同步', () async {
      write('a.jpg', [1]);
      write('.nomedia', []);
      write('.thumbnails/t.jpg', [1]);
      write('.pending-1-b.jpg', [1]);
      write('dl/c.mp4', [1]);
      write('dl/c.mp4.aria2', [1]);
      write('dl/d.part', [1]);
      write('sub/2026/e.jpg', [1]);
      Directory('${folder.path}/empty').createSync();
      final rels = (await listLocalFiles(folder.path)).map((f) => f.rel);
      expect(rels.toSet(), {'a.jpg', 'sub/2026/e.jpg'});
    });

    test('文件夹不存在时报错，不当作“全部文件已消失”', () async {
      final t = await addTask();
      write('a.jpg', [1]);
      final e = engine();
      await settle(e, t);
      folder.renameSync('${tmp.path}/gone');
      final r = await e.run(t);
      expect(r.stop, SyncStop.task);
      expect(await db.file(t.id, 'a.jpg'), isNotNull);
    });

    test('A9 稳定性门槛：大小持续变化的文件不入队', () async {
      final t = await addTask();
      final e = engine();
      final f = write('rec.mp4', [1]);
      for (var i = 0; i < 4; i++) {
        await e.scanner.scan(t);
        expect((await fileOf(t, 'rec.mp4')).state, SyncState.observing);
        f.writeAsBytesSync([1, for (var j = 0; j <= i; j++) 2]);
        f.setLastModifiedSync(t0);
        now = now.add(const Duration(seconds: 61));
      }
      await e.scanner.scan(t);
      expect((await fileOf(t, 'rec.mp4')).state, SyncState.observing);
      expect(hashed, isEmpty);
      // 不再变化，再过 60 秒才入队
      now = now.add(const Duration(seconds: 61));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'rec.mp4')).state, SyncState.pending);
    });

    test('A9 稳定性门槛：两次扫描间隔不足 60 秒、或最后修改不满 60 秒都不入队', () async {
      final t = await addTask();
      final e = engine();
      write('old.jpg', [1]);
      // 最后修改时间比首次扫描晚 40 秒（如刚写完、或时间不准）
      write('fresh.jpg', [2], mtime: now.add(const Duration(seconds: 40)));
      await e.scanner.scan(t);
      now = now.add(const Duration(seconds: 30));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'old.jpg')).state, SyncState.observing);
      now = now.add(const Duration(seconds: 31));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'old.jpg')).state, SyncState.pending);
      // 两次扫描已间隔 61 秒，但距最后修改只有 21 秒
      expect((await fileOf(t, 'fresh.jpg')).state, SyncState.observing);
      now = now.add(const Duration(seconds: 40));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'fresh.jpg')).state, SyncState.pending);
    });

    test('A10 增量：size+mtime 不变不重算 sha256；变化后重新观察并重算', () async {
      final t = await addTask();
      final e = engine();
      final f = write('a.jpg', [1, 2, 3]);
      write('b.jpg', [4]);
      await settle(e, t);
      expect(hashed..sort(), ['a.jpg', 'b.jpg']);
      hashed.clear();
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(minutes: 5));
        await e.scanner.scan(t);
      }
      expect(hashed, isEmpty);
      f.setLastModifiedSync(t0.add(const Duration(minutes: 1)));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.observing);
      now = now.add(const Duration(seconds: 61));
      await e.scanner.scan(t);
      expect(hashed, ['a.jpg']);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('手机上已消失的文件删除本地记录', () async {
      final t = await addTask();
      final e = engine();
      write('a.jpg', [1]).deleteSync(); // 测试准备：仅在临时目录
      write('b.jpg', [1]);
      await e.scanner.scan(t);
      expect(await db.file(t.id, 'b.jpg'), isNotNull);
      File('${folder.path}/b.jpg').deleteSync();
      await e.scanner.scan(t);
      expect(await db.file(t.id, 'b.jpg'), isNull);
    });

    test('文件夹名合法化（08 §5.2）', () {
      expect(legalFolderName('Camera'), 'Camera');
      expect(legalFolderName('a:b?c'), 'a_b_c');
      expect(legalFolderName('.hidden'), 'hidden');
      expect(legalFolderName('Name. '), 'Name');
      expect(legalFolderName('CON'), '_CON');
      expect(legalFolderName('...'), '手机');
      expect(legalFolderName('desktop.ini'), '手机');
    });
  });

  group('上传（08 §6、§9.4）', () {
    test('分块上传、commit 回执 → 保留（终态），客户端路径为 <文件夹名>/<相对路径>', () async {
      final t = await addTask();
      final e = engine();
      write('2026/a.jpg', [for (var i = 0; i < 10; i++) i]);
      await settle(e, t);
      final r = await e.run(t);
      expect(r.uploaded, 1);
      expect(srv.initPaths, ['Camera/2026/a.jpg']);
      expect(srv.initBodies.single['src'], '${folder.path}/2026/a.jpg');
      expect(srv.log.where((l) => l.startsWith('PUT')).length, 3); // 4+4+2
      expect(srv.landed('测试手机/Camera/2026/a.jpg'), [
        for (var i = 0; i < 10; i++) i,
      ]);
      final f = await fileOf(t, '2026/a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, isNull);
      expect(f.itemId, 1);
      expect(f.remotePath, '测试手机/Camera/2026/a.jpg');
      expect(f.uploadId, isNull);
      expect((await db.counts(t.id)).done, 1);
    });

    test('0 字节文件：init 后直接 commit', () async {
      final t = await addTask();
      final e = engine();
      write('empty.txt', []);
      await settle(e, t);
      await e.run(t);
      expect(srv.log.where((l) => l.startsWith('PUT')), isEmpty);
      expect((await fileOf(t, 'empty.txt')).state, SyncState.kept);
    });

    test('秒传：服务端已有同内容 → init exists，不 PUT', () async {
      final t = await addTask();
      final e = engine();
      final bytes = [9, 9, 9];
      srv.items.add(
        FakeItem(
          itemId: 7,
          src: '/old',
          path: '测试手机/Camera/old.jpg',
          bytes: bytes,
          sha256: sha256.convert(bytes).toString(),
        ),
      );
      write('new.jpg', bytes);
      await settle(e, t);
      await e.run(t);
      expect(
        srv.log.where((l) => !l.startsWith('POST /api/sync/init')),
        isEmpty,
      );
      final f = await fileOf(t, 'new.jpg');
      expect(f.state, SyncState.kept);
      expect(f.itemId, 7);
      expect(f.remotePath, '测试手机/Camera/old.jpg');
    });

    test('A11 队列按 (mtime 升序, 路径)：最旧的先传', () async {
      final t = await addTask();
      final e = engine();
      write('c.jpg', [3], mtime: t0.add(const Duration(minutes: 3)));
      write('a.jpg', [1], mtime: t0.add(const Duration(minutes: 2)));
      write('z.jpg', [26], mtime: t0);
      write('b.jpg', [2], mtime: t0.add(const Duration(minutes: 2)));
      await settle(e, t);
      await e.run(t);
      expect(srv.initPaths, [
        'Camera/z.jpg',
        'Camera/a.jpg',
        'Camera/b.jpg',
        'Camera/c.jpg',
      ]);
    });

    test('A11 正在上传的文件不被新出现的更旧文件打断：停止后续传优先', () async {
      final t = await addTask();
      final e = engine();
      write('big.mp4', [for (var i = 0; i < 12; i++) i]);
      await settle(e, t);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT') puts++;
        return null;
      };
      // 第一次运行在第 1 块后停止
      await e.run(t, shouldStop: () => puts >= 1);
      final mid = await fileOf(t, 'big.mp4');
      expect(mid.state, SyncState.uploading);
      expect(mid.uploadOffset, 4);
      // 出现一个 mtime 更早的新文件，并已稳定
      write('older.jpg', [1], mtime: t0.subtract(const Duration(days: 1)));
      await settle(e, t);
      srv.intercept = null;
      await e.run(t);
      expect(srv.initPaths, ['Camera/big.mp4', 'Camera/older.jpg']);
      expect(
        srv.log.where((l) => l.startsWith('HEAD')).length,
        1,
        reason: '续传前先查会话偏移',
      );
      expect(srv.landed('测试手机/Camera/big.mp4')!.length, 12);
    });

    test('offset 不匹配：按服务端返回的 offset 继续，内容完整', () async {
      final t = await addTask();
      final e = engine();
      final bytes = [for (var i = 0; i < 10; i++) i];
      write('a.bin', bytes);
      await settle(e, t);
      // 服务端已收 6 字节（上次响应丢失），本地记录仍是 0
      await db.updateFile(t.id, 'a.bin', {
        'state': SyncState.uploading,
        'upload_id': 'u-old',
        'upload_offset': 0,
      });
      srv.sessions['u-old'] = FakeSession(
        path: '测试手机/Camera/a.bin',
        src: 's',
        size: 10,
        sha256: sha256.convert(bytes).toString(),
      )..received.addAll(bytes.take(6));
      // HEAD 返回过期的 0（模拟），PUT offset=0 → 409 offset=6
      srv.intercept = (req) => req.method == 'HEAD'
          ? http.Response('', 200, headers: {'upload-offset': '0'})
          : null;
      await e.run(t);
      expect(srv.log, contains('PUT /api/sync/upload/u-old'));
      expect(srv.landed('测试手机/Camera/a.bin'), bytes);
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
    });

    test('commit 时会话已不存在（404）→ 重新 init，命中秒传', () async {
      final t = await addTask();
      final e = engine();
      final bytes = [1, 2, 3];
      write('a.jpg', bytes);
      await settle(e, t);
      // 第一次 commit 实际已落地，但响应丢失后重发得到 404（会话已删）
      var commits = 0;
      srv.intercept = (req) {
        if (req.url.path.endsWith('/commit') && commits++ == 0) {
          final id = req.url.pathSegments[req.url.pathSegments.length - 2];
          final s = srv.sessions.remove(id)!;
          srv.items.add(
            FakeItem(
              itemId: 1,
              src: s.src,
              path: s.path,
              bytes: s.received,
              sha256: s.sha256,
            ),
          );
          return FakeSyncServer.error(404, 'NOT_FOUND');
        }
        return null;
      };
      await e.run(t);
      expect(srv.initPaths.length, 2);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.itemId, 1);
      expect(srv.items.length, 1, reason: '不产生第二份');
    });
  });

  group('错误码（08 §5.1、§6.7、§9.4）', () {
    Future<(SyncTask, SyncEngine)> ready() async {
      final t = await addTask();
      final e = engine();
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      return (t, e);
    }

    void failInit(int status, String code) => srv.intercept = (req) =>
        req.url.path == '/api/sync/init'
        ? FakeSyncServer.error(status, code)
        : null;

    test('BAD_NAME → 保留在手机上，原因“电脑不支持的文件名”，不再重试', () async {
      final (t, e) = await ready();
      failInit(400, 'BAD_NAME');
      final r = await e.run(t);
      expect(r.stop, SyncStop.none);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, '电脑不支持的文件名');
      srv.log.clear();
      await e.run(t);
      expect(srv.log, isEmpty);
      expect((await db.counts(t.id)).problems, 1);
    });

    for (final (status, code, reason) in [
      (507, 'INSUFFICIENT_STORAGE', '电脑硬盘空间不足'),
      (404, 'NOT_FOUND', '电脑上的片库不可用'),
      (403, 'FORBIDDEN', '电脑已关闭上传权限'),
    ]) {
      test('$status $code → 暂停任务，文件留在 pending', () async {
        final (t, e) = await ready();
        failInit(status, code);
        final r = await e.run(t);
        expect(r.stop, SyncStop.paused);
        final task = (await db.task(t.id))!;
        expect(task.paused, isTrue);
        expect(task.pauseReason, reason);
        expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
        srv.log.clear();
        expect((await e.run(task)).stop, SyncStop.paused);
        expect(srv.log, isEmpty, reason: '暂停后不再请求');
      });
    }

    test('503 SHARE_OFFLINE → 本次停止（不暂停），文件 pending', () async {
      final (t, e) = await ready();
      failInit(503, 'SHARE_OFFLINE');
      final r = await e.run(t);
      expect(r.stop, SyncStop.task);
      expect((await db.task(t.id))!.paused, isFalse);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('422 CHECKSUM_MISMATCH → error，会话清空，用户重试回到 pending', () async {
      final (t, e) = await ready();
      srv.intercept = (req) => req.url.path.endsWith('/commit')
          ? FakeSyncServer.error(422, 'CHECKSUM_MISMATCH')
          : null;
      await e.run(t);
      var f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.error);
      expect(f.uploadId, isNull);
      expect(f.lastError, '文件校验不一致');
      await db.requeue(t.id, 'a.jpg');
      f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.pending);
    });

    test('网络错误 → pending + 退避 + 重连；连续 5 次转 error', () async {
      final (t, e) = await ready();
      var pings = 0;
      srv.intercept = (req) {
        if (req.url.path == '/api/ping') {
          pings++;
          return null;
        }
        throw http.ClientException('down');
      };
      var r = await e.run(t);
      expect(pings, greaterThan(0), reason: '沿用 LfbClient.reconnect');
      var f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.pending);
      expect(f.errors, 1);
      expect(f.nextRetryAt, greaterThan(now.millisecondsSinceEpoch));
      // 退避未到：不重试
      srv.log.clear();
      r = await e.run(t);
      expect(srv.log.where((l) => l.contains('/sync/')), isEmpty);
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(minutes: 10));
        r = await e.run(t);
      }
      f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.error);
      expect(f.errors, 5);
      expect(r.stop, SyncStop.none);
      // error 退避到期后自动回到 pending 并上传成功
      srv.intercept = null;
      now = now.add(const Duration(hours: 1));
      await e.run(t);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
    });

    test('电脑不可达（重连失败）→ 本次停止', () async {
      final (t, e) = await ready();
      srv.intercept = (req) => throw http.ClientException('down');
      final r = await e.run(t);
      expect(r.stop, SyncStop.task);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('回执与本地 sha256 不一致 → error（不当作已上传）', () async {
      final (t, e) = await ready();
      srv.intercept = (req) => req.url.path == '/api/sync/init'
          ? FakeSyncServer.json({
              'exists': true,
              'receipt': {
                'itemId': 1,
                'path': 'x',
                'size': 3,
                'sha256': '0' * 64,
                'mtime': 0,
              },
            })
          : null;
      await e.run(t);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.error);
      expect(f.itemId, isNull);
    });

    test('serverId 不符 → 不上传', () async {
      final t = await addTask();
      final other = SyncEngine(
        db: db,
        client: LfbClient(
          host: 'h',
          port: 1,
          token: 't',
          serverId: 'other',
          httpClient: srv.client,
        ),
        clock: () => now,
        hasher: hasher,
      );
      expect((await other.run(t)).stop, SyncStop.task);
      expect(srv.log, isEmpty);
    });
  });

  test('A2 / R8 状态机属性：随机注入错误，文件只在保留方向的状态间转换，手机文件原样不动', () async {
    final rnd = Random(42);
    final t = await addTask();
    final e = engine(chunk: 3);
    final originals = <String, List<int>>{};
    for (var i = 0; i < 12; i++) {
      final b = [for (var j = 0; j < rnd.nextInt(20); j++) rnd.nextInt(256)];
      originals['f$i.bin'] = b;
      write('f$i.bin', b, mtime: t0.add(Duration(seconds: i)));
    }
    await settle(e, t);
    const allowed = {
      SyncState.observing,
      SyncState.pending,
      SyncState.uploading,
      SyncState.kept,
      SyncState.error,
    };
    final faults = <http.Response Function()>[
      () => throw http.ClientException('x'),
      () => FakeSyncServer.error(500, 'INTERNAL'),
      () => FakeSyncServer.error(503, 'SHARE_OFFLINE'),
      () => FakeSyncServer.error(404, 'NOT_FOUND'),
      () => FakeSyncServer.error(429, 'TOO_MANY_UPLOADS'),
      () => FakeSyncServer.offsetMismatch(0),
      () => FakeSyncServer.error(422, 'CHECKSUM_MISMATCH'),
      () => http.Response('garbage', 200),
    ];
    srv.intercept = (req) {
      if (req.url.path == '/api/ping') return null;
      return rnd.nextDouble() < 0.3
          ? faults[rnd.nextInt(faults.length)]()
          : null;
    };
    for (var round = 0; round < 60; round++) {
      if (rnd.nextDouble() < 0.2) {
        await db.setPaused(t.id, false); // 404 暂停后“继续”
      }
      final task = (await db.task(t.id))!;
      await e.run(task, shouldStop: () => rnd.nextDouble() < 0.05);
      for (final f in (await db.files(t.id)).values) {
        expect(allowed, contains(f.state), reason: f.state);
      }
      now = now.add(const Duration(minutes: 31));
    }
    srv.intercept = null;
    await db.setPaused(t.id, false);
    for (var i = 0; i < 3; i++) {
      now = now.add(const Duration(hours: 1));
      await e.run((await db.task(t.id))!);
    }
    for (final MapEntry(:key, :value) in originals.entries) {
      expect(File('${folder.path}/$key').readAsBytesSync(), value);
    }
    final files = (await db.files(t.id)).values;
    expect(files.every((f) => f.state == SyncState.kept), isTrue);
    for (final f in files) {
      expect(
        srv.items.firstWhere((i) => i.itemId == f.itemId).bytes,
        originals[f.rel],
      );
    }
  });

  group('刷新索引与对账（08 §9.8，A12）', () {
    test('pending 而电脑上已有同 sha256 → 计数但保持 pending，由 init 秒传确认；已传但 manifest 缺记录 → 保留并记异常', () async {
      final t = await addTask();
      final e = engine();
      write('a.jpg', [1]);
      write('b.jpg', [2]);
      write('c.jpg', [3]);
      await settle(e, t);
      await e.run(t); // 全部上传，itemId 1..3
      // b 的记录在电脑上丢失；新文件 d 本地 pending，但电脑上已有它的记录（如重装 App 前传过）
      final b = srv.items.firstWhere((i) => i.path.endsWith('b.jpg'));
      srv.items.remove(b);
      final dBytes = [4, 4];
      write('d.jpg', dBytes);
      await settle(e, t);
      srv.items.add(
        FakeItem(
          itemId: 9,
          src: '${folder.path}/d.jpg',
          path: '测试手机/Camera/d.jpg',
          bytes: dBytes,
          sha256: sha256.convert(dBytes).toString(),
        ),
      );
      expect((await fileOf(t, 'd.jpg')).state, SyncState.pending);
      srv.log.clear();
      final r = await e.refreshIndex(t);
      expect(r.error, isNull);
      expect(r.consistent, 2);
      expect(r.found, 1);
      expect(r.anomalies, 1);
      expect(srv.log.where((l) => l.contains('manifest')), isNotEmpty);
      // manifest 不检查落地文件：不直接记为已传
      expect((await fileOf(t, 'd.jpg')).state, SyncState.pending);
      final bf = await fileOf(t, 'b.jpg');
      expect(bf.state, SyncState.kept);
      expect(bf.reason, '电脑上没有对应的同步记录');
      // 异常的不自动重传；d 由 init 秒传确认
      srv.log.clear();
      srv.initBodies.clear();
      await e.run(t);
      expect(srv.initPaths, ['Camera/d.jpg']);
      expect(srv.log.where((l) => l.startsWith('PUT')), isEmpty);
      final d = await fileOf(t, 'd.jpg');
      expect(d.state, SyncState.kept);
      expect(d.itemId, 9);
    });

    test('manifest 分页全部拉取', () async {
      final t = await addTask();
      final e = engine();
      for (var i = 0; i < 3; i++) {
        final b = [i];
        srv.items.add(
          FakeItem(
            itemId: i + 1,
            src: '${folder.path}/x$i',
            path: 'p$i',
            bytes: b,
            sha256: sha256.convert(b).toString(),
          ),
        );
      }
      var pages = 0;
      srv.intercept = (req) {
        if (req.url.path.endsWith('manifest')) pages++;
        return null;
      };
      final got = <int>[];
      var after = 0;
      while (true) {
        final p = await client.syncManifest('k3', after: after, limit: 2);
        got.addAll(p.items.map((i) => i.itemId));
        if (p.next == null) break;
        after = p.next!;
      }
      expect(got, [1, 2, 3]);
      expect(pages, 2);
      expect((await e.refreshIndex(t)).error, isNull);
    });
  });

  test('删除手机文件只在 sync_delete.dart 的 deleteSyncedFile 中出现一次（R1、R8、P4）', () {
    final sources = [
      'lib/services/sync_db.dart',
      'lib/services/sync_scan.dart',
      'lib/services/sync_engine.dart',
      'lib/services/sync_controller.dart',
      'lib/services/sync_lease.dart',
      'lib/services/sync_policy.dart',
      'lib/services/sync_background.dart',
      'lib/services/sync_foreground.dart',
      'lib/pages/sync_page.dart',
      'lib/pages/sync_add_page.dart',
      'lib/pages/sync_log_page.dart',
    ];
    // 允许：sqflite 删除本地记录（表名 sync_files / sync_tasks）
    final banned = RegExp(
      r"\.(delete|deleteSync)\((?!\s*'sync_(files|tasks)')|\.rename(Sync)?\(|"
      r'FileMode\.(write|append)|truncate\(|openWrite\(|writeAs(Bytes|String)',
    );
    expect(banned.hasMatch('File(p).delete();'), isTrue);
    expect(banned.hasMatch('f.deleteSync()'), isTrue);
    expect(banned.hasMatch('f.openWrite()'), isTrue);
    expect(banned.hasMatch("db.delete(\n 'sync_files')"), isFalse);
    for (final s in sources) {
      final text = File(s).readAsStringSync();
      expect(banned.hasMatch(text), isFalse, reason: s);
    }

    // 唯一的删除点：sync_delete.dart 中 deleteSyncedFile 函数体内恰好一次，且无其他写操作
    final del = File('lib/services/sync_delete.dart').readAsStringSync();
    final calls = RegExp(r'\.(delete|deleteSync)\(').allMatches(del).toList();
    expect(calls, hasLength(1));
    final start = del.indexOf('Future<DeleteOutcome> deleteSyncedFile(');
    expect(start, greaterThan(0));
    final end = del.indexOf('\n  }\n', start);
    expect(calls.single.start, inInclusiveRange(start, end));
    expect(
      RegExp(
        r'\.rename(Sync)?\(|FileMode\.|truncate\(|openWrite\(|writeAs(Bytes|String)|'
        r'\.create(Sync)?\(|\.deleteSync\(|recursive',
      ).hasMatch(del),
      isFalse,
    );

    // 取回（sync_restore.dart）：只写自己以独占方式新建的临时文件 / 占位文件，改名只有临时文件 → 占位
    final rs = File('lib/services/sync_restore.dart').readAsStringSync();
    for (final m in RegExp(r'(\w+)\.(delete|deleteSync)\(').allMatches(rs)) {
      expect(m[1], anyOf('tmp', 'slot'), reason: m[0]);
      expect(m[2], 'delete');
    }
    final renames = RegExp(r'(\w+)\.rename(Sync)?\(').allMatches(rs).toList();
    expect(renames.map((m) => m[0]), ['tmp.rename(']);
    final writes = RegExp(r'(\w+)\.openWrite\(').allMatches(rs).toList();
    expect(writes.map((m) => m[0]), ['tmp.openWrite(']);
    expect(
      RegExp(r'writeAs(Bytes|String)|truncate\(|FileMode\.').hasMatch(rs),
      isFalse,
    );
    for (final m in RegExp(r'\.create\(([^)]*)\)').allMatches(rs)) {
      expect(
        m[1],
        anyOf(contains('exclusive: true'), contains('recursive: true')),
      );
    }

    // P3 原生侧（后台 Worker、平台通道、Application）：不得有任何文件删除 / 改名 / 写入
    const kotlin = 'android/app/src/main/kotlin/com/lanfilebrowser/lfb_app';
    final ktBanned = RegExp(
      r'\.delete\(|deleteRecursively|deleteOnExit|renameTo|Files\.(delete|move)|'
      r'FileOutputStream|RandomAccessFile|\.write(Bytes|Text)\(',
    );
    expect(ktBanned.hasMatch('File(p).delete()'), isTrue);
    for (final s in [
      '$kotlin/SyncWorker.kt',
      '$kotlin/PlatformCommon.kt',
      '$kotlin/LfbApplication.kt',
    ]) {
      final text = File(s).readAsStringSync();
      expect(ktBanned.hasMatch(text), isFalse, reason: s);
    }
  });
}
