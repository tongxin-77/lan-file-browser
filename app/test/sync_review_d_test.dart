import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/models/server.dart';
import 'package:lfb_app/pages/sync_page.dart';
import 'package:lfb_app/services/sync_background.dart';
import 'package:lfb_app/services/sync_controller.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_engine.dart';
import 'package:lfb_app/services/sync_foreground.dart';
import 'package:lfb_app/services/sync_policy.dart';
import 'package:lfb_app/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

/// 审查第 D 批：后台调度与原生（08 §9.1、§9.7）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late SyncDb db;
  late FakeSyncServer srv;
  late LfbClient client;
  late DateTime now;

  final t0 = DateTime(2026, 1, 1);
  const server = SavedServer(serverId: 'srv', name: 'PC', lastIp: 'h', port: 1);
  const wifi = NetState(wifi: true, unmetered: true);
  const noWifi = NetState(wifi: false, unmetered: false);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_d_');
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
      httpClient: _Slow(srv.client),
    );
    now = t0.add(const Duration(hours: 1));
  });

  tearDown(() async {
    _Slow.after = Duration.zero;
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<String> hasher(String path) async =>
      sha256.convert(await File(path).readAsBytes()).toString();

  Future<SyncTask> addTask(String name, {bool wifiOnly = false}) async {
    final dir = Directory('${tmp.path}/$name')..createSync();
    final id = await db.addTask(
      serverId: 'srv',
      shareId: 'k3',
      shareName: '照片',
      folder: dir.path,
      folderName: name,
      now: 0,
      wifiOnly: wifiOnly,
    );
    return (await db.task(id))!;
  }

  void write(SyncTask t, String rel, List<int> bytes) {
    final f = File('${t.folder}/$rel')..createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    f.setLastModifiedSync(t0);
  }

  SyncEngine engine() => SyncEngine(
    db: db,
    client: client,
    clock: () => now,
    hasher: hasher,
    chunkSize: 4,
  );

  Future<void> settle(SyncTask t) async {
    final e = engine();
    await e.scanner.scan(t);
    now = now.add(const Duration(seconds: 61));
    await e.scanner.scan(t);
  }

  Future<SyncFile> fileOf(SyncTask t, String rel) async =>
      (await db.file(t.id, rel))!;

  int puts() => srv.log.where((l) => l.startsWith('PUT')).length;

  Future<void> until(FutureOr<bool> Function() cond) async {
    for (var i = 0; i < 500; i++) {
      if (await cond()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('等待超时');
  }

  BackgroundSync bg({
    BackgroundHost? host,
    ValueListenable<bool>? playing,
    NetworkProbe? network,
    Duration plainLimit = const Duration(minutes: 9),
    Duration promoteTimeout = const Duration(seconds: 10),
  }) => BackgroundSync(
    db: db,
    loadServers: () async => [(server, 't')],
    clientFor: (_, _) => client,
    host: host ?? _Host(),
    network: network ?? () async => wifi,
    playback: playing,
    clock: () => now,
    hasher: hasher,
    chunkSize: 4,
    plainLimit: plainLimit,
    progressEvery: const Duration(milliseconds: 5),
    promoteTimeout: promoteTimeout,
    recheckEvery: const Duration(milliseconds: 5),
  );

  group('1 播放标志随生命周期与心跳（08 §9.7）', () {
    test('退到后台（hidden / paused / detached）清除，回到前台置回，inactive 不变', () {
      expect(playbackFlagOnLifecycle(AppLifecycleState.hidden), isFalse);
      expect(playbackFlagOnLifecycle(AppLifecycleState.paused), isFalse);
      expect(playbackFlagOnLifecycle(AppLifecycleState.detached), isFalse);
      expect(playbackFlagOnLifecycle(AppLifecycleState.resumed), isTrue);
      expect(playbackFlagOnLifecycle(AppLifecycleState.inactive), isNull);
    });

    test('原生播放标志超过 3 分钟未刷新视为未播放（进程内残留）', () {
      expect(playbackFresh(playing: true, age: Duration.zero), isTrue);
      expect(
        playbackFresh(playing: true, age: const Duration(minutes: 2)),
        isTrue,
      );
      expect(playbackFresh(playing: true, age: playbackStaleAfter), isFalse);
      expect(
        playbackFresh(playing: true, age: const Duration(hours: 5)),
        isFalse,
      );
      expect(playbackFresh(playing: false, age: Duration.zero), isFalse);
      expect(playbackHeartbeat * 2, lessThan(playbackStaleAfter));
    });
  });

  group('2 定时触发轮转：3 个以上任务都能轮到（08 §9.2）', () {
    test('4 个任务、并发上限 2：几轮定时触发后全部上传', () async {
      final tasks = [
        for (final n in ['A', 'B', 'C', 'D']) await addTask(n),
      ];
      for (final t in tasks) {
        write(t, 'x.bin', [t.id, 1, 2]);
        await settle(t);
      }
      final ctl = SyncController(clock: () => now, db: db, engine: engine());
      for (var round = 0; round < 4; round++) {
        ctl.autoStartAll(await db.tasks());
        await until(() => ctl.runningCount == 0);
      }
      for (final t in tasks) {
        expect(
          (await fileOf(t, 'x.bin')).state,
          SyncState.kept,
          reason: t.folderName,
        );
      }
      ctl.dispose();
    });
  });

  group('3 停止后不再上报进度（残留通知）', () {
    test('stop() 之后 ticker 停止、不再调用 progress', () async {
      final t = await addTask('A');
      write(t, 'a.bin', List.generate(40, (i) => i));
      await settle(t);
      final host = _Host(promoteResult: true);
      late BackgroundSync job;
      var n = 0;
      srv.intercept = (req) {
        if (req.method == 'PUT' && ++n == 2) {
          _Slow.after = const Duration(milliseconds: 60);
          job.stop();
          host.stopped = true;
        }
        return null;
      };
      job = bg(host: host);
      await job.run();
      expect(host.reports, isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(host.afterStop, 0, reason: '停止后仍在上报进度');
    });
  });

  group('4 运行中暂停 / 开启仅 Wi-Fi 后停止（08 §9.7）', () {
    Future<SyncTask> big() async {
      final t = await addTask('A');
      write(t, 'a.bin', List.generate(80, (i) => i));
      await settle(t);
      return t;
    }

    test('后台：用户在 App 里暂停任务 → 块之间停下，会话保留', () async {
      final t = await big();
      _Slow.after = const Duration(milliseconds: 10);
      srv.intercept = (req) {
        if (req.method == 'PUT' && puts() == 1) {
          unawaited(db.setPaused(t.id, true, '已暂停'));
        }
        return null;
      };
      final r = await bg(host: _Host(promoteResult: true)).run();
      expect(puts(), lessThan(20), reason: '暂停后仍传完了整个文件');
      expect(r, contains('已暂停'));
      final f = await fileOf(t, 'a.bin');
      expect(f.state, SyncState.uploading);
      expect(f.uploadId, isNotNull);
    });

    test('后台：运行中打开“仅 Wi-Fi”且当前不在 Wi-Fi → 停下并记录原因', () async {
      final t = await big();
      _Slow.after = const Duration(milliseconds: 10);
      srv.intercept = (req) {
        if (req.method == 'PUT' && puts() == 1) {
          unawaited(db.updateTask(t.id, {'wifi_only': 1}));
        }
        return null;
      };
      final r = await bg(
        host: _Host(promoteResult: true),
        network: () async => noWifi,
      ).run();
      expect(puts(), lessThan(20));
      expect(r, contains('仅 Wi-Fi'));
      expect((await fileOf(t, 'a.bin')).state, SyncState.uploading);
    });

    test('后台：仅 Wi-Fi 任务运行中 Wi-Fi 断开 → 停下', () async {
      final t = await addTask('A', wifiOnly: true);
      write(t, 'a.bin', List.generate(80, (i) => i));
      await settle(t);
      _Slow.after = const Duration(milliseconds: 10);
      var net = wifi;
      srv.intercept = (req) {
        if (req.method == 'PUT' && puts() == 1) net = noWifi;
        return null;
      };
      final r = await bg(
        host: _Host(promoteResult: true),
        network: () async => net,
      ).run();
      expect(puts(), lessThan(20));
      expect(r, contains('仅 Wi-Fi'));
    });

    test('前台：后台以外的地方暂停任务（数据库）→ 控制器也停下', () async {
      final t = await big();
      _Slow.after = const Duration(milliseconds: 10);
      srv.intercept = (req) {
        if (req.method == 'PUT' && puts() == 1) {
          unawaited(db.setPaused(t.id, true, '已暂停'));
        }
        return null;
      };
      final ctl = SyncController(
        clock: () => now,
        db: db,
        engine: engine(),
        recheckEvery: const Duration(milliseconds: 5),
      );
      await ctl.start(t.id);
      expect(puts(), lessThan(20));
      expect(ctl.run(t.id).message, contains('已暂停'));
      ctl.dispose();
    });
  });

  group('5 后台无网络约束（NOT_REQUIRED）后由 Dart 判定', () {
    test('完全没有网络 → 快速结束并记录原因，不连电脑', () async {
      final t = await addTask('A');
      write(t, 'a.jpg', [1]);
      await settle(t);
      final r = await bg(
        network: () async =>
            const NetState(wifi: false, unmetered: false, connected: false),
      ).run();
      expect(r, contains('没有网络'));
      expect(srv.log, isEmpty);
      expect(await db.meta(BackgroundMeta.result), r);
    });

    test('调度：有未暂停任务就排（不再区分网络类型）；没有则取消', () async {
      expect(scheduleFor(const []), isFalse);
      final a = await addTask('A', wifiOnly: true);
      expect(scheduleFor([a]), isTrue);
      await db.setPaused(a.id, true, '已暂停');
      expect(scheduleFor(await db.tasks()), isFalse);
    });
  });

  group('6 未升级时播放等待受普通 Worker 时限约束', () {
    test('等待上限 = min(30 分钟, 普通时限剩余)', () async {
      final t = await addTask('A');
      write(t, 'a.bin', [1, 2, 3]);
      await settle(t);
      final r = await bg(
        playing: ValueNotifier(true),
        plainLimit: const Duration(milliseconds: 50),
      ).run().timeout(const Duration(seconds: 5));
      expect(r, isNot(contains('已上传 1')));
      expect(puts(), 0);
    });
  });

  group('7 attach 时 App 不可见不触发前台同步', () {
    test('隐藏状态下 attach → 不 tick；回到前台才触发', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      var checks = 0;
      final fg = SyncForeground(
        openDb: () async => db,
        hasAccess: () async {
          checks++;
          return false;
        },
      );
      await fg.attach(server, client);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(checks, 0, reason: '不可见时不应触发');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(checks, 1);
      fg.detach();
    });
  });

  group('9 promote 无回复不卡住', () {
    test('原生一直不回复 → 超时视为未升级，照常在普通时限内运行并结束', () async {
      final t = await addTask('A');
      write(t, 'a.bin', [1, 2, 3]);
      await settle(t);
      final host = _Host(hang: true);
      final r = await bg(
        host: host,
        promoteTimeout: const Duration(milliseconds: 30),
      ).run().timeout(const Duration(seconds: 5));
      expect(r, contains('已上传 1 个文件'));
      expect(host.promotes, 1);
      expect(await db.leaseOwner(t.id, now.millisecondsSinceEpoch), isNull);
    });
  });

  group('10 权限引导按系统版本（08 §9.1）', () {
    test('Android 11+ / 未知：所有文件访问；Android 10 及以下：存储权限', () {
      expect(allFilesAccessGuide(30).body, contains('允许访问所有文件'));
      expect(allFilesAccessGuide(null).body, contains('允许访问所有文件'));
      final q = allFilesAccessGuide(29);
      expect(q.body, isNot(contains('所有文件')));
      expect(q.title, contains('存储'));
      expect(q.body, contains('不再询问'));
    });

    testWidgets('Android 10：显示存储权限引导；设置页打不开时提示手动开启', (tester) async {
      final pageDb = await tester.runAsync(
        () => SyncDb.open(
          factory: databaseFactoryFfi,
          path: '${tmp.path}/page.db',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildNightTheme(),
          home: SyncPage(
            server: server,
            client: client,
            db: pageDb,
            checkAccess: () async => false,
            storageInfo: () async =>
                const StorageInfo(sdk: 29, primary: '/storage/emulated/0'),
            requestAccess: () async => false,
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      expect(find.text(allFilesAccessGuide(29).title), findsOneWidget);
      expect(find.textContaining('允许访问所有文件'), findsNothing);
      await tester.tap(find.text('去开启'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('手动开启'), findsOneWidget);
      await tester.runAsync(() => pageDb!.close());
    });
  });
}

/// 假宿主：记录升级请求与进度；[stopped] 置真后的上报计入 [afterStop]。
class _Host implements BackgroundHost {
  _Host({this.promoteResult = false, this.hang = false});

  final bool promoteResult;
  final bool hang;
  int promotes = 0;
  bool stopped = false;
  int afterStop = 0;
  final reports = <String>[];

  @override
  Future<bool> promote() {
    promotes++;
    return hang ? Completer<bool>().future : Future.value(promoteResult);
  }

  @override
  void progress(String text, {required int files, required int bytes}) {
    reports.add(text);
    if (stopped) afterStop++;
  }
}

/// 响应返回前延迟 [after]（让定时器有机会在请求之间触发）。
class _Slow extends http.BaseClient {
  _Slow(this.inner);

  final http.Client inner;
  static Duration after = Duration.zero;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final r = await inner.send(request);
    if (after > Duration.zero) await Future<void>.delayed(after);
    return r;
  }
}
