import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_delete.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_lease.dart';
import 'package:lfb_app/services/sync_policy.dart';
import 'package:lfb_app/services/sync_restore.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 手机文件夹同步 P4：确认后删除（08 §4 R3/R4/R7–R11/R13、§9.4–9.6、§9.9，§11.2 A1、A3–A7、A12–A14）。
void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late Directory folder;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;
  late bool access;

  /// 实际被删除的文件与删除前一刻的字节。
  /// [verify] 为删除调用前最近一次 verify（单条请求，应正是本文件的当场确认）。
  late List<
    ({
      String path,
      List<int> bytes,
      ({int itemId, String status, List<int>? disk})? verify,
    })
  >
  unlinked;
  late List<String> breakers;

  final t0 = DateTime(2026, 1, 1);
  const day = Duration(days: 1);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_p4_');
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
    access = true;
    unlinked = [];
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

  bool exists(String rel) => File('${folder.path}/$rel').existsSync();

  Future<String> hasher(String path) async =>
      sha256.convert(await File(path).readAsBytes()).toString();

  /// [unlink] 为 null 时用真实删除，但先记下删除前一刻的字节。
  SyncEngine engine({Future<void> Function(File f)? unlink}) => SyncEngine(
    db: db,
    client: client,
    clock: () => now,
    hasher: hasher,
    chunkSize: 4,
    hasAccess: () async => access,
    storageInfo: () async =>
        const StorageInfo(sdk: 33, primary: '/storage/emulated/0'),
    onBreaker: (task, reason) => breakers.add(reason),
    unlinkForTest:
        unlink ??
        (f) async {
          unlinked.add((
            path: f.path,
            bytes: f.readAsBytesSync(),
            verify: srv.verifies.lastOrNull,
          ));
          await f.delete(); // 测试替身：仅删除临时目录中的文件
        },
  );

  Future<SyncTask> addTask({String mode = 'delete', int grace = 0}) async {
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: folder.path,
      folderName: 'Camera',
      now: 0,
      mode: mode,
      graceDays: grace,
    );
    return (await db.task(id))!;
  }

  Future<SyncTask> reload(SyncTask t) async => (await db.task(t.id))!;

  Future<LeaseHolder> lease(SyncTask t, [String owner = 'test']) async {
    final l = (await LeaseHolder.acquire(
      db,
      t.id,
      owner,
      clock: () => now,
      heartbeat: const Duration(hours: 1),
    ))!;
    addTearDown(l.release);
    return l;
  }

  Future<void> settle(SyncEngine e, SyncTask t) async {
    await e.scanner.scan(t);
    now = now.add(const Duration(seconds: 61));
    await e.scanner.scan(t);
  }

  Future<SyncFile> fileOf(SyncTask t, String rel) async =>
      (await db.file(t.id, rel))!;

  int verifyCalls() =>
      srv.log.where((l) => l == 'POST /api/sync/verify').length;

  /// 上传并完成首次 verify（宽限 [grace] 天）→ waiting_delete。
  Future<(SyncTask, SyncEngine, LeaseHolder)> waiting({
    int grace = 1,
    Map<String, List<int>> files = const {
      'a.jpg': [1, 2, 3, 4, 5],
    },
  }) async {
    final t = await addTask(grace: grace);
    final e = engine();
    files.forEach(write);
    await settle(e, t);
    final l = await lease(t);
    await e.run(t, lease: l);
    for (final rel in files.keys) {
      expect(
        (await fileOf(t, rel)).state,
        SyncState.waitingDelete,
        reason: rel,
      );
    }
    return (t, e, l);
  }

  group('删除流程（08 §9.5）', () {
    test('宽限 0 天：上传 → verify ok → 本地复核 + 重算 → 再次 verify → 写日志 → 删除', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('2026/a.jpg', [1, 2, 3, 4, 5, 6]);
      await settle(e, t);
      final l = await lease(t);
      final r = await e.run(t, lease: l);
      expect(r.deleted, 1);
      expect(exists('2026/a.jpg'), isFalse);
      expect(verifyCalls(), 2, reason: '首次确认 + 删除前当场确认');
      final f = await fileOf(t, '2026/a.jpg');
      expect(f.state, SyncState.deleted);
      final logs = await db.deleteLogs();
      expect(logs, hasLength(1));
      final log = logs.single;
      expect(log.src, '${folder.path}/2026/a.jpg');
      expect(log.shareId, 'k3');
      expect(log.serverId, 'srv');
      expect(log.remotePath, '测试手机/Camera/2026/a.jpg');
      expect(log.size, 6);
      expect(log.sha256, sha256.convert([1, 2, 3, 4, 5, 6]).toString());
      expect(log.result, 'ok');
      expect(log.deletedAt, now.millisecondsSinceEpoch);
      // 删除后再扫描：deleted 记录保留（不删本地记录），目录保留
      await e.scanner.scan(await reload(t));
      expect((await fileOf(t, '2026/a.jpg')).state, SyncState.deleted);
      expect(Directory('${folder.path}/2026').existsSync(), isTrue);
    });

    test('A2 保留模式：从不 verify、从不删除', () async {
      final t = await addTask(mode: 'keep');
      final e = engine();
      write('a.jpg', [1]);
      await settle(e, t);
      final l = await lease(t);
      for (var i = 0; i < 3; i++) {
        now = now.add(day * 30);
        await e.run(await reload(t), lease: l);
      }
      expect(verifyCalls(), 0);
      expect(unlinked, isEmpty);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
    });

    test('没有租约（lease: null）不进入删除阶段', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1]);
      await settle(e, t);
      await e.run(t);
      expect(verifyCalls(), 0);
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.uploaded);
    });

    test('A3 宽限期：未到期不删、不做删除 verify；到期时再次 verify 后才删', () async {
      final (t, e, l) = await waiting(grace: 7);
      final f = await fileOf(t, 'a.jpg');
      expect(f.deleteAfter, f.verifiedAt! + 7 * day.inMilliseconds);
      final before = verifyCalls();
      now = now.add(day * 6);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(verifyCalls(), before, reason: '未到期不做删除前确认');
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(verifyCalls(), before + 1);
      expect(exists('a.jpg'), isFalse);
    });

    test('A3 R7 宽限期内电脑上的文件被删 → 到期 verify missing → 不删、kept，不自动重传', () async {
      final (t, e, l) = await waiting();
      srv.items.single.disk = null;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, '电脑上的文件已被移走或删除');
      srv.log.clear();
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l);
      expect(srv.log.where((x) => x.contains('init')), isEmpty);
      // 用户“重新上传”后上传成功，但不会再进入删除
      await db.requeue(t.id, 'a.jpg');
      srv.items.single.disk = List.of(srv.items.single.bytes);
      srv.items.clear(); // 让它真的重新上传
      await e.run(await reload(t), lease: l);
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
    });

    for (final (status, state, reason) in [
      ('missing', SyncState.kept, '电脑上的文件已被移走或删除'),
      ('unknown', SyncState.kept, '电脑上没有对应的同步记录'),
      ('mismatch', SyncState.kept, '电脑上的文件与手机上的不一致'),
      ('offline', SyncState.waitingDelete, null),
      ('error', SyncState.waitingDelete, null),
      ('bogus', SyncState.waitingDelete, null),
    ]) {
      test('到期 verify 返回 $status → 不删（$state）', () async {
        final (t, e, l) = await waiting();
        srv.verifyStatus = (_) => status;
        now = now.add(day * 2);
        final r = await e.run(await reload(t), lease: l);
        expect(r.deleted, 0);
        expect(unlinked, isEmpty);
        expect(exists('a.jpg'), isTrue);
        final f = await fileOf(t, 'a.jpg');
        expect(f.state, state);
        expect(f.reason, reason);
        final task = await reload(t);
        expect(task.breaker, status == 'mismatch');
        expect(await db.deleteLogs(), isEmpty);
      });
    }

    for (final (name, fault) in <(String, http.Response Function())>[
      ('网络错误', () => throw http.ClientException('down')),
      ('500', () => FakeSyncServer.error(500, 'INTERNAL')),
      ('503', () => FakeSyncServer.error(503, 'SHARE_OFFLINE')),
      ('404', () => FakeSyncServer.error(404, 'NOT_FOUND')),
      ('403', () => FakeSyncServer.error(403, 'FORBIDDEN')),
      ('无法解析', () => http.Response('garbage', 200)),
      (
        '结果 itemId 不符',
        () => FakeSyncServer.json({
          'items': [
            {'itemId': 999, 'status': 'ok'},
          ],
        }),
      ),
      ('结果为空', () => FakeSyncServer.json({'items': <Object>[]})),
    ]) {
      test('到期 verify 请求失败（$name）→ 不删，原地等待', () async {
        final (t, e, l) = await waiting();
        srv.intercept = (req) =>
            req.url.path == '/api/sync/verify' ? fault() : null;
        now = now.add(day * 2);
        await e.run(await reload(t), lease: l);
        expect(unlinked, isEmpty);
        expect(exists('a.jpg'), isTrue);
        expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
      });
    }

    test('verify 401 → 不删，全局熔断', () async {
      final (t, e, l) = await waiting();
      srv.intercept = (req) => req.url.path == '/api/sync/verify'
          ? FakeSyncServer.error(401, 'UNAUTHORIZED')
          : null;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(await db.globalBreaker(), isNotNull);
      srv.intercept = null;
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue, reason: '全局熔断后不删');
      await db.resumeGlobalBreaker(now.millisecondsSinceEpoch);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isFalse);
    });

    test('首次 verify 非 ok：mismatch → kept + 熔断；missing → kept；offline → 仍为 uploaded', () async {
      final t = await addTask(grace: 3);
      final e = engine();
      write('m.jpg', [1]);
      write('x.jpg', [2]);
      write('z.jpg', [3]);
      await settle(e, t);
      srv.verifyStatus = (id) {
        final p = srv.items.firstWhere((i) => i.itemId == id).path;
        if (p.endsWith('m.jpg')) return 'mismatch';
        if (p.endsWith('x.jpg')) return 'missing';
        return 'offline';
      };
      final l = await lease(t);
      await e.run(t, lease: l);
      expect((await fileOf(t, 'm.jpg')).state, SyncState.kept);
      expect((await fileOf(t, 'x.jpg')).state, SyncState.kept);
      expect((await fileOf(t, 'z.jpg')).state, SyncState.uploaded);
      expect((await reload(t)).breaker, isTrue);
      expect(breakers, hasLength(1));
    });

    test('服务端磁盘内容被改（大小不变）→ verify mismatch → 不删且熔断', () async {
      final (t, e, l) = await waiting();
      srv.items.single.disk![0] ^= 0xff;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      final task = await reload(t);
      expect(task.breaker, isTrue);
      expect(task.breakerReason, contains('不一致'));
      expect(breakers, isNotEmpty);
    });

    test('A4 R4 本地 size / mtime 变化 → 不删、重新观察后作为新内容上传', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1, 2, 3],
          'b.jpg': [4, 5, 6],
        },
      );
      write('a.jpg', [1, 2, 3, 4]); // size 变
      File('${folder.path}/b.jpg').setLastModifiedSync(t0.add(day)); // mtime 变
      now = now.add(day * 2);
      final d = e.deleter;
      expect(
        await d.deleteSyncedFile(t.id, 'a.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(
        await d.deleteSyncedFile(t.id, 'b.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(unlinked, isEmpty);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.observing);
      expect((await fileOf(t, 'b.jpg')).state, SyncState.observing);
      expect(await db.deleteLogs(), isEmpty);
    });

    test('A4 verify 期间本地文件被改 → verify 之后的复核发现 → 不删', () async {
      final (t, e, l) = await waiting();
      srv.intercept = (req) {
        if (req.url.path == '/api/sync/verify') {
          write('a.jpg', [9, 9, 9, 9, 9, 9, 9]);
        }
        return null;
      };
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(unlinked, isEmpty);
      expect(File('${folder.path}/a.jpg').readAsBytesSync(), [
        9,
        9,
        9,
        9,
        9,
        9,
        9,
      ]);
    });

    test('本地同大小同 mtime 但内容被改 → 删除前重算 sha256 发现 → 不删、熔断，不做 verify', () async {
      final (t, e, l) = await waiting();
      final before = verifyCalls();
      write('a.jpg', [5, 4, 3, 2, 1]); // 同大小，mtime 还原为 t0
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(File('${folder.path}/a.jpg').readAsBytesSync(), [5, 4, 3, 2, 1]);
      expect(verifyCalls(), before);
      expect((await reload(t)).breaker, isTrue);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.observing);
      expect(f.noDelete, isTrue);
    });

    test('A6 R11 删除日志写入失败 → 不删', () async {
      final (t, e, l) = await waiting();
      await db.db.execute('DROP TABLE delete_log');
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(unlinked, isEmpty);
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
    });

    test('A7 R13 删除调用失败 → kept（删除失败），日志 failed，文件原样，不再尝试', () async {
      final t = await addTask(grace: 0);
      var calls = 0;
      final e = engine(
        unlink: (f) async {
          calls++;
          throw const FileSystemException('denied');
        },
      );
      write('a.jpg', [1, 2]);
      await settle(e, t);
      final l = await lease(t);
      await e.run(t, lease: l);
      expect(calls, 1);
      expect(File('${folder.path}/a.jpg').readAsBytesSync(), [1, 2]);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, '删除失败');
      expect((await db.deleteLogs()).single.result, 'failed');
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l);
      expect(calls, 1);
    });

    test('删除调用“成功”但文件仍在 → 记为失败', () async {
      final t = await addTask(grace: 0);
      final e = engine(unlink: (f) async {});
      write('a.jpg', [1, 2]);
      await settle(e, t);
      await e.run(t, lease: await lease(t));
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      expect((await db.deleteLogs()).single.result, 'failed');
    });

    test('无全部文件访问权限 → 不删', () async {
      final (t, e, l) = await waiting();
      access = false;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
    });

    test('任务暂停 / 宽限未满 / 非删除模式时，删除函数入口直接拒绝', () async {
      final (t, e, l) = await waiting();
      final d = e.deleter;
      expect(await d.deleteSyncedFile(t.id, 'a.jpg', l), DeleteOutcome.refused);
      now = now.add(day * 2);
      await db.setPaused(t.id, true, 'x');
      expect(await d.deleteSyncedFile(t.id, 'a.jpg', l), DeleteOutcome.refused);
      await db.setPaused(t.id, false);
      expect(exists('a.jpg'), isTrue);
      expect(await d.deleteSyncedFile(t.id, 'a.jpg', l), DeleteOutcome.deleted);
    });

    test('租约丢失（被他人接管）→ 中途停止，不删', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      now = now.add(day * 2);
      // 租约过期后被他人接管
      await db.acquireLease(
        t.id,
        'other',
        now:
            now.millisecondsSinceEpoch +
            LeaseHolder.defaultTtl.inMilliseconds * 10,
        ttl: const Duration(days: 30),
      );
      await e.run(await reload(t), lease: l);
      expect(unlinked, isEmpty);
      expect(exists('a.jpg') && exists('b.jpg'), isTrue);
    });

    test('删除阶段可在文件之间安全停止', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
          'c.jpg': [3],
        },
      );
      now = now.add(day * 2);
      await e.run(
        await reload(t),
        lease: l,
        shouldStop: () => unlinked.isNotEmpty,
      );
      expect(unlinked, hasLength(1));
    });
  });

  group('路径与文件类型（检查 5）', () {
    Future<(SyncTask, SyncEngine, LeaseHolder)> withRow(String rel) async {
      final (t, e, l) = await waiting();
      final a = await fileOf(t, 'a.jpg');
      await db.insertFile(t.id, rel, {
        'state': SyncState.waitingDelete,
        'size': a.size,
        'mtime': a.mtime,
        'sha256': a.sha256,
        'item_id': a.itemId,
        'remote_path': a.remotePath,
        'remote_sha256': a.remoteSha256,
        'verified_at': a.verifiedAt,
        'delete_after': a.deleteAfter,
        'del_eligible': 1,
      });
      now = now.add(day * 2);
      return (t, e, l);
    }

    test('相对路径越出任务文件夹（..）→ 不删', () async {
      final outside = File('${tmp.path}/victim.jpg')
        ..writeAsBytesSync([1, 2, 3, 4, 5])
        ..setLastModifiedSync(t0);
      final (t, e, l) = await withRow('../victim.jpg');
      expect(
        await e.deleter.deleteSyncedFile(t.id, '../victim.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(outside.existsSync(), isTrue);
      expect(unlinked, isEmpty);
    });

    test('路径是目录 → 不删（只删单个普通文件）', () async {
      Directory('${folder.path}/dir.jpg').createSync();
      final (t, e, l) = await withRow('dir.jpg');
      expect(
        await e.deleter.deleteSyncedFile(t.id, 'dir.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(Directory('${folder.path}/dir.jpg').existsSync(), isTrue);
      expect(unlinked, isEmpty);
    });

    test('路径是符号链接（指向文件夹外的同内容文件）→ 不删', () async {
      final outside = File('${tmp.path}/real.jpg')
        ..writeAsBytesSync([1, 2, 3, 4, 5])
        ..setLastModifiedSync(t0);
      try {
        Link('${folder.path}/link.jpg').createSync(outside.path);
      } on FileSystemException {
        markTestSkipped('本机无创建符号链接权限（07 §1）');
        return;
      }
      final (t, e, l) = await withRow('link.jpg');
      expect(
        await e.deleter.deleteSyncedFile(t.id, 'link.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(outside.existsSync(), isTrue);
      expect(Link('${folder.path}/link.jpg').existsSync(), isTrue);
      expect(unlinked, isEmpty);
    });

    test('中间目录是符号链接 → 不删', () async {
      final real = Directory('${tmp.path}/elsewhere')..createSync();
      File('${real.path}/a.jpg')
        ..writeAsBytesSync([1, 2, 3, 4, 5])
        ..setLastModifiedSync(t0);
      try {
        Link('${folder.path}/sub').createSync(real.path);
      } on FileSystemException {
        markTestSkipped('本机无创建符号链接权限（07 §1）');
        return;
      }
      final (t, e, l) = await withRow('sub/a.jpg');
      expect(
        await e.deleter.deleteSyncedFile(t.id, 'sub/a.jpg', l),
        isNot(DeleteOutcome.deleted),
      );
      expect(File('${real.path}/a.jpg').existsSync(), isTrue);
    });
  });

  group('模式切换（08 §9.4，A13）', () {
    test('删除 → 保留：uploaded / waiting_delete 全部转 kept，之后不删', () async {
      final t = await addTask(grace: 3);
      final e = engine();
      write('a.jpg', [1]);
      write('b.jpg', [2]);
      await settle(e, t);
      srv.verifyStatus = (id) => id == 2 ? 'offline' : null; // b 留在 uploaded
      final l = await lease(t);
      await e.run(t, lease: l);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
      expect((await fileOf(t, 'b.jpg')).state, SyncState.uploaded);
      await db.setMode(t.id, 'keep', graceDays: 3);
      for (final rel in ['a.jpg', 'b.jpg']) {
        final f = await fileOf(t, rel);
        expect(f.state, SyncState.kept);
        expect(f.reason, isNull);
      }
      srv.verifyStatus = null;
      now = now.add(day * 10);
      await e.run(await reload(t), lease: l);
      // 再改回删除：之前的文件已是 kept，不纳入
      await db.setMode(t.id, 'delete', graceDays: 0);
      now = now.add(day * 10);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg') && exists('b.jpg'), isTrue);
      expect(unlinked, isEmpty);
    });

    test('P2/P3 保留模式已上传的 kept 记录，改为删除后不被删除；之后的新文件才删', () async {
      final t = await addTask(mode: 'keep');
      final e = engine();
      write('old.jpg', [1]);
      await settle(e, t);
      final l = await lease(t);
      await e.run(t, lease: l);
      expect((await fileOf(t, 'old.jpg')).state, SyncState.kept);
      await db.setMode(t.id, 'delete', graceDays: 0);
      write('new.jpg', [2], mtime: t0.add(const Duration(minutes: 1)));
      await settle(e, await reload(t));
      now = now.add(day);
      await e.run(await reload(t), lease: l);
      expect(exists('old.jpg'), isTrue);
      expect(exists('new.jpg'), isFalse);
      expect((await fileOf(t, 'old.jpg')).state, SyncState.kept);
    });

    test('数据库 v2 升级到 v3：已有 kept 记录不可删（del_eligible 默认 0）', () async {
      final path = '${tmp.path}/up.db';
      final v2 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 2,
          onCreate: (d, _) async {
            final schema = await SyncDb.open(
              factory: databaseFactoryFfi,
              path: inMemoryDatabasePath,
            );
            final rows = await schema.db.rawQuery(
              "SELECT sql FROM sqlite_master WHERE type='table' AND name IN "
              "('sync_tasks','sync_leases','sync_meta')",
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
              'last_error TEXT, next_retry_at INTEGER, reason TEXT, PRIMARY KEY(task_id, rel))',
            );
            await d.execute(
              'CREATE TABLE delete_log(id INTEGER PRIMARY KEY AUTOINCREMENT, '
              'task_id INTEGER NOT NULL, src TEXT NOT NULL, share_id TEXT NOT NULL, '
              'server_id TEXT NOT NULL, remote_path TEXT, size INTEGER NOT NULL, '
              'sha256 TEXT NOT NULL, deleted_at INTEGER NOT NULL, result TEXT NOT NULL)',
            );
            await d.insert('sync_files', {
              'task_id': 1,
              'rel': 'x.jpg',
              'state': 'kept',
            });
          },
        ),
      );
      await v2.close();
      final up = await SyncDb.open(factory: databaseFactoryFfi, path: path);
      final f = (await up.file(1, 'x.jpg'))!;
      expect(f.delEligible, isFalse);
      expect(f.noDelete, isFalse);
      await up.close();
    });
  });

  group('熔断（08 §9.6，A5）', () {
    test('熔断后其他到期文件也不删；手动恢复后才删', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      srv.items.first.disk = [7]; // a 在电脑上被改
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg') && exists('b.jpg'), isTrue);
      expect((await reload(t)).breaker, isTrue);
      now = now.add(day);
      await e.run(await reload(t), lease: l);
      expect(exists('b.jpg'), isTrue);
      expect(await db.affectedByBreaker(t.id), hasLength(1));
      await db.resumeDeletes(t.id);
      await e.run(await reload(t), lease: l);
      expect(exists('b.jpg'), isFalse);
      expect(exists('a.jpg'), isTrue);
    });

    test('最近 50 次 verify 中非 ok（offline / error 除外）超过 5 次 → 熔断', () async {
      final files = {
        for (var i = 0; i < 8; i++) 'f$i.jpg': [i],
      };
      final t = await addTask(grace: 1);
      final e = engine();
      files.forEach(write);
      await settle(e, t);
      srv.verifyStatus = (id) => id <= 6 ? 'missing' : null;
      final l = await lease(t);
      await e.run(t, lease: l);
      expect((await reload(t)).breaker, isTrue);
      expect(breakers.single, contains('确认失败过多'));
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(unlinked, isEmpty);
    });

    test('offline / error 不计入失败率', () async {
      final files = {
        for (var i = 0; i < 8; i++) 'f$i.jpg': [i],
      };
      final t = await addTask(grace: 1);
      final e = engine();
      files.forEach(write);
      await settle(e, t);
      srv.verifyStatus = (id) => id.isEven ? 'offline' : 'error';
      await e.run(t, lease: await lease(t));
      expect((await reload(t)).breaker, isFalse);
    });

    test('回执 sha256 与本地不一致 → 熔断', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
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
      await e.run(t, lease: await lease(t));
      expect((await reload(t)).breaker, isTrue);
      expect(exists('a.jpg'), isTrue);
    });

    test('507 空间不足 → 熔断（并暂停上传）', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      srv.intercept = (req) => req.url.path == '/api/sync/init'
          ? FakeSyncServer.error(507, 'INSUFFICIENT_STORAGE')
          : null;
      await e.run(t, lease: await lease(t));
      final task = await reload(t);
      expect(task.breaker, isTrue);
      expect(task.paused, isTrue);
    });

    test('A12 对账：waiting_delete 在 manifest 中找不到 → kept + 熔断', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      srv.items.removeAt(0);
      final r = await e.refreshIndex(await reload(t));
      expect(r.anomalies, 1);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      expect((await fileOf(t, 'b.jpg')).state, SyncState.waitingDelete);
      expect((await reload(t)).breaker, isTrue);
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('b.jpg'), isTrue);
    });

    test('A14 手机时间倒退超过 1 小时 → 全局熔断', () async {
      // 宽限 1 天；手机时间先跳到 3 天后运行一次（到期前已记下最高时间——这里先推迟到期只记时间）
      final (t, e, l) = await waiting(grace: 30);
      now = now.add(day * 3);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      // 再倒退 2 小时，并把宽限改为 0（已到期）：时间不可信 → 全局熔断，不删
      now = now.subtract(const Duration(hours: 2));
      await db.setMode(t.id, 'delete', graceDays: 0);
      await e.run(await reload(t), lease: l);
      expect(await db.globalBreaker(), isNotNull);
      expect(exists('a.jpg'), isTrue);
      // 用户确认恢复：高水位重置为当前时间，不会因同一次倒退再次熔断
      await db.resumeGlobalBreaker(now.millisecondsSinceEpoch);
      await e.run(await reload(t), lease: l);
      expect(await db.globalBreaker(), isNull);
      expect(exists('a.jpg'), isFalse);
    });

    test('A14 连接的电脑与任务不符 → 不删', () async {
      final (t, _, l) = await waiting();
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
        hasAccess: () async => true,
        unlinkForTest: (f) async =>
            unlinked.add((path: f.path, bytes: [], verify: null)),
      );
      now = now.add(day * 2);
      expect(
        await other.deleter.deleteSyncedFile(t.id, 'a.jpg', l),
        DeleteOutcome.refused,
      );
      expect(unlinked, isEmpty);
    });
  });

  group('删除日志与取回（08 §9.9）', () {
    Future<DeleteLogEntry> deletedOne(List<int> bytes) async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('2026/a.jpg', bytes);
      await settle(e, t);
      await e.run(t, lease: await lease(t));
      expect(exists('2026/a.jpg'), isFalse);
      return (await db.deleteLogs()).single;
    }

    test('取回到原路径：校验 sha256 后改名到位，记为保留且不再删除', () async {
      final log = await deletedOne([1, 2, 3, 4]);
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
      );
      expect(r.ok, isTrue, reason: r.message);
      expect(r.path, '${folder.path}/2026/a.jpg');
      expect(File(r.path!).readAsBytesSync(), [1, 2, 3, 4]);
      final f = await fileOf((await db.tasks()).single, '2026/a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.noDelete, isTrue);
      // 没有遗留临时文件
      expect(
        Directory('${folder.path}/2026')
            .listSync()
            .map((x) => x.path.split(RegExp(r'[/\\]')).last),
        ['a.jpg'],
      );
      // 取回后再同步：不会再上传、不会再删除
      final t = (await db.tasks()).single;
      final e = engine();
      final l = await lease(t);
      now = now.add(day * 30);
      await settle(e, t);
      await e.run(await reload(t), lease: l);
      expect(File(r.path!).existsSync(), isTrue);
    });

    test('原路径已有文件 → 绝不覆盖，另存为带序号的名字', () async {
      final log = await deletedOne([1, 2, 3, 4]);
      write('2026/a.jpg', [7, 7]);
      write('2026/a (1).jpg', [8, 8]);
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
      );
      expect(r.ok, isTrue, reason: r.message);
      expect(r.path, '${folder.path}/2026/a (2).jpg');
      expect(File('${folder.path}/2026/a.jpg').readAsBytesSync(), [7, 7]);
      expect(File('${folder.path}/2026/a (1).jpg').readAsBytesSync(), [8, 8]);
      expect(File(r.path!).readAsBytesSync(), [1, 2, 3, 4]);
    });

    test('下载内容校验不一致 → 不写入目标、不留临时文件', () async {
      final log = await deletedOne([1, 2, 3, 4]);
      srv.items.single.disk = [1, 2, 3, 5];
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
      );
      expect(r.ok, isFalse);
      final dir = Directory('${folder.path}/2026');
      expect(dir.listSync(), isEmpty);
    });

    test('电脑上已没有这个文件 → 提示，不写任何文件', () async {
      final log = await deletedOne([1, 2, 3, 4]);
      srv.items.single.disk = null;
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
      );
      expect(r.ok, isFalse);
      expect(r.message, contains('电脑上已没有这个文件'));
      expect(Directory('${folder.path}/2026').listSync(), isEmpty);
    });

    test('没有下载权限 → 提示文件在电脑上的位置', () async {
      final log = await deletedOne([1, 2, 3, 4]);
      srv.intercept = (req) => req.url.path == '/api/download'
          ? FakeSyncServer.error(403, 'FORBIDDEN')
          : null;
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
      );
      expect(r.ok, isFalse);
      expect(r.message, contains('照片/测试手机/Camera/2026/a.jpg'));
    });
  });

  test('A1 R8 属性测试：随机注入 verify 结果、网络错误、本地改动、电脑端改动、中途停止，'
      '被删除的文件删除前一刻都 verify ok 且电脑上的字节与本地逐字节一致', () async {
    var totalDeleted = 0, totalKept = 0;
    for (final seed in [1, 2, 3, 4, 5]) {
      final rnd = Random(seed);
      final dir = Directory('${tmp.path}/s$seed')..createSync();
      final id = await db.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: dir.path,
        folderName: 'S$seed',
        now: 0,
        mode: 'delete',
        graceDays: rnd.nextInt(2),
      );
      var t = (await db.task(id))!;
      final e = engine();
      final l = await lease(t, 'p$seed');
      for (var i = 0; i < 10; i++) {
        final f = File('${dir.path}/f$i.bin');
        f.writeAsBytesSync([
          for (var j = 0; j < 1 + rnd.nextInt(12); j++) rnd.nextInt(256),
        ]);
        f.setLastModifiedSync(t0.add(Duration(seconds: i)));
      }
      const statuses = [
        'ok',
        'mismatch',
        'missing',
        'unknown',
        'offline',
        'error',
      ];
      srv.verifyStatus = (_) => rnd.nextDouble() < 0.25
          ? statuses[rnd.nextInt(statuses.length)]
          : null;
      srv.intercept = (req) {
        if (req.url.path == '/api/ping') return null;
        final x = rnd.nextDouble();
        if (x < 0.05) throw http.ClientException('x');
        if (x < 0.08) return FakeSyncServer.error(500, 'INTERNAL');
        return null;
      };
      unlinked.clear();
      final verifiesBefore = srv.verifies.length;
      for (var round = 0; round < 25; round++) {
        // 本地改动：改内容（同大小同 mtime）/ 改大小
        if (rnd.nextDouble() < 0.2) {
          final files = dir.listSync().whereType<File>().toList();
          if (files.isNotEmpty) {
            final f = files[rnd.nextInt(files.length)];
            final b = f.readAsBytesSync();
            final m = f.lastModifiedSync();
            if (rnd.nextBool() && b.isNotEmpty) {
              b[0] ^= 1;
              f.writeAsBytesSync(b);
            } else {
              f.writeAsBytesSync([...b, 1]);
            }
            f.setLastModifiedSync(m);
          }
        }
        // 电脑端改动：改内容 / 移走
        if (rnd.nextDouble() < 0.15 && srv.items.isNotEmpty) {
          final it = srv.items[rnd.nextInt(srv.items.length)];
          if (rnd.nextBool()) {
            it.disk = null;
          } else if (it.disk != null && it.disk!.isNotEmpty) {
            it.disk![0] ^= 1;
          }
        }
        if (rnd.nextDouble() < 0.2) await db.resumeDeletes(id);
        await db.setPaused(id, false);
        t = (await db.task(id))!;
        await e.scanner.scan(t);
        await e.run(t, lease: l, shouldStop: () => rnd.nextDouble() < 0.03);
        now = now.add(Duration(hours: 6 + rnd.nextInt(24)));
      }
      // 断言：每个被删除的文件，删除调用前最近一次 verify 正是它的当场确认、结果 ok，
      // 且当时电脑磁盘上的字节 == 删除前一刻本地的字节
      expect(srv.verifies.length, greaterThan(verifiesBefore));
      final rows = await db.files(id);
      final logs = [
        for (final g in await db.deleteLogs())
          if (g.taskId == id && g.result == 'ok') g,
      ];
      expect(logs.length, unlinked.length);
      for (final u in unlinked) {
        final log = logs.firstWhere((g) => g.src == u.path);
        final row = rows[u.path.substring(dir.path.length + 1)]!;
        expect(row.state, SyncState.deleted);
        final last = u.verify!;
        expect(last.itemId, row.itemId, reason: 'seed $seed ${u.path}');
        expect(last.status, 'ok', reason: 'seed $seed ${u.path}');
        expect(last.disk, u.bytes, reason: 'seed $seed ${u.path}');
        expect(sha256.convert(u.bytes).toString(), log.sha256);
      }
      // 未被删除的文件都还在原处
      for (final f in (await db.files(id)).values) {
        final p = '${dir.path}/${f.rel}';
        if (f.state == SyncState.deleted) {
          expect(File(p).existsSync(), isFalse);
        }
      }
      totalDeleted += unlinked.length;
      totalKept += rows.values.where((f) => f.state == SyncState.kept).length;
      srv.verifyStatus = null;
      srv.intercept = null;
    }
    // 不是空跑：既有删除，也有因注入异常而保留的
    expect(totalDeleted, greaterThan(5));
    expect(totalKept, greaterThan(0));
  });
}
