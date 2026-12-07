package com.lanfilebrowser.lfb_app

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.roundToInt

// 绑定 Wi-Fi 绕过 VPN 已移到 LfbApplication（进程级，后台同步也生效，docs/08-sync.md 9.7）；
// 自动发现、VPN 检测、全部文件访问判定等不依赖 Activity 的方法在 PlatformCommon（与后台引擎共用）。
class MainActivity : FlutterActivity() {
    private var wifiLock: WifiManager.WifiLock? = null
    private var notificationAsked = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.lanfilebrowser/platform")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquireWifiLock" -> {
                        acquireWifiLock()
                        result.success(null)
                    }
                    "releaseWifiLock" -> {
                        releaseWifiLock()
                        result.success(null)
                    }
                    // 加密片库：最近任务缩略图空白、禁止截屏（docs/04-vault.md 8）
                    "setSecure" -> {
                        if (call.arguments == true) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(null)
                    }
                    // 播放器手势：只调本窗口亮度、媒体音量（docs/05-playback.md 4.5）
                    "getBrightness" -> result.success(currentBrightness())
                    "setBrightness" -> {
                        setBrightness((call.arguments as Number).toFloat())
                        result.success(null)
                    }
                    "getVolume" -> result.success(currentVolume())
                    "setVolume" -> {
                        setVolume((call.arguments as Number).toDouble())
                        result.success(null)
                    }
                    "canInstallPackages" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                            packageManager.canRequestPackageInstalls()
                    )
                    "openInstallSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName"),
                                )
                            )
                        }
                        result.success(null)
                    }
                    "installApk" -> {
                        try {
                            installApk(File(call.arguments as String))
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("INSTALL_FAILED", e.message, null)
                        }
                    }
                    // 手机文件夹同步：全部文件访问（docs/08-sync.md 9.1）
                    "requestAllFilesAccess" -> result.success(requestAllFilesAccess())
                    "storageRoots" -> result.success(storageRoots())
                    // 后台同步：通知权限、电池优化、应用设置（docs/08-sync.md 9.1、9.7）
                    "requestNotifications" -> {
                        requestNotifications()
                        result.success(null)
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        requestIgnoreBatteryOptimizations()
                        result.success(null)
                    }
                    "openAppSettings" -> {
                        openSettings(
                            Intent(
                                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.parse("package:$packageName"),
                            )
                        )
                        result.success(null)
                    }
                    // App 更新兜底：系统浏览器打开 Release 页面（docs/02-release.md 5.2）
                    "openUrl" -> result.success(
                        try {
                            startActivity(
                                Intent(Intent.ACTION_VIEW, Uri.parse(call.arguments as String))
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            true
                        } catch (e: Exception) {
                            false
                        }
                    )
                    else -> if (!PlatformCommon.handle(this, call, result)) {
                        result.notImplemented()
                    }
                }
            }
    }

    // Android 13+ 首次弹系统授权框（永久拒绝后系统不再弹框，因此之后改为打开通知设置）；
    // 更低版本无运行时权限，通知被关时打开本 App 通知设置
    private fun requestNotifications() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !notificationAsked &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            notificationAsked = true
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS)
            return
        }
        openSettings(
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        )
    }

    // 自装 APK 不受商店政策限制，直接弹系统“忽略电池优化”确认框；不支持时打开电池优化列表
    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimizations() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName"),
                )
            )
        } catch (e: Exception) {
            openSettings(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        }
    }

    // 打开 [intent]，失败退到本 App 的应用详情页；都打不开返回 false
    private fun openSettings(intent: Intent): Boolean =
        tryStart(intent) || tryStart(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        )

    private fun tryStart(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (e: Exception) {
        false
    }

    // 返回是否打开了权限框 / 设置页（false 时 Dart 提示手动开启；授予结果由 Dart 回到前台后重新判定）。
    // Android 11+ 跳“所有文件访问”设置页（本 App → 列表页 → 应用详情页依次兜底）；
    // 更低版本请求存储运行时权限，用户选过“不再询问”后系统不再弹框、静默拒绝：
    // 请求过且 shouldShowRequestPermissionRationale 为 false → 打开应用详情页
    private fun requestAllFilesAccess(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return tryStart(
                Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName"),
                )
            ) || openSettings(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
        }
        val prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getBoolean(KEY_STORAGE_ASKED, false) &&
            !shouldShowRequestPermissionRationale(Manifest.permission.READ_EXTERNAL_STORAGE)
        ) {
            return openSettings(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
            )
        }
        prefs.edit().putBoolean(KEY_STORAGE_ASKED, true).apply()
        requestPermissions(
            arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.WRITE_EXTERNAL_STORAGE,
            ),
            REQUEST_STORAGE,
        )
        return true
    }

    // 内部存储 + 可移除存储（SD 卡）的根目录；Android/data 等应用私有目录不在其中
    private fun storageRoots(): List<String> {
        val roots = mutableListOf(Environment.getExternalStorageDirectory().absolutePath)
        for (dir in getExternalFilesDirs(null)) {
            val path = dir?.absolutePath ?: continue
            val i = path.indexOf("/Android/data/")
            if (i > 0) {
                val root = path.substring(0, i)
                if (root !in roots) roots.add(root)
            }
        }
        return roots
    }

    // 窗口未单独设置亮度（-1）时读系统亮度；多数机型范围 0–255，部分机型更大或非线性，仅作起点
    private fun currentBrightness(): Double {
        val b = window.attributes.screenBrightness
        if (b >= 0) return b.toDouble()
        val sys = Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, 128)
        return (sys / 255.0).coerceIn(0.0, 1.0)
    }

    private fun setBrightness(value: Float) {
        val lp = window.attributes
        lp.screenBrightness = if (value < 0) {
            WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        } else {
            value.coerceIn(0.01f, 1f)
        }
        window.attributes = lp
    }

    private fun currentVolume(): Double {
        val am = getSystemService(AudioManager::class.java) ?: return 0.0
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        return if (max > 0) am.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / max else 0.0
    }

    // flags = 0：不弹系统音量条，由播放器显示自己的指示条；勿扰模式下可能抛 SecurityException
    private fun setVolume(value: Double) {
        val am = getSystemService(AudioManager::class.java) ?: return
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        val index = (value * max).roundToInt().coerceIn(0, max)
        if (index == am.getStreamVolume(AudioManager.STREAM_MUSIC)) return
        try {
            am.setStreamVolume(AudioManager.STREAM_MUSIC, index, 0)
        } catch (ignored: SecurityException) {
        }
    }

    // 经 FileProvider 把缓存目录 apk/ 下的安装包交给系统安装器（docs/02-release.md 5.2）
    private fun installApk(file: File) {
        val uri = FileProvider.getUriForFile(this, "$packageName.apkprovider", file)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
    }

    // 播放期间保持 Wi-Fi 不省电（docs/05-playback.md 2.4）：API 29+ 用 LOW_LATENCY，更早回退 HIGH_PERF
    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            @Suppress("DEPRECATION")
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wm.createWifiLock(mode, "lfb:playback").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun releaseWifiLock() {
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
    }


    companion object {
        private const val REQUEST_STORAGE = 4201
        private const val REQUEST_NOTIFICATIONS = 4202
        private const val PREFS = "lfb_native"
        private const val KEY_STORAGE_ASKED = "storage_permission_asked"
    }

    override fun onDestroy() {
        releaseWifiLock()
        // 进程级状态不随 Activity 销毁复位：播放页来不及 dispose 时清掉播放标志（docs/08-sync.md 9.7），
        // 释放本 Activity 持有的 MulticastLock（后台 Worker 仍在用时不真正释放）
        SyncBridge.setPlaying(false)
        PlatformCommon.releaseMulticastLock(this)
        super.onDestroy()
    }
}
