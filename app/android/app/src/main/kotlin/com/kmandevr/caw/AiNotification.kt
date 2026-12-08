// The AI helper's notification (owner, 2026-12-08): while C.A.W is in the background, "the AI needs you" (a request
// waiting for Allow or Deny, or the AI's question) on a default-importance "AI helper" channel.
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
 * Methods on "caw/ai_attention" (lib/platform/ai_attention.dart):
 * - `notify` {title, text}: shows or replaces the one notification; tapping it opens C.A.W (an explicit, immutable
 *   PendingIntent to [MainActivity]) and removes it.
 * - `notifyHide`: removes it.
 * - `requestNotifications`: asks for POST_NOTIFICATIONS on Android 13+ (nothing to ask before); answers whether
 *   notifications are enabled now.
 *
 * Without the permission, NotificationManager.notify posts nothing and does not throw (developer.android.com
 * "Notification runtime permission", read 2026-12-08); the app still shows the badge on its AI button.
 */
class AiNotification(private val activity: Activity) : MethodChannel.MethodCallHandler {
    private var pending: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "notify" -> {
                show(call.argument<String>("title") ?: "C.A.W", call.argument<String>("text") ?: "")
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

    private fun show(title: String, text: String) {
        val manager = manager() ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "AI helper", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "When the AI you let in needs your answer"
            })
        }
        val open = PendingIntent.getActivity(activity, NOTIFICATION_ID,
            Intent(activity, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val n = Notification.Builder(activity, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.sym_action_chat)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setOnlyAlertOnce(false)
            .build()
        try {
            manager.notify(NOTIFICATION_ID, n)
        } catch (_: SecurityException) {
            // Not allowed: the AI button's badge still shows in the app.
        }
    }

    companion object {
        private const val CHANNEL_ID = "ai_helper"
        private const val NOTIFICATION_ID = 7003
        private const val PERMISSION_REQUEST = 4723
    }
}
