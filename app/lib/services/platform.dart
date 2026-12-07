import 'package:flutter/services.dart';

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

  /// 去开启全部文件访问：Android 11+ 打开系统设置页，更低版本弹运行时权限框。
  /// 结果在回到 App 后用 [hasAllFilesAccess] 重新判定。
  static Future<void> requestAllFilesAccess() async {
    try {
      await _channel.invokeMethod<void>('requestAllFilesAccess');
    } on Exception {
      // 忽略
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

  /// 用系统浏览器打开 [url]（浏览器不受本进程绑定 Wi-Fi 的影响，可走 VPN / 代理）。
  static Future<bool> openUrl(String url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', url) ?? false;
    } on Exception {
      return false;
    }
  }
}
