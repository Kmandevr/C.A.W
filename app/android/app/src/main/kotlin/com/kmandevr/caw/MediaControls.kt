// Other apps' audio and the media buttons: the audio focus (asked while the transport plays, so other apps' media pause;
// a loss to media or a call pauses C.A.W, a notification's duck does nothing) and a MediaSession whose buttons (headset, car, watch, the playback notification) drive the transport.
package com.kmandevr.caw

import android.app.Activity
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

// developer.android.com, read 2026-12-02 and again 2026-12-04: "Manage audio focus" (API 26+: AudioFocusRequest, the same
// instance to request and abandon; automatic ducking needs a holder that "did not set setWillPauseWhenDucked(true)", and
// with it and a listener the system is told "to use your callback rather than perform automatic ducking";
// Android 12+ fades out the holder when another app asks for AUDIOFOCUS_GAIN and keeps its players muted until it asks
// again; apps targeting 15+ get AUDIOFOCUS_REQUEST_FAILED unless in front or running a foreground service), "Responding
// to media buttons" (Android 8+: buttons go to the last app with a MediaSession that played audio locally, while its
// session is active; the session's default onMediaButtonEvent turns the key into its Callback) and Android 13's "Media
// controls derived from PlaybackState" (play/pause, previous and next slots from the actions, then custom actions).
/** The "caw/media_controls" channel: requestFocus, abandonFocus and setState in; "command" and "focusLost" back. */
class MediaControls(activity: Activity, private val channel: MethodChannel) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())
    private val audio = activity.getSystemService(AudioManager::class.java)
    private val session = MediaSession(activity.applicationContext, "C.A.W")

    private val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
        .setAudioAttributes(AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build())
        // The duck comes as a callback instead of automatic ducking, so C.A.W neither ducks nor pauses for a
        // notification sound (owner, 2026-12-04; onFocusChange). False would let the system duck it.
        .setWillPauseWhenDucked(true)
        .setOnAudioFocusChangeListener({ change -> onFocusChange(change) }, main)
        .build()
    private var focus = false
    private var closed = false

    init {
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() = command("play")
            override fun onPause() = command("pause")
            override fun onStop() = command("stop")
            override fun onSkipToNext() = command("next")
            override fun onSkipToPrevious() = command("previous")
            override fun onCustomAction(action: String, extras: android.os.Bundle?) {
                if (action == CUSTOM_STOP) command("stop")
            }
        }, main)
        setState("stopped", "C.A.W")
        // Active while the app runs: Android 8+ sends the buttons only to the app that last played audio, so an
        // active session that is stopped takes nothing from another app that played since.
        session.isActive = true
        token = session.sessionToken
        live = this
    }

    private fun command(name: String) {
        channel.invokeMethod("command", name)
    }

    // A loss to another app's media or a call (permanent or transient) pauses and gives the request up: there is no
    // resume on a later gain (owner, 2026-12-02), and the next play asks again. A duck (a notification sound, or
    // anything else asking AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK) does nothing at all (owner, 2026-12-04): no pause, and
    // no duck either, because setWillPauseWhenDucked(true) tells the system to call here instead of ducking.
    private fun onFocusChange(change: Int) {
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                abandon()
                channel.invokeMethod("focusLost", change)
            }
            // AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK: C.A.W plays on at full level, keeping the focus.
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestFocus" -> {
                val granted = audio?.requestAudioFocus(focusRequest) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
                focus = true  // abandoned on stop either way
                result.success(granted)
            }
            "abandonFocus" -> {
                abandon()
                result.success(null)
            }
            "setState" -> {
                setState(call.argument<String>("state") ?: "stopped", call.argument<String>("title") ?: "C.A.W")
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun abandon() {
        if (!focus) return
        focus = false
        audio?.abandonAudioFocusRequest(focusRequest)
    }

    private fun setState(state: String, title: String) {
        val code = when (state) {
            "playing" -> PlaybackState.STATE_PLAYING
            "paused" -> PlaybackState.STATE_PAUSED
            else -> PlaybackState.STATE_STOPPED
        }
        session.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or
                PlaybackState.ACTION_STOP or PlaybackState.ACTION_SKIP_TO_NEXT or PlaybackState.ACTION_SKIP_TO_PREVIOUS)
            // Android 13+ draws the notification's controls from here: Stop comes after previous, play/pause and next.
            .addCustomAction(PlaybackState.CustomAction.Builder(CUSTOM_STOP, "Stop",
                android.R.drawable.ic_menu_close_clear_cancel).build())
            .setState(code, PlaybackState.PLAYBACK_POSITION_UNKNOWN, if (code == PlaybackState.STATE_PLAYING) 1f else 0f)
            .build())
        session.setMetadata(MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, "C.A.W")
            .build())
    }

    /** The activity is going away: focus given back, the session released. */
    fun close() {
        if (closed) return
        closed = true
        if (live === this) {
            live = null
            token = null
        }
        abandon()
        session.isActive = false
        session.release()
    }

    companion object {
        private const val CUSTOM_STOP = "com.kmandevr.caw.media.STOP"

        /** The live session's token, for the playback notification's media style; null while there is none. */
        @Volatile var token: MediaSession.Token? = null

        /** The live session's owner, for AppClose.kt; main thread. */
        var live: MediaControls? = null
    }
}
