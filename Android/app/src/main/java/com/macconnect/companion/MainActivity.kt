package com.macconnect.companion

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import com.macconnect.companion.files.FileTransferValidator
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.macconnect.companion.ui.MacConnectAppState
import com.macconnect.companion.ui.MacConnectTheme
import com.macconnect.companion.ui.MainNavigationShell

class MainActivity : ComponentActivity() {
    private var pendingSharedText by mutableStateOf<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        captureSharedText(intent)

        setContent {
            val appState = remember { MacConnectAppState(applicationContext) }
            val currentSharedText = pendingSharedText
            LaunchedEffect(currentSharedText, appState.connectionState, appState.clipboardPolicy.syncEnabled) {
                if (currentSharedText != null) {
                    when {
                        !appState.clipboardPolicy.syncEnabled -> {
                            appState.reportShareFeedback("Enable Clipboard Sharing under Status before sharing text to Mac")
                            pendingSharedText = null
                        }
                        appState.connectionState is com.macconnect.companion.networking.SessionConnectionState.Connected -> {
                            appState.handleSharedTextFromIntent(currentSharedText)
                            pendingSharedText = null
                        }
                        appState.pairedTrust != null &&
                            appState.connectionState is com.macconnect.companion.networking.SessionConnectionState.Disconnected -> {
                            appState.connectToPairedMac()
                        }
                        appState.pairedTrust == null -> {
                            appState.reportShareFeedback("Pair with your Mac before sharing text")
                            pendingSharedText = null
                        }
                    }
                }
            }
            val lifecycleOwner = LocalLifecycleOwner.current
            DisposableEffect(lifecycleOwner) {
                val observer = LifecycleEventObserver { _, event ->
                    if (event == Lifecycle.Event.ON_RESUME) {
                        appState.refreshState()
                    }
                }
                lifecycleOwner.lifecycle.addObserver(observer)
                onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
            }

            val notificationPermissionLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.RequestPermission(),
            ) {
                appState.refreshState()
            }
            val cameraPermissionLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.RequestPermission(),
            ) {
                appState.refreshState()
            }
            val mediaPermissionLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.RequestMultiplePermissions(),
            ) {
                appState.refreshState()
            }
            val phoneStatePermissionLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.RequestPermission(),
            ) {
                appState.refreshState()
            }
            val addSafFolderLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.OpenDocumentTree(),
            ) { uri ->
                if (uri != null) {
                    appState.addAuthorizedSafRoot(uri)
                }
            }
            val pickPhotosLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.PickMultipleVisualMedia(FileTransferValidator.MAX_BATCH_PHOTO_COUNT),
            ) { uris ->
                appState.sendPickedPhotosToMac(uris)
            }
            val pickFilesLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.OpenMultipleDocuments(),
            ) { uris ->
                appState.sendPickedFilesToMac(uris)
            }

            MacConnectTheme {
                MainNavigationShell(
                    state = appState,
                    onRequestPostNotifications = {
                        if (Build.VERSION.SDK_INT >= 33) {
                            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                        }
                    },
                    onRequestCameraPermission = {
                        cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
                    },
                    onOpenNotificationListenerSettings = {
                        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                    },
                    onOpenBatterySettings = {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", packageName, null),
                        )
                        startActivity(intent)
                    },
                    onRequestMediaPermission = {
                        val perms = when {
                            Build.VERSION.SDK_INT >= 34 -> arrayOf(
                                Manifest.permission.READ_MEDIA_IMAGES,
                                Manifest.permission.READ_MEDIA_VIDEO,
                                Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
                            )
                            Build.VERSION.SDK_INT == 33 -> arrayOf(
                                Manifest.permission.READ_MEDIA_IMAGES,
                                Manifest.permission.READ_MEDIA_VIDEO,
                            )
                            else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
                        }
                        mediaPermissionLauncher.launch(perms)
                    },
                    onRequestPhoneStatePermission = {
                        phoneStatePermissionLauncher.launch(Manifest.permission.READ_PHONE_STATE)
                    },
                    onAddSafFolder = {
                        addSafFolderLauncher.launch(null)
                    },
                    onPickPhotosToSend = {
                        pickPhotosLauncher.launch(
                            PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo),
                        )
                    },
                    onPickFilesToSend = {
                        pickFilesLauncher.launch(arrayOf("*/*"))
                    },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        captureSharedText(intent)
    }

    private fun captureSharedText(intent: Intent?) {
        if (intent?.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            val shared = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!shared.isNullOrEmpty()) {
                pendingSharedText = shared
            }
        }
    }
}
