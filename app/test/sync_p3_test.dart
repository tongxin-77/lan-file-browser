import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/models/server.dart';
import 'package:lfb_app/services/sync_background.dart';
import 'package:lfb_app/services/sync_controller.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_lease.dart';
import 'package:lfb_app/services/sync_policy.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 手机文件夹同步 P3（08 §9.7、§12）：租约互斥、仅 Wi-Fi、播放暂停、后台入口安全退出、
/// 被系统停止后会话保留且只往保留方向退。
void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late Directory folder;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;

  final t0 = DateTime(2026, 1, 1);
  const server = SavedServer(serverId: 'srv', name: 'PC', lastIp: 'h', port: 1);
  const wifi = NetState(wifi: true, unmetered: true);
  const noWifi = NetState(wifi: false, unmetered: false);
  const hotspot = NetState(wifi: true, unmetered: false);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_p3_');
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
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  File write(String rel, List<int> bytes) {
    final f = File('${folder.path}/$rel')..createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    f.setLastModifiedSync(t0);
    return f;
  }

  Future<String> hasher(String path) async =>
      sha256.convert(await File(path).readAsBytes()).toString();

  Future<SyncTask> addTask({
    bool wifiOnly = true,
    String name = 'Camera',
  }) async {
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: folder.path,
      folderName: name,
      now: 0,
      wifiOnly: wifiOnly,
    );
    return (await db.task(id))!;
  }

  SyncEngine engine({int chunk = 4}) => SyncEngine(
    db: db,
    client: client,
    clock: () => now,
    hasher: hasher,
    chunkSize: chunk,
  );

  /// 两次扫描间隔 61 秒：稳定文件进入 pending。
  Future<void> settle(SyncTask t) async {
    final e = engine();
    await e.scanner.scan(t);
    now = now.add(const Duration(seconds: 61));
    await e.scanner.scan(t);
  }

  Future<SyncFile> fileOf(SyncTask t, String rel) async =>
      (await db.file(t.id, rel))!;

  int syncRequests() => srv.log.where((l) => l.contains('/api/sync/')).length;

  BackgroundSync bg({
    List<(SavedServer, String)>? creds,
    LfbClient Function(SavedServer, String)? make,
    ValueListenable<bool>? playing,
    NetState? net = wifi,
    FakeHost? host,
    Duration plainLimit = const Duration(minutes: 9),
    Duration heartbeat = const Duration(seconds: 30),
    Future<bool> Function()? access,
  }) => BackgroundSync(
    db: db,
    loadServers: () async => creds ?? [(server, 't')],
    clientFor: make ?? (_, _) => client,
    host: host ?? FakeHost(),
    network: () async => net,
    playback: playing,
    hasAccess: access,
    clock: () => now,
    hasher: hasher,
    chunkSize: 4,
    plainLimit: plainLimit,
    heartbeat: heartbeat,
    progressEvery: const Duration(milliseconds: 5),
  );

  /// 轮询直到 [cond] 为真（真实时间，最多约 5 秒）。
  Future<void> until(FutureOr<bool> Function() cond) async {
    for (var i = 0; i < 500; i++) {
      if (await cond()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('等待超时');
  }

  group('租约互斥（08 §9.7 单实例）', () {
    const ttl = Duration(minutes: 2);
    int ms() => now.millisecondsSinceEpoch;

    test('并发获取同一任务：只有一个执行者成功', () async {
      for (var round = 0; round < 20; round++) {
        final owners = ['ui-$round', 'bg-$round', 'fg-$round'];
        final got = await Future.wait([
          for (final o in owners)
            db.acquireLease(round, o, now: ms(), ttl: ttl),
        ]);
        expect(got.where((g) => g), hasLength(1), reason: 'round $round');
        final winner = owners[got.indexOf(true)];
        expect(await db.leaseOwner(round, ms()), winner);
        await db.releaseLease(round, winner);
      }
    });

    test('持有者心跳超时（2 分钟）后可被接管；原持有者续期失败、立即标记丢失', () async {
      final a = await LeaseHolder.acquire(db, 1, 'ui-a', clock: () => now);
      expect(a, isNotNull);
      expect(await db.acquireLease(1, 'bg-b', now: ms(), ttl: ttl), isFalse);
      now = now.add(const Duration(minutes: 1));
      expect(await a!.renew(), isTrue); // 正常心跳续期
      now = now.add(const Duration(minutes: 1, seconds: 59));
      expect(await db.acquireLease(1, 'bg-b', now: ms(), ttl: ttl), isFalse);
      now = now.add(const Duration(seconds: 2)); // 超过上次续期 + 2 分钟
      expect(await db.acquireLease(1, 'bg-b', now: ms(), ttl: ttl), isTrue);
      expect(await a.renew(), isFalse);
      expect(a.lost, isTrue);
      await a.release(); // 只释放自己的：不影响接管者
      expect(await db.leaseOwner(1, ms()), 'bg-b');
    });

    test('正常释放后他人立即可取；非持有者释放无效；同一持有者可重入', () async {
      expect(await db.acquireLease(1, 'ui-a', now: ms(), ttl: ttl), isTrue);
      expect(await db.acquireLease(1, 'ui-a', now: ms(), ttl: ttl), isTrue);
      await db.releaseLease(1, 'bg-b');
      expect(await db.acquireLease(1, 'bg-b', now: ms(), ttl: ttl), isFalse);
      await db.releaseLease(1, 'ui-a');
      expect(await db.leaseOwner(1, ms()), isNull);
      expect(await db.acquireLease(1, 'bg-b', now: ms(), ttl: ttl), isTrue);
    });

    test('全部执行者合计最多 2 个任务同时运行（08 §9.2）', () async {
      expect(await db.acquireLease(1, 'ui-a', now: ms(), ttl: ttl), isTrue);
      expect(await db.acquireLease(2, 'ui-a', now: ms(), ttl: ttl), isTrue);
      expect(await db.acquireLease(3, 'bg-b', now: ms(), ttl: ttl), isFalse);
      await db.releaseLease(1, 'ui-a');
      expect(await db.acquireLease(3, 'bg-b', now: ms(), ttl: ttl), isTrue);
    });

    test('后台持有任务租约时，前台“立即同步”不运行、不发请求并说明原因', () async {
      final t = await addTask(wifiOnly: false);
      write('a.jpg', [1, 2, 3]);
      await settle(t);
      expect(await db.acquireLease(t.id, 'bg-x', now: ms(), ttl: ttl), isTrue);
      final ctl = SyncController(clock: () => now, db: db, engine: engine());
      await ctl.start(t.id);
      expect(ctl.run(t.id).message, contains('正在同步'));
      expect(syncRequests(), 0);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
      ctl.dispose();
    });

    test('前台持有租约时，后台跳过该任务；前台结束释放后后台可运行', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      await settle(t);
      final ui = await LeaseHolder.acquire(db, t.id, 'ui-x', clock: () => now);
      final r1 = await bg().run();
      expect(r1, contains('正在前台同步'));
      expect(syncRequests(), 0);
      await ui!.release();
      final r2 = await bg().run();
      expect(r2, contains('已上传 1 个文件'));
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      expect(await db.leaseOwner(t.id, ms()), isNull); // 结束后释放
    });

    test('前台与后台同时启动同一任务：文件只上传一次', () async {
      final t = await addTask();
      write('a.jpg', List.generate(40, (i) => i));
      await settle(t);
      final slow = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        serverId: 'srv',
        httpClient: _Slow(srv.client),
      );
      final ctl = SyncController(
        clock: () => now,
        db: db,
        engine: SyncEngine(
          db: db,
          client: slow,
          clock: () => now,
          hasher: hasher,
          chunkSize: 4,
        ),
      );
      final job = bg(make: (_, _) => slow);
      await Future.wait([ctl.start(t.id), job.run()]);
      expect(srv.initBodies, hasLength(1));
      expect(srv.items, hasLength(1));
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      ctl.dispose();
    });

    test('执行中租约被接管（心跳失败）→ 在块之间停止，会话保留', () async {
      final t = await addTask();
      final data = List.generate(64, (i) => i);
      write('a.bin', data);
      await settle(t);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 2) {
          // 模拟本执行者被冻结超过 2 分钟、另一执行者接管
          // 直接改写持有者：不受心跳续期先后影响（原先靠过期接管，心跳抢先续期时偶发失败）
          now = now.add(const Duration(minutes: 3));
          db.db.rawUpdate(
            'UPDATE sync_leases SET owner = ?, expires_at = ? WHERE task_id = ?',
            [
              'ui-other',
              now.add(const Duration(minutes: 2)).millisecondsSinceEpoch,
              t.id,
            ],
          );
        }
        return null;
      };
      final job = BackgroundSync(
        db: db,
        loadServers: () async => [(server, 't')],
        clientFor: (_, _) => LfbClient(
          host: 'h',
          port: 1,
          token: 't',
          serverId: 'srv',
          httpClient: _Slow(srv.client),
        ),
        host: FakeHost(promoteResult: true),
        network: () async => wifi,
        clock: () => now,
        hasher: hasher,
        chunkSize: 4,
        heartbeat: const Duration(milliseconds: 5),
      );
      final r = await job.run();
      expect(r, contains('前台接管了同步'));
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.uploading);
      expect(f.uploadId, isNotNull);
      expect(f.uploadOffset, lessThan(data.length));
      expect(File('${folder.path}/a.bin').readAsBytesSync(), data);
    });
  });

  group('仅 Wi-Fi（08 §9.1）', () {
    test('判定：仅 Wi-Fi 需有 Wi-Fi 且不计费；关闭“仅 Wi-Fi”或无法判断时不拦截', () async {
      final on = await addTask();
      final off = await addTask(wifiOnly: false, name: 'B');
      expect(wifiOnlyBlock(on, wifi), isNull);
      expect(wifiOnlyBlock(on, noWifi), contains('没有连接 Wi-Fi'));
      expect(wifiOnlyBlock(on, hotspot), contains('按流量计费'));
      expect(wifiOnlyBlock(on, null), isNull);
      expect(wifiOnlyBlock(off, noWifi), isNull);
      expect(on.wifiOnly, isTrue);
      expect(off.wifiOnly, isFalse);
    });

    test('后台调度约束：全部任务仅 Wi-Fi → 不计费网络；有任务允许移动数据 → 任意网络；无任务 → 取消', () async {
      expect(scheduleFor(const []), isNull);
      final a = await addTask();
      expect(scheduleFor([a])?.unmetered, isTrue);
      final b = await addTask(wifiOnly: false, name: 'B');
      expect(scheduleFor([a, b])?.unmetered, isFalse);
      await db.setPaused(b.id, true, '已暂停');
      expect(scheduleFor(await db.tasks())?.unmetered, isTrue);
      await db.setPaused(a.id, true, '已暂停');
      expect(scheduleFor(await db.tasks()), isNull);
    });

    test('前台手动同步也遵守：不在 Wi-Fi → 不运行，显示原因', () async {
      final t = await addTask();
      write('a.jpg', [1]);
      await settle(t);
      final ctl = SyncController(
        clock: () => now,
        db: db,
        engine: engine(),
        network: () async => hotspot,
      );
      await ctl.start(t.id);
      expect(ctl.run(t.id).message, contains('仅 Wi-Fi'));
      expect(ctl.run(t.id).running, isFalse);
      expect(syncRequests(), 0);
      // 关闭“仅 Wi-Fi”后照常上传
      await db.updateTask(t.id, {'wifi_only': 0});
      await ctl.start(t.id);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      ctl.dispose();
    });

    test('后台：仅 Wi-Fi 任务在非 Wi-Fi 下跳过，不连电脑', () async {
      final t = await addTask();
      write('a.jpg', [1]);
      await settle(t);
      final r = await bg(net: noWifi).run();
      expect(r, contains('仅 Wi-Fi'));
      expect(srv.log, isEmpty);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });
  });

  group('播放时暂停上传（08 §9.7）', () {
    test('后台：播放开始 → 块之间停下、会话保留；播放结束 → 续传完成', () async {
      final t = await addTask();
      final data = List.generate(64, (i) => i);
      write('a.bin', data);
      await settle(t);
      final playing = ValueNotifier(false);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 2) playing.value = true;
        return null;
      };
      final done = bg(
        playing: playing,
        host: FakeHost(promoteResult: true),
      ).run();
      await until(
        () async => (await fileOf(t, 'a.bin')).uploadOffset == 8 && puts == 2,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(puts, 2, reason: '播放期间不再上传');
      final mid = await fileOf(t, 'a.bin');
      expect(mid.state, SyncState.uploading);
      expect(mid.uploadId, isNotNull);
      playing.value = false;
      final r = await done;
      expect(r, contains('已上传 1 个文件'));
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
      expect(srv.landed('测试手机/Camera/a.bin'), data);
    });

    test('后台：播放超过最长等待 → 结束本次，下次继续', () async {
      final t = await addTask();
      write('a.bin', List.generate(16, (i) => i));
      await settle(t);
      final playing = ValueNotifier(true);
      final job = BackgroundSync(
        db: db,
        loadServers: () async => [(server, 't')],
        clientFor: (_, _) => client,
        host: FakeHost(),
        network: () async => wifi,
        playback: playing,
        clock: () => now,
        hasher: hasher,
        chunkSize: 4,
        maxPauseWait: const Duration(milliseconds: 20),
      );
      final r = await job.run();
      expect(r, contains('播放时间较长'));
      expect(srv.log.where((l) => l.startsWith('PUT')), isEmpty);
      expect((await fileOf(t, 'a.bin')).state, SyncState.pending);
    });

    test('前台：播放中不启动，原因“正在播放视频”', () async {
      final t = await addTask(wifiOnly: false);
      write('a.jpg', [1]);
      await settle(t);
      final playing = ValueNotifier(true);
      final ctl = SyncController(
        clock: () => now,
        db: db,
        engine: engine(),
        playback: playing,
      );
      await ctl.start(t.id);
      expect(ctl.run(t.id).message, playbackPausedText);
      expect(syncRequests(), 0);
      playing.value = false;
      await ctl.start(t.id);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.kept);
      ctl.dispose();
    });

    test('前台：上传中开始播放 → 块之间停下，会话保留', () async {
      final t = await addTask(wifiOnly: false);
      write('a.bin', List.generate(32, (i) => i));
      await settle(t);
      final playing = ValueNotifier(false);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 1) playing.value = true;
        return null;
      };
      final ctl = SyncController(
        clock: () => now,
        db: db,
        engine: engine(),
        playback: playing,
      );
      await ctl.start(t.id);
      expect(puts, 1);
      expect(ctl.run(t.id).message, playbackPausedText);
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.uploading);
      expect(f.uploadOffset, 4);
      expect(await db.leaseOwner(t.id, now.millisecondsSinceEpoch), isNull);
      ctl.dispose();
    });
  });

  group('后台入口安全退出（08 §9.7）', () {
    Future<SyncTask> ready() async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      await settle(t);
      return t;
    }

    test('没有该电脑的 token → 跳过，不发任何请求，记录结果', () async {
      final t = await ready();
      final r = await bg(creds: const []).run();
      expect(r, contains('没有这台电脑的授权'));
      expect(srv.log, isEmpty);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
      expect(await db.meta(BackgroundMeta.result), r);
      expect(await db.meta(BackgroundMeta.startedAt), isNotNull);
      expect(await db.meta(BackgroundMeta.finishedAt), isNotNull);
    });

    test('连不上电脑 → 跳过，下次再试，文件状态不变', () async {
      final t = await ready();
      final down = LfbClient(
        host: 'h',
        port: 1,
        token: 't',
        serverId: 'srv',
        httpClient: MockClient((_) async => throw http.ClientException('x')),
      );
      final r = await bg(make: (_, _) => down).run();
      expect(r, contains('连不上电脑'));
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('地址上已不是这台电脑（serverId 不符）→ 不上传', () async {
      final t = await ready();
      srv.intercept = (req) => req.url.path == '/api/ping'
          ? FakeSyncServer.json({
              'id': 'other',
              'name': 'X',
              'version': '1',
              'needPair': false,
            })
          : null;
      final r = await bg().run();
      expect(r, contains('连不上电脑'));
      expect(syncRequests(), 0);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('token 已失效 → 不上传，提示重新配对（后台不清 token）', () async {
      final t = await ready();
      srv.intercept = (req) => req.url.path == '/api/ping'
          ? FakeSyncServer.json({
              'id': 'srv',
              'name': 'PC',
              'version': '1',
              'needPair': true,
            })
          : null;
      final r = await bg().run();
      expect(r, contains('授权已失效'));
      expect(syncRequests(), 0);
      expect((await fileOf(t, 'a.jpg')).state, SyncState.pending);
    });

    test('没有任务 / 未授予全部文件访问 → 直接结束', () async {
      expect(await bg().run(), contains('没有需要同步的文件夹'));
      await ready();
      expect(await bg(access: () async => false).run(), contains('所有文件访问权限'));
      expect(srv.log, isEmpty);
    });
  });

  group('前台服务与系统停止（08 §9.7）', () {
    test('有待传文件才请求升级为前台服务；没有则不升级', () async {
      final t = await addTask();
      write('a.jpg', [1, 2, 3]);
      await settle(t);
      final host = FakeHost(promoteResult: true);
      await bg(host: host).run();
      expect(host.promotes, 1);
      final host2 = FakeHost(promoteResult: true);
      await bg(host: host2).run(); // 已全部上传
      expect(host2.promotes, 0);
    });

    test('被系统停止（模拟取消）→ 块之间安全停止，会话保留；下次 HEAD 续传完成', () async {
      final t = await addTask();
      final data = List.generate(40, (i) => i * 3);
      write('a.bin', data);
      await settle(t);
      late BackgroundSync job;
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 3) job.stop();
        return null;
      };
      job = bg(host: FakeHost(promoteResult: true));
      final r = await job.run();
      expect(r, contains('已停止'));
      expect(puts, 3);
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.uploading);
      expect(f.uploadId, isNotNull);
      expect(f.uploadOffset, 12);
      expect(await db.leaseOwner(t.id, now.millisecondsSinceEpoch), isNull);
      expect(File('${folder.path}/a.bin').readAsBytesSync(), data);

      srv.intercept = null;
      srv.log.clear();
      final r2 = await bg().run();
      expect(r2, contains('已上传 1 个文件'));
      expect(srv.log, contains('HEAD /api/sync/upload/u0'));
      expect(srv.initBodies, hasLength(1)); // 续传，没有重新 init
      expect(srv.landed('测试手机/Camera/a.bin'), data);
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
    });

    test('Android 12+ 不允许启动前台服务 → 降级：普通 Worker 时限到即安全停止', () async {
      final t = await addTask();
      write('a.bin', List.generate(40, (i) => i));
      await settle(t);
      final host = FakeHost(promoteResult: false);
      var puts = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++puts == 2) {
          now = now.add(const Duration(minutes: 10));
        }
        return null;
      };
      final r = await bg(host: host).run();
      expect(host.promotes, 1);
      expect(r, contains('后台时间用完'));
      expect(puts, 2);
      expect((await fileOf(t, 'a.bin')).state, SyncState.uploading);
    });

    test('已升级为前台服务时不受普通 Worker 时限约束', () async {
      final t = await addTask();
      write('a.bin', List.generate(40, (i) => i));
      await settle(t);
      srv.intercept = (req) {
        if (req.method == 'PUT') now = now.add(const Duration(minutes: 10));
        return null;
      };
      final r = await bg(host: FakeHost(promoteResult: true)).run();
      expect(r, contains('已上传 1 个文件'));
      expect((await fileOf(t, 'a.bin')).state, SyncState.kept);
    });

    test('属性：随机时刻被停止多次，状态只在保留方向，最终完整上传且手机文件不变', () async {
      final rnd = Random(7);
      final t = await addTask();
      final files = {
        for (var i = 0; i < 5; i++)
          'f$i.bin': List.generate(
            10 + rnd.nextInt(30),
            (j) => (i * 31 + j) & 0xff,
          ),
      };
      files.forEach(write);
      await settle(t);
      const allowed = {
        SyncState.observing,
        SyncState.pending,
        SyncState.uploading,
        SyncState.kept,
        SyncState.error,
      };
      for (var round = 0; round < 30; round++) {
        late BackgroundSync job;
        final stopAt = 1 + rnd.nextInt(6);
        var n = 0;
        srv.intercept = (req) {
          if (++n == stopAt) job.stop();
          if (rnd.nextInt(10) == 0) throw http.ClientException('断网');
          return null;
        };
        job = bg(host: FakeHost(promoteResult: rnd.nextBool()));
        await job.run();
        for (final f in (await db.files(t.id)).values) {
          expect(allowed, contains(f.state), reason: f.rel);
        }
        now = now.add(const Duration(minutes: 31)); // 退避 / error 到期
      }
      srv.intercept = null;
      for (var i = 0; i < 5; i++) {
        await bg().run();
        now = now.add(const Duration(minutes: 31));
      }
      for (final MapEntry(key: rel, value: bytes) in files.entries) {
        expect((await fileOf(t, rel)).state, SyncState.kept, reason: rel);
        expect(srv.landed('测试手机/Camera/$rel'), bytes, reason: rel);
        expect(File('${folder.path}/$rel').readAsBytesSync(), bytes);
      }
    });
  });

  test('schema 升级：v1 库打开后补建租约与元数据表，原有任务保留', () async {
    final path = '${tmp.path}/v1.db';
    final v1 = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (d, _) async {
          await d.execute(
            'CREATE TABLE sync_tasks(id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'server_id TEXT NOT NULL, share_id TEXT NOT NULL, '
            "share_name TEXT NOT NULL DEFAULT '', folder TEXT NOT NULL, "
            "folder_name TEXT NOT NULL, mode TEXT NOT NULL DEFAULT 'keep', "
            'grace_days INTEGER NOT NULL DEFAULT 7, '
            'wifi_only INTEGER NOT NULL DEFAULT 1, '
            'paused INTEGER NOT NULL DEFAULT 0, pause_reason TEXT, '
            'breaker INTEGER NOT NULL DEFAULT 0, breaker_reason TEXT, '
            'breaker_at INTEGER, last_scan_at INTEGER, last_sync_at INTEGER, '
            'created_at INTEGER NOT NULL)',
          );
          // v1 的另两张表（P4 的 v3 升级会给它们加列）
          await d.execute(
            'CREATE TABLE sync_files(task_id INTEGER NOT NULL, rel TEXT NOT NULL, '
            'state TEXT NOT NULL, PRIMARY KEY(task_id, rel))',
          );
          await d.execute(
            'CREATE TABLE delete_log(id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'task_id INTEGER NOT NULL, src TEXT NOT NULL, share_id TEXT NOT NULL, '
            'server_id TEXT NOT NULL, remote_path TEXT, size INTEGER NOT NULL, '
            'sha256 TEXT NOT NULL, deleted_at INTEGER NOT NULL, result TEXT NOT NULL)',
          );
          await d.insert('sync_tasks', {
            'server_id': 'srv',
            'share_id': 'k3',
            'folder': '/x',
            'folder_name': 'x',
            'created_at': 0,
          });
        },
      ),
    );
    await v1.close();
    final up = await SyncDb.open(factory: databaseFactoryFfi, path: path);
    expect(await up.tasks(), hasLength(1));
    expect(await up.acquireLease(1, 'a', now: 0, ttl: Duration.zero), isTrue);
    await up.setMeta('k', 'v');
    expect(await up.meta('k'), 'v');
    await up.close();
  });
}

/// 假宿主：记录升级请求与进度。
class FakeHost implements BackgroundHost {
  FakeHost({this.promoteResult = false});

  final bool promoteResult;
  int promotes = 0;
  final reports = <(String, int, int)>[];

  @override
  Future<bool> promote() async {
    promotes++;
    return promoteResult;
  }

  @override
  void progress(String text, {required int files, required int bytes}) =>
      reports.add((text, files, bytes));
}

/// 每个请求延迟几毫秒，让并发执行者 / 心跳定时器有机会交错。
class _Slow extends http.BaseClient {
  _Slow(this.inner);

  final http.Client inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await Future<void>.delayed(const Duration(milliseconds: 3));
    return inner.send(request);
  }
}
