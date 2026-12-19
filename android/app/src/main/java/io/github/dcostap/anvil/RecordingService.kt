package io.github.dcostap.anvil

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaRecorder
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.sqrt

internal fun Context.recordings() = File(filesDir, "recordings")
internal fun File.peaks() = File(parentFile, "$name.peaks")
private const val SAMPLE_MS = 80L
internal val recordingName = Regex("voice-[0-9]+\\.(?:ogg|m4a)")
internal fun Context.audioUri(file: File) = FileProvider.getUriForFile(this, "$packageName.files", file)
internal fun durationLabel(ms: Long) = "${ms / 60000}:${(ms / 1000 % 60).toString().padStart(2, '0')}"

// The Machine keeps the base name when it converts either generation of recordings to MP3.
private val convertedRecording = Regex("(voice-[0-9]+)\\.mp3")
internal fun File.recordingFor(sent: String): File? {
    if (sent.matches(recordingName)) return resolve(sent).takeIf { it.isFile }
    val base = convertedRecording.matchEntire(sent)?.groupValues?.get(1) ?: return null
    return resolve("$base.ogg").takeIf { it.isFile } ?: resolve("$base.m4a").takeIf { it.isFile }
}

// Only the service owns the microphone. The app can show these controls on any screen. `chat` is the Machine and
// Terminal whose composer started the take; the take goes into that draft when it stops.
internal class Take(val file: File, val chat: Pair<String, String>?) {
    var started = SystemClock.elapsedRealtime()
    var pausedAt by mutableStateOf<Long?>(null)
    val elapsed get() = (pausedAt ?: SystemClock.elapsedRealtime()) - started
    var bars by mutableStateOf(ByteArray(60))
}

class RecordingService : Service() {
    companion object {
        internal var take by mutableStateOf<Take?>(null)
            private set
        internal var revision by mutableStateOf(0)
        private const val CHANNEL = "recording"
        private const val LIVE = 7301
        internal const val SAVED = 7302
        private const val START = "record"
        private const val MACHINE = "machine"
        private const val TERMINAL = "terminal"
        const val PAUSE = "pause"
        const val RESUME = "resume"
        const val STOP = "stop"
        fun start(context: Context, chat: Pair<String, String>? = null) {
            val intent = Intent(context, RecordingService::class.java).setAction(START)
            if (chat != null) intent.putExtra(MACHINE, chat.first).putExtra(TERMINAL, chat.second)
            context.startForegroundService(intent)
        }
        fun control(context: Context, action: String) {
            context.startService(Intent(context, RecordingService::class.java).setAction(action))
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val levels = ByteArrayOutputStream()
    private val notifications by lazy { getSystemService(NotificationManager::class.java) }
    private val audio by lazy { getSystemService(AudioManager::class.java) }
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()).build()
    private var recorder: MediaRecorder? = null
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            val current = take
            when {
                current == null && intent?.action == START -> begin(intent)
                current == null -> stopSelf()
                intent?.action == STOP -> finish()
                intent?.action == PAUSE && current.pausedAt == null -> {
                    recorder!!.pause()
                    current.pausedAt = SystemClock.elapsedRealtime()
                    handler.removeCallbacks(sample)
                    notifications.notify(LIVE, ongoing(current))
                }
                intent?.action == RESUME && current.pausedAt != null -> {
                    recorder!!.resume()
                    current.started += SystemClock.elapsedRealtime() - current.pausedAt!!
                    current.pausedAt = null
                    handler.post(sample)
                    notifications.notify(LIVE, ongoing(current))
                }
            }
        } catch (e: Exception) { finish(e) }
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    private fun begin(intent: Intent) {
        SpeechService.stop()
        notifications.createNotificationChannel(NotificationChannel(CHANNEL, "Recordings", NotificationManager.IMPORTANCE_LOW))
        // Write to a unique destination. A failed stop or a later take cannot erase this one.
        val folder = recordings().apply { mkdirs() }
        val machine = intent.getStringExtra(MACHINE)
        val terminal = intent.getStringExtra(TERMINAL)
        val chat = if (machine != null && terminal != null) machine to terminal else null
        val current = Take(File(folder, "voice-${System.currentTimeMillis()}.ogg"), chat)
        check(current.file.createNewFile())
        take = current
        startForeground(LIVE, ongoing(current))
        levels.reset()
        val mic = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(this) else MediaRecorder()
        recorder = mic
        mic.setAudioSource(MediaRecorder.AudioSource.MIC)
        mic.setOutputFormat(MediaRecorder.OutputFormat.OGG)
        mic.setAudioEncoder(MediaRecorder.AudioEncoder.OPUS)
        mic.setAudioChannels(1)
        mic.setAudioSamplingRate(48000)
        mic.setAudioEncodingBitRate(24000)
        mic.setOutputFile(current.file)
        mic.setMaxDuration(60 * 60 * 1000)
        mic.setMaxFileSize(15L * 1024 * 1024 - 65536)
        mic.setOnInfoListener { source, event, _ ->
            if (source === recorder && (event == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED ||
                    event == MediaRecorder.MEDIA_RECORDER_INFO_MAX_FILESIZE_REACHED)) finish()
        }
        mic.setOnErrorListener { source, _, _ -> if (source === recorder) finish(IllegalStateException("Microphone error")) }
        // Ask other players to pause for the whole take, including pauses. A refusal need not prevent capture.
        audio.requestAudioFocus(focus)
        cue(true)
        mic.prepare()
        mic.start()
        current.started = SystemClock.elapsedRealtime()
        handler.post(sample)
    }

