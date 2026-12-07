package com.lanfilebrowser.lfb_app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.media.MediaScannerConnection
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address

/**
 * `com.lanfilebrowser/platform` 通道中不依赖 Activity 的方法：前台（MainActivity）与
 * 后台同步引擎（SyncWorker，docs/08-sync.md 9.7）共用。
 */
object PlatformCommon {
    // 进程内只有一把（不计引用的）MulticastLock，按持有者（UI 的 Activity、后台的 SyncWorker）
    // 记账：全部持有者都释放后才真正释放，先结束的一方不会释放另一方仍在用的锁。只在主线程读写。
    private var multicastLock: WifiManager.MulticastLock? = null
    private val multicastOwners = mutableSetOf<Any>()

    /**
     * 处理 [call]；不认识的方法返回 false（由调用方决定 notImplemented）。
     * [owner] 为调用方（MulticastLock 按它记账；结束时须 [releaseMulticastLock]）。
     */
    fun handle(
        context: Context,
        call: MethodCall,
        result: MethodChannel.Result,
        owner: Any = context,
    ): Boolean {
        val ctx = context.applicationContext
        when (call.method) {
            // 局域网自动发现（docs/01-connection.md 2.2）
            "acquireMulticastLock" -> {
                acquireMulticastLock(ctx, owner)
                result.success(null)
            }
            "releaseMulticastLock" -> {
                releaseMulticastLock(owner)
                result.success(null)
            }
            "wifiAddress" -> result.success(wifiAddress(ctx))
            "isVpnActive" -> result.success(isVpnActive(ctx))
            "deviceName" -> result.success("${Build.MANUFACTURER} ${Build.MODEL}")
            // 配对硬件指纹（docs/01-connection.md 3.4）：Android 8+ 按签名密钥 + 用户 + 设备，重装不变
            "androidId" -> result.success(
                Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ANDROID_ID)
            )
            // 手机文件夹同步（docs/08-sync.md 9.1、9.7）
            "hasAllFilesAccess" -> result.success(hasAllFilesAccess(ctx))
            "networkState" -> result.success(networkState(ctx))
            // Android 10 及以下不删 SD 卡上的文件（docs/08-sync.md R16）：API 级别 + 主存储根
            "storageInfo" -> result.success(
                mapOf(
                    "sdk" to Build.VERSION.SDK_INT,
                    "primary" to Environment.getExternalStorageDirectory().absolutePath,
                )
            )
            "setPlaybackActive" -> {
                SyncBridge.setPlaying(call.arguments == true)
                result.success(null)
            }
            "isPlaybackActive" -> result.success(SyncBridge.playbackState())
            "scheduleSync" -> {
                SyncScheduler.schedule(ctx)
                result.success(null)
            }
            "cancelSync" -> {
                SyncScheduler.cancel(ctx)
                result.success(null)
            }
            "notificationsAllowed" -> result.success(
                NotificationManagerCompat.from(ctx).areNotificationsEnabled()
            )
            // 删除模式（docs/08-sync.md 9.5、9.6、9.9）：删除 / 取回后通知媒体库；熔断通知
            "scanMedia" -> {
                (call.arguments as? String)?.let {
                    MediaScannerConnection.scanFile(ctx, arrayOf(it), null, null)
                }
                result.success(null)
            }
            "notifySyncAlert" -> {
                notifySyncAlert(
                    ctx,
                    call.argument<String>("title") ?: "",
                    call.argument<String>("text") ?: "",
                )
                result.success(null)
            }
            "isIgnoringBatteryOptimizations" -> result.success(
                ctx.getSystemService(PowerManager::class.java)
                    ?.isIgnoringBatteryOptimizations(ctx.packageName) ?: false
            )
            else -> return false
        }
        return true
    }

    private const val ALERT_CHANNEL = "lfb_sync_alert"
    private const val ALERT_ID = 2002

    /** 熔断等需要用户处理的提醒（默认重要性，与进度通知的低重要性渠道分开）。 */
    private fun notifySyncAlert(ctx: Context, title: String, text: String) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            nm.getNotificationChannel(ALERT_CHANNEL) == null
        ) {
            nm.createNotificationChannel(
                NotificationChannel(ALERT_CHANNEL, "同步提醒", NotificationManager.IMPORTANCE_DEFAULT)
            )
        }
        val open = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)?.let {
            PendingIntent.getActivity(ctx, 2, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val n = NotificationCompat.Builder(ctx, ALERT_CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_warning)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        try {
            nm.notify(ALERT_ID, n)
        } catch (ignored: SecurityException) {
            // 未授予通知权限：任务页仍醒目显示熔断原因
        }
    }

    private fun acquireMulticastLock(ctx: Context, owner: Any) {
        multicastOwners.add(owner)
        if (multicastLock?.isHeld == true) return
        try {
            val wm = ctx.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wm.createMulticastLock("lfb:discovery").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (ignored: Exception) {
        }
    }

    /** 释放 [owner] 持有的部分（Activity 销毁、Worker 结束时也调用）；没有持有者时才真正释放。 */
    fun releaseMulticastLock(owner: Any) {
        if (!multicastOwners.remove(owner) || multicastOwners.isNotEmpty()) return
        try {
            multicastLock?.let { if (it.isHeld) it.release() }
        } catch (ignored: Exception) {
        }
        multicastLock = null
    }

    // Wi-Fi / 有线（非 VPN）网络的 IPv4 "地址/前缀"，供 Dart 计算子网广播地址
    private fun wifiAddress(ctx: Context): String? {
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return null
        @Suppress("DEPRECATION")
        for (n in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(n) ?: continue
            if (!isLan(caps)) continue
            val lp = cm.getLinkProperties(n) ?: continue
            for (la in lp.linkAddresses) {
                val a = la.address
                if (a is Inet4Address) return "${a.hostAddress}/${la.prefixLength}"
            }
        }
        return null
    }

    /**
     * 同步“仅 Wi-Fi”判定（docs/08-sync.md 9.1）：wifi = 有非 VPN 的 Wi-Fi / 有线网络；
     * unmetered = 其中有不按流量计费的（手机热点等计费 Wi-Fi 不算，与 WorkManager UNMETERED 一致）；
     * connected = 有任何非 VPN 网络（不要求已验证 / 能上外网，docs/08-sync.md 9.7）。
     */
    private fun networkState(ctx: Context): Map<String, Boolean> {
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
            ?: return mapOf("wifi" to false, "unmetered" to false, "connected" to false)
        var wifi = false
        var unmetered = false
        var connected = false
        @Suppress("DEPRECATION")
        for (n in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(n) ?: continue
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) connected = true
            if (!isLan(caps)) continue
            wifi = true
            if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) unmetered = true
        }
        return mapOf("wifi" to wifi, "unmetered" to unmetered, "connected" to connected)
    }

    private fun isLan(caps: NetworkCapabilities): Boolean =
        !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
            (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))

    private fun isVpnActive(ctx: Context): Boolean {
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return false
        @Suppress("DEPRECATION")
        return cm.allNetworks.any {
            cm.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }
    }

    private fun hasAllFilesAccess(ctx: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            ctx.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }
}
