// Settings › Sound › "Silence notification sounds while C.A.W is open" (owner, 2026-12-04): with the user's Do Not
// Disturb access, C.A.W's own Do Not Disturb rule (an AutomaticZenRule, Android 10+) silences notification sounds but
// keeps every notification visible (heads-up, status bar, shade) while C.A.W is in front or playing. C.A.W only turns
// its own rule on and off: the user's Do Not Disturb filter, policy, schedules and Bedtime are never touched, so there
// is nothing of theirs to save or put back.
//
// developer.android.com, read 2026-12-04: AutomaticZenRule (the API 29 constructor: name, owner "can be null if you're
// using setAutomaticZenRuleState ... instead of ConditionProviderService", configurationActivity "an activity that handles
// ACTION_AUTOMATIC_ZEN_RULE ... required if you are not using a ConditionProviderService" and validated as "a valid and
// enabled Activity" by addAutomaticZenRule; the ZenPolicy "overrides the global policy while this rule is" active),
// NotificationManager (addAutomaticZenRule returns the id, null if not created; getAutomaticZenRule returns null when
// the rule does not exist; these throw SecurityException without isNotificationPolicyAccessGranted, the access asked
// for through Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS; setAutomaticZenRuleState API 29 "Use this method to
// put the system into Do Not Disturb mode or request that it exits", ignored while the user has overridden the rule;
// getAutomaticZenRuleState API 35), Condition (STATE_TRUE / STATE_FALSE; its id is the rule's conditionId),
// ZenPolicy.Builder (API 29: allowAlarms, allowMedia, allowCalls, allowRepeatCallers, allowMessages, allowReminders,
// allowEvents, allowSystem, showAllVisualEffects; allowConversations API 30) and Manifest.permission
// .ACCESS_NOTIFICATION_POLICY ("Marker permission ... Protection level: normal").
package com.kmandevr.caw

import android.annotation.TargetApi
import android.app.Activity
import android.app.AutomaticZenRule
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.service.notification.Condition
import android.service.notification.ZenPolicy
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The "caw/notification_silence" channel: supported, granted, openAccessSettings and set(on) (answers whether the
 *  rule is on now, read back from Android). */
