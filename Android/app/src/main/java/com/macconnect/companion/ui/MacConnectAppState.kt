package com.macconnect.companion.ui

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import com.macconnect.companion.device.DeviceCapabilityDetector
import com.macconnect.companion.device.DeviceProfileSnapshot
import com.macconnect.companion.device.MacConnectForegroundService
import com.macconnect.companion.networking.DiscoveredMacEndpoint
import com.macconnect.companion.networking.DiscoveryState
import com.macconnect.companion.networking.NsdDiscoveryManager
import com.macconnect.companion.networking.NsdDiscoveryProtocol
import com.macconnect.companion.pairing.PermissionOnboardingBuilder
import com.macconnect.companion.pairing.PermissionRationaleItem
import com.macconnect.companion.security.AndroidKeystoreManager
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.KeystoreStorageProtocol
import com.macconnect.companion.security.LogEntry
import com.macconnect.companion.security.LogLevel

enum class CompanionDestination(val title: String) {
    STATUS("Status"),
    DISCOVER("Discover"),
    PERMISSIONS("Permissions"),
    DIAGNOSTICS("Diagnostics"),
}

/**
 * UI state holder for the Phase 4 Android companion shell.
 * Never fabricates Mac pairing or active connection state.
 */
class MacConnectAppState(
    context: Context,
    private val keystore: KeystoreStorageProtocol = AndroidKeystoreManager(context),
    private val discoveryManager: NsdDiscoveryProtocol = NsdDiscoveryManager(context),
) {
    private val appContext = context.applicationContext

    var selectedDestination by mutableStateOf(CompanionDestination.STATUS)
    var deviceProfile by mutableStateOf(DeviceCapabilityDetector.snapshot(appContext))
        private set
    var deviceIdHex by mutableStateOf("")
        private set
    var discoveryState by mutableStateOf<DiscoveryState>(DiscoveryState.Idle)
        private set
    var discoveredMacs by mutableStateOf<List<DiscoveredMacEndpoint>>(emptyList())
        private set
    var foregroundServiceRunning by mutableStateOf(false)
        private set
    var postNotificationsGranted by mutableStateOf(checkPostNotifications(appContext))
        private set
    var rationales by mutableStateOf<List<PermissionRationaleItem>>(emptyList())
        private set
    var recentLogs by mutableStateOf<List<LogEntry>>(emptyList())
        private set
    var lastErrorMessage by mutableStateOf<String?>(null)
        private set

    init {
        initializeIdentity()
        refreshState()
    }

    private fun initializeIdentity() {
        runCatching {
            deviceIdHex = keystore.getOrCreateDeviceIdHex()
        }.onFailure { err ->
            lastErrorMessage = err.message ?: "Failed to initialize AndroidKeyStore identity"
            AppLogger.log(LogLevel.ERROR, "Security", "Keystore init failed", err)
        }
    }

    fun refreshState() {
        deviceProfile = DeviceCapabilityDetector.snapshot(appContext)
        postNotificationsGranted = checkPostNotifications(appContext)
        rationales = PermissionOnboardingBuilder.buildRationales(
            apiLevel = deviceProfile.apiLevel,
            postNotificationsGranted = postNotificationsGranted,
            batteryOptimizationIgnored = deviceProfile.isBatteryOptimizationIgnored,
        )
        recentLogs = AppLogger.recentEntries()
    }

    fun startDiscovery() {
        lastErrorMessage = null
        discoveryManager.startDiscovery(
            onStateChanged = { state ->
                discoveryState = state
                if (state is DiscoveryState.WifiUnavailable) {
                    lastErrorMessage = state.reason
                } else if (state is DiscoveryState.Failed) {
                    lastErrorMessage = state.reason
                }
                recentLogs = AppLogger.recentEntries()
            },
            onEndpointsChanged = { endpoints ->
                discoveredMacs = endpoints
                recentLogs = AppLogger.recentEntries()
            },
        )
    }

    fun stopDiscovery() {
        discoveryManager.stopDiscovery()
        discoveryState = DiscoveryState.Idle
        discoveredMacs = emptyList()
        recentLogs = AppLogger.recentEntries()
    }

    fun startForegroundCompanionService() {
        if (Build.VERSION.SDK_INT >= 33 && !postNotificationsGranted) {
            lastErrorMessage = "Grant Notification permission first so the connectedDevice status notification can be shown."
            return
        }
        lastErrorMessage = null
        MacConnectForegroundService.start(appContext)
        foregroundServiceRunning = true
        recentLogs = AppLogger.recentEntries()
    }

    fun stopForegroundCompanionService() {
        MacConnectForegroundService.stop(appContext)
        foregroundServiceRunning = false
        recentLogs = AppLogger.recentEntries()
    }

    fun clearError() {
        lastErrorMessage = null
    }

    companion object {
        private fun checkPostNotifications(context: Context): Boolean {
            return if (Build.VERSION.SDK_INT >= 33) {
                ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.POST_NOTIFICATIONS,
                ) == PackageManager.PERMISSION_GRANTED
            } else {
                true
            }
        }
    }
}
