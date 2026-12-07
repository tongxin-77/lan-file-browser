import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lfb_app/api/api_exception.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/services/sync_controller.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_lease.dart';
import 'package:lfb_app/services/sync_scan.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 同步引擎代码审查第 B 批（08 §6.1–6.4a 服务端新行为配合、§9.2、§9.4、§9.6–9.8）。
void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late Directory folder;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;
  late List<String> breakers;

  final t0 = DateTime(2026, 1, 1);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_b_');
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
    breakers = [];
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

  Future<String> hasher(String path) async =>
      sha256.convert(await File(path).readAsBytes()).toString();

  SyncEngine engine({int chunk = 4, Hasher? hash, LfbClient? c}) => SyncEngine(
    db: db,
    client: c ?? client,
    clock: () => now,
    hasher: hash ?? hasher,
    chunkSize: chunk,
    onBreaker: (_, reason) => breakers.add(reason),
  );

  Future<SyncTask> addTask({String mode = 'keep', int grace = 1}) async {
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: folder.path,
      folderName: 'Camera',
      now: 0,
      wifiOnly: false,
      mode: mode,
      graceDays: grace,
    );
    return (await db.task(id))!;
  }

  Future<SyncTask> reload(SyncTask t) async => (await db.task(t.id))!;

  Future<void> settle(SyncEngine e, SyncTask t) async {
    await e.scanner.scan(t);
    now = now.add(const Duration(seconds: 61));
    await e.scanner.scan(t);
  }

  Future<SyncFile> fileOf(SyncTask t, String rel) async =>
      (await db.file(t.id, rel))!;

  FakeItem item(int id, String src, String path, List<int> bytes) => FakeItem(
    itemId: id,
    src: src,
    path: path,
    bytes: bytes,
    sha256: sha256.convert(bytes).toString(),
  );

  /// 把 MockClient 收到的（已 finalize 的）请求转给假服务端。
  Future<http.Response> forward(http.Request req) async {
    final copy = http.Request(req.method, req.url)
      ..headers.addAll(req.headers)
      ..bodyBytes = req.bodyBytes;
    return http.Response.fromStream(await srv.client.send(copy));
  }

  SyncController controller(SyncEngine e) =>
      SyncController(db: db, engine: e, clock: () => now);

  group('1 对账按 itemId 不按 src 过滤（08 §9.8）', () {
    test('秒传复用了别的文件夹的旧记录 → 对账一致，不误报异常、不熔断', () async {
      final t = await addTask(mode: 'delete');
      final bytes = [9, 9, 9];
      srv.items.add(
        item(7, '/sdcard/Other/old.jpg', '测试手机/Other/old.jpg', bytes),
      );
      write('new.jpg', bytes);
      final e = engine();
      await settle(e, t);
      final lease = (await LeaseHolder.acquire(
        db,
        t.id,
        'test',
        clock: () => now,
        heartbeat: const Duration(hours: 1),
      ))!;
      addTearDown(lease.release);
      await e.run(t, lease: lease);
      expect((await fileOf(t, 'new.jpg')).state, SyncState.waitingDelete);
      expect((await fileOf(t, 'new.jpg')).itemId, 7);
      final r = await e.refreshIndex(await reload(t));
      expect(r.error, isNull);
      expect(r.anomalies, 0);
      expect(r.consistent, 1);
      expect((await fileOf(t, 'new.jpg')).state, SyncState.waitingDelete);
      expect((await reload(t)).breaker, isFalse);
      expect(breakers, isEmpty);
    });
  });

  group('2 对账命中 manifest 的 pending 仍交给 init 秒传核对落地文件', () {
    test('manifest 有同 sha256 记录但落地文件已被移走 → 保持 pending，之后正常上传', () async {
      final t = await addTask();
      final bytes = [4, 4];
      final old = item(9, '${folder.path}/d.jpg', '测试手机/Camera/d.jpg', bytes)
        ..disk = null; // 电脑上已被移走
      srv.items.add(old);
      write('d.jpg', bytes);
      final e = engine();
      await settle(e, t);
      final r = await e.refreshIndex(t);
      expect(r.error, isNull);
      final d = await fileOf(t, 'd.jpg');
      expect(d.state, SyncState.pending, reason: 'manifest 不检查落地文件，不能直接记为已传');
      expect(d.itemId, isNull);
      await e.run(t);
      final after = await fileOf(t, 'd.jpg');
      expect(after.state, SyncState.kept);
      expect(after.itemId, isNot(9), reason: '重新上传了一份');
      expect(srv.landed(after.remotePath!), bytes);
    });
  });

  group('3 稳定性与前台循环（08 §9.2、§9.7）', () {
    test('mtime 在未来的文件：两次观察间隔满 60 秒即入队，并提示“文件时间在未来”', () async {
      final t = await addTask();
      write('future.jpg', [1], mtime: now.add(const Duration(days: 2)));
      final e = engine();
      await settle(e, t);
      final f = await fileOf(t, 'future.jpg');
      expect(f.state, SyncState.pending);
      expect(f.lastError, contains('文件时间在未来'));
    });

    test('哈希连续失败 3 次 → error（带原因），30 分钟后重新观察', () async {
      final t = await addTask();
      write('a.jpg', [1]);
      var fail = true;
      final e = engine(
        hash: (p) async {
          if (fail) throw const FileSystemException('busy');
          return hasher(p);
        },
      );
      await e.scanner.scan(t);
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(seconds: 61));
        await e.scanner.scan(t);
      }
      var f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.error);
      expect(f.lastError, contains('读取手机文件失败'));
      expect(f.sha256, isNull);
      // 退避未到：扫描不改变它
      now = now.add(const Duration(minutes: 1));
      await e.scanner.scan(t);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.error);
      // 到期后回到观察，读取恢复后入队并上传
      fail = false;
      now = now.add(const Duration(minutes: 31));
      await e.run(t);
      now = now.add(const Duration(seconds: 61));
      await e.run(t);
      f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
    });

    test('前台：有文件一直在写入时，本轮没有可上传的文件就结束（不占住并发名额）', () async {
      final t = await addTask();
      write('rec.mp4', [1], mtime: now); // 刚写入，不会稳定
      final ctl = controller(engine());
      await ctl
          .start(t.id)
          .timeout(
            const Duration(seconds: 5),
            onTimeout: () => fail('前台循环没有结束'),
          );
      expect(ctl.run(t.id).running, isFalse);
      expect(ctl.run(t.id).message, contains('等待'));
      expect(await db.leaseOwner(t.id, now.millisecondsSinceEpoch), isNull);
      ctl.dispose();
    });
  });

  group('4 422 单独计数（08 §9.6）', () {
    test('之前有网络错误计数，第 1 次 422 不熔断；同一文件第 2 次 422 才熔断', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      await db.updateFile(t.id, 'a.jpg', {'errors': 3});
      srv.intercept = (req) => req.url.path.endsWith('/commit')
          ? FakeSyncServer.error(422, 'CHECKSUM_MISMATCH')
          : null;
      await e.run(t);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.error);
      expect((await reload(t)).breaker, isFalse, reason: '第 1 次 422');
      expect(breakers, isEmpty);
      await db.requeue(t.id, 'a.jpg');
      await e.run(t);
      expect((await reload(t)).breaker, isTrue, reason: '第 2 次 422');
    });

    test('数据库 v3 升级：sync_files 增加 422 计数列（默认 0），原有记录保留', () async {
      final path = '${tmp.path}/v3.db';
      final v3 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 3,
          onCreate: (d, _) async {
            final schema = await SyncDb.open(
              factory: databaseFactoryFfi,
              path: inMemoryDatabasePath,
            );
            final rows = await schema.db.rawQuery(
              "SELECT sql FROM sqlite_master WHERE type='table' AND name IN "
              "('sync_tasks','sync_leases','sync_meta','delete_log','sync_verify')",
            );
            await schema.close();
            for (final r in rows) {
              await d.execute(r['sql']! as String);
            }
            await d.execute(
              'CREATE TABLE sync_files(task_id INTEGER NOT NULL, rel TEXT NOT NULL, '
              'size INTEGER, mtime INTEGER, sha256 TEXT, seen_size INTEGER, '
              'seen_mtime INTEGER, seen_at INTEGER, state TEXT NOT NULL, '
              'upload_id TEXT, upload_offset INTEGER NOT NULL DEFAULT 0, '
              'item_id INTEGER, remote_path TEXT, remote_sha256 TEXT, '
              'verified_at INTEGER, delete_after INTEGER, errors INTEGER NOT NULL DEFAULT 0, '
              'last_error TEXT, next_retry_at INTEGER, reason TEXT, '
              'del_eligible INTEGER NOT NULL DEFAULT 0, no_delete INTEGER NOT NULL DEFAULT 0, '
              'PRIMARY KEY(task_id, rel))',
            );
            await d.insert('sync_files', {
              'task_id': 1,
              'rel': 'x.jpg',
              'state': 'error',
              'errors': 2,
            });
          },
        ),
      );
      await v3.close();
      final up = await SyncDb.open(factory: databaseFactoryFfi, path: path);
      final cols = await up.db.rawQuery('PRAGMA table_info(sync_files)');
      expect(cols.map((c) => c['name']), contains('checksum_fails'));
      final row = (await up.db.query('sync_files')).single;
      expect(row['checksum_fails'], 0);
      expect(row['errors'], 2);
      expect((await up.file(1, 'x.jpg'))!.state, SyncState.error);
      await up.close();
    });
  });

  group('5 会话 404 不暂停任务（08 §9.4）', () {
    test('重新 init 后 PUT 仍 404 → 文件回 pending 稍后重试，任务不暂停', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      srv.intercept = (req) =>
          req.method == 'PUT' ? FakeSyncServer.error(404, 'NOT_FOUND') : null;
      final r = await e.run(t);
      expect(r.stop, isNot(SyncStop.paused));
      expect((await reload(t)).paused, isFalse);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.pending);
      expect(f.uploadId, isNull);
      expect(f.nextRetryAt, greaterThan(now.millisecondsSinceEpoch));
      // 恢复后正常上传
      srv.intercept = null;
      now = now.add(const Duration(minutes: 10));
      await e.run(t);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
    });

    test('init 404 仍暂停任务（片库不可用）', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      srv.intercept = (req) => req.url.path == '/api/sync/init'
          ? FakeSyncServer.error(404, 'NOT_FOUND')
          : null;
      expect((await e.run(t)).stop, SyncStop.paused);
    });
  });

  group('6 文件名与扫描健壮性（08 §9.2）', () {
    test('取名不做反斜杠替换：按目录前缀截取', () {
      expect(childName('/sd/Camera', r'/sd/Camera/x\b.jpg'), r'x\b.jpg');
      expect(childName('/sd/Camera', '/sd/Camera/b.jpg'), 'b.jpg');
      expect(childName('/sd/Camera/', '/sd/Camera/b.jpg'), 'b.jpg');
    });

    test(
      r'名字含反斜杠的文件（x\b.jpg 与 b.jpg 并存）不冲突；电脑拒收（BAD_NAME / BAD_PATH）→ kept',
      () async {
        final t = await addTask();
        write(r'x\b.jpg', [1]);
        write('b.jpg', [2]);
        write(r'y\..', [3]);
        final e = engine();
        await settle(e, t);
        expect((await db.files(t.id)).keys.toSet(), {
          r'x\b.jpg',
          'b.jpg',
          r'y\..',
        });
        await e.run(t);
        for (final rel in [r'x\b.jpg', r'y\..']) {
          final bad = await fileOf(t, rel);
          expect(bad.state, SyncState.kept, reason: rel);
          expect(bad.reason, '电脑不支持的文件名', reason: rel);
        }
        expect((await fileOf(t, 'b.jpg')).itemId, isNotNull);
      },
      skip: Platform.isWindows ? 'Windows 上不能创建含反斜杠的文件名' : null,
    );

    test('单个条目写库失败不中断整个扫描', () async {
      final bad = _FailingDb(db.db, failRel: 'bad.jpg');
      final id = await bad.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: folder.path,
        folderName: 'Camera',
        now: 0,
      );
      final t = (await bad.task(id))!;
      write('a.jpg', [1]);
      write('bad.jpg', [2]);
      write('c.jpg', [3]);
      final s = SyncScanner(bad, clock: () => now, hasher: hasher);
      await s.scan(t);
      final rels = (await bad.files(t.id)).keys.toSet();
      expect(rels, {'a.jpg', 'c.jpg'});
      expect((await bad.task(id))!.lastScanAt, isNotNull);
    });
  });

  group('7 超时（08 §6.1、§6.2）', () {
    test('init 不用默认 10 秒短超时（服务端可能全量哈希大文件）', () async {
      final slow = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        serverId: 'srv',
        timeout: const Duration(milliseconds: 100),
        httpClient: MockClient((req) async {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          return forward(req);
        }),
      );
      final r = await slow.syncInit(
        share: 'k3',
        path: 'Camera/a.jpg',
        src: '/a.jpg',
        size: 1,
        sha256: sha256.convert([1]).toString(),
        mtime: 0,
      );
      expect(r.uploadId, isNotNull);
    });

    test('PUT 按空闲超时：持续有进展的慢速上传不超时', () async {
      final c = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        httpClient: MockClient.streaming((req, body) async {
          var n = 0;
          // 慢速链路：每 64 KiB 用 30 ms
          await for (final chunk in body) {
            for (var i = 0; i < chunk.length; i += 64 << 10) {
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            n += chunk.length;
          }
          return http.StreamedResponse(
            Stream.value('{"offset":$n}'.codeUnits),
            200,
          );
        }),
      );
      final bytes = List.filled(1 << 20, 7); // 约 16 段，每段 30 ms，共约 0.5 秒
      final off = await c.syncPut(
        'u',
        0,
        bytes,
        idle: const Duration(milliseconds: 200),
      );
      expect(off, bytes.length);
    });

    test('PUT 无进展超过空闲时间 → 网络错误', () async {
      final c = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        httpClient: MockClient.streaming((req, body) async {
          await body.first; // 收到第一段后不再读取
          await Future<void>.delayed(const Duration(seconds: 2));
          return http.StreamedResponse(const Stream.empty(), 200);
        }),
      );
      await expectLater(
        c.syncPut(
          'u',
          0,
          List.filled(1 << 20, 7),
          idle: const Duration(milliseconds: 200),
        ),
        throwsA(isA<NetworkException>()),
      );
    });
  });

  group('8 用户停止后定时触发不再自动启动（08 §9.7）', () {
    test('用户点“停止”→ 定时触发跳过；用户“立即同步”或回到前台后恢复', () async {
      final t = await addTask();
      write('a.bin', List.generate(16, (i) => i));
      final e = engine();
      await settle(e, t);
      late SyncController ctl;
      srv.intercept = (req) {
        if (req.method == 'PUT') ctl.stop(t.id); // 用户在上传中点“停止”
        return null;
      };
      ctl = controller(e);
      await ctl.start(t.id);
      expect((await fileOf(t, 'a.bin')).state, SyncState.uploading);
      srv.intercept = null;
      srv.log.clear();
      await ctl.start(t.id, auto: true); // 60 秒定时触发
      expect(srv.log, isEmpty, reason: '用户停止的任务不被定时触发重启');
      ctl.clearUserStops(); // App 回到前台
      await ctl.start(t.id, auto: true);
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
      ctl.dispose();
    });

    test('用户停止后点“立即同步”立即恢复', () async {
      final t = await addTask();
      write('a.bin', List.generate(16, (i) => i));
      final e = engine();
      await settle(e, t);
      final ctl = controller(e);
      ctl.stop(t.id);
      await ctl.start(t.id);
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
      ctl.dispose();
    });

    test('系统停止（退到后台 / 播放）不影响定时触发', () async {
      final t = await addTask();
      write('a.bin', List.generate(16, (i) => i));
      final e = engine();
      await settle(e, t);
      late SyncController ctl;
      srv.intercept = (req) {
        if (req.method == 'PUT') ctl.stopAll();
        return null;
      };
      ctl = controller(e);
      await ctl.start(t.id, auto: true);
      srv.intercept = null;
      await ctl.start(t.id, auto: true);
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
      ctl.dispose();
    });
  });

  group('9 刷新索引与上传互斥、独立租约、可停止（08 §9.7、§9.8）', () {
    test('刷新索引一调用就置 refreshing：紧接着的“立即同步”不运行', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      final ctl = controller(e);
      final refresh = ctl.refreshIndex(t.id);
      expect(ctl.run(t.id).refreshing, isTrue);
      await ctl.start(t.id);
      expect(await refresh, isNotNull);
      expect(srv.initBodies, isEmpty, reason: '刷新期间不上传');
      ctl.dispose();
    });

    test('每次执行用独立的租约持有者', () async {
      final t = await addTask();
      write('a.bin', List.generate(8, (i) => i));
      final e = engine();
      await settle(e, t);
      final owners = <Future<String?>>[];
      srv.intercept = (req) {
        if (req.method == 'PUT' || req.url.path.endsWith('manifest')) {
          owners.add(db.leaseOwner(t.id, now.millisecondsSinceEpoch));
        }
        return null;
      };
      final ctl = controller(e);
      await ctl.start(t.id);
      await ctl.refreshIndex(t.id);
      final got = await Future.wait(owners);
      expect(got.whereType<String>(), hasLength(got.length));
      expect(got, everyElement(isNot(ctl.owner)));
      expect(got.toSet().length, 2, reason: '上传与刷新各自一个持有者');
      ctl.dispose();
    });

    test('stopAll 也停止刷新索引（不再对账）', () async {
      final t = await addTask();
      write('a.jpg', [1]);
      final e = engine();
      await settle(e, t);
      await e.run(t);
      srv.items.clear(); // 若继续对账会记为异常
      final gate = Completer<void>();
      final gated = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        serverId: 'srv',
        httpClient: MockClient((req) async {
          if (req.url.path.endsWith('manifest')) await gate.future;
          return forward(req);
        }),
      );
      final ctl = controller(engine(c: gated));
      final refresh = ctl.refreshIndex(t.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      ctl.stopAll();
      gate.complete();
      final r = await refresh;
      expect(r?.anomalies ?? 0, 0);
      expect((await fileOf(t, 'a.jpg')).reason, isNull);
      expect(ctl.run(t.id).refreshing, isFalse);
      ctl.dispose();
    });
  });

  group('服务端配合：取消会话（08 §6.4a）', () {
    Future<(SyncTask, SyncEngine)> midUpload() async {
      final t = await addTask();
      write('a.bin', List.generate(12, (i) => i));
      final e = engine();
      await settle(e, t);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT') puts++;
        return null;
      };
      await e.run(t, shouldStop: () => puts >= 1);
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.uploading);
      expect(f.uploadId, 'u0');
      srv.intercept = null;
      srv.log.clear();
      return (t, e);
    }

    test('上传中本地文件内容变化 → 取消旧会话', () async {
      final (t, e) = await midUpload();
      write('a.bin', [1, 2, 3], mtime: t0.add(const Duration(minutes: 1)));
      await e.run(t);
      expect(srv.log, contains('DELETE /api/sync/upload/u0'));
      expect(srv.sessions.containsKey('u0'), isFalse);
      expect((await fileOf(t, 'a.bin')).state, SyncState.observing);
    });

    test('上传中本地文件被删除 → 取消旧会话', () async {
      final (t, e) = await midUpload();
      File('${folder.path}/a.bin').deleteSync(); // 测试准备：仅在临时目录
      await e.run(t);
      expect(srv.log, contains('DELETE /api/sync/upload/u0'));
      expect(await db.file(t.id, 'a.bin'), isNull);
    });

    test('取消失败不阻塞流程', () async {
      final (t, e) = await midUpload();
      srv.intercept = (req) =>
          req.method == 'DELETE' ? throw http.ClientException('down') : null;
      write('a.bin', [1, 2, 3], mtime: t0.add(const Duration(minutes: 1)));
      final r = await e.run(t);
      expect(r.stop, SyncStop.none);
      expect((await fileOf(t, 'a.bin')).state, SyncState.observing);
    });

    test('移除任务 → 取消该任务的会话，不碰任何文件', () async {
      final (t, e) = await midUpload();
      final ctl = controller(e);
      await ctl.removeTask(t.id);
      expect(srv.log, contains('DELETE /api/sync/upload/u0'));
      expect(await db.task(t.id), isNull);
      expect(File('${folder.path}/a.bin').existsSync(), isTrue);
      ctl.dispose();
    });

    test('用户“重试”从头上传 → 取消旧会话', () async {
      final (t, e) = await midUpload();
      await db.updateFile(t.id, 'a.bin', {'state': SyncState.error});
      final ctl = controller(e);
      await ctl.requeue(t.id, 'a.bin');
      expect(srv.log, contains('DELETE /api/sync/upload/u0'));
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.pending);
      expect(f.uploadId, isNull);
      ctl.dispose();
    });
  });

  group('服务端配合：commit / PUT 失败后续传（08 §6.2、§6.4）', () {
    test('commit 500 → 保留会话；退避后先 HEAD 确认已收全再 commit，不重新 PUT', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      var commits = 0;
      srv.intercept = (req) =>
          req.url.path.endsWith('/commit') && commits++ == 0
          ? FakeSyncServer.error(500, 'INTERNAL')
          : null;
      await e.run(t);
      var f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.pending);
      expect(f.uploadId, 'u0');
      srv.log.clear();
      now = now.add(const Duration(minutes: 1));
      await e.run(t);
      expect(srv.log, [
        'HEAD /api/sync/upload/u0',
        'POST /api/sync/upload/u0/commit',
      ]);
      f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
    });

    test('commit 网络错误 → 保留会话，下次 HEAD 后 commit', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      final e = engine();
      await settle(e, t);
      var commits = 0;
      srv.intercept = (req) {
        if (req.url.path.endsWith('/commit') && commits++ == 0) {
          throw http.ClientException('reset');
        }
        return null;
      };
      await e.run(t);
      expect((await fileOf(t, 'a.jpg')).uploadId, 'u0');
      now = now.add(const Duration(minutes: 1));
      await e.run(t);
      expect(srv.initBodies, hasLength(1));
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
    });

    test('PUT 连接错误（服务端提前拒绝）→ 先 HEAD 取偏移续传，不计入错误次数', () async {
      final t = await addTask();
      final data = List.generate(12, (i) => i);
      write('a.bin', data);
      final e = engine();
      await settle(e, t);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 2) {
          // 服务端已写入前 2 字节后连接断开
          final s = srv.sessions['u0']!;
          s.received.addAll(req.bodyBytes.take(2));
          throw http.ClientException('connection reset');
        }
        return null;
      };
      final r = await e.run(t);
      expect(r.stop, SyncStop.none);
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.kept);
      expect(f.errors, 0);
      expect(srv.log.where((l) => l.startsWith('HEAD')), isNotEmpty);
      expect(srv.log, isNot(contains('GET /api/ping')), reason: '不当作断网去重连');
      expect(srv.landed('测试手机/Camera/a.bin'), data);
    });

    test('PUT 连接错误且 HEAD 也失败 → 按网络错误退避', () async {
      final t = await addTask();
      write('a.bin', List.generate(12, (i) => i));
      final e = engine();
      await settle(e, t);
      srv.intercept = (req) {
        if (req.method == 'PUT' || req.method == 'HEAD') {
          throw http.ClientException('down');
        }
        return null;
      };
      await e.run(t);
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.pending);
      expect(f.errors, 1);
      expect(f.uploadId, 'u0', reason: '保留会话以便续传');
    });

    test('块大小不超过 32 MiB（服务端只排空 ≤ 32 MiB 的请求体）', () {
      expect(engine(chunk: 8 << 20).chunkSize, lessThanOrEqualTo(32 << 20));
      expect(SyncEngine(db: db, client: client).chunkSize, 8 << 20);
    });
  });
}

/// 指定文件写库时抛出 [DatabaseException]（模拟单条记录写入失败）。
class _FailingDb extends SyncDb {
  _FailingDb(super.db, {required this.failRel});

  final String failRel;

  @override
  Future<void> insertFile(
    int taskId,
    String rel,
    Map<String, Object?> values,
  ) async {
    if (rel == failRel) await db.execute('INSERT INTO no_such_table VALUES(1)');
    return super.insertFile(taskId, rel, values);
  }
}
