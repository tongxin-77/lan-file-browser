import 'package:flutter/foundation.dart';

import 'sync_db.dart';

/// 手机当前网络（原生 `networkState`）：[wifi] 有非 VPN 的 Wi-Fi / 有线网络，
/// [unmetered] 该网络不按流量计费（WorkManager `NetworkType.UNMETERED` 同义）。
class NetState {
  const NetState({required this.wifi, required this.unmetered});

  final bool wifi;
  final bool unmetered;
}

/// 取当前网络；null 表示无法判断（非 Android / 测试环境）。
typedef NetworkProbe = Future<NetState?> Function();

/// “仅 Wi-Fi”不满足时的原因（08 §9.1）；可以同步返回 null。
/// [net] 为 null（无法判断）时不拦截：Android 上原生方法总是存在，只有测试 / 非 Android 会走到这里。
String? wifiOnlyBlock(SyncTask task, NetState? net) {
  if (!task.wifiOnly || net == null) return null;
  if (!net.wifi) return '仅 Wi-Fi：当前没有连接 Wi-Fi';
  if (!net.unmetered) return '仅 Wi-Fi：当前 Wi-Fi 按流量计费（如手机热点）';
  return null;
}

/// 后台周期任务的网络约束：全部（未暂停的）任务都是“仅 Wi-Fi”时要求不计费网络，
/// 否则只要求有网络（各任务执行时再按 [wifiOnlyBlock] 判断）。没有任务返回 null（取消调度）。
({bool unmetered})? scheduleFor(List<SyncTask> tasks) {
  final active = tasks.where((t) => !t.paused).toList();
  if (active.isEmpty) return null;
  return (unmetered: active.every((t) => t.wifiOnly));
}

/// 本 App 播放页是否活跃（08 §9.7：播放时暂停上传）。播放页进入置真、退出置假；
/// 同一引擎内的前台同步直接监听；后台引擎经原生 `SyncBridge` 收到同样的状态。
final playbackActive = ValueNotifier<bool>(false);

/// 播放时暂停上传的提示。
const playbackPausedText = '正在播放视频，上传已暂停';
