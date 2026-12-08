// The update's notification (owner, 2026-12-08): the download's progress, then the result, on a low-importance
// "Updates" channel; the notification permission (Android 13+) is asked only when the user starts an update.
package com.kmandevr.caw

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Methods on "caw/updates" (handed over by [UpdateInstaller]):
 * - `notify` {title, text, progress, ongoing}: shows or updates one notification. progress is 0..1000, -1 for a
 *   moving bar, -2 for none; ongoing keeps it in the drawer while the download runs. Tapping it opens C.A.W (an
 *   explicit, immutable PendingIntent to [MainActivity]).
 * - `notifyHide`: removes it.
 * - `requestNotifications`: asks for POST_NOTIFICATIONS on Android 13+ (nothing to ask before); answers whether
 *   notifications are enabled now.
 *
 * Without the permission, NotificationManager.notify posts nothing and does not throw (developer.android.com
 * "Notification runtime permission", read 2026-12-08); updates still run, shown in the app.
 */
class UpdateNotification(private val activity: Activity) {
    private var pending: MethodChannel.Result? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "notify" -> {
                show(
                    call.argument<String>("title") ?: "C.A.W update",
                    call.argument<String>("text") ?: "",
                    call.argument<Int>("progress") ?: -2,
                    call.argument<Boolean>("ongoing") == true,
                )
                result.success(null)
            }
            "notifyHide" -> {
                manager()?.cancel(NOTIFICATION_ID)
                result.success(null)
            }
            "requestNotifications" -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || allowed()) return result.success(allowed())
                if (pending != null) return result.error("busy", "a permission request is already open", null)
                pending = result
                activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_REQUEST)
            }
            else -> result.notImplemented()
        }
    }

    /** MainActivity forwards the answer here; true when it was this class's request. */
    fun onPermissionResult(requestCode: Int): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        pending?.success(allowed())
        pending = null
        return true
    }

    private fun manager(): NotificationManager? = activity.getSystemService(NotificationManager::class.java)

    private fun allowed(): Boolean = manager()?.areNotificationsEnabled() ?: false

    private fun show(title: String, text: String, progress: Int, ongoing: Boolean) {
        val manager = manager() ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "Updates", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Downloading and installing a C.A.W update"
                setShowBadge(false)
            })
        }
        val open = PendingIntent.getActivity(activity, NOTIFICATION_ID,
            Intent(activity, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val builder = Notification.Builder(activity, CHANNEL_ID)
            .setSmallIcon(if (ongoing) android.R.drawable.stat_sys_download else android.R.drawable.stat_sys_download_done)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(open)
            .setOngoing(ongoing)
            .setOnlyAlertOnce(true)
            .setAutoCancel(!ongoing)
        if (progress >= -1) builder.setProgress(1000, progress.coerceIn(0, 1000), progress == -1)
        try {
            manager.notify(NOTIFICATION_ID, builder.build())
        } catch (_: SecurityException) {
            // Not allowed: the app shows the update itself.
        }
    }

    companion object {
        private const val CHANNEL_ID = "updates"
        private const val NOTIFICATION_ID = 4242
        private const val PERMISSION_REQUEST = 7311
    }
}
