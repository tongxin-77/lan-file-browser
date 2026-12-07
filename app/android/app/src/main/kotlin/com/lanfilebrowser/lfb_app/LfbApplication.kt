package com.lanfilebrowser.lfb_app

import android.app.Application
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest

/**
 * 进程级初始化：开着 VPN 时让整个进程绕过 VPN 走 Wi-Fi（docs/01-connection.md 7.1）。
 * 原先在 MainActivity 中注册，后台同步（WorkManager 拉起、无 Activity，docs/08-sync.md 9.7）
 * 时不生效，因此移到 Application：Activity 与后台 Worker / 前台服务共用同一绑定，进程存活期间一直有效。
 */
class LfbApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        bindProcessToWifi()
    }

    // 默认 NetworkRequest 带 NOT_VPN，只匹配底层 Wi-Fi；VPN 不允许绕过时绑定失败，忽略即可。
    private fun bindProcessToWifi() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            private var bound: Network? = null

            override fun onAvailable(network: Network) {
                try {
                    if (cm.bindProcessToNetwork(network)) bound = network
                } catch (ignored: Exception) {
                }
            }

            override fun onLost(network: Network) {
                if (network != bound) return
                bound = null
                try {
                    cm.bindProcessToNetwork(null)
                } catch (ignored: Exception) {
                }
            }
        }
        try {
            cm.registerNetworkCallback(request, callback)
        } catch (ignored: Exception) {
        }
    }
}
