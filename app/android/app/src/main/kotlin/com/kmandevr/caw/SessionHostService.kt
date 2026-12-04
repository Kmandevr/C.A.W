// Hosting a live-collaboration session in the background (lib/model/collab/hosting.dart): a foreground service of
// type connectedDevice that keeps the app, and the session's host on its collab isolate, running while the session
// runs, with a notification ("Hosting 'Song'", how many people are connected, and Stop).
//
// developer.android.com, read 2026-12-04: "Foreground service types" (connectedDevice: "Interactions with external
// devices that require a Bluetooth, NFC, IR, USB, or network connection"; declare FOREGROUND_SERVICE_CONNECTED_DEVICE,
// and at least one of CHANGE_NETWORK_STATE, CHANGE_WIFI_STATE, CHANGE_WIFI_MULTICAST_STATE, NFC or TRANSMIT_IR in the
// manifest, or hold one of the Bluetooth, UWB or USB grants it lists; Android 14+ needs the type declared), and the
// pages PlaybackService.kt cites on starting a foreground service from the front and on its notification.
package com.kmandevr.caw

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class SessionHostService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    // A start through startForegroundService must reach startForeground (developer.android.com "Launch a foreground
    // service", read 2026-12-04), and [Assumption] stopping it before then crashes the app: so a command promotes first
    // when the service is not in front yet, and only then stops it; a hide asked while that start is still on its
    // way ([hide]) is carried out here, after the promotion.
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SHOW -> {
                pendingStart = false
                val name = (intent.getStringExtra(EXTRA_NAME) ?: "").take(MAX_NAME)
                val members = intent.getIntExtra(EXTRA_MEMBERS, 0).coerceIn(0, 999)
                if (!promote(name, members)) {
                    // A start through startForegroundService must still reach startForeground before it stops.
                    promoteMinimal()
                    finish()
                } else if (hideRequested) {
                    finish()
                }
            }
            ACTION_STOP -> {
                if (!foreground && !promote("", 0)) promoteMinimal()
                val l = listener
                // The app's engine, and with it the host, is gone: nothing to stop but the notification.
                if (l == null) finish() else l()
            }
            else -> {
                pendingStart = false
                if (!foreground && !promote("", 0)) promoteMinimal()
                finish()
            }
        }
        return START_NOT_STICKY
    }

    private fun finish() {
        hideRequested = false
        foreground = false
        running = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun promote(name: String, members: Int): Boolean {
        val n = notification(name, members)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(NOTIFICATION_ID, n)
            }
            foreground = true
            true
        } catch (_: RuntimeException) {
            false  // ForegroundServiceStartNotAllowedException (Android 12+, from the background) or SecurityException
        }
    }

    // The last resort before stopping: the plainest notification Android takes, with no type on Android 9 and
    // earlier and the declared one after; if even this is refused there is nothing more the service can do.
    private fun promoteMinimal() {
        try {
            val n = Notification.Builder(this, CHANNEL_ID).setSmallIcon(android.R.drawable.stat_sys_upload).build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            } else {
                startForeground(NOTIFICATION_ID, n)
            }
        } catch (_: RuntimeException) {
        }
    }

    private fun notification(name: String, members: Int): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager != null && manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Hosting", NotificationManager.IMPORTANCE_LOW).apply {
                description = "While C.A.W hosts a session for others"
                setShowBadge(false)
            })
        }
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        // Explicit intents only: the app's own activity and this (not exported) service.
        val open = PendingIntent.getActivity(this, 10,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), flags)
        val stop = PendingIntent.getService(this, 11,
            Intent(this, SessionHostService::class.java).setAction(ACTION_STOP), flags)
        val title = if (name.isEmpty()) "C.A.W is hosting a session" else "Hosting ‘$name’"
        val text = when (members) {
            0 -> "Waiting for people to join"
            1 -> "1 person connected"
            else -> "$members people connected"
        }
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .addAction(Notification.Action.Builder(
                Icon.createWithResource(this, android.R.drawable.ic_menu_close_clear_cancel), "Stop hosting", stop).build())
            .build()
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Swiped away from Recents: the app closes (AppClose.kt), and the session's host with it.
        super.onTaskRemoved(rootIntent)
        AppClose.onTaskRemoved(this)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        running = false
        foreground = false
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "session_host"
        private const val NOTIFICATION_ID = 7002
        private const val ACTION_SHOW = "com.kmandevr.caw.session_host.SHOW"
        private const val ACTION_STOP = "com.kmandevr.caw.session_host.STOP"
        private const val EXTRA_NAME = "name"
        private const val EXTRA_MEMBERS = "members"
        private const val MAX_NAME = 40

        /** The notification's Stop button, on the main thread; set while the Flutter engine is attached. */
        var listener: (() -> Unit)? = null
        @Volatile var running = false
        private var instance: SessionHostService? = null

        // Main thread only: in front ([promote] succeeded); a startForegroundService whose onStartCommand hasn't run
        // yet; a hide asked meanwhile, done once it has.
        private var foreground = false
        private var pendingStart = false
        private var hideRequested = false

        /** Starts (while the app is in front) or updates the service. False when Android refused. */
        fun show(context: Context, name: String, members: Int): Boolean {
            val intent = Intent(context, SessionHostService::class.java).setAction(ACTION_SHOW)
                .putExtra(EXTRA_NAME, name).putExtra(EXTRA_MEMBERS, members)
            return try {
                hideRequested = false
                if (running) {
                    context.startService(intent)
                } else {
                    context.startForegroundService(intent)
                    pendingStart = true
                }
                running = true
                true
            } catch (_: RuntimeException) {
                false
            }
        }

        /** Stops the service; while its start is still on its way, once that start has promoted it ([onStartCommand]),
         *  never with stopService before startForeground. */
        fun hide(context: Context) {
            if (!running) return
            running = false
            if (pendingStart) {
                hideRequested = true
            } else {
                context.stopService(Intent(context, SessionHostService::class.java))
            }
        }

        /** The app is closing (AppClose.kt): the notification goes now, then the service. */
        fun end(context: Context) {
            instance?.stopForeground(Service.STOP_FOREGROUND_REMOVE)
            listener = null
            hide(context)
        }
    }
}

/** The "caw/session_host" channel: show and hide; the notification's Stop comes back as "stop". */
class SessionHostChannel(private val activity: Activity, channel: MethodChannel) : MethodChannel.MethodCallHandler {
    private val ownListener: () -> Unit

    // This engine started the service (its host runs on this engine's collab isolate).
    private var ownsHost = false

    init {
        val main = Handler(Looper.getMainLooper())
        ownListener = { main.post { channel.invokeMethod("stop", null) } }
        SessionHostService.listener = ownListener
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "show" -> {
                val ok = SessionHostService.show(activity.applicationContext,
                    call.argument<String>("name") ?: "", call.argument<Int>("members") ?: 0)
                if (ok) ownsHost = true
                result.success(ok)
            }
            "hide" -> {
                if (ownsHost) SessionHostService.hide(activity.applicationContext)
                ownsHost = false
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** The activity, and with it this engine, is going away: when this engine hosted, its host (on the engine's
     *  collab isolate) goes too, so the service and its notification do, whatever the reason (while the app closes,
     *  AppClose.kt ends it after the last save). A copy another app started never hosted and leaves it alone. */
    fun close() {
        if (SessionHostService.listener === ownListener) SessionHostService.listener = null
        if (ownsHost && !AppClose.closing) SessionHostService.hide(activity.applicationContext)
        ownsHost = false
    }
}
