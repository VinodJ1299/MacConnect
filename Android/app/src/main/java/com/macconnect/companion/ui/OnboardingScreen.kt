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
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.macconnect.companion.pairing.PermissionCategory
import com.macconnect.companion.pairing.PermissionRationaleItem

@Composable
fun PermissionsOnboardingScreen(
    rationales: List<PermissionRationaleItem>,
    onRequestPostNotifications: () -> Unit,
    onRequestCameraPermission: () -> Unit,
    onOpenNotificationListenerSettings: () -> Unit,
    onOpenBatterySettings: () -> Unit,
    onRequestMediaAndSafAccess: () -> Unit = {},
    onRequestPhoneStatePermission: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    LazyColumn(
        modifier = modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Text("Transparent Permissions", style = MaterialTheme.typography.headlineSmall)
            Spacer(modifier = Modifier.height(4.dp))
            Text(
                text = "MacConnect explains why every permission is needed before prompting and never collects background data silently.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        items(rationales, key = { it.category.name }) { item ->
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(item.title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                        Text(
                            text = if (item.isGranted) "Granted" else item.phaseNote,
                            style = MaterialTheme.typography.labelMedium,
                            color = if (item.isGranted) {
                                MaterialTheme.colorScheme.primary
                            } else {
                                MaterialTheme.colorScheme.secondary
                            },
                        )
                    }
                    Spacer(modifier = Modifier.height(6.dp))
                    Text(item.rationale, style = MaterialTheme.typography.bodySmall)

                    if (item.category == PermissionCategory.NOTIFICATIONS_RUNTIME && !item.isGranted) {
                        Spacer(modifier = Modifier.height(10.dp))
                        Button(onClick = onRequestPostNotifications) {
                            Text("Allow Companion Notification")
                        }
                    } else if (item.category == PermissionCategory.CAMERA_QR_PAIRING && !item.isGranted) {
                        Spacer(modifier = Modifier.height(10.dp))
                        Button(onClick = onRequestCameraPermission) {
                            Text("Allow Camera for QR Pairing")
                        }
                    } else if (item.category == PermissionCategory.NOTIFICATION_LISTENER_ACCESS) {
                        Spacer(modifier = Modifier.height(10.dp))
                        if (item.isGranted) {
                            OutlinedButton(onClick = onOpenNotificationListenerSettings) {
                                Text("Manage / Revoke Notification Access")
                            }
                        } else {
                            Button(onClick = onOpenNotificationListenerSettings) {
                                Text("Enable Notification Access")
                            }
                        }
                    } else if (item.category == PermissionCategory.BATTERY_OPTIMIZATION && !item.isGranted) {
                        Spacer(modifier = Modifier.height(10.dp))
                        OutlinedButton(onClick = onOpenBatterySettings) {
                            Text("Open App Battery Settings")
                        }
                    } else if (item.category == PermissionCategory.MEDIA_AND_SAF_ACCESS) {
                        Spacer(modifier = Modifier.height(10.dp))
                        Button(onClick = onRequestMediaAndSafAccess) {
                            Text(if (item.isGranted) "Manage Media & Folders" else "Grant Media Access")
                        }
                    } else if (item.category == PermissionCategory.CALL_NOTIFICATIONS && !item.isGranted) {
                        Spacer(modifier = Modifier.height(10.dp))
                        Button(onClick = onRequestPhoneStatePermission) {
                            Text("Allow Call State Alerts")
                        }
                    }
                }
            }
        }
    }
}
