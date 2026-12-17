package io.github.dcostap.anvil

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.MediaPlayer
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.PowerManager
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import kotlinx.coroutines.*
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.UUID

private val speechSpeeds = listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 1.75f, 2f)
private fun speedLabel(speed: Float) = speed.toString().removeSuffix(".0") + "×"

// The service owns the request and playback, even when the row scrolls away or Android locks the screen.
class SpeechService : Service() {
    companion object {
        private const val CHANNEL = "speech"
        private const val ID = 7310
        private var pending: Pair<MachineLink, String>? = null
        internal var current by mutableStateOf<SpeechService?>(null)
            private set
        internal var error by mutableStateOf<String?>(null)

        fun read(context: Context, link: MachineLink, text: String) {
            if (pending != null || current != null || RecordingService.take != null) return
            error = null
            pending = link to text
            try { context.startForegroundService(Intent(context, SpeechService::class.java).setAction("read")) }
            catch (_: IllegalStateException) { pending = null; error = "Cannot start playback right now" }
        }

        fun stop() {
            pending = null
            current?.finish()
        }
    }

    private val scope = MainScope()
    private var pausedTimeout: Job? = null
    private val player = MediaPlayer()
    private val preferences by lazy { getSharedPreferences(CHANNEL, MODE_PRIVATE) }
    private val session by lazy { MediaSession(this, CHANNEL) }
    private val audio by lazy { getSystemService(AudioManager::class.java) }
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attributes)
        .setWillPauseWhenDucked(true).setOnAudioFocusChangeListener { if (it < 0) pause() }.build()
    private val unplugged = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (duration == 0L) finish() else pause()
        }
    }
    internal var playing by mutableStateOf(false)
        private set
    internal var speed by mutableFloatStateOf(1f)
        private set
    internal var duration by mutableLongStateOf(0)
        private set
    internal var position by mutableLongStateOf(0)
        private set

    override fun onBind(intent: Intent?) = null

    override fun onCreate() {
        super.onCreate()
        speed = preferences.getFloat("speed", 1f)
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Read aloud", NotificationManager.IMPORTANCE_LOW))
        ContextCompat.registerReceiver(this, unplugged, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), ContextCompat.RECEIVER_NOT_EXPORTED)
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() = play()
            override fun onPause() = pause()
            override fun onStop() = finish()
            override fun onSeekTo(pos: Long) = seek(pos)
            override fun onSetPlaybackSpeed(speed: Float) = changeSpeed(speed)
        })
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != "read" && current !== this) { stopSelf(); return START_NOT_STICKY }
        when (intent?.action) {
            "read" -> {
                val request = pending
                pending = null
                if (request == null || RecordingService.take != null) { stopSelf(); return START_NOT_STICKY }
                current = this
                publish()
                scope.launch { prepare(request.first, request.second) }
            }
            "play" -> play()
            "pause" -> pause()
            else -> finish()
        }
        return START_NOT_STICKY
    }

    private suspend fun prepare(link: MachineLink, reply: String) {
        val swarm = Swarm.of(this)
        swarm.hold(link)
        try {
            val text = withContext(Dispatchers.Default) { speechText(reply) }
            if (text.isBlank()) return finish("Nothing to read aloud")
            val file = withContext(Dispatchers.IO) { cachedSpeech(link.record.machine, text) }
            if (!withContext(Dispatchers.IO) { file.isFile }) {
                val token = UUID.randomUUID().toString()
                val bytes = try {
                    link.call("audio.speak", JSONObject().put("token", token), text.toByteArray()).bytes
                } catch (e: CancellationException) {
                    link.cancelAudio(token)
                    throw e
                }
                withContext(Dispatchers.IO) {
                    val temp = File.createTempFile("reply", ".part", file.parentFile)
                    try { temp.writeBytes(bytes); check(temp.renameTo(file)) } finally { temp.delete() }
                }
            }
            player.setAudioAttributes(attributes)
            player.setWakeMode(this, PowerManager.PARTIAL_WAKE_LOCK)
            player.setOnCompletionListener { finish() }
            player.setOnErrorListener { _, _, _ -> file.delete(); finish("Cannot play this reply"); true }
            player.setOnPreparedListener {
                if (current !== this) return@setOnPreparedListener
                duration = player.duration.toLong()
                if (duration <= 0) { file.delete(); finish("Cannot play this reply"); return@setOnPreparedListener }
                session.setMetadata(MediaMetadata.Builder().putString(MediaMetadata.METADATA_KEY_TITLE, "Pi reply")
                    .putLong(MediaMetadata.METADATA_KEY_DURATION, duration).build())
                session.isActive = true
                play()
                scope.launch {
                    while (isActive) {
                        if (playing && swarm.foreground) position = player.currentPosition.toLong()
                        delay(250)
                    }
                }
            }
            player.setDataSource(file.path)
            player.prepareAsync()
        } catch (e: CancellationException) { throw e }
        catch (e: MachineError) { finish(e.message ?: "Cannot generate speech") }
        catch (_: Exception) { finish("Cannot play this reply") }
        finally { swarm.release(link) }
    }

    // A private, disposable cache. A reply can have different text after a branch change or a longer transcript read.
    private fun cachedSpeech(machine: String, text: String): File {
        val folder = File(cacheDir, "speech").apply { mkdirs() }
        val hash = MessageDigest.getInstance("SHA-256").digest("$machine\u0000$text".toByteArray())
        val file = File(folder, hash.joinToString("") { "%02x".format(it) } + ".mp3")
        val now = System.currentTimeMillis()
        var size = 0L
        for (old in folder.listFiles().orEmpty().sortedByDescending { it.lastModified() }) {
            size += old.length()
            if (now - old.lastModified() > 86400000L || size > 64L * 1024 * 1024) old.delete()
        }
        return file
    }

    internal fun play() {
        if (current !== this || duration <= 0 || playing) return
        if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return finish("Cannot play audio right now")
        pausedTimeout?.cancel()
        player.start()
        if (player.playbackParams.speed != speed) player.playbackParams = player.playbackParams.setSpeed(speed)
        playing = true
        publish()
    }

    internal fun pause() {
        if (current !== this || !playing) return
        player.pause()
        playing = false
        position = player.currentPosition.toLong()
        audio.abandonAudioFocusRequest(focus)
        publish()
        pausedTimeout = scope.launch { delay(15 * 60 * 1000L); finish() }
    }

    internal fun seek(ms: Long) {
        if (current !== this || duration <= 0) return
        position = ms.coerceIn(0, duration)
        player.seekTo(position, MediaPlayer.SEEK_CLOSEST)
        publish()
    }

    internal fun changeSpeed(value: Float) {
        if (current !== this || duration <= 0 || value !in speechSpeeds || speed == value) return
        // Android resumes a paused player when given nonzero playback parameters.
        if (playing) {
            player.playbackParams = player.playbackParams.setSpeed(value)
            position = player.currentPosition.toLong()
        }
        speed = value
        preferences.edit().putFloat("speed", value).apply()
        publish()
    }

    private fun publish() {
        val ready = duration > 0
        val state = if (!ready) PlaybackState.STATE_BUFFERING else if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        var actions = PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_SEEK_TO
        if (Build.VERSION.SDK_INT >= 31) actions = actions or PlaybackState.ACTION_SET_PLAYBACK_SPEED
        session.setPlaybackState(PlaybackState.Builder().setActions(PlaybackState.ACTION_STOP or if (ready) actions else 0L)
            .setState(state, position, if (playing) speed else 0f).build())
        fun action(id: Int, name: String) = Notification.Action.Builder(android.graphics.drawable.Icon.createWithResource(this, id), name,
            PendingIntent.getService(this, ID, Intent(this, SpeechService::class.java).setAction(name.lowercase()), PendingIntent.FLAG_IMMUTABLE)).build()
        val style = Notification.MediaStyle().setMediaSession(session.sessionToken)
        val note = Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_speaker).setOnlyAlertOnce(true).setOngoing(true)
            .setContentTitle(if (ready) "Pi reply" else "Preparing speech").setStyle(style)
            .setContentIntent(PendingIntent.getActivity(this, ID, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        if (ready) note.addAction(if (playing) action(R.drawable.ic_pause, "Pause") else action(R.drawable.ic_play, "Play"))
        note.addAction(action(R.drawable.ic_stop, "Stop"))
        if (ready) style.setShowActionsInCompactView(0, 1) else style.setShowActionsInCompactView(0)
        startForeground(ID, note.build())
    }

    private fun finish(problem: String? = null) {
        if (current === this) {
            error = problem
            current = null
        }
        scope.cancel()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (current === this) current = null
        scope.cancel()
        unregisterReceiver(unplugged)
        audio.abandonAudioFocusRequest(focus)
        session.release()
        player.release()
        super.onDestroy()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SpeechBar() {
    SpeechService.error?.let { Notice(it, Modifier.padding(horizontal = 12.dp), "Dismiss" to { SpeechService.error = null }) }
    val reading = SpeechService.current ?: return
    val colors = MaterialTheme.colorScheme
    AudioBar {
        if (reading.duration == 0L) {
            CircularProgressIndicator(Modifier.padding(14.dp).size(20.dp), strokeWidth = 2.dp)
            Text("Preparing speech", Modifier.weight(1f), style = MaterialTheme.typography.labelLarge)
        } else {
            IconButton(onClick = { if (reading.playing) reading.pause() else reading.play() }) {
                Icon(painterResource(if (reading.playing) R.drawable.ic_pause else R.drawable.ic_play),
                    if (reading.playing) "Pause reading" else "Resume reading",
                    Modifier.size(32.dp).background(colors.primary, CircleShape).padding(6.dp), tint = colors.onPrimary)
            }
            var drag by remember(reading) { mutableStateOf<Float?>(null) }
            val position = drag ?: reading.position.toFloat()
            val time = MaterialTheme.typography.labelMedium.copy(fontFeatureSettings = "tnum")
            Text(durationLabel(position.toLong()), style = time, maxLines = 1)
            Slider(position, { drag = it }, Modifier.weight(1f).padding(horizontal = 8.dp), valueRange = 0f..reading.duration.toFloat(),
                onValueChangeFinished = { drag?.let { reading.seek(it.toLong()) }; drag = null },
                thumb = { Box(Modifier.padding(vertical = 4.dp).size(12.dp).background(colors.primary, CircleShape)) },
                track = { state ->
                    SliderDefaults.Track(state, Modifier.height(4.dp), thumbTrackGapSize = 0.dp, drawStopIndicator = null,
                        colors = SliderDefaults.colors(inactiveTrackColor = colors.onSurface.copy(alpha = 0.2f)))
                })
            Text(durationLabel(reading.duration), color = colors.onSurfaceVariant, style = time, maxLines = 1)
            Box {
                var open by remember(reading) { mutableStateOf(false) }
                val label = speedLabel(reading.speed)
                TextButton({ open = true }, Modifier.semantics {
                    contentDescription = "Playback speed"
                    stateDescription = label
                }, contentPadding = PaddingValues(horizontal = 4.dp)) { Text(label, maxLines = 1) }
                DropdownMenu(open, { open = false }) {
                    for (speed in speechSpeeds) DropdownMenuItem({ Text(speedLabel(speed)) }, {
                        open = false
                        reading.changeSpeed(speed)
                    })
                }
            }
        }
        IconButton(onClick = { SpeechService.stop() }) {
            Icon(painterResource(R.drawable.ic_close), "Stop reading", Modifier.size(20.dp), tint = colors.onSurfaceVariant)
        }
    }
}
