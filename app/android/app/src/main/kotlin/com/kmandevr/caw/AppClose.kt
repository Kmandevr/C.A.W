// Swiping C.A.W away from Recents closes it (owner, 2026-12-04): playback and recording stop, the project is saved, the
// engine's audio device closes, notification sounds come back (NotificationSilence.kt), the playback service and its
// notification and media session go, and the app's processes end. Two ways in, whichever comes first: the playback
// service's onTaskRemoved (while something plays, the service keeps the process alive) and the activity finishing
// (MainActivity.onDestroy: Back never finishes it, it moves the task behind, so a finish is the user closing it).
//
// developer.android.com, read 2026-12-04: <service> android:stopWithTask ("If set to true, the system automatically
// stops the service when the user removes a task that is rooted in an activity that the app owns. The default value is
// false"; left false so onTaskRemoved runs here) and Process.killProcess (an app can kill its own processes).
package com.kmandevr.caw

import android.app.ActivityManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.MethodChannel

/** The "caw/app_close" channel: "close" goes to the Dart side (lib/platform/app_close.dart), which answers once saved. */
object AppClose {
    /** How long the Dart side gets for its last save before the process ends anyway. */
    private const val LIMIT_MS = 2000L

    /** The live Flutter engine's channel; null while there is none. Main thread only. */
    var channel: MethodChannel? = null

    /** True once a close has begun: MainActivity then keeps its Flutter engine so the Dart side can finish. */
    @Volatile var closing = false
        private set

    /** Closes the app: the Dart side's last save (bounded), then everything native, then the processes. Main thread. */
    fun close(context: Context) {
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
