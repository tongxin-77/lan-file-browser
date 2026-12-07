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

// ---- 删除保护（第 C 批，08 §4 R15、R16）----

/// 规范化的路径段：`/`（及 `\`）分段，去掉空段与 `.`，处理 `..`；小写
/// （Android 共享存储大小写不敏感：宁可多判重叠，也不漏判）。
List<String> _segs(String path) {
  final out = <String>[];
  for (final s in path.replaceAll(r'\', '/').split('/')) {
    if (s.isEmpty || s == '.') continue;
    if (s == '..') {
      if (out.isNotEmpty) out.removeLast();
      continue;
    }
    out.add(s.toLowerCase());
  }
  return out;
}

/// [path] 与 [folder] 相同或在其下（按路径段比较：`/DCIM2` 不在 `/DCIM` 下）。
bool pathWithin(String path, String folder) {
  final p = _segs(path), f = _segs(folder);
  if (p.length < f.length) return false;
  for (var i = 0; i < f.length; i++) {
    if (p[i] != f[i]) return false;
  }
  return true;
}

/// 两个文件夹相同或互为祖先 / 子孙。
bool foldersOverlap(String a, String b) => pathWithin(a, b) || pathWithin(b, a);

/// 新建任务或把任务改为“确认后删除”时的冲突（R15）：只要一方是删除模式且文件夹重叠，
/// 返回冲突的已有任务（不论片库、电脑）；两方都是保留时允许。[exceptId] 为正在修改的任务自身。
SyncTask? deleteModeConflict(
  Iterable<SyncTask> tasks, {
  required String folder,
  required bool deleteMode,
  int? exceptId,
}) {
  for (final t in tasks) {
    if (t.id == exceptId || (!deleteMode && !t.deleteMode)) continue;
    if (foldersOverlap(t.folder, folder)) return t;
  }
  return null;
}

/// 与任务 [t] 文件夹重叠的提示。
String overlapText(SyncTask t) =>
    '与同步文件夹“${t.folderName}”（${t.folder}，到 ${t.shareName}）重叠';

/// 原生 `storageInfo`：系统 API 级别与主存储（内部存储）根目录。
class StorageInfo {
  const StorageInfo({required this.sdk, required this.primary});
  final int sdk;
  final String primary;
}

const sdDeleteBlockedText = '系统不允许删除 SD 卡上的文件（Android 10 及以下）';

/// 不能使用“确认后删除”的原因（R16）；可以删除返回 null。Android 10（API 29）及以下
/// 应用不能删除可移除存储（SD 卡等非主存储）上的文件；[info] 为 null（取不到）同样不允许。
String? sdDeleteBlock(String folder, StorageInfo? info) {
  if (info == null) return '无法确认文件夹所在的存储位置，暂不提供删除';
  if (info.sdk >= 30 || pathWithin(folder, info.primary)) return null;
  return sdDeleteBlockedText;
}
