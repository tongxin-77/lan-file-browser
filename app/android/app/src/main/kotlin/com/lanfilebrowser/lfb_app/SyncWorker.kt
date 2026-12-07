package com.lanfilebrowser.lfb_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit

/**
 * 后台同步（docs/08-sync.md 9.7，P3）：WorkManager 周期任务（≥ 15 分钟）。
 *
 * 每次运行启动一个无界面 FlutterEngine 执行 Dart 入口 `syncBackgroundMain`
 * （lib/services/sync_background.dart），同步逻辑与前台共用 Dart 实现；本类只负责：
 * - 持 WifiLock（进程级 Wi-Fi 绑定在 [LfbApplication]）；
 * - Dart 发现有待传文件时请求 [setForeground] 升级为 dataSync 前台服务（常驻通知 + “停止”），
 *   被系统拒绝（Android 12+ 后台启动限制，IllegalStateException /
 *   ForegroundServiceStartNotAllowedException）时告诉 Dart 降级，在普通 Worker 时限内运行；
 * - Worker 被停止（系统约束不再满足、普通 Worker 约 10 分钟上限、Android 15 dataSync
 *   6 小时上限：WorkManager 2.10+ 的 SystemForegroundService.onTimeout 会停止 Worker）
 *   或通知上点“停止” → 通知 Dart 在块之间安全停止，最多等 [STOP_GRACE_MS] 后销毁引擎。
 *   上传会话与 `uploading` 状态保留，下次续传。
 * 本文件不含任何文件操作。
 */