    // Keep a compact peak history for the picker. Only push live bars to Compose while the app shows.
    private val sample = object : Runnable {
        override fun run() {
            val current = take ?: return
            if (current.pausedAt != null) return
            val peak = runCatching { recorder!!.maxAmplitude }.getOrDefault(0)
            val level = (sqrt(peak.coerceIn(0, 32767) / 32767.0) * 127).toInt()
            levels.write(level)
            if (Swarm.of(this@RecordingService).foreground) {
                val bars = current.bars
                current.bars = ByteArray(bars.size) { i -> if (i == bars.lastIndex) level.toByte() else bars[i + 1] }
            }
            handler.postDelayed(this, SAMPLE_MS)
        }
    }

    private fun finish(error: Exception? = null) {
        handler.removeCallbacks(sample)
        val current = take
        val duration = current?.elapsed ?: 0L
        val mic = recorder
        recorder = null
        // Android can already have stopped the encoder at its duration or size limit.
        val stopError = runCatching { mic?.stop() }.exceptionOrNull()
        val releaseError = runCatching { mic?.release() }.exceptionOrNull()
        audio.abandonAudioFocusRequest(focus)
        val problem = error ?: stopError ?: releaseError
        if (problem != null) android.util.Log.w("AnvilRecording", "Recording interrupted", problem)
        val file = current?.file
        val recorded = file != null && file.length() > 0
        if (!recorded) file?.delete()
        take = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        if (file == null || !recorded) {
            Toast.makeText(this, "Could not record audio", Toast.LENGTH_LONG).show()
            return
        }
        try {
            java.io.DataOutputStream(file.peaks().outputStream().buffered()).use { out ->
                out.writeLong(duration)
                levels.writeTo(out)
            }
        } catch (_: java.io.IOException) { file.peaks().delete() }
        revision++
        cue(false)
        val chat = current.chat
        if (chat != null) Swarm.of(this).attachRecording(chat.first, chat.second, file)
        if (problem != null) Toast.makeText(this, "Recording interrupted. The file may be incomplete.", Toast.LENGTH_LONG).show()
        if (!Swarm.of(this).foreground) saved(file, duration, attached = chat != null)
    }

    override fun onDestroy() {
        if (recorder != null) finish()
        super.onDestroy()
    }

    private fun cue(start: Boolean) {
        runCatching {
            val sound = ToneGenerator(AudioManager.STREAM_MUSIC, 18)
            sound.startTone(if (start) ToneGenerator.TONE_PROP_BEEP else ToneGenerator.TONE_PROP_BEEP2, 160)
            handler.postDelayed({ sound.release() }, 220)
        }
    }

    private fun ongoing(current: Take): Notification {
        val paused = current.pausedAt != null
        fun action(name: String) = PendingIntent.getService(this, 0, Intent(this, RecordingService::class.java).setAction(name), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_mic).setOngoing(true).setOnlyAlertOnce(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .setContentTitle(if (paused) "Recording paused · ${durationLabel(current.elapsed)}" else "Recording audio")
            .setUsesChronometer(!paused).setWhen(System.currentTimeMillis() - current.elapsed).setShowWhen(!paused)
            .apply { if (Build.VERSION.SDK_INT >= 31) setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE) }
            .addAction(Notification.Action.Builder(null, if (paused) "Resume" else "Pause", action(if (paused) RESUME else PAUSE)).build())
            .addAction(Notification.Action.Builder(null, "Stop", action(STOP)).build()).build()
    }

    // A take that is already in a draft offers only Play.
    private fun saved(file: File, duration: Long, attached: Boolean) {
        fun open(action: String) = PendingIntent.getActivity(this, SAVED, Intent(action).setClassName(this, "$packageName.SavedRecording")
            .setData(audioUri(file)), PendingIntent.FLAG_IMMUTABLE)
        val attach = open(Intent.ACTION_SEND)
        val play = open(Intent.ACTION_VIEW)
        val notification = Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_mic).setAutoCancel(true)
            .setContentTitle("Recording ${if (attached) "attached" else "saved"} · ${durationLabel(duration)}")
            .setContentIntent(if (attached) play else attach)
            .addAction(Notification.Action.Builder(null, "Play", play).build())
        if (!attached) notification.addAction(Notification.Action.Builder(null, "Attach", attach).build())
        notifications.notify(SAVED, notification.build())
    }
}
