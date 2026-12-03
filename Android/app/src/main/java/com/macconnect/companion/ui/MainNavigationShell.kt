package com.macconnect.companion.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.macconnect.companion.files.FileTransferAction
import com.macconnect.companion.files.FileTransferState
import com.macconnect.companion.files.MediaAccessStatus
import com.macconnect.companion.networking.DiscoveryState
import com.macconnect.companion.networking.SessionConnectionState

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MainNavigationShell(
    state: MacConnectAppState,
    onRequestPostNotifications: () -> Unit,
    onRequestCameraPermission: () -> Unit,
    onOpenNotificationListenerSettings: () -> Unit,
    onOpenBatterySettings: () -> Unit,
    onRequestMediaPermission: () -> Unit = {},
    onRequestPhoneStatePermission: () -> Unit = {},
    onAddSafFolder: () -> Unit = {},
    onPickPhotosToSend: () -> Unit = {},
    onPickFilesToSend: () -> Unit = {},
) {
    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text("MacConnect Companion") },
            )
        },
        bottomBar = {
            NavigationBar {
                CompanionDestination.entries.forEach { destination ->
                    NavigationBarItem(
                        selected = state.selectedDestination == destination,
                        onClick = { state.selectedDestination = destination },
                        icon = { Text(destination.title.take(1)) },
                        label = { Text(destination.title) },
                    )
                }
            }
        },
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
        ) {
            state.lastErrorMessage?.let { errorMsg ->
                Card(modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(12.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(
                            text = errorMsg,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                            modifier = Modifier.weight(1f),
                        )
                        TextButton(onClick = state::clearError) {
                            Text("Dismiss")
                        }
                    }
                }
            }

            when (state.selectedDestination) {
                CompanionDestination.STATUS -> StatusTab(
                    state = state,
                    onRequestCameraPermission = onRequestCameraPermission,
                    onOpenNotificationListenerSettings = onOpenNotificationListenerSettings,
                    onRequestMediaPermission = onRequestMediaPermission,
                    onAddSafFolder = onAddSafFolder,
                    onPickPhotosToSend = onPickPhotosToSend,
                    onPickFilesToSend = onPickFilesToSend,
                )
                CompanionDestination.DISCOVER -> DiscoverTab(state)
                CompanionDestination.PERMISSIONS -> PermissionsOnboardingScreen(
                    rationales = state.rationales,
                    onRequestPostNotifications = onRequestPostNotifications,
                    onRequestCameraPermission = onRequestCameraPermission,
                    onOpenNotificationListenerSettings = onOpenNotificationListenerSettings,
                    onOpenBatterySettings = onOpenBatterySettings,
                    onRequestMediaAndSafAccess = onRequestMediaPermission,
                    onRequestPhoneStatePermission = onRequestPhoneStatePermission,
                )
                CompanionDestination.DIAGNOSTICS -> DiagnosticsTab(state)
            }
        }
    }
}

