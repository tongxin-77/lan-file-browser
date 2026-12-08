import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/app.dart';
import 'package:lfb_app/pages/connect_page.dart';
import 'package:lfb_app/services/app_update.dart';
import 'package:lfb_app/services/update_checker.dart';
import 'package:lfb_app/widgets/update_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 连不上电脑也能更新 App（02 §5.2）：连接中页 / 连接页有设置入口并自动检查，
/// 检查更新不依赖电脑。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'lfb',
      packageName: 'lfb',
      version: '0.1.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final android = AndroidDeviceInfo.setMockInitialValues(
      version: AndroidBuildVersion.setMockInitialValues(
        codename: 'REL',
        incremental: '',
        previewSdkInt: 0,
        release: '14',
        sdkInt: 34,
      ),
      board: '',
      bootloader: '',
      brand: '',
      device: '',
      display: '',
      fingerprint: '',
      hardware: '',
      host: '',
      id: '',
      manufacturer: '',
      model: '',
      product: '',
      name: '',
      supported32BitAbis: const [],
      supported64BitAbis: const ['arm64-v8a'],
      supportedAbis: const ['arm64-v8a'],
      tags: '',
      time: 0,
      type: '',
      isPhysicalDevice: true,
      freeDiskSize: 0,
      totalDiskSize: 0,
      systemFeatures: const [],
      isLowRamDevice: false,
      physicalRamSize: 0,
      availableRamSize: 0,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/device_info'),
          (_) async => android.data,
        );
  });

  http.Response json(Object body, [int status = 200]) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  Map<String, dynamic> release(String tag) => {
    'tag_name': tag,
    'body': '说明',
    'html_url': 'https://github.com/$githubRepo/releases/tag/$tag',
    'draft': false,
    'prerelease': false,
    'assets': [
      {
        'name': 'lfb-app-arm64-v8a.apk',
        'browser_download_url': 'https://dl/lfb-app-arm64-v8a.apk',
      },
    ],
  };

  bool isGithub(http.BaseRequest r) => r.url.host == 'api.github.com';

  group('UpdateChecker 不带电脑', () {
    test('checkNow 不带电脑：只查 GitHub，已是最新', () async {
      final seen = <Uri>[];
      final mock = MockClient((req) async {
        seen.add(req.url);
        return json(release('v0.1.0'));
      });
      final r = await http.runWithClient(
        () => UpdateChecker(() => null).checkNow(),
        () => mock,
      );
      expect(r, (text: '已是最新版本', failed: false));
      expect(seen, [
        Uri.parse('https://api.github.com/repos/$githubRepo/releases/latest'),
      ]);
    });

    test('checkNow 不带电脑：GitHub 失败时返回失败（面板另给浏览器按钮）', () async {
      final mock = MockClient((_) async => json({}, 429));
      final r = await http.runWithClient(
        () => UpdateChecker(() => null).checkNow(),
        () => mock,
      );
      expect(r!.failed, isTrue);
      expect(r.text, contains('稍后再试'));
    });

    testWidgets('start() 未连接时自动检查并弹框；之后连上电脑：只一个定时器、不重复弹框，并补查电脑端', (
      tester,
    ) async {
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: key, home: const SizedBox()),
      );
      final github = <Uri>[];
      final pings = <Uri>[];
      final mock = MockClient((req) async {
        if (isGithub(req)) {
          github.add(req.url);
          return json(release('v0.2.0'));
        }
        pings.add(req.url);
        return json({'id': 's1', 'name': 'PC', 'version': '9.9.9'});
      });
      final timers = <Timer>[];
      final checker = UpdateChecker(() => key.currentContext);
      final client = LfbClient(
        host: '10.0.0.1',
        port: 8686,
        token: 't',
        serverId: 's1',
        httpClient: mock,
      );
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      // 统计 start 创建的周期定时器
      final zone = ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, f) {
          final t = parent.createPeriodicTimer(zone, period, f);
          timers.add(t);
          return t;
        },
      );
      void start([LfbClient? c]) => runZoned(
        () => http.runWithClient(() => checker.start(c), () => mock),
        zoneSpecification: zone,
      );

      start();
      await settle();
      expect(github, hasLength(1));
      expect(pings, isEmpty);
      expect(find.byType(UpdateDialog), findsOneWidget);

      // 对话框还开着（检查未结束）时连上电脑：等这次结束后再以电脑补查一次
      start(client);
      await settle();
      expect(pings, isEmpty);
      await tester.tap(find.text('稍后'));
      await settle();
      expect(pings, hasLength(1));
      expect(github, hasLength(2));
      expect(find.byType(UpdateDialog), findsNothing); // “稍后”过的版本不再自动弹

      // 同一台电脑再 start：24 小时内不再检查；全程只有一个定时器
      start(client);
      start();
      await settle();
      expect(github, hasLength(2));
      expect(find.byType(UpdateDialog), findsNothing);
      expect(timers, hasLength(1));
      for (final t in timers) {
        t.cancel();
      }
    });
  });

  group('未连接电脑时的设置入口', () {
    late List<http.BaseRequest> seen;
    late MockClient mock;

    setUp(() {
      SharedPreferences.setMockInitialValues({
        'servers': jsonEncode([
          {
            'serverId': 's1',
            'name': '书房电脑',
            'lastIp': '10.0.0.1',
            'port': 8686,
            'ips': <String>[],
          },
        ]),
        'lastServerId': 's1',
      });
      FlutterSecureStorage.setMockInitialValues({'token_s1': 'tok1'});
      lanDiscovery.probe = (_, _) async => [];
      seen = [];
      mock = MockClient((req) async {
        seen.add(req);
        if (isGithub(req)) return json(release('v0.1.0'));
        throw const SocketException('unreachable');
      });
    });

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
    }

    Future<void> expectSettings(WidgetTester tester) async {
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.text('App 版本'), findsOneWidget);
      expect(find.text('检查更新'), findsOneWidget);
      expect(find.text('同步到电脑'), findsNothing);
    }

    testWidgets('连接中页连接失败：自动检查更新（只查 GitHub），右上角设置可检查更新', (tester) async {
      await http.runWithClient(() async {
        await tester.pumpWidget(const LfbApp());
        await settle(tester);
      }, () => mock);
      expect(find.textContaining('正在连接「书房电脑」'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(seen.where(isGithub), hasLength(1));
      await expectSettings(tester);
      await tester.pumpWidget(const SizedBox()); // 释放自动重试计时器
    });

    testWidgets('连接电脑页：右上角设置可检查更新', (tester) async {
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(navigatorKey: navigatorKey, home: const ConnectPage()),
        );
        await settle(tester);
      }, () => mock);
      await expectSettings(tester);
    });
  });
}
