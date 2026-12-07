import 'dart:async';
import 'dart:math';

import 'sync_db.dart';

/// 执行者标识：`<种类>-<随机>`，每个 UI 控制器 / 后台运行各一个。
String newLeaseOwner(String kind) {
  final r = Random.secure();
  return '$kind-${List.generate(6, (_) => r.nextInt(36).toRadixString(36)).join()}';
}

/// 持有一个任务的租约并定时续期（08 §9.7 单实例：超时 2 分钟可接管）。
/// 续期失败（已被接管）或出错时 [lost] 置真，执行者应在块之间安全停止。
class LeaseHolder {
  LeaseHolder._(this.db, this.taskId, this.owner, this.clock, this.ttl);

  final SyncDb db;
  final int taskId;
  final String owner;
  final DateTime Function() clock;
  final Duration ttl;
  Timer? _timer;
  bool lost = false;

  static const defaultTtl = Duration(minutes: 2);

  /// 获取租约；被其他执行者持有或并发已满返回 null。成功后每 [heartbeat] 续期一次。
  static Future<LeaseHolder?> acquire(
    SyncDb db,
    int taskId,
    String owner, {
    DateTime Function()? clock,
    Duration ttl = defaultTtl,
    Duration heartbeat = const Duration(seconds: 30),
    int maxActive = 2,
  }) async {
    final now = clock ?? DateTime.now;
    final ok = await db.acquireLease(
      taskId,
      owner,
      now: now().millisecondsSinceEpoch,
      ttl: ttl,
      maxActive: maxActive,
    );
    if (!ok) return null;
    final h = LeaseHolder._(db, taskId, owner, now, ttl);
    h._timer = Timer.periodic(heartbeat, (_) => h.renew());
    return h;
  }

  /// 续期一次（心跳）；失败则 [lost]。
  Future<bool> renew() async {
    if (lost) return false;
    try {
      final ok = await db.renewLease(
        taskId,
        owner,
        now: clock().millisecondsSinceEpoch,
        ttl: ttl,
      );
      if (!ok) lost = true;
    } on Object {
      lost = true;
    }
    return !lost;
  }

  /// 停止心跳并释放（只释放自己的）。
  Future<void> release() async {
    _timer?.cancel();
    _timer = null;
    try {
      await db.releaseLease(taskId, owner);
    } on Object {
      // 释放失败：租约到期后自然失效
    }
  }
}
