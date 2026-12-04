// Settings › Sound › "Silence notification sounds while C.A.W is open" (owner, 2026-12-04): with the user's Do Not
// Disturb access, a Do Not Disturb policy that silences notification sounds but keeps every notification visible
// (heads-up, status bar, shade), while C.A.W is in front or playing; the user's own setting comes back exactly after.
//
// developer.android.com, read 2026-12-04: NotificationManager (isNotificationPolicyAccessGranted, the access asked for
// through Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS; setInterruptionFilter and setNotificationPolicy "Only
// available if policy access is granted"; INTERRUPTION_FILTER_PRIORITY "all notifications are suppressed except those
// that match the priority criteria"; apps targeting Android 15 (VANILLA_ICE_CREAM, C.A.W targets 36) "cannot modify the
// global interruption filter" or policy: the calls "instead activate or deactivate an AutomaticZenRule associated to
// the app" whose ZenPolicy follows the Policy given, and getNotificationPolicy returns that rule's policy),
// NotificationManager.Policy (PRIORITY_CATEGORY_ALARMS/MEDIA API 28, CALLS/REPEAT_CALLERS API 23; suppressedVisualEffects
// "Visual effects to suppress for a notification that is filtered by Do Not Disturb mode", 0 suppresses none; the
// 5-argument constructor API 30) and Manifest.permission.ACCESS_NOTIFICATION_POLICY ("Marker permission ...
// Protection level: normal").
package com.kmandevr.caw

import android.app.Activity
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The "caw/notification_silence" channel: granted, openAccessSettings and set(on) (answers whether it silences). */
class NotificationSilence(private val activity: Activity) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = activity.applicationContext
        when (call.method) {
            "granted" -> result.success(granted(context))
            "openAccessSettings" -> result.success(try {
                activity.startActivity(Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS))
                true
            } catch (_: ActivityNotFoundException) {
                false
            } catch (_: SecurityException) {
                false
            })
            "set" -> result.success(if (call.argument<Boolean>("on") == true) silence(context) else {
                restore(context)
                false
            })
            else -> result.notImplemented()
        }
    }

    companion object {
        private const val PREFS = "notification_silence"

        private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

        fun granted(context: Context): Boolean = manager(context)?.isNotificationPolicyAccessGranted ?: false

        // Notification and message sounds silenced; alarms, media (C.A.W's own sound) and calls from anyone (with
        // repeat callers) still sound, and no visual effect is suppressed, so notifications still show.
        private fun quietPolicy(): NotificationManager.Policy {
            val categories = NotificationManager.Policy.PRIORITY_CATEGORY_ALARMS or
                NotificationManager.Policy.PRIORITY_CATEGORY_MEDIA or
                NotificationManager.Policy.PRIORITY_CATEGORY_CALLS or
                NotificationManager.Policy.PRIORITY_CATEGORY_REPEAT_CALLERS
            val any = NotificationManager.Policy.PRIORITY_SENDERS_ANY
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                NotificationManager.Policy(categories, any, any, 0, NotificationManager.Policy.CONVERSATION_SENDERS_NONE)
            } else {
                NotificationManager.Policy(categories, any, any, 0)
            }
        }

        /** Silences notification sounds: true when C.A.W's policy is on. Left alone (false) without the access, or
         *  when the user's own Do Not Disturb is already on (theirs is at least as quiet, and stays theirs). */
        fun silence(context: Context): Boolean {
            val nm = manager(context) ?: return false
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (prefs.getBoolean("active", false)) return true
            return try {
                if (!nm.isNotificationPolicyAccessGranted) return false
                val filter = nm.currentInterruptionFilter
                if (filter != NotificationManager.INTERRUPTION_FILTER_ALL) return false
                val old = nm.notificationPolicy
                // Saved before anything changes (commit, not apply), so a crash or a kill restores it on the next start.
                prefs.edit()
                    .putBoolean("active", true)
                    .putInt("filter", filter)
                    .putInt("categories", old.priorityCategories)
                    .putInt("calls", old.priorityCallSenders)
                    .putInt("messages", old.priorityMessageSenders)
                    .putInt("visual", old.suppressedVisualEffects)
                    .putInt("conversations",
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) old.priorityConversationSenders else -1)
                    .commit()
                nm.notificationPolicy = quietPolicy()
                nm.setInterruptionFilter(NotificationManager.INTERRUPTION_FILTER_PRIORITY)
                true
            } catch (_: SecurityException) {
                restore(context)  // the access was withdrawn meanwhile
                false
            }
        }

        /** Puts back what [silence] saved (also what a crashed or killed run left; called at every start). The filter
         *  goes back only while it is still C.A.W's (before Android 15 it is the global one: a change the user made
         *  meanwhile wins); from Android 15 the call only turns C.A.W's own rule off. Then the saved policy. */
        fun restore(context: Context) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (!prefs.getBoolean("active", false)) return
            val nm = manager(context)
            try {
                if (nm != null && nm.isNotificationPolicyAccessGranted) {
                    val ownRule = Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM
                    if (ownRule || nm.currentInterruptionFilter == NotificationManager.INTERRUPTION_FILTER_PRIORITY) {
                        nm.setInterruptionFilter(prefs.getInt("filter", NotificationManager.INTERRUPTION_FILTER_ALL))
                    }
                    val categories = prefs.getInt("categories", 0)
                    val calls = prefs.getInt("calls", 0)
                    val messages = prefs.getInt("messages", 0)
                    val visual = prefs.getInt("visual", 0)
                    val conversations = prefs.getInt("conversations", -1)
                    nm.notificationPolicy = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && conversations >= 0) {
                        NotificationManager.Policy(categories, calls, messages, visual, conversations)
                    } else {
                        NotificationManager.Policy(categories, calls, messages, visual)
                    }
                }
            } catch (_: RuntimeException) {
                // SecurityException (the user withdrew the access while C.A.W's policy was on) or a policy the system
                // refused: nothing more C.A.W may put back.
            }
            prefs.edit().clear().commit()
        }
    }
}
