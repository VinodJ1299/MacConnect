package com.macconnect.companion

import android.app.Application
import com.macconnect.companion.device.MacConnectForegroundService
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel

class MacConnectApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        MacConnectForegroundService.ensureChannel(this)
        AppLogger.log(LogLevel.INFO, "Lifecycle", "MacConnectApplication initialized")
    }
}
