import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'services/sync_background.dart';

/// 后台同步引擎入口：原生 `SyncWorker`（WorkManager）启动的无界面 FlutterEngine 执行（08 §9.7）。
@pragma('vm:entry-point')
Future<void> syncBackgroundMain() => backgroundSyncMain();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  WidgetsBinding.instance.addObserver(vaultController); // 切后台 / 锁屏即上锁
  MediaKit.ensureInitialized();
  // 旧版图片磁盘缓存（cached_network_image 默认缓存，含原图）已不再使用，清掉释放空间
  DefaultCacheManager().emptyCache().ignore();
  // 竖屏为主；播放页单独切横屏
  SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const LfbApp());
  refreshSyncSchedule(); // 按现有同步任务恢复 / 更新后台周期任务
}
