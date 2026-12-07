import 'package:flutter/services.dart';

import 'sync_policy.dart';

/// 连接失败且手机开着 VPN 时追加的提示（01 §7.1）。
const vpnHint =
    '手机开着 VPN，可能拦截了局域网连接。请在 VPN 里打开“绕过局域网/私有网络”，'
    '或在分应用代理中排除 LAN File Browser。';

/// [vpn] 为真时在连接错误 [message] 后另起一行追加 [vpnHint]。
String withVpnHint(String message, {required bool vpn}) =>
    vpn ? '$message\n$vpnHint' : message;

/// 查询 VPN 状态后为连接错误追加提示。
Future<String> connectionErrorText(String message) async =>
    withVpnHint(message, vpn: await PlatformService.isVpnActive());

/// Android 原生能力（MainActivity.kt 中的 MethodChannel）。
class PlatformService {
  static const _channel = MethodChannel('com.lanfilebrowser/platform');

  /// 播放期间持有 WifiLock（docs/05-playback.md 2.4）。失败不影响播放。
  static Future<void> acquireWifiLock() async {
    try {
      await _channel.invokeMethod<void>('acquireWifiLock');
    } on Exception {
      // 忽略：非 Android 或系统拒绝
    }
  }

  static Future<void> releaseWifiLock() async {
    try {
      await _channel.invokeMethod<void>('releaseWifiLock');
    } on Exception {
      // 同上
    }
  }

  /// 自动发现期间持有 MulticastLock，部分机型否则收不到广播回复（01 §2.2）。
  static Future<void> acquireMulticastLock() async {
    try {
      await _channel.invokeMethod<void>('acquireMulticastLock');
    } on Exception {
      // 忽略：非 Android 或系统拒绝
    }
  }

  static Future<void> releaseMulticastLock() async {
    try {
      await _channel.invokeMethod<void>('releaseMulticastLock');
    } on Exception {
      // 同上
    }
  }

  /// 当前 Wi-Fi / 有线网络的 IPv4 地址与前缀，如 `192.168.1.23/24`；无则 null。
  static Future<String?> wifiAddress() async {
    try {
      return await _channel.invokeMethod<String>('wifiAddress');
    } on Exception {
      return null;
    }
  }

  /// 手机当前是否开着 VPN（任一网络带 TRANSPORT_VPN）。
  static Future<bool> isVpnActive() async {
    try {
      return await _channel.invokeMethod<bool>('isVpnActive') ?? false;
    } on Exception {
      return false;
    }
  }

  /// 配对时上报的设备名，如 “Google Pixel 8”。
  static Future<String> deviceName() async {
    try {
      return await _channel.invokeMethod<String>('deviceName') ?? 'Android';
    } on Exception {
      return 'Android';
    }
  }

  /// `Settings.Secure.ANDROID_ID`（Android 8+ 按签名密钥 + 用户 + 设备，重装不变），
  /// 只用于计算配对指纹（01 §3.4）；失败为 null。
  static Future<String?> androidId() async {
    try {
      return await _channel.invokeMethod<String>('androidId');
    } on Exception {
      return null;
    }
  }

  /// 窗口 FLAG_SECURE：最近任务缩略图空白、禁止截屏（04 §8）。
  static Future<void> setSecure(bool on) async {
    try {
      await _channel.invokeMethod<void>('setSecure', on);
    } on Exception {
      // 忽略：非 Android
    }
  }

  /// 本 App 窗口当前亮度 0…1（未单独设置时为系统亮度的近似值）；失败为 null。
  static Future<double?> getBrightness() async {
    try {
      return await _channel.invokeMethod<double>('getBrightness');
    } on Exception {
      return null;
    }
  }

  /// 只调本 App 窗口亮度（screenBrightness）；传负数恢复跟随系统。
  static Future<void> setBrightness(double value) async {
    try {
      await _channel.invokeMethod<void>('setBrightness', value);
    } on Exception {
      // 忽略
    }
  }

  /// 媒体音量（STREAM_MUSIC）0…1；失败为 null。
  static Future<double?> getVolume() async {
    try {
      return await _channel.invokeMethod<double>('getVolume');
    } on Exception {
      return null;
    }
  }

  /// 设置媒体音量 0…1，不弹系统音量条。
  static Future<void> setVolume(double value) async {
    try {
      await _channel.invokeMethod<void>('setVolume', value);
    } on Exception {
      // 忽略
    }
  }

  /// 是否已允许本 App“安装未知应用”（Android 8+ 需用户授予）。
  static Future<bool> canInstallPackages() async {
    try {
      return await _channel.invokeMethod<bool>('canInstallPackages') ?? false;
    } on Exception {
      return false;
    }
  }

  /// 打开本 App 的“安装未知应用”设置页。
  static Future<void> openInstallSettings() async {
    try {
      await _channel.invokeMethod<void>('openInstallSettings');
    } on Exception {
      // 忽略
    }
  }

  /// 经 FileProvider 调用系统安装器安装 [path]（须位于应用缓存目录 apk/ 下）。
  static Future<bool> installApk(String path) async {
    try {
      await _channel.invokeMethod<void>('installApk', path);
      return true;
    } on Exception {
      return false;
    }
  }

  /// 是否可读写手机上的全部文件（08 §9.1）：Android 11+ 为“所有文件访问权限”
  /// （`Environment.isExternalStorageManager()`），更低版本为存储运行时权限。
  static Future<bool> hasAllFilesAccess() async {
    try {
      return await _channel.invokeMethod<bool>('hasAllFilesAccess') ?? false;
    } on Exception {
      return false;
    }
  }