class NotificationSilence(private val activity: Activity) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = activity.applicationContext
        when (call.method) {
            "supported" -> result.success(supported)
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
        private const val RULE_NAME = "C.A.W: notification sounds off"

        /** Android 10+: setAutomaticZenRuleState and ZenPolicy need API 29. Below, the setting is greyed out. */
        val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

        private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

        fun granted(context: Context): Boolean = manager(context)?.isNotificationPolicyAccessGranted ?: false

        @TargetApi(Build.VERSION_CODES.Q)
        private fun conditionId(context: Context): Uri = Condition.newId(context).appendPath("silence").build()

        // Notification, message, reminder, event and system sounds silenced; alarms, media (C.A.W's own sound) and
        // calls from anyone (with repeat callers) still sound; nothing visual is hidden, so notifications still show.
        @TargetApi(Build.VERSION_CODES.Q)
        private fun policy(): ZenPolicy {
            val b = ZenPolicy.Builder()
                .allowAlarms(true)
                .allowMedia(true)
                .allowCalls(ZenPolicy.PEOPLE_TYPE_ANYONE)
                .allowRepeatCallers(true)
                .allowMessages(ZenPolicy.PEOPLE_TYPE_NONE)
                .allowReminders(false)
                .allowEvents(false)
                .allowSystem(false)
                .showAllVisualEffects()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) b.allowConversations(ZenPolicy.CONVERSATION_SENDERS_NONE)
            return b.build()
        }

        // C.A.W's rule: the saved id while Android still has it, else a new one (the user may have deleted it in
        // Settings). Its configuration activity is MainActivity (it handles ACTION_AUTOMATIC_ZEN_RULE: opens C.A.W).
        @TargetApi(Build.VERSION_CODES.Q)
        private fun rule(context: Context, nm: NotificationManager, create: Boolean): String? {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val saved = prefs.getString("rule_id", null)
            if (saved != null && nm.getAutomaticZenRule(saved) != null) return saved
            if (!create) return null
            val id = nm.addAutomaticZenRule(AutomaticZenRule(RULE_NAME, null,
                ComponentName(context, MainActivity::class.java), conditionId(context), policy(),
                NotificationManager.INTERRUPTION_FILTER_PRIORITY, true)) ?: return null
            prefs.edit().putString("rule_id", id).apply()
            return id
        }

        @TargetApi(Build.VERSION_CODES.Q)
        private fun setState(context: Context, nm: NotificationManager, id: String, on: Boolean) {
            nm.setAutomaticZenRuleState(id, Condition(conditionId(context),
                if (on) "While C.A.W is open" else "C.A.W is closed",
                if (on) Condition.STATE_TRUE else Condition.STATE_FALSE))
        }

        /** Turns C.A.W's rule on; answers whether it is on now, read back from Android: on Android 15+ the rule's
         *  own state; before, that the rule exists, is enabled and Do Not Disturb is in effect (the closest Android
         *  offers there). False without the access or below Android 10. */
        fun silence(context: Context): Boolean {
            if (!supported) return false
            val nm = manager(context) ?: return false
            return try {
                if (!nm.isNotificationPolicyAccessGranted) return false
                val id = rule(context, nm, create = true) ?: return false
                setState(context, nm, id, true)
                isOn(nm, id)
            } catch (_: RuntimeException) {
                false  // SecurityException: the access was withdrawn meanwhile
            }
        }

        @TargetApi(Build.VERSION_CODES.Q)
        private fun isOn(nm: NotificationManager, id: String): Boolean {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                return nm.getAutomaticZenRuleState(id) == Condition.STATE_TRUE
            }
            val r = nm.getAutomaticZenRule(id) ?: return false
            return r.isEnabled && nm.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_ALL
        }

        /** Turns C.A.W's rule off (a no-op when it is off or gone). Called when C.A.W goes behind stopped, stops
         *  behind, the setting goes off, the app closes, and at every start (a run that crashed or was killed while
         *  the rule was on). Without the access there is nothing C.A.W may change ([Assumption] Android then ends the
         *  rule's effect itself; developer.android.com does not say, 2026-12-04). */
        fun restore(context: Context) {
            restoreLegacy(context)
            if (!supported) return
            val nm = manager(context) ?: return
            try {
                if (!nm.isNotificationPolicyAccessGranted) return
                val id = rule(context, nm, create = false) ?: return
                setState(context, nm, id, false)
            } catch (_: RuntimeException) {
            }
        }

        // An earlier test build (never released) changed the global filter and policy and saved the user's; if one
        // left them changed (the policy still exactly the one it set), they go back once, and the saved copy goes.
        private fun restoreLegacy(context: Context) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (!prefs.getBoolean("active", false)) return
            val nm = manager(context)
            try {
                if (nm != null && nm.isNotificationPolicyAccessGranted) {
                    val now = nm.notificationPolicy
                    val legacyCategories = NotificationManager.Policy.PRIORITY_CATEGORY_ALARMS or
                        NotificationManager.Policy.PRIORITY_CATEGORY_MEDIA or
                        NotificationManager.Policy.PRIORITY_CATEGORY_CALLS or
                        NotificationManager.Policy.PRIORITY_CATEGORY_REPEAT_CALLERS
                    val stillOurs = now.priorityCategories == legacyCategories &&
                        now.priorityCallSenders == NotificationManager.Policy.PRIORITY_SENDERS_ANY &&
                        now.suppressedVisualEffects == 0
                    if (stillOurs) {
                        if (nm.currentInterruptionFilter == NotificationManager.INTERRUPTION_FILTER_PRIORITY) {
                            nm.setInterruptionFilter(prefs.getInt("filter", NotificationManager.INTERRUPTION_FILTER_ALL))
                        }
                        val conversations = prefs.getInt("conversations", -1)
                        val categories = prefs.getInt("categories", 0)
                        val calls = prefs.getInt("calls", 0)
                        val messages = prefs.getInt("messages", 0)
                        val visual = prefs.getInt("visual", 0)
                        nm.notificationPolicy = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && conversations >= 0) {
                            NotificationManager.Policy(categories, calls, messages, visual, conversations)
                        } else {
                            NotificationManager.Policy(categories, calls, messages, visual)
                        }
                    }
                }
            } catch (_: RuntimeException) {
            }
            prefs.edit().remove("active").remove("filter").remove("categories").remove("calls")
                .remove("messages").remove("visual").remove("conversations").commit()
        }
    }
}
