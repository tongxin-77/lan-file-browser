import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lfb_app/api/api_exception.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/models/server.dart';
import 'package:lfb_app/pages/sync_add_page.dart';
import 'package:lfb_app/pages/sync_log_page.dart';
import 'package:lfb_app/pages/sync_page.dart';
import 'package:lfb_app/services/sync_controller.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_delete.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_lease.dart';
import 'package:lfb_app/services/sync_policy.dart';
import 'package:lfb_app/services/sync_restore.dart';
import 'package:lfb_app/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 代码审查第 C 批：删除保护（08 §4 R15–R17、§9.4–9.9）。
void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late Directory folder;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;
  late StorageInfo? storage;
  late List<String> unlinked;

  final t0 = DateTime(2026, 1, 1);
  const day = Duration(days: 1);
  const primary = '/storage/emulated/0';

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_c_');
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
    storage = const StorageInfo(sdk: 33, primary: primary);
    unlinked = [];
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

  String shaOf(List<int> b) => sha256.convert(b).toString();

  /// 在转发给假服务端前先执行 [before]（可异步改数据库，模拟并发）。
  LfbClient hooked(Future<void> Function(http.BaseRequest req) before) =>
      LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        serverId: 'srv',
        httpClient: MockClient((req) async {
          await before(req);
          final copy = http.Request(req.method, req.url)
            ..headers.addAll(req.headers)
            ..bodyBytes = req.bodyBytes;
          return http.Response.fromStream(await srv.client.send(copy));
        }),
      );

  SyncEngine engine({LfbClient? c}) => SyncEngine(
    db: db,
    client: c ?? client,
    clock: () => now,
    hasher: hasher,
    chunkSize: 4,
    hasAccess: () async => true,
    storageInfo: () async => storage,
    unlinkForTest: (f) async {
      unlinked.add(f.path);
      await f.delete(); // 测试替身：仅删除临时目录中的文件
    },
  );

  Future<SyncTask> addTask({
    String mode = 'delete',
    int grace = 0,
    String? dir,
    String name = 'Camera',
  }) async {
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: dir ?? folder.path,
      folderName: name,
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
      expect((await fileOf(t, rel)).state, SyncState.waitingDelete);
    }
    return (t, e, l);
  }

  group('第 1 条：嵌套同步文件夹（A）', () {
    test('按路径段比较：/DCIM 与 /DCIM2 不重叠；相同、祖先 / 子孙、大小写、. 与 .. 都算重叠', () {
      expect(foldersOverlap('$primary/DCIM', '$primary/DCIM2'), isFalse);
      expect(foldersOverlap('$primary/DCIM2', '$primary/DCIM'), isFalse);
      expect(foldersOverlap('$primary/DCIM', '$primary/DCIM/Camera'), isTrue);
      expect(foldersOverlap('$primary/DCIM/Camera', '$primary/DCIM'), isTrue);
      expect(foldersOverlap('$primary/DCIM/', '$primary/DCIM'), isTrue);
      expect(foldersOverlap('$primary/dcim', '$primary/DCIM/x'), isTrue);
      expect(foldersOverlap('$primary/a/../DCIM', '$primary/DCIM'), isTrue);
      expect(foldersOverlap('$primary/./DCIM//x', '$primary/DCIM/x'), isTrue);
      expect(foldersOverlap('$primary/Download', '$primary/DCIM'), isFalse);
      expect(pathWithin('$primary/DCIM/a.jpg', '$primary/DCIM'), isTrue);
      expect(pathWithin('$primary/DCIM2/a.jpg', '$primary/DCIM'), isFalse);
    });

    test('任一方为删除模式且文件夹重叠 → 冲突；两方都保留 → 允许', () {
      const keepParent = SyncTask(
        id: 1,
        serverId: 'other',
        shareId: 'x',
        shareName: '备份',
        folder: '$primary/DCIM',
        folderName: 'DCIM',
      );
      const delPics = SyncTask(
        id: 2,
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: '$primary/Pictures',
        folderName: 'Pictures',
        mode: 'delete',
      );
      const tasks = [keepParent, delPics];
      SyncTask? c(String f, bool del, [int? except]) => deleteModeConflict(
        tasks,
        folder: f,
        deleteMode: del,
        exceptId: except,
      );
      expect(c('$primary/DCIM/Camera', true)?.id, 1, reason: '新建删除，已有保留（别的电脑）');
      expect(c('$primary/DCIM/Camera', false), isNull, reason: '两方都保留');
      expect(c('$primary/DCIM2', true), isNull);
      expect(c('$primary/Pictures/x', false)?.id, 2, reason: '已有删除，新建保留');
      expect(c(primary, false)?.id, 2, reason: '新建的是祖先');
      expect(c('$primary/Pictures', true, 2), isNull, reason: '改模式时排除自己');
    });

    test('删除前兜底：还有其他任务覆盖该文件 → 不删，转保留并说明冲突', () async {
      final (t, e, l) = await waiting();
      await addTask(mode: 'keep', dir: tmp.path, name: 'all'); // 祖先文件夹
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(unlinked, isEmpty);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, contains('重叠'));
    });

    test('只是名字前缀相同的兄弟文件夹（Camera2）不算覆盖 → 照常删除', () async {
      final (t, e, l) = await waiting();
      Directory('${tmp.path}/Camera2').createSync();
      await addTask(mode: 'keep', dir: '${tmp.path}/Camera2', name: 'C2');
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isFalse);
    });
  });

  group('第 11 条：Android 10 及以下 SD 卡（B）', () {
    test('API ≤ 29 且不在主存储 → 不提供删除；API ≥ 30 或在主存储 → 可以；信息未知 → 不提供', () {
      const old = StorageInfo(sdk: 29, primary: primary);
      expect(sdDeleteBlock('/storage/1234-ABCD/DCIM', old), contains('SD 卡'));
      expect(sdDeleteBlock('$primary/DCIM', old), isNull);
      expect(sdDeleteBlock('${primary}2/DCIM', old), isNotNull);
      expect(
        sdDeleteBlock(
          '/storage/1234-ABCD/DCIM',
          const StorageInfo(sdk: 30, primary: primary),
        ),
        isNull,
      );
      expect(sdDeleteBlock('$primary/DCIM', null), isNotNull);
    });

    test('删除前兜底：API 29 的 SD 卡文件夹 → 不删，转保留并说明', () async {
      final (t, e, l) = await waiting();
      storage = const StorageInfo(sdk: 29, primary: primary); // 测试文件夹不在主存储
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.kept);
      expect(f.reason, contains('SD 卡'));
    });

    test('删除前兜底：存储信息取不到 → 不删，原地等待', () async {
      final (t, e, l) = await waiting();
      storage = null;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
    });

    testWidgets('“确认后删除”置灰并显示原因，点击无效', (tester) async {
      String? picked;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNightTheme(),
          home: Scaffold(
            body: SyncModePicker(
              mode: 'keep',
              graceDays: 7,
              onMode: (m) => picked = m,
              onGrace: (_) {},
              deleteBlocked: '系统不允许删除 SD 卡上的文件',
            ),
          ),
        ),
      );
      expect(find.text('系统不允许删除 SD 卡上的文件'), findsOneWidget);
      await tester.tap(find.text('确认后删除手机上的文件'));
      await tester.pump();
      expect(picked, isNull);
    });
  });

  group('第 2 条：按内容记住保护', () {
    test('保留期上传的文件改名后，删除模式下秒传 → 仍不删', () async {
      final t = await addTask(mode: 'keep');
      final e = engine();
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      final l = await lease(t);
      await e.run(t, lease: l);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      await db.setMode(t.id, 'delete', graceDays: 0);
      File('${folder.path}/a.jpg').renameSync('${folder.path}/b.jpg');
      await settle(e, await reload(t));
      await e.run(await reload(t), lease: l);
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l);
      expect(exists('b.jpg'), isTrue);
      final f = await fileOf(t, 'b.jpg');
      expect(f.state, SyncState.kept);
      expect(f.delEligible, isFalse);
    });

    test('“重新上传”的文件改名后 → 仍不删', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      final l = await lease(t);
      srv.verifyStatus = (_) => 'missing';
      await e.run(t, lease: l);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      srv.verifyStatus = null;
      await db.requeue(t.id, 'a.jpg');
      await e.run(await reload(t), lease: l);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      File('${folder.path}/a.jpg').renameSync('${folder.path}/c.jpg');
      await settle(e, await reload(t));
      await e.run(await reload(t), lease: l);
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l);
      expect(exists('c.jpg'), isTrue);
    });

    test('取回的文件移到子目录后 → 仍不删', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1, 2, 3, 4]);
      await settle(e, t);
      final l = await lease(t);
      await e.run(t, lease: l);
      expect(exists('a.jpg'), isFalse);
      await l.release();
      final log = (await db.deleteLogs()).single;
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
        clock: () => now,
      );
      expect(r.ok, isTrue, reason: r.message);
      Directory('${folder.path}/moved').createSync();
      File(r.path!).renameSync('${folder.path}/moved/a.jpg');
      final l2 = await lease(t, 'again');
      await settle(e, await reload(t));
      await e.run(await reload(t), lease: l2);
      now = now.add(day * 30);
      await e.run(await reload(t), lease: l2);
      expect(exists('moved/a.jpg'), isTrue);
    });

    test('v4 → v5 升级：已有保留 / 永不删除记录的内容进入保护', () async {
      final path = '${tmp.path}/v4.db';
      final v4 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 4,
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
              'checksum_fails INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(task_id, rel))',
            );
            for (final (rel, state, sha, noDel) in [
              ('k.jpg', 'kept', 'k' * 64, 0),
              ('n.jpg', 'pending', 'n' * 64, 1),
              ('w.jpg', 'waiting_delete', 'w' * 64, 0),
            ]) {
              await d.insert('sync_files', {
                'task_id': 1,
                'rel': rel,
                'state': state,
                'sha256': sha,
                'no_delete': noDel,
                'del_eligible': state == 'waiting_delete' ? 1 : 0,
              });
            }
          },
        ),
      );
      await v4.close();
      final up = await SyncDb.open(factory: databaseFactoryFfi, path: path);
      expect(await up.isProtected('k' * 64), isTrue);
      expect(await up.isProtected('n' * 64), isTrue);
      expect(await up.isProtected('w' * 64), isFalse);
      final w = (await up.file(1, 'w.jpg'))!;
      expect(w.delEligible, isTrue);
      await up.close();
    });
  });

  group('第 3 条：恢复全局熔断', () {
    test('时间倒退熔断后用户恢复 → 高水位重置为当前时间，不再立即熔断', () async {
      final (t, e, l) = await waiting(grace: 30);
      now = now.add(day * 3);
      await e.run(await reload(t), lease: l);
      now = now.subtract(const Duration(hours: 2));
      await e.run(await reload(t), lease: l);
      expect(await db.globalBreaker(), isNotNull);
      await db.resumeGlobalBreaker(now.millisecondsSinceEpoch);
      expect(
        await db.meta(SyncDb.clockHighKey),
        '${now.millisecondsSinceEpoch}',
      );
      await e.run(await reload(t), lease: l);
      expect(await db.globalBreaker(), isNull);
    });
  });

  group('第 4 条：暂时无法确认的文件退避，不挡住后面的文件', () {
    test('到期删除：a 得到 offline → 退避跳过，b 照常删除；退避期内不再请求 a', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      srv.verifyStatus = (id) => id == 1 ? 'offline' : null;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(exists('b.jpg'), isFalse);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.waitingDelete);
      final before = verifyCalls();
      await e.run(await reload(t), lease: l);
      expect(verifyCalls(), before, reason: '退避期内不再确认 a');
      srv.verifyStatus = null;
      now = now.add(const Duration(hours: 7)); // 超过退避上限
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isFalse);
    });

    test('到期删除：a 的 verify 500 → 退避，b 照常删除', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      srv.intercept = (req) =>
          req.url.path == '/api/sync/verify' && req.body.contains('"itemId":1')
          ? FakeSyncServer.error(500, 'INTERNAL')
          : null;
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
      expect(exists('b.jpg'), isFalse);
    });

    test('首次确认：a 得到 error → 退避跳过，b 照常确认并删除', () async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('a.jpg', [1]);
      write('b.jpg', [2]);
      await settle(e, t);
      srv.verifyStatus = (id) => id == 1 ? 'error' : null;
      await e.run(t, lease: await lease(t));
      expect((await fileOf(t, 'a.jpg')).state, SyncState.uploaded);
      expect(exists('a.jpg'), isTrue);
      expect(exists('b.jpg'), isFalse);
    });

    test('电脑整体连不上 → 结束本阶段（不逐个文件重试）', () async {
      final (t, e, l) = await waiting(
        files: {
          'a.jpg': [1],
          'b.jpg': [2],
        },
      );
      srv.intercept = (req) => req.url.path == '/api/sync/verify'
          ? throw http.ClientException('down')
          : null;
      final before = verifyCalls();
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(verifyCalls(), before + 1);
      expect(exists('a.jpg') && exists('b.jpg'), isTrue);
    });
  });

  group('第 5 条：宽限天数按当前设置', () {
    test('首次确认期间调大宽限 → 到期时间按新天数，不在本次删除', () async {
      final t = await addTask(grace: 0);
      var first = true;
      final e = engine(
        c: hooked((req) async {
          if (req.url.path == '/api/sync/verify' && first) {
            first = false;
            await db.setMode(t.id, 'delete', graceDays: 7);
          }
        }),
      );
      write('a.jpg', [1, 2]);
      await settle(e, t);
      await e.run(t, lease: await lease(t));
      expect(exists('a.jpg'), isTrue);
      final f = await fileOf(t, 'a.jpg');
      expect(f.state, SyncState.waitingDelete);
      expect(f.deleteAfter, f.verifiedAt! + 7 * day.inMilliseconds);
    });

    test('删除时按“首次确认时间 + 当前宽限”复核', () async {
      final (t, e, l) = await waiting();
      await db.updateTask(t.id, {'grace_days': 7}); // 不经 setMode，到期时间未重算
      now = now.add(day * 2);
      expect(
        await e.deleter.deleteSyncedFile(t.id, 'a.jpg', l),
        DeleteOutcome.refused,
      );
      expect(exists('a.jpg'), isTrue);
      now = now.add(day * 6);
      expect(
        await e.deleter.deleteSyncedFile(t.id, 'a.jpg', l),
        DeleteOutcome.deleted,
      );
    });
  });

  group('第 6 条：写 del_eligible 用当前数据库状态', () {
    test('上传期间该记录被标记永不删除 → 回执写入时不可删', () async {
      final t = await addTask(grace: 0);
      final e = engine(
        c: hooked((req) async {
          if (req.url.path.endsWith('/commit')) {
            await db.updateFile(t.id, 'a.jpg', {'no_delete': 1});
          }
        }),
      );
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      await e.run(t); // 不进入删除阶段：只看回执写入的结果
      final f = await fileOf(t, 'a.jpg');
      expect(f.delEligible, isFalse);
      expect(f.state, SyncState.kept);
    });

    test('上传期间该内容进入保护 → 回执写入时不可删', () async {
      final t = await addTask(grace: 0);
      final e = engine(
        c: hooked((req) async {
          if (req.url.path.endsWith('/commit')) {
            await db.protect(shaOf([1, 2, 3]), 'test');
          }
        }),
      );
      write('a.jpg', [1, 2, 3]);
      await settle(e, t);
      await e.run(t, lease: await lease(t));
      expect(exists('a.jpg'), isTrue);
      expect((await fileOf(t, 'a.jpg')).delEligible, isFalse);
    });

    test('受保护的内容即使已是 waiting_delete 也不删', () async {
      final (t, e, l) = await waiting();
      await db.protect(shaOf([1, 2, 3, 4, 5]), 'test');
      now = now.add(day * 2);
      await e.run(await reload(t), lease: l);
      expect(exists('a.jpg'), isTrue);
    });
  });

  group('第 7 / 9 条：取回', () {
    Future<(SyncTask, DeleteLogEntry)> deletedOne() async {
      final t = await addTask(grace: 0);
      final e = engine();
      write('2026/a.jpg', [1, 2, 3, 4]);
      await settle(e, t);
      final l = await lease(t);
      await e.run(t, lease: l);
      await l.release();
      expect(exists('2026/a.jpg'), isFalse);
      return (t, (await db.deleteLogs()).single);
    }

    test('任务正在同步（租约被占）→ 提示稍后再试，不下载、不写文件', () async {
      final (t, log) = await deletedOne();
      await lease(t, 'bg-x');
      srv.log.clear();
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
        clock: () => now,
      );
      expect(r.ok, isFalse);
      expect(r.message, contains('稍后'));
      expect(srv.log, isNot(contains('GET /api/download')));
      expect(Directory('${folder.path}/2026').listSync(), isEmpty);
    });

    test('取回先写内容保护；取回期间持有并释放任务租约', () async {
      final (t, log) = await deletedOne();
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
        clock: () => now,
      );
      expect(r.ok, isTrue, reason: r.message);
      expect(await db.isProtected(log.sha256), isTrue);
      expect(await db.leaseOwner(t.id, now.millisecondsSinceEpoch), isNull);
    });

    test('落位成功但标记失败 → 如实提示，文件在、内容受保护', () async {
      final (_, log) = await deletedOne();
      await db.db.execute('DROP TABLE sync_files');
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
        clock: () => now,
      );
      expect(r.ok, isTrue);
      expect(r.message, contains('未能标记'));
      expect(r.message, contains('请勿开启删除'));
      expect(File('${folder.path}/2026/a.jpg').existsSync(), isTrue);
      expect(await db.isProtected(log.sha256), isTrue);
    });

    test('markRestored：已有记录（含 deleted）或没有记录都成功，重复调用不报错', () async {
      final t = await addTask();
      await db.insertFile(t.id, 'x.jpg', {'state': SyncState.deleted});
      for (final rel in ['x.jpg', 'y.jpg', 'y.jpg']) {
        await db.markRestored(t.id, rel, size: 1, mtime: 2, sha256: 's' * 64);
        final f = await fileOf(t, rel);
        expect(f.state, SyncState.kept);
        expect(f.noDelete, isTrue);
      }
    });

    test('任务已移除：不需要租约也能取回，仍校验、不覆盖、写内容保护', () async {
      final (t, log) = await deletedOne();
      final ctl = SyncController(db: db, engine: engine(), clock: () => now);
      expect(await ctl.removeTask(t.id), isTrue);
      ctl.dispose();
      write('2026/a.jpg', [9]);
      final r = await restoreFromPc(
        db: db,
        client: client,
        log: log,
        hasher: hasher,
        clock: () => now,
      );
      expect(r.ok, isTrue, reason: r.message);
      expect(r.path, '${folder.path}/2026/a (1).jpg');
      expect(File('${folder.path}/2026/a.jpg').readAsBytesSync(), [9]);
      expect(await db.isProtected(log.sha256), isTrue);
    });

    testWidgets('同步页有全局“删除记录”入口，能看到已移除任务的记录', (tester) async {
      await tester.runAsync(() async {
        await db.insertDeleteLog(
          task: const SyncTask(
            id: 42,
            serverId: 'srv',
            shareId: 'k3',
            shareName: '照片',
            folder: '/storage/emulated/0/Old',
            folderName: 'Old',
          ),
          src: '/storage/emulated/0/Old/gone.jpg',
          remotePath: '测试手机/Old/gone.jpg',
          size: 3,
          sha256: 'g' * 64,
          now: 0,
        );
        await db.finishDeleteLog(1, 'ok');
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNightTheme(),
          home: SyncPage(
            server: const SavedServer(
              serverId: 'srv',
              name: 'PC',
              lastIp: 'h',
              port: 1,
            ),
            client: client,
            db: db,
            checkAccess: () async => true,
            notificationsAllowed: () async => true,
            batteryUnrestricted: () async => true,
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.tap(find.text('删除记录'));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      expect(find.byType(SyncLogPage), findsOneWidget);
      expect(find.text('gone.jpg'), findsOneWidget);
    });
  });

  group('第 8 条：openDownload 与取回的失败路径', () {
    LfbClient streaming(
      Future<http.StreamedResponse> Function(http.BaseRequest req) h, {
      void Function()? onUnauthorized,
    }) => LfbClient(
      host: 'h',
      port: 1,
      token: 't',
      serverId: 'srv',
      httpClient: MockClient.streaming((req, _) => h(req)),
      onUnauthorized: onUnauthorized,
    );

    const log = DeleteLogEntry(
      id: 1,
      taskId: 999,
      src: '/nowhere/a.jpg',
      shareId: 'k3',
      shareName: '照片',
      serverId: 'srv',
      remotePath: 'p/a.jpg',
      size: 4,
      sha256: 'x',
      deletedAt: 0,
      result: 'ok',
    );

    test('401 → 调用 onUnauthorized 并抛 ApiException', () async {
      var called = 0;
      final c = streaming(
        (_) async => http.StreamedResponse(
          Stream.value(
            '{"error":{"code":"UNAUTHORIZED","message":"x"}}'.codeUnits,
          ),
          401,
        ),
        onUnauthorized: () => called++,
      );
      await expectLater(
        c.openDownload('k3', 'p/a.jpg'),
        throwsA(isA<ApiException>()),
      );
      expect(called, 1);
    });

    test('错误响应正文读取失败 → NetworkException（不是 ClientException）', () async {
      final c = streaming(
        (_) async => http.StreamedResponse(
          Stream<List<int>>.error(http.ClientException('reset')),
          500,
        ),
      );
      await expectLater(
        c.openDownload('k3', 'p/a.jpg'),
        throwsA(isA<NetworkException>()),
      );
    });

    test('正文长时间没有数据 → 空闲超时，以 NetworkException 结束并取消连接', () async {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      final c = streaming((_) async => http.StreamedResponse(body.stream, 200));
      final res = await c.openDownload(
        'k3',
        'p/a.jpg',
        idle: const Duration(milliseconds: 100),
      );
      body.add([1]);
      await expectLater(res.stream.toBytes(), throwsA(isA<NetworkException>()));
      expect(cancelled, isTrue);
    });

    test('正文读取出错 → NetworkException', () async {
      final c = streaming(
        (_) async => http.StreamedResponse(
          Stream<List<int>>.error(const SocketException('x')),
          200,
        ),
      );
      final res = await c.openDownload('k3', 'p/a.jpg');
      await expectLater(res.stream.toBytes(), throwsA(isA<NetworkException>()));
    });

    test('取回：建目录失败 → 取消响应流，返回失败结果', () async {
      final blocker = File('${tmp.path}/blocker')..writeAsBytesSync([0]);
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      final c = streaming((_) async => http.StreamedResponse(body.stream, 200));
      final r = await restoreFromPc(
        db: db,
        client: c,
        log: DeleteLogEntry(
          id: 1,
          taskId: 999,
          src: '${blocker.path}/sub/a.jpg',
          shareId: 'k3',
          shareName: '照片',
          serverId: 'srv',
          remotePath: 'p/a.jpg',
          size: 4,
          sha256: 'x',
          deletedAt: 0,
          result: 'ok',
        ),
        hasher: hasher,
      );
      expect(r.ok, isFalse);
      expect(cancelled, isTrue);
      await body.close();
    });

    test('取回：下载中途出错 → 失败结果，不留临时文件', () async {
      final dir = Directory('${tmp.path}/r')..createSync();
      final c = streaming(
        (_) async => http.StreamedResponse(
          Stream<List<int>>.fromFutures([
            Future.value([1, 2]),
            Future.error(http.ClientException('reset')),
          ]),
          200,
        ),
      );
      final r = await restoreFromPc(
        db: db,
        client: c,
        log: DeleteLogEntry(
          id: 1,
          taskId: 999,
          src: '${dir.path}/a.jpg',
          shareId: 'k3',
          shareName: '照片',
          serverId: 'srv',
          remotePath: 'p/a.jpg',
          size: 4,
          sha256: 'x',
          deletedAt: 0,
          result: 'ok',
        ),
        hasher: hasher,
      );
      expect(r.ok, isFalse);
      expect(dir.listSync(), isEmpty);
    });

    test('取回：openDownload 的错误分支抛 ClientException → 仍返回结果（不抛出）', () async {
      final c = streaming(
        (_) async => http.StreamedResponse(
          Stream<List<int>>.error(http.ClientException('reset')),
          500,
        ),
      );
      final r = await restoreFromPc(db: db, client: c, log: log);
      expect(r.ok, isFalse);
    });
  });

  group('第 10 条：移除任务', () {
    test('sync_db.dart 不使用事务（同步代码不得跨引擎使用事务）', () {
      final src = File('lib/services/sync_db.dart').readAsStringSync();
      expect(src.contains('transaction('), isFalse);
    });

    test('任务被其他执行者持有租约 → 不移除，返回 false', () async {
      final t = await addTask();
      await lease(t, 'bg-x');
      final ctl = SyncController(db: db, engine: engine(), clock: () => now);
      expect(await ctl.removeTask(t.id), isFalse);
      expect(await db.task(t.id), isNotNull);
      ctl.dispose();
    });

    test('移除：先保护已上传内容，再删记录；删除日志保留', () async {
      final (t, e, l) = await waiting();
      await l.release();
      final ctl = SyncController(db: db, engine: e, clock: () => now);
      expect(await ctl.removeTask(t.id), isTrue);
      ctl.dispose();
      expect(await db.task(t.id), isNull);
      expect(await db.files(t.id), isEmpty);
      expect(await db.isProtected(shaOf([1, 2, 3, 4, 5])), isTrue);
    });
  });
}
