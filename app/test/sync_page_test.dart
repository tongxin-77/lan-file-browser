import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lfb_app/api/lfb_client.dart';
import 'package:lfb_app/models/server.dart';
import 'package:lfb_app/pages/sync_add_page.dart';
import 'package:lfb_app/pages/sync_page.dart';
import 'package:lfb_app/services/sync_db.dart';
import 'package:lfb_app/services/sync_policy.dart';
import 'package:lfb_app/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_fake_server.dart';

void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late SyncDb db;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lfb_sync_page_');
    db = await SyncDb.open(
      factory: databaseFactoryFfi,
      path: '${tmp.path}/sync.db',
    );
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  const server = SavedServer(serverId: 'srv', name: 'PC', lastIp: 'h', port: 1);

  Future<void> pump(WidgetTester tester, {required bool access}) async {
    final client = LfbClient(
      host: 'h',
      port: 1,
      token: 't',
      serverId: 'srv',
      httpClient: FakeSyncServer().client,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildNightTheme(),
        home: SyncPage(
          server: server,
          client: client,
          db: db,
          checkAccess: () async => access,
        ),
      ),
    );
    // 真实的 sqlite IO 需在 runAsync 中完成
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
  }

  testWidgets('未授予全部文件访问：显示引导与“去开启”，不显示任务与添加', (tester) async {
    await pump(tester, access: false);
    expect(find.text('需要“所有文件访问权限”'), findsOneWidget);
    expect(find.text('去开启'), findsOneWidget);
    expect(find.text('添加同步文件夹'), findsNothing);
  });

  testWidgets('任务卡片：文件夹、目标片库、计数与操作；其他电脑的任务不可同步', (tester) async {
    await tester.runAsync(() async {
      await db.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: '/storage/emulated/0/DCIM/Camera',
        folderName: 'Camera',
        now: 0,
      );
      await db.addTask(
        serverId: 'other',
        shareId: 'k9',
        shareName: '备份',
        folder: '/storage/emulated/0/Download',
        folderName: 'Download',
        now: 0,
      );
    });
    await pump(tester, access: true);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('到 照片'), findsOneWidget);
    expect(find.text('待传 0 · 已传 0 · 错误 0'), findsNWidgets(2));
    expect(find.text('立即同步'), findsOneWidget);
    expect(find.text('刷新索引'), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('属于另一台电脑，连接那台电脑后才能同步'), findsOneWidget);
    expect(find.text('添加同步文件夹'), findsOneWidget);
  });

  testWidgets('删除模式任务卡片：等待删除 / 已删除计数与熔断原因；全局熔断提示', (tester) async {
    await tester.runAsync(() async {
      final id = await db.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: '/storage/emulated/0/DCIM/Camera',
        folderName: 'Camera',
        now: 0,
        mode: 'delete',
        graceDays: 7,
      );
      await db.tripBreaker(id, '电脑上的文件与手机上的不一致：a.jpg', 0);
      await db.tripGlobalBreaker('手机时间比上次运行时倒退了', 0);
    });
    await pump(tester, access: true);
    expect(find.text('待传 0 · 已传 0 · 错误 0\n等待删除 0 · 已删除 0'), findsOneWidget);
    expect(find.text('已暂停删除：电脑上的文件与手机上的不一致：a.jpg'), findsOneWidget);
    expect(find.textContaining('已暂停删除所有手机文件'), findsOneWidget);
    expect(find.text('恢复删除'), findsOneWidget);
  });

  testWidgets('手动暂停只显示“已暂停”；有原因时显示“已暂停：原因”', (tester) async {
    late int other;
    await tester.runAsync(() async {
      await db.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: '/storage/emulated/0/DCIM/Camera',
        folderName: 'Camera',
        now: 0,
      );
      other = await db.addTask(
        serverId: 'srv',
        shareId: 'k3',
        shareName: '照片',
        folder: '/storage/emulated/0/Download',
        folderName: 'Download',
        now: 0,
      );
      await db.setPaused(other, true, '电脑已关闭上传权限');
    });
    await pump(tester, access: true);
    expect(find.text('已暂停：电脑已关闭上传权限'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    // 等数据库写入与刷新完成（全量并行跑时较慢），最多 5 秒
    for (var i = 0; i < 100 && find.text('已暂停').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.textContaining('已暂停：已暂停'), findsNothing);
  });

  group('手机文件夹选择器标题', () {
    late Directory a, b;
    setUp(() {
      a = Directory('${tmp.path}/emulated/0')..createSync(recursive: true);
      b = Directory('${tmp.path}/1A2B-3C4D')..createSync();
      Directory('${a.path}/DCIM').createSync();
    });

    String slash(Directory d) => d.path.replaceAll(r'\', '/');

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
    }

    String title(WidgetTester tester) =>
        (tester.widget<AppBar>(find.byType(AppBar)).title! as Text).data!;

    testWidgets('只有一个存储：进入根目录标题为“手机存储”，子文件夹为文件夹名', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: FolderPickerPage(roots: [slash(a)])),
      );
      await settle(tester);
      expect(title(tester), '手机存储');
      await tester.tap(find.text('DCIM'));
      await settle(tester);
      expect(title(tester), 'DCIM');
    });

    testWidgets('有 SD 卡：进入各存储根目录标题与第一层命名一致', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: FolderPickerPage(roots: [slash(a), slash(b)])),
      );
      await settle(tester);
      await tester.tap(find.text('手机存储'));
      await settle(tester);
      expect(title(tester), '手机存储');
      tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
      await settle(tester);
      await tester.tap(find.text('SD 卡（1A2B-3C4D）'));
      await settle(tester);
      expect(title(tester), 'SD 卡（1A2B-3C4D）');
    });
  });

  test('存储权限引导：中英文之间有空格', () {
    for (final sdk in [29, 30]) {
      final body = allFilesAccessGuide(sdk).body;
      expect(body, contains(' LAN File Browser '), reason: 'sdk $sdk');
      expect(body, isNot(contains('允许LAN')));
    }
  });
}
