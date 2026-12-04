// Swiping C.A.W away from Recents closes it (owner, 2026-12-04): playback and recording stop, the project is saved, the
// engine's audio device closes, notification sounds come back (NotificationSilence.kt), the playback service and its
// notification and media session go, and the app's processes end. Two ways in, whichever comes first: the playback
// service's onTaskRemoved (while something plays, the service keeps the process alive), when the task removed is C.A.W's
// main one, and the main activity finishing (MainActivity.onDestroy: Back never finishes it, it moves the task behind,
// so a finish of the main task's root is the user closing it).
//
// developer.android.com, read 2026-12-04: <service> android:stopWithTask ("If set to true, the system automatically
// stops the service when the user removes a task that is rooted in an activity that the app owns. The default value is
// false"; left false so onTaskRemoved runs here) and Process.killProcess (an app can kill its own processes).
package com.kmandevr.caw

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

/** The "caw/app_close" channel: "close" goes to the Dart side (lib/platform/app_close.dart), which answers once saved. */
object AppClose {
    /** When the processes end whatever the Dart side is doing: past its whole budget (1.5 s, AppClose.limit in
     *  lib/model/app_close.dart; nativeLimit there is kept equal to this). */
    private const val LIMIT_MS = 2500L

    // The app's own activity, the root of C.A.W's main task, and its engine's channel. MainActivity is exported (the
    // launcher), so another app can start a second copy in a task of its own or of that app; such a copy never takes
    // the channel, and neither its finishing nor its going away closes the app or drops the real engine's channel.
    private var owner: WeakReference<Activity>? = null
    private var channel: MethodChannel? = null
    private var mainTask = -1

    /** An activity's engine is ready: it becomes the one the close asks when it is the root of C.A.W's main task
     *  (the first such task in this process, or the same task again after a recreation). Main thread. */
    fun attach(activity: Activity, ch: MethodChannel) {
        if (!activity.isTaskRoot) return
        if (mainTask != -1 && activity.taskId != mainTask && owner?.get() != null) return
        mainTask = activity.taskId
        owner = WeakReference(activity)
        channel = ch
    }

    /** Whether [activity] is the one whose engine the close asks. */
    fun owns(activity: Activity): Boolean = owner?.get() === activity

    /** The activity is going away: its channel goes with it, only if it was the one. */
    fun detach(activity: Activity) {
        if (!owns(activity) || closing) return
        owner = null
        channel = null
    }

    /** The activity finishes (not a configuration change): the user closed C.A.W only when this is the main task's
     *  root, the owner; a copy in another task finishing changes nothing. */
    fun onActivityFinishing(activity: Activity) {
        if (owns(activity) && activity.isTaskRoot) close(activity)
    }

    /** A task of C.A.W's was removed from Recents (the playback service's onTaskRemoved): the app closes only when
     *  that was its main task, so it no longer is among the app's tasks ([Assumption] Android drops the task from
     *  ActivityManager.appTasks before it calls onTaskRemoved; if not, the activity's finish closes it instead). */
    fun onTaskRemoved(context: Context) {
        if (mainTask != -1) {
            val alive = try {
                context.getSystemService(ActivityManager::class.java)?.appTasks?.any { taskId(it.taskInfo) == mainTask }
                    ?: false
            } catch (_: RuntimeException) {
                false  // a task already gone (IllegalArgumentException from taskInfo): treat as removed
            }
            if (alive) return
        }
        close(context)
    }

    @Suppress("DEPRECATION")
    private fun taskId(info: ActivityManager.RecentTaskInfo): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) info.taskId else info.id

    /** True once a close has begun: the owner then keeps its Flutter engine so the Dart side can finish. */
    @Volatile var closing = false
        private set

    /** Closes the app: the Dart side's last save (bounded), then everything native, then the processes. Main thread. */
    private fun close(context: Context) {
        if (closing) return
        closing = true
        val app = context.applicationContext
        val main = Handler(Looper.getMainLooper())
        var done = false
        fun finish() {
            if (done) return
            done = true
            end(app)
        }
        val ch = channel
        if (ch == null) return finish()
        main.postDelayed({ finish() }, LIMIT_MS)
        try {
            ch.invokeMethod("close", null, object : MethodChannel.Result {
                override fun success(result: Any?) = finish()
                override fun error(code: String, message: String?, details: Any?) = finish()
                override fun notImplemented() = finish()
            })
        } catch (_: RuntimeException) {
            finish()  // the engine went away meanwhile
        }
    }

    // Everything native, then the processes: the compiler's first, this one last.
    private fun end(app: Context) {
        NotificationSilence.restore(app)
        MediaControls.live?.close()
        PlaybackService.end(app)
        SessionHostService.end(app)
        val me = Process.myPid()
        try {
            app.getSystemService(ActivityManager::class.java)?.runningAppProcesses?.forEach {
                if (it.pid != me && it.uid == Process.myUid()) Process.killProcess(it.pid)
            }
        } catch (_: RuntimeException) {
        }
        Process.killProcess(me)
    }
}
