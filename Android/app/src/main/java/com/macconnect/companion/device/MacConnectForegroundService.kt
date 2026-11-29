package com.macconnect.companion.device

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.macconnect.companion.MainActivity
import com.macconnect.companion.R
import com.macconnect.companion.security.AppLogger
import com.macconnect.companion.security.LogLevel

/**
 * User-visible `connectedDevice` Foreground Service foundation (ADR-004).
 * Never runs silently; informs the user whenever Wi-Fi companion readiness is active.
 */
class MacConnectForegroundService : Service() {

    override fun onCreate() {
        super.onCreate()
        ensureChannel(this)
        AppLogger.log(LogLevel.INFO, "Service", "MacConnectForegroundService created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                AppLogger.log(LogLevel.INFO, "Service", "Stopping connectedDevice foreground service")
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            else -> {
                val statusText = intent?.getStringExtra(EXTRA_STATUS_TEXT) ?: "Ready on Wi-Fi"
                val notification = buildNotification(statusText)
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
                AppLogger.log(LogLevel.INFO, "Service", "Foreground service active: $statusText")
                return START_STICKY
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        AppLogger.log(LogLevel.INFO, "Service", "MacConnectForegroundService destroyed")
        super.onDestroy()
    }

    private fun buildNotification(statusText: String): Notification {
        val launchIntent = Intent(this, MainActivity::class.java)
        val contentPending = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, MacConnectForegroundService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(statusText)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(contentPending)
            .addAction(0, "Stop", stopPending)
            .build()
    }

    companion object {
        const val CHANNEL_ID = "macconnect_session_channel"
        const val NOTIFICATION_ID = 1001
        const val ACTION_START = "com.macconnect.companion.action.START"
        const val ACTION_STOP = "com.macconnect.companion.action.STOP"
        const val EXTRA_STATUS_TEXT = "extra_status_text"

        fun ensureChannel(context: Context) {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    context.getString(R.string.service_channel_name),
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = context.getString(R.string.service_channel_description)
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
        }

        fun start(context: Context, statusText: String = "Ready on Wi-Fi") {
            val intent = Intent(context, MacConnectForegroundService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_STATUS_TEXT, statusText)
            }
            context.startForegroundService(intent)
        }

        fun stop(context: Context) {
            val intent = Intent(context, MacConnectForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            context.startService(intent)
        }
    }
}
