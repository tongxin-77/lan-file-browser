import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/app.dart';
import 'package:lfb_app/pages/connect_page.dart';
import 'package:lfb_app/services/server_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 重装后认出同一台手机（01 §3.4）：硬件指纹 = sha256(ANDROID_ID:serverId)，
/// 配对时上报；服务端返回的设备 ID 按电脑保存，之后配对这台电脑时使用。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String sha(String s) => sha256.convert(utf8.encode(s)).toString();

  group('pairFingerprint', () {
    test('sha256(ANDROID_ID:serverId) 的小写十六进制', () {
      final fp = pairFingerprint('1a2b3c4d5e6f7a8b', 'srv-1');
      expect(fp, sha('1a2b3c4d5e6f7a8b:srv-1'));
      expect(fp, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(pairFingerprint('1a2b3c4d5e6f7a8b', 'srv-2'), isNot(fp));
    });

    test('无效 ANDROID_ID 或缺 serverId 不上报', () {
      for (final id in [
        null,
        '',
        '  ',
        '9774d56d682e549c',
        '0',
        '0000000000000000',
      ]) {
        expect(pairFingerprint(id, 'srv-1'), isNull, reason: '$id');
      }
      expect(pairFingerprint('1a2b3c4d5e6f7a8b', ''), isNull);
    });
  });

  group('按电脑保存的设备 ID', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('未保存时用本机 deviceId；保存后该电脑用服务端返回的 ID，其他电脑不变', () async {
      final store = ServerStore();
      final own = await store.deviceId();
      expect(await store.deviceIdFor('s1'), own);
      await store.saveDeviceId('s1', 'old-id');
      expect(await store.deviceIdFor('s1'), 'old-id');
      expect(await store.deviceIdFor('s2'), own);
      expect(await ServerStore().deviceIdFor('s1'), 'old-id'); // 持久化
    });
  });

  group('pairDevice', () {
    const channel = MethodChannel('com.lanfilebrowser/platform');
    String? androidId;
    late List<Map<String, dynamic>> pairBodies;
    String? replyDeviceId;

    setUp(() {
      SharedPreferences.setMockInitialValues({'deviceId': 'fresh-install'});
      androidId = '1a2b3c4d5e6f7a8b';
      pairBodies = [];
      replyDeviceId = 'old-id';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'androidId') return androidId;
            if (call.method == 'deviceName') return 'Xiaomi Mi 14';
            return null;
          });
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    http.Response json(Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

    final mock = MockClient((req) async {
      if (req.url.path == '/api/pair') {
        pairBodies.add((jsonDecode(req.body) as Map).cast<String, dynamic>());
        return json({
          'token': 'tok',
          'serverId': 's9',
          'name': '新电脑',
          'deviceId': ?replyDeviceId,
        });
      }
      return http.Response('', 404);
    });

    Future<void> pair() => pairDevice(
      LfbClient(host: '10.0.0.9', port: 8686, httpClient: mock),
      '123456',
      's9',
    );

    test('上报指纹，保存服务端返回的原设备 ID 并在下次配对时使用', () async {
      await pair();
      expect(pairBodies, hasLength(1));
      expect(pairBodies[0]['deviceId'], 'fresh-install');
      expect(pairBodies[0]['deviceName'], 'Xiaomi Mi 14');
      expect(pairBodies[0]['fingerprint'], sha('1a2b3c4d5e6f7a8b:s9'));
      expect(await serverStore.deviceIdFor('s9'), 'old-id');

      await pair();
      expect(pairBodies[1]['deviceId'], 'old-id');
    });

    test('取不到 ANDROID_ID：不上报指纹；旧服务端不返回 deviceId 时沿用本机 ID', () async {
      androidId = null;
      replyDeviceId = null;
      await pair();
      expect(pairBodies[0].containsKey('fingerprint'), isFalse);
      expect(await serverStore.deviceIdFor('s9'), 'fresh-install');
    });
  });
}