@Composable
private fun StatusTab(
    state: MacConnectAppState,
    onRequestCameraPermission: () -> Unit,
    onOpenNotificationListenerSettings: () -> Unit,
    onRequestMediaPermission: () -> Unit,
    onAddSafFolder: () -> Unit,
    onPickPhotosToSend: () -> Unit,
    onPickFilesToSend: () -> Unit,
) {
    val profile = state.deviceProfile
    val trust = state.pairedTrust
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (state.showQrPairing) {
            item {
                QrPairingCard(
                    cameraGranted = state.cameraGranted,
                    isPairingBusy = state.isPairingBusy,
                    onRequestCameraPermission = onRequestCameraPermission,
                    onQrPayloadDetected = state::startQrPairing,
                    onCancel = { state.showQrPairing = false },
                )
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        text = "Session: ${connectionLabel(state.connectionState)}",
                        style = MaterialTheme.typography.titleMedium,
                    )

                    if (trust == null) {
                        Text(
                            "Not paired with any Mac. Tap Pair with Mac and scan the QR code shown on MacConnect.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Button(onClick = { state.showQrPairing = true }) {
                            Text("Pair with Mac (QR)")
                        }
                    } else {
                        Text("Paired Mac: ${trust.macDisplayName}")
                        Text("Endpoint: ${trust.macHost}:${trust.macPort}", fontFamily = FontFamily.Monospace)
                        Text("Mac ID: ${trust.macDeviceId.take(16)}…", fontFamily = FontFamily.Monospace)

                        if (state.connectionState is SessionConnectionState.Connected) {
                            val rtt = (state.connectionState as SessionConnectionState.Connected).rttMs
                            Text("Heartbeat RTT: ${rtt?.let { "$it ms" } ?: "Measuring…"}")
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (state.connectionState is SessionConnectionState.Connected ||
                                state.connectionState is SessionConnectionState.ConnectingTls ||
                                state.connectionState is SessionConnectionState.Authenticating ||
                                state.connectionState is SessionConnectionState.Reconnecting
                            ) {
                                OutlinedButton(onClick = state::disconnectSession) {
                                    Text("Disconnect")
                                }
                            } else {
                                Button(onClick = state::connectToPairedMac) {
                                    Text("Connect")
                                }
                            }
                            var showRevokeConfirm by remember { mutableStateOf(false) }
                            OutlinedButton(onClick = { showRevokeConfirm = true }) {
                                Text("Revoke Trust")
                            }
                            if (showRevokeConfirm) {
                                AlertDialog(
                                    onDismissRequest = { showRevokeConfirm = false },
                                    title = { Text("Revoke Mac Trust?") },
                                    text = { Text("This will disconnect MacConnect, delete stored pairing keys and tokens, and require a new QR pairing to reconnect.") },
                                    confirmButton = {
                                        Button(
                                            onClick = {
                                                showRevokeConfirm = false
                                                state.revokePairedMac()
                                            },
                                        ) {
                                            Text("Revoke")
                                        }
                                    },
                                    dismissButton = {
                                        TextButton(onClick = { showRevokeConfirm = false }) {
                                            Text("Cancel")
                                        }
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("Detected Device Profile", style = MaterialTheme.typography.titleMedium)
                    Text("Device: ${profile.marketName}")
                    Text("Android OS: ${profile.androidRelease} (API ${profile.apiLevel})")
                    Text(
                        "Keystore ID: ${state.deviceIdHex.take(16).ifEmpty { "Unavailable" }}…",
                        fontFamily = FontFamily.Monospace,
                    )
                    Text("Android 15+ OTP Redaction Active: ${profile.appliesAndroid15OtpRedaction}")
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Notification Synchronization (Phase 6)", style = MaterialTheme.typography.titleMedium)
                    Text(
                        text = if (state.notificationListenerGranted) {
                            "Notification Access: Granted • Forwarded this session: ${state.forwardedNotificationCount}"
                        } else {
                            "Notification Access: Not Granted"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    if (!state.notificationListenerGranted) {
                        Button(onClick = onOpenNotificationListenerSettings) {
                            Text("Enable Notification Access")
                        }
                    } else {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Forward notifications to Mac", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.notificationPolicy.syncEnabled,
                                onCheckedChange = state::setNotificationSyncEnabled,
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Mask notification text (privacy)", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.notificationPolicy.maskSensitiveContent,
                                onCheckedChange = state::setMaskSensitiveNotifications,
                            )
                        }
                        OutlinedButton(onClick = onOpenNotificationListenerSettings) {
                            Text("Revoke / Manage Notification Access")
                        }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Clipboard Synchronization (Phase 7)", style = MaterialTheme.typography.titleMedium)
                    Text(
                        text = if (state.clipboardPolicy.syncEnabled) {
                            "Opt-In Enabled • Foreground user push & Mac receive (no background clipboard scraping)"
                        } else {
                            "Disabled • Enable opt-in sharing to send or receive clipboard text"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text("Enable Clipboard Sharing", modifier = Modifier.weight(1f))
                        Switch(
                            checked = state.clipboardPolicy.syncEnabled,
                            onCheckedChange = state::setClipboardSyncEnabled,
                        )
                    }
                    if (state.clipboardPolicy.syncEnabled) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Accept Clipboard from Mac", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.clipboardPolicy.acceptFromMac,
                                onCheckedChange = state::setAcceptClipboardFromMac,
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Mask Clipboard Previews", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.clipboardPolicy.maskPreviews,
                                onCheckedChange = state::setMaskClipboardPreviews,
                            )
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                onClick = state::pushForegroundClipboardNow,
                                enabled = state.connectionState is SessionConnectionState.Connected,
                            ) {
                                Text("Send Phone Clipboard")
                            }
                            if (state.clipboardSummary != null) {
                                OutlinedButton(onClick = state::clearClipboardHistory) {
                                    Text("Clear")
                                }
                            }
                        }
                    }
                    state.clipboardSummary?.let { summary ->
                        Text(
                            "${summary.lastDirection}: ${summary.statusText}",
                            style = MaterialTheme.typography.bodySmall,
                        )
                        if (summary.previewMasked.isNotEmpty()) {
                            Text(
                                summary.previewMasked,
                                style = MaterialTheme.typography.bodySmall,
                                fontFamily = FontFamily.Monospace,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                    state.clipboardFeedbackMessage?.let { msg ->
                        Text(
                            msg,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.primary,
                        )
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Call Alerts (Level 1)", style = MaterialTheme.typography.titleMedium)
                    Text(
                        if (state.phoneStateGranted) {
                            "Phone-state permission granted. Call audio forwarding and remote answer require Dialer role and remain disabled."
                        } else {
                            "Optional: grant Read Phone State in Permissions to alert your Mac on incoming/missed calls."
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text("Enable Call Alerts", modifier = Modifier.weight(1f))
                        Switch(
                            checked = state.callPolicy.syncEnabled,
                            enabled = state.phoneStateGranted,
                            onCheckedChange = state::setCallSyncEnabled,
                        )
                    }
                    if (state.callPolicy.syncEnabled && state.phoneStateGranted) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Include Caller Label", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.callPolicy.showCallerName,
                                onCheckedChange = state::setCallShowCallerName,
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text("Notify Missed Calls", modifier = Modifier.weight(1f))
                            Switch(
                                checked = state.callPolicy.notifyMissedCalls,
                                onCheckedChange = state::setCallNotifyMissed,
                            )
                        }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Files & Photo Transfer (Phase 8)", style = MaterialTheme.typography.titleMedium)
                    val mediaText = when (state.mediaAccessStatus) {
                        MediaAccessStatus.FULL -> "Gallery Access: Full"
                        MediaAccessStatus.PARTIAL_USER_SELECTED -> "Gallery Access: Selected Photos"
                        MediaAccessStatus.NONE -> "Gallery Access: Not Granted (Photo Picker Still Available)"
                    }
                    Text(
                        "$mediaText • Authorized SAF Folders: ${state.safRoots.size}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = onAddSafFolder) {
                            Text("Add SAF Folder")
                        }
                        if (state.mediaAccessStatus != MediaAccessStatus.FULL) {
                            OutlinedButton(onClick = onRequestMediaPermission) {
                                Text("Allow Gallery")
                            }
                        }
                    }
                    state.safRoots.forEach { root ->
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(root.displayName, modifier = Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                            TextButton(onClick = { state.removeAuthorizedSafRoot(root.treeUriId) }) {
                                Text("Revoke")
                            }
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            onClick = onPickPhotosToSend,
                            enabled = state.connectionState is SessionConnectionState.Connected,
                        ) {
                            Text("Send Photos")
                        }
                        OutlinedButton(
                            onClick = onPickFilesToSend,
                            enabled = state.connectionState is SessionConnectionState.Connected,
                        ) {
                            Text("Send Files")
                        }
                    }
                    state.filesFeedbackMessage?.let { msg ->
                        Text(msg, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                    }
                    state.activeTransfers.take(5).forEach { tx ->
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(
                                "${tx.fileName} • ${tx.state.wireValue} (${tx.bytesTransferred}/${tx.totalBytes} B)",
                                style = MaterialTheme.typography.bodySmall,
                            )
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                if (tx.state == FileTransferState.IN_PROGRESS) {
                                    TextButton(onClick = { state.pauseTransfer(tx.transferId) }) { Text("Pause") }
                                } else if (tx.state == FileTransferState.PAUSED) {
                                    TextButton(onClick = { state.resumeTransfer(tx.transferId) }) { Text("Resume") }
                                } else if (tx.state == FileTransferState.FAILED) {
                                    TextButton(onClick = { state.retryTransfer(tx.transferId) }) { Text("Retry") }
                                }
                                if (tx.state == FileTransferState.QUEUED || tx.state == FileTransferState.IN_PROGRESS || tx.state == FileTransferState.PAUSED) {
                                    TextButton(onClick = { state.cancelTransfer(tx.transferId) }) { Text("Cancel") }
                                }
                            }
                        }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text("connectedDevice Foreground Service", style = MaterialTheme.typography.titleMedium)
                    Spacer(modifier = Modifier.height(6.dp))
                    Text(
                        if (state.foregroundServiceRunning) "Service Active" else "Service Stopped",
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    Spacer(modifier = Modifier.height(10.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Button(
                            onClick = state::startForegroundCompanionService,
                            enabled = !state.foregroundServiceRunning,
                        ) {
                            Text("Start Service")
                        }
                        OutlinedButton(
                            onClick = state::stopForegroundCompanionService,
                            enabled = state.foregroundServiceRunning,
                        ) {
                            Text("Stop")
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DiscoverTab(state: MacConnectAppState) {
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Text("Local Wi-Fi Discovery (_macconnect._tcp.)", style = MaterialTheme.typography.titleMedium)
            Spacer(modifier = Modifier.height(6.dp))
            Text("Status: ${discoveryLabel(state.discoveryState)}")
            Spacer(modifier = Modifier.height(10.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(onClick = state::startDiscovery) { Text("Scan Wi-Fi") }
                OutlinedButton(onClick = state::stopDiscovery) { Text("Stop") }
            }
        }
        if (state.discoveredMacs.isEmpty()) {
            item {
                Text(
                    "No MacConnect services found on the local Wi-Fi network.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            items(state.discoveredMacs) { mac ->
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(modifier = Modifier.padding(14.dp)) {
                        Text(mac.serviceName, style = MaterialTheme.typography.titleSmall)
                        Text(
                            if (mac.resolved) "${mac.hostAddress}:${mac.port}" else "Resolving address…",
                            style = MaterialTheme.typography.bodySmall,
                            fontFamily = FontFamily.Monospace,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DiagnosticsTab(state: MacConnectAppState) {
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        item {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text("Redacted Diagnostic Logs", style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = state::refreshState) { Text("Refresh") }
            }
        }
        if (state.recentLogs.isEmpty()) {
            item { Text("No log entries recorded yet.", style = MaterialTheme.typography.bodySmall) }
        } else {
            items(state.recentLogs.take(25)) { entry ->
                Text(
                    text = "[${entry.level.name}][${entry.category}] ${entry.message}",
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = FontFamily.Monospace,
                )
            }
        }
    }
}

private fun discoveryLabel(state: DiscoveryState): String = when (state) {
    DiscoveryState.Idle -> "Idle"
    DiscoveryState.Browsing -> "Scanning local Wi-Fi…"
    is DiscoveryState.WifiUnavailable -> "Wi-Fi Unavailable"
    is DiscoveryState.Failed -> "Failed: ${state.reason}"
}

private fun connectionLabel(state: SessionConnectionState): String = when (state) {
    SessionConnectionState.Unpaired -> "Not Paired"
    SessionConnectionState.Disconnected -> "Disconnected"
    SessionConnectionState.ConnectingTls -> "Establishing TLS 1.3…"
    SessionConnectionState.Authenticating -> "Authenticating…"
    is SessionConnectionState.Connected -> "Connected"
    is SessionConnectionState.Reconnecting -> "Reconnecting (Attempt ${state.attempt}, ${state.nextRetrySeconds}s)…"
    SessionConnectionState.Revoked -> "Revoked"
    is SessionConnectionState.Error -> "Error: ${state.message}"
}
