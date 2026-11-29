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
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.macconnect.companion.networking.DiscoveryState

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MainNavigationShell(
    state: MacConnectAppState,
    onRequestPostNotifications: () -> Unit,
    onOpenBatterySettings: () -> Unit,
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
                CompanionDestination.STATUS -> StatusTab(state)
                CompanionDestination.DISCOVER -> DiscoverTab(state)
                CompanionDestination.PERMISSIONS -> PermissionsOnboardingScreen(
                    rationales = state.rationales,
                    onRequestPostNotifications = onRequestPostNotifications,
                    onOpenBatterySettings = onOpenBatterySettings,
                )
                CompanionDestination.DIAGNOSTICS -> DiagnosticsTab(state)
            }
        }
    }
}

@Composable
private fun StatusTab(state: MacConnectAppState) {
    val profile = state.deviceProfile
    LazyColumn(
        modifier = Modifier.fillMaxSize().padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Text("Connection Status: Not Paired", style = MaterialTheme.typography.titleMedium)
                    Spacer(modifier = Modifier.height(4.dp))
                    Text(
                        "QR pairing and TLS 1.3 handshake are scheduled for Phase 5.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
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