  /// 去开启全部文件访问：Android 11+ 打开系统设置页；更低版本弹运行时权限框，
  /// 已被永久拒绝（“不再询问”）时打开应用详情页。返回是否打开了权限框 / 设置页
  /// （false：系统设置页都打不开，需提示用户手动开启）。授予结果在回到 App 后用
  /// [hasAllFilesAccess] 重新判定。
  static Future<bool> requestAllFilesAccess() async {
    try {
      return await _channel.invokeMethod<bool>('requestAllFilesAccess') ??
          false;
    } on Exception {
      return false;
    }
  }

  /// 可选的存储根目录：内部存储与 SD 卡（`/storage/XXXX-XXXX`）。
  static Future<List<String>> storageRoots() async {
    try {
      final r = await _channel.invokeMethod<List<Object?>>('storageRoots');
      return [...?r?.whereType<String>()];
    } on Exception {
      return const ['/storage/emulated/0'];
    }
  }

  /// 系统 API 级别与主存储（内部存储）根目录（08 §9.1 R16：Android 10 及以下不删 SD 卡上的文件）；
  /// 失败（非 Android）为 null。前台与后台引擎都可用（`PlatformCommon`）。
  static Future<StorageInfo?> storageInfo() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('storageInfo');
      final sdk = m?['sdk'], primary = m?['primary'];
      if (sdk is! int || primary is! String || primary.isEmpty) return null;
      return StorageInfo(sdk: sdk, primary: primary);
    } on Exception {
      return null;
    }
  }

  // ---- 手机文件夹同步 P3：后台调度（08 §9.7） ----

  /// 当前网络：有无网络、有无 Wi-Fi / 有线、是否不计费；失败（非 Android）为 null。
  static Future<NetState?> networkState() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('networkState');
      if (m == null) return null;
      return NetState(
        wifi: m['wifi'] == true,
        unmetered: m['unmetered'] == true,
        connected: m['connected'] != false,
      );
    } on Exception {
      return null;
    }
  }

  /// 播放页活跃状态告知原生（后台同步引擎经 `SyncBridge` 感知）。
  static Future<void> setPlaybackActive(bool on) async {
    try {
      await _channel.invokeMethod<void>('setPlaybackActive', on);
    } on Exception {
      // 忽略
    }
  }

  /// 原生侧记录的播放状态（后台引擎启动时及每 [playbackHeartbeat] 读取）：原生返回
  /// 标志与距上次置真 / 心跳的毫秒数，超过 [playbackStaleAfter] 视为未播放（[playbackFresh]）。
  static Future<bool> isPlaybackActive() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>(
        'isPlaybackActive',
      );
      final age = m?['ageMs'];
      return playbackFresh(
        playing: m?['playing'] == true,
        age: Duration(milliseconds: age is int ? age : 1 << 40),
      );
    } on Exception {
      return false;
    }
  }

  /// 排 WorkManager 周期任务（≥ 15 分钟，`UPDATE` 策略，无网络约束，08 §9.7）。
  static Future<void> scheduleSync() async {
    try {
      await _channel.invokeMethod<void>('scheduleSync');
    } on Exception {
      // 忽略：非 Android
    }
  }

  /// 取消后台周期任务（没有同步任务时）。
  static Future<void> cancelSync() async {
    try {
      await _channel.invokeMethod<void>('cancelSync');
    } on Exception {
      // 忽略
    }
  }

  /// 通知是否可见（Android 13+ 需运行时授权 POST_NOTIFICATIONS）。
  static Future<bool> notificationsAllowed() async {
    try {
      return await _channel.invokeMethod<bool>('notificationsAllowed') ?? false;
    } on Exception {
      return false;
    }
  }

  /// 申请通知权限（Android 13+ 弹系统框；更低版本或已拒绝过时打开通知设置）。
  static Future<void> requestNotifications() async {
    try {
      await _channel.invokeMethod<void>('requestNotifications');
    } on Exception {
      // 忽略
    }
  }

  /// 通知媒体库某路径已变化（删除 / 取回后相册刷新，08 §9.5、§9.9）。失败静默。
  static Future<void> scanMedia(String path) async {
    try {
      await _channel.invokeMethod<void>('scanMedia', path);
    } on Exception {
      // 忽略
    }
  }

  /// 需要用户处理的同步提醒通知（熔断，08 §9.6）。失败静默。
  static Future<void> notifySyncAlert(String title, String text) async {
    try {
      await _channel.invokeMethod<void>('notifySyncAlert', {
        'title': title,
        'text': text,
      });
    } on Exception {
      // 忽略
    }
  }

  /// 是否已“不限制电池”（忽略电池优化）。
  static Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          false;
    } on Exception {
      return false;
    }
  }

  /// 请求忽略电池优化（系统确认框；失败时打开电池优化列表）。
  static Future<void> requestIgnoreBatteryOptimizations() async {
    try {
      await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
    } on Exception {
      // 忽略
    }
  }

  /// 打开本 App 的系统“应用详情”页（自启动 / 后台运行设置多在其中或附近）。
  static Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod<void>('openAppSettings');
    } on Exception {
      // 忽略
    }
  }

  /// 用系统浏览器打开 [url]（浏览器不受本进程绑定 Wi-Fi 的影响，可走 VPN / 代理）。
  static Future<bool> openUrl(String url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', url) ?? false;
    } on Exception {
      return false;
    }
  }
}
