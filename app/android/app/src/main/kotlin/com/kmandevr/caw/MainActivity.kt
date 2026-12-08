// The Android host: thermal and battery-saver signals for the resource adapter, the C++ compiler channel, MIDI
// devices and the Bluetooth MIDI scan, saving exports, the music video's encoder, haptics, the display's refresh rate
// (DisplayRate.kt), the microphone permission, the audio route (AudioRoute.kt), installing updates (UpdateInstaller.kt) and
// background playback (PlaybackService.kt) with the audio focus and media buttons (MediaControls.kt), closing on a
// swipe from Recents (AppClose.kt), silencing notification sounds while in use (NotificationSilence.kt), and hosting a
// collaboration session (SessionHostService.kt) with LAN discovery (LanDiscovery.kt).
package com.kmandevr.caw

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.PowerManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var eventSink: EventChannel.EventSink? = null
    private var thermalListener: PowerManager.OnThermalStatusChangedListener? = null
    private var powerSaveReceiver: BroadcastReceiver? = null
    private var pendingSave: Pair<String, MethodChannel.Result>? = null
    private var linkedFolders: LinkedFolders? = null
    private var bluetoothMidi: BluetoothMidi? = null
    private var midiOutput: MidiOutput? = null
    private var pendingFolder: FolderSave? = null
    private var micPermission: MicPermission? = null
    private var updateInstaller: UpdateInstaller? = null
    private var playback: PlaybackChannel? = null
    private var mediaControls: MediaControls? = null
    private var companion: CompanionClient? = null
    private var sessionHost: SessionHostChannel? = null
    private var lanDiscovery: LanDiscovery? = null
    private var aiNotification: AiNotification? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val updatesChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATES_METHOD_CHANNEL)
        if (BuildConfig.SELF_UPDATES) {
            val updates = UpdateInstaller(this) { updatesChannel }
            updateInstaller = updates
            updatesChannel.setMethodCallHandler { call, result -> updates.handle(call, result) }
        } else {
            // The play flavour: Google Play updates the app, so the installer is never built or reached.
            updatesChannel.setMethodCallHandler { _, result -> result.notImplemented() }
        }

        // The companion app's service (CompanionClient.kt, docs/companion-protocol.md): "absent" until one is installed.
        val companionClient = CompanionClient(this)
        companion = companionClient
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, COMPANION_METHOD_CHANNEL)
            .setMethodCallHandler { call, result -> companionClient.handle(call, result) }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, RESOURCE_METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "read") {
                    result.success(readResourceSignals())
                } else if (call.method == "device") {
                    result.success(readDeviceFacts())
                } else if (call.method == "thermal") {
                    result.success(readThermal())
                } else if (call.method == "sustained") {
                    // 1.1.2: Sustained Performance Mode while playing, where the device has it ([Fact,
                    // developer.android.com PowerManager.isSustainedPerformanceModeSupported, API 24, read
                    // 2026-11-24] "Applications should check ... before using Window.setSustainedPerformanceMode").
                    // Returns whether it is supported; asks for it only then.
                    val supported = sustainedSupported()
                    if (supported) window.setSustainedPerformanceMode(call.argument<Boolean>("on") == true)
                    result.success(supported)
                } else if (call.method == "performance") {
                    result.success(mapOf("sdk" to Build.VERSION.SDK_INT, "sustainedPerformance" to sustainedSupported()))
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, COMPILER_METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                val args = call.argument<List<String>>("args")
                if (call.method == "run" && args != null) {
                    CompilerClient(applicationContext).run(args) { code, output ->
                        result.success(mapOf("code" to code, "output" to output))
                    }
                } else if (call.method == "installToolchain") {
                    // Unpacking takes seconds the first time: off the main thread.
                    val main = android.os.Handler(mainLooper)
                    Thread {
                        try {
                            val dir = ToolchainInstaller.install(applicationContext)
                            main.post { result.success(dir.absolutePath) }
                        } catch (e: Exception) {
                            main.post { result.error("unavailable", e.message, null) }
                        }
                    }.start()
                } else {
                    result.notImplemented()
                }
            }

        // Saving an export: the system picker asks where, then the file is copied there a chunk at a time, so a long
        // WAV never has to fit in memory (#91).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILES_METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "shareText") {
                    // The Benchmark's result: the system's share sheet with the text (a summary, then its JSON).
                    val text = call.argument<String>("text")
                    if (text == null) {
                        result.error("missing", "no text to share", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val send = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, text)
                            putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject") ?: "")
                        }
                        startActivity(Intent.createChooser(send, null))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("unavailable", e.message, null)
                    }
                    return@setMethodCallHandler
                }
                if (call.method == "saveFolder") {
                    // Stems: the system's folder picker, then each file copied into a new document there.
                    val paths = call.argument<List<String>>("paths")
                    val names = call.argument<List<String>>("names")
                    if (paths == null || names == null || paths.size != names.size || pendingSave != null || pendingFolder != null) {
                        result.error("busy", "a save is already open or the files are missing", null)
                        return@setMethodCallHandler
                    }
                    pendingFolder = FolderSave(paths, names, call.argument<String>("mime") ?: "audio/wav", result)
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), SAVE_FOLDER_REQUEST)
                    } catch (e: Exception) {
                        pendingFolder = null
                        result.error("unavailable", e.message, null)
                    }
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                val name = call.argument<String>("name")
                if (call.method != "saveCopy" || path == null || name == null || pendingSave != null) {
                    if (pendingSave != null) result.error("busy", "a save is already open", null) else result.notImplemented()
                    return@setMethodCallHandler
                }
                pendingSave = Pair(path, result)
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = call.argument<String>("mime") ?: "application/octet-stream"
                    putExtra(Intent.EXTRA_TITLE, name)
                }
                try {
                    startActivityForResult(intent, SAVE_REQUEST)
                } catch (e: Exception) {
                    pendingSave = null
                    result.error("unavailable", e.message, null)
                }
            }

        // The music video's MP4 encoder: H.264 + AAC with MediaCodec and MediaMuxer (VideoEncoder.kt).
        VideoEncoder().also { video ->
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/video").setMethodCallHandler(video)
            // Frames as raw bytes (no codec copy): video_encoder.dart's binary path.
            flutterEngine.dartExecutor.binaryMessenger.setMessageHandler("caw/video_frame", video.frameHandler)
        }

        // Touch feedback with the vibrator's fine primitives (Haptics.kt).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, HAPTICS_METHOD_CHANNEL).setMethodCallHandler(Haptics(this))

        // The screen's refresh rates and the frame-rate setting's request (DisplayRate.kt).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DISPLAY_METHOD_CHANNEL).setMethodCallHandler(DisplayRate(this))

        // Linked sample folders: the folder picker, listing and file descriptors (LinkedFolders.kt, #229).
        val folders = LinkedFolders(this)
        linkedFolders = folders
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/linked_folders").setMethodCallHandler(folders)

        // RECORD_AUDIO, asked only when audio input is turned on or a track is armed (MicPermission.kt).
        val mic = MicPermission(this)
        micPermission = mic
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PERMISSIONS_METHOD_CHANNEL).setMethodCallHandler(mic)

        // Back at the app's root (lib/platform/app_task.dart): the task goes behind the others, never finished, so
        // the project and background playback carry on.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/app_task").setMethodCallHandler { call, result ->
            if (call.method == "toBackground") result.success(moveTaskToBack(true)) else result.notImplemented()
        }

        // The AI connector's public tunnel (lib/platform/tunnel_binary.dart): cloudflared, which CI packs as
        // libcloudflared.so because Android 10+ executes only files the APK installs in nativeLibraryDir. Dart runs it.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/tunnel").setMethodCallHandler { call, result ->
            if (call.method == "executable") {
                val exe = java.io.File(applicationInfo.nativeLibraryDir, "libcloudflared.so")
                result.success(if (exe.isFile) exe.absolutePath else null)
            } else {
                result.notImplemented()
            }
        }

        // The AI helper's "needs you" notification while in the background (AiNotification.kt).
        val ai = AiNotification(this)
        aiNotification = ai
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/ai_attention").setMethodCallHandler(ai)

        // Background playback: the foreground service and its notification's buttons (PlaybackService.kt).
        val playbackChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYBACK_METHOD_CHANNEL)
        val pb = PlaybackChannel(this, playbackChannel)
        playback = pb
        playbackChannel.setMethodCallHandler(pb)
        // Live collaboration (hidden groundwork): hosting a session in the background (SessionHostService.kt) and
        // LAN discovery (LanDiscovery.kt).
        val sessionHostChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/session_host")
        val sh = SessionHostChannel(this, sessionHostChannel)
        sessionHost = sh
        sessionHostChannel.setMethodCallHandler(sh)
        val nsdChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/nsd")
        val nsd = LanDiscovery(this, nsdChannel)
        lanDiscovery = nsd
        nsdChannel.setMethodCallHandler(nsd)
        // Swiping C.A.W away from Recents closes it, after the Dart side's last save (AppClose.kt).
        AppClose.attach(this, MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/app_close"))
        // Settings › Sound › Silence notification sounds (NotificationSilence.kt): first, whatever a run that crashed
        // or was killed left silenced comes back; the Dart side silences again if it should.
        NotificationSilence.restore(applicationContext)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/notification_silence")
            .setMethodCallHandler(NotificationSilence(this))
        // Other apps' audio and the media buttons: the audio focus and the media session (MediaControls.kt).
        val mediaChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/media_controls")
        val media = MediaControls(this, mediaChannel)
        mediaControls = media
        mediaChannel.setMethodCallHandler(media)

        // MIDI devices (MidiInput.kt) and the in-app Bluetooth LE MIDI scan (BluetoothMidi.kt).
        val midi = MidiInput(applicationContext)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MIDI_EVENT_CHANNEL).setStreamHandler(midi)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MIDI_METHOD_CHANNEL).setMethodCallHandler(midi)
        // MIDI out (MidiOutput.kt, engine API 48): the devices' input ports and the sender thread.
        val midiOut = MidiOutput(applicationContext)
        midiOutput = midiOut
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/midi/out/devices").setStreamHandler(midiOut)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/midi/out").setMethodCallHandler(midiOut)
        // The routed audio devices and their changes, for output latency compensation (AudioRoute.kt).
        val route = AudioRoute(applicationContext)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_ROUTE_EVENT_CHANNEL).setStreamHandler(route)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_ROUTE_METHOD_CHANNEL).setMethodCallHandler(route)
        // Headphones unplugged, for Settings › Sound › Pause when unplugged (#244).
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "caw/audio_noisy").setStreamHandler(AudioNoisy(applicationContext))
        val bluetooth = BluetoothMidi(this)
        bluetoothMidi = bluetooth
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, BLUETOOTH_EVENT_CHANNEL).setStreamHandler(bluetooth)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BLUETOOTH_METHOD_CHANNEL).setMethodCallHandler(bluetooth)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, RESOURCE_EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    startMonitoring(events)
                }

                override fun onCancel(arguments: Any?) {
                    stopMonitoring()
                }
            })
    }

    // The device facts an anonymous telemetry report carries (docs/app.md "Privacy, telemetry and feedback"): the
    // Android release, total RAM, the SoC model (Android 12+), and the maker's Build.MANUFACTURER and Build.MODEL.
    // Never the device's own name (Settings › About phone), a serial number or a build fingerprint.
    private fun readDeviceFacts(): Map<String, Any?> {
        val memory = ActivityManager.MemoryInfo()
        (getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager)?.getMemoryInfo(memory)
        val soc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MODEL else null
        return mapOf(
            "osRelease" to Build.VERSION.RELEASE,
            "totalMemBytes" to memory.totalMem,
            "socModel" to soc,
            "manufacturer" to Build.MANUFACTURER,
            "model" to Build.MODEL,
        )
    }

    private fun readResourceSignals(): Map<String, Any?> {
        val power = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            power?.currentThermalStatus
        } else {
            null
        }
        return mapOf(
            "thermalStatus" to thermalStatus,
            "batterySaver" to power?.isPowerSaveMode,
        )
    }

    private fun sustainedSupported(): Boolean =
        (getSystemService(Context.POWER_SERVICE) as? PowerManager)?.isSustainedPerformanceModeSupported == true

    // The Benchmark's heat test: the thermal status and the headroom forecast 10 s ahead (1.0: severe throttling
    // starts; NaN where unsupported or asked again within about a second, then left out).
    private fun readThermal(): Map<String, Any?> {
        val power = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val status = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) power?.currentThermalStatus else null
        val headroom = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) power?.getThermalHeadroom(10) else null
        return mapOf(
            "thermalStatus" to status,
            "thermalHeadroom" to headroom?.takeIf { !it.isNaN() }?.toDouble(),
        )
    }

    private fun startMonitoring(sink: EventChannel.EventSink) {
        stopMonitoring()
        eventSink = sink
        val power = getSystemService(Context.POWER_SERVICE) as? PowerManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && power != null) {
            val listener = PowerManager.OnThermalStatusChangedListener { emitResourceSignals() }
            power.addThermalStatusListener(listener)
            thermalListener = listener
        }

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                emitResourceSignals()
            }
        }
        val filter = IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(receiver, filter)
        }
        powerSaveReceiver = receiver
        emitResourceSignals()
    }

    private fun emitResourceSignals() {
        eventSink?.success(readResourceSignals())
    }

    private fun stopMonitoring() {
        val power = getSystemService(Context.POWER_SERVICE) as? PowerManager
        thermalListener?.let { listener ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                power?.removeThermalStatusListener(listener)
            }
        }
        thermalListener = null
        powerSaveReceiver?.let { receiver ->
            try {
                unregisterReceiver(receiver)
            } catch (_: IllegalArgumentException) {
                // It may already have been unregistered during Activity teardown.
            }
        }
        powerSaveReceiver = null
        eventSink = null
    }

    @Deprecated("startActivityForResult keeps this simple; the app has one save at a time")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (linkedFolders?.onActivityResult(requestCode, resultCode, data) == true) return
        if (requestCode == SAVE_FOLDER_REQUEST) return saveIntoFolder(resultCode, data)
        if (requestCode != SAVE_REQUEST) return super.onActivityResult(requestCode, resultCode, data)
        val (path, result) = pendingSave ?: return
        pendingSave = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) return result.success(null)
        val main = android.os.Handler(mainLooper)
        Thread {
            try {
                java.io.FileInputStream(path).use { input ->
                    val output = openForWrite(uri) ?: throw java.io.IOException("cannot open the destination")
                    output.use { input.copyTo(it, 1 shl 16) }
                }
                main.post { result.success(uri.toString()) }
            } catch (e: Exception) {
                main.post { result.error("failed", e.message, null) }
            }
        }.start()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (bluetoothMidi?.onPermissionResult(requestCode) == true) return
        if (micPermission?.onPermissionResult(requestCode) == true) return
        if (playback?.onPermissionResult(requestCode) == true) return
        if (updateInstaller?.notification?.onPermissionResult(requestCode) == true) return
        if (aiNotification?.onPermissionResult(requestCode) == true) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private class FolderSave(val paths: List<String>, val names: List<String>, val mime: String,
                             val result: MethodChannel.Result)

    private fun saveIntoFolder(resultCode: Int, data: Intent?) {
        val save = pendingFolder ?: return
        pendingFolder = null
        val tree = data?.data
        if (resultCode != RESULT_OK || tree == null) return save.result.success(-1)
        val main = android.os.Handler(mainLooper)
        Thread {
            try {
                val parent = android.provider.DocumentsContract.buildDocumentUriUsingTree(
                    tree, android.provider.DocumentsContract.getTreeDocumentId(tree))
                var copied = 0
                for (i in save.paths.indices) {
                    val doc = android.provider.DocumentsContract.createDocument(contentResolver, parent, save.mime, save.names[i])
                        ?: throw java.io.IOException("cannot create " + save.names[i])
                    java.io.FileInputStream(save.paths[i]).use { input ->
                        val output = openForWrite(doc) ?: throw java.io.IOException("cannot open " + save.names[i])
                        output.use { input.copyTo(it, 1 shl 16) }
                    }
                    copied++
                }
                main.post { save.result.success(copied) }
            } catch (e: Exception) {
                main.post { save.result.error("failed", e.message, null) }
            }
        }.start()
    }

    /** Opens a picked document for writing. "wt" truncates a file being replaced (plain "w" leaves an older, longer
     *  file's tail on some Android versions), but not every documents provider takes "wt" for a file it has just
     *  created, so a refusal tries "w", which a new, empty file needs no truncation for. */
    private fun openForWrite(uri: android.net.Uri): java.io.OutputStream? =
        try {
            contentResolver.openOutputStream(uri, "wt")
        } catch (e: Exception) {
            if (e !is java.io.FileNotFoundException && e !is IllegalArgumentException && e !is UnsupportedOperationException) throw e
            contentResolver.openOutputStream(uri, "w")
        }

    // While the app closes (AppClose.kt), the Flutter engine outlives this activity for the Dart side's last save;
    // the process ends right after, engine and all.
    override fun shouldDestroyEngineWithHost(): Boolean =
        !(AppClose.closing && AppClose.owns(this)) && super.shouldDestroyEngineWithHost()

    override fun onDestroy() {
        // Finishing (not a configuration change) as the main task's root: the user swiped C.A.W away; Back never
        // finishes it, it moves the task behind. The close starts before the engine would go, so the Dart side can
        // still save. A copy another app started in its own task closes nothing (AppClose.kt).
        val main = AppClose.owns(this)
        if (isFinishing && !isChangingConfigurations) AppClose.onActivityFinishing(this)
        AppClose.detach(this)  // this engine goes with the activity (only if it was the close's one)
        stopMonitoring()
        bluetoothMidi?.close()
        bluetoothMidi = null
        // MIDI out: notes ended on every device and the engine detached, so a new activity's engine can attach.
        midiOutput?.close()
        midiOutput = null
        updateInstaller?.dispose()
        updateInstaller = null
        companion?.dispose()
        companion = null
        playback?.close(isFinishing && main)
        playback = null
        sessionHost?.close()
        sessionHost = null
        lanDiscovery?.close()
        lanDiscovery = null
        mediaControls?.close()
        mediaControls = null
        super.onDestroy()
    }

    companion object {
        private const val RESOURCE_METHOD_CHANNEL = "caw/resource_signals"
        private const val UPDATES_METHOD_CHANNEL = "caw/updates"
        private const val COMPANION_METHOD_CHANNEL = "caw/companion"
        private const val RESOURCE_EVENT_CHANNEL = "caw/resource_signals/events"
        private const val COMPILER_METHOD_CHANNEL = "caw/compiler"
        private const val MIDI_EVENT_CHANNEL = "caw/midi"
        private const val MIDI_METHOD_CHANNEL = "caw/midi/control"
        private const val BLUETOOTH_EVENT_CHANNEL = "caw/midi/bluetooth/events"
        private const val BLUETOOTH_METHOD_CHANNEL = "caw/midi/bluetooth"
        private const val FILES_METHOD_CHANNEL = "caw/files"
        private const val HAPTICS_METHOD_CHANNEL = "caw/haptics"
        private const val DISPLAY_METHOD_CHANNEL = "caw/display"
        private const val PERMISSIONS_METHOD_CHANNEL = "caw/permissions"
        private const val PLAYBACK_METHOD_CHANNEL = "caw/playback_service"
        private const val AUDIO_ROUTE_METHOD_CHANNEL = "caw/audio_route"
        private const val AUDIO_ROUTE_EVENT_CHANNEL = "caw/audio_route/events"
        private const val SAVE_REQUEST = 4711
        private const val SAVE_FOLDER_REQUEST = 4712
    }
}
