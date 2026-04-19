package com.farmer.farmer_viewer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat

class FarmerForegroundService : Service() {

    companion object {
        private const val CHANNEL_ID = "farmer_ble_monitor"
        private const val CHANNEL_NAME = "Farmer BLE Monitor"
        private const val NOTIFICATION_ID = 43001

        private const val EXTRA_TEXT = "extra_text"
        private const val ACTION_START = "action_start"
        private const val ACTION_UPDATE = "action_update"
        private const val ACTION_STOP = "action_stop"

        fun start(context: Context, text: String) {
            val intent = Intent(context, FarmerForegroundService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_TEXT, text)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun update(context: Context, text: String) {
            val intent = Intent(context, FarmerForegroundService::class.java).apply {
                action = ACTION_UPDATE
                putExtra(EXTRA_TEXT, text)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, FarmerForegroundService::class.java))
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: ACTION_START
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "BLE monitor active"

        when (action) {
            ACTION_STOP -> {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_UPDATE -> {
                ensureForeground(text)
            }
            ACTION_START -> {
                ensureForeground(text)
            }
            else -> ensureForeground(text)
        }

        return START_STICKY
    }

    private fun ensureForeground(text: String) {
        createNotificationChannel()
        val notification = buildNotification(text)
        startForeground(NOTIFICATION_ID, notification)
    }

    private fun buildNotification(text: String): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Farmer Viewer")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW
        )
        manager.createNotificationChannel(channel)
    }
}