class SyncWorker(context: Context, params: WorkerParameters) :
    CoroutineWorker(context, params) {

    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private val finished = CompletableDeferred<Unit>()

    // promoted 在 Worker 协程中写、主线程读；stopping 置真后不再更新常驻通知
    @Volatile
    private var promoted = false

    @Volatile
    private var stopping = false
    private var wifiLock: WifiManager.WifiLock? = null

    override suspend fun doWork(): Result {
        val scope = CoroutineScope(currentCoroutineContext()) // 随 Worker 取消
        acquireWifiLock()
        try {
            withContext(Dispatchers.Main) {
                SyncBridge.worker = this@SyncWorker
                startEngine(scope)
            }
            finished.await()
            return Result.success()
        } catch (e: CancellationException) {
            // 被系统 / 用户停止：请 Dart 安全停止，等它写完状态
            withContext(NonCancellable + Dispatchers.Main) {
                requestStop()
                withTimeoutOrNull(STOP_GRACE_MS) { finished.await() }
            }
            throw e
        } finally {
            withContext(NonCancellable + Dispatchers.Main) {
                if (SyncBridge.worker === this@SyncWorker) SyncBridge.worker = null
                channel?.setMethodCallHandler(null)
                channel = null
                engine?.destroy()
                engine = null
                // 后台引擎自动发现时持有的 MulticastLock（只释放本 Worker 的那份，docs/01 2.2）
                PlatformCommon.releaseMulticastLock(this@SyncWorker)
                // 停止前最后一次 progress 可能重新发出了 ongoing 通知：结束时一定撤掉
                promoted = false
                cancelNotification()
            }
            releaseWifiLock()
        }
    }

    private fun startEngine(scope: CoroutineScope) {
        val ctx = applicationContext
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(ctx)
        loader.ensureInitializationComplete(ctx, null)
        val e = FlutterEngine(ctx) // 自动注册插件（sqflite、shared_preferences、secure storage 等）
        MethodChannel(e.dartExecutor.binaryMessenger, "com.lanfilebrowser/platform")
            .setMethodCallHandler { call, result ->
                if (!PlatformCommon.handle(ctx, call, result, owner = this)) {
                    result.notImplemented()
                }
            }
        channel = MethodChannel(e.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "promote" -> {
                        var ok = false
                        scope.launch {
                            try {
                                setForeground(
                                    foregroundInfo(buildNotification("准备上传", null, null))
                                )
                                ok = !stopping
                            } catch (e: CancellationException) {
                                throw e
                            } catch (e: Throwable) {
                                // 后台不允许启动前台服务：降级为普通 Worker
                            }
                            promoted = ok
                        }.invokeOnCompletion { cause ->
                            // 任何结束方式都回复：Worker 已取消时协程体根本不执行、执行中被取消
                            // 抛 CancellationException，否则 Dart 的 await promote() 会一直挂起
                            val reply = ok && cause == null
                            Handler(Looper.getMainLooper()).post { result.success(reply) }
                        }
                    }
                    "progress" -> {
                        if (promoted && !stopping) {
                            notify(
                                buildNotification(
                                    call.argument<String>("text") ?: "",
                                    call.argument<Number>("files")?.toInt(),
                                    call.argument<Number>("bytes")?.toLong(),
                                )
                            )
                        }
                        result.success(null)
                    }
                    "finished" -> {
                        finished.complete(Unit)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        engine = e
        e.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "syncBackgroundMain")
        )
    }

    /** 请 Dart 在块之间安全停止（主线程调用）；之后不再更新常驻通知。 */
    fun requestStop() {
        stopping = true
        promoted = false
        channel?.invokeMethod("stop", null)
    }

    /** 播放页状态变化（主线程调用）。 */
    fun onPlayback(playing: Boolean) {
        channel?.invokeMethod("playback", playing)
    }

    private fun foregroundInfo(n: Notification): ForegroundInfo =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ForegroundInfo(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            ForegroundInfo(NOTIFICATION_ID, n)
        }

    private fun cancelNotification() {
        try {
            applicationContext.getSystemService(NotificationManager::class.java)
                ?.cancel(NOTIFICATION_ID)
        } catch (ignored: Exception) {
        }
    }

    private fun notify(n: Notification) {
        try {
            applicationContext.getSystemService(NotificationManager::class.java)
                ?.notify(NOTIFICATION_ID, n)
        } catch (ignored: Exception) {
            // 未授予通知权限等：通知只是展示
        }
    }

    private fun buildNotification(text: String, files: Int?, bytes: Long?): Notification {
        val ctx = applicationContext
        val nm = ctx.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            nm?.getNotificationChannel(NOTIFICATION_CHANNEL) == null
        ) {
            nm?.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL,
                    "同步到电脑",
                    NotificationManager.IMPORTANCE_LOW,
                )
            )
        }
        val stop = PendingIntent.getBroadcast(
            ctx,
            0,
            Intent(ctx, SyncStopReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val open = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)?.let {
            PendingIntent.getActivity(ctx, 1, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val left = if (files != null && bytes != null) {
            "剩余 $files 个文件 · ${formatBytes(bytes)}"
        } else {
            null
        }
        return NotificationCompat.Builder(ctx, NOTIFICATION_CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle("正在同步到电脑")
            .setContentText(left ?: text)
            .setStyle(
                NotificationCompat.BigTextStyle()
                    .bigText(if (left != null) "$left\n$text" else text)
            )
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setContentIntent(open)
            .addAction(0, "本次停止", stop)
            .build()
    }

    private fun formatBytes(b: Long): String = when {
        b >= 1L shl 30 -> String.format("%.1f GB", b / (1L shl 30).toDouble())
        b >= 1L shl 20 -> String.format("%.1f MB", b / (1L shl 20).toDouble())
        else -> "${(b + 1023) / 1024} KB"
    }

    // 上传期间 Wi-Fi 不省电（同 docs/05-playback.md 2.4 的做法）。HIGH_PERF 在 API 34 起无效、
    // LOW_LATENCY 只在前台亮屏时生效，均为尽力而为；与播放用的锁分开，互不释放对方。
    private fun acquireWifiLock() {
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val mode = if (Build.VERSION.SDK_INT >= 34) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm.createWifiLock(mode, "lfb:sync").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (ignored: Exception) {
        }
    }

    private fun releaseWifiLock() {
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (ignored: Exception) {
        }
        wifiLock = null
    }

    companion object {
        const val CHANNEL = "com.lanfilebrowser/sync_bg"
        const val NOTIFICATION_CHANNEL = "lfb_sync"
        const val NOTIFICATION_ID = 4210
        const val STOP_GRACE_MS = 5000L
    }
}

/**
 * 前台引擎（播放页）与后台同步 Worker 之间的进程内状态。只在主线程读写。
 * 播放标志带心跳（docs/08-sync.md 9.7）：播放页每分钟重新置真一次，[playbackState] 带上
 * 距上次置真的时间，Dart 侧超过 3 分钟视为未播放（页面没能清除的进程内残留）。
 */
object SyncBridge {
    @Volatile
    var playing = false
        private set

    @Volatile
    private var beatAt = 0L

    @Volatile
    var worker: SyncWorker? = null

    fun setPlaying(value: Boolean) {
        val changed = playing != value
        playing = value
        if (value) beatAt = SystemClock.elapsedRealtime()
        if (changed) worker?.onPlayback(value)
    }

    fun playbackState(): Map<String, Any> = mapOf(
        "playing" to playing,
        "ageMs" to SystemClock.elapsedRealtime() - beatAt,
    )
}

/** 通知上的“停止”：只停止本次运行（不取消周期任务，下个周期照常）。 */
class SyncStopReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        SyncBridge.worker?.requestStop()
    }
}

/** 周期任务调度（docs/08-sync.md 9.7）。重启 / 升级后由 WorkManager 自身恢复。 */
object SyncScheduler {
    private const val WORK = "lfb_sync"

    // 不设网络约束：CONNECTED / UNMETERED 在 API 28+ 经 JobScheduler 要求网络已验证（能上外网），
    // 局域网无外网 / 门户未认证时 Worker 永不执行。有无网络、“仅 Wi-Fi”由 Dart 按任务判定。
    fun schedule(ctx: Context) {
        val constraints = Constraints.Builder()
            .setRequiredNetworkType(NetworkType.NOT_REQUIRED)
            .build()
        val request = PeriodicWorkRequestBuilder<SyncWorker>(15, TimeUnit.MINUTES)
            .setConstraints(constraints)
            .build()
        WorkManager.getInstance(ctx)
            .enqueueUniquePeriodicWork(WORK, ExistingPeriodicWorkPolicy.UPDATE, request)
    }

    fun cancel(ctx: Context) {
        WorkManager.getInstance(ctx).cancelUniqueWork(WORK)
    }
}
