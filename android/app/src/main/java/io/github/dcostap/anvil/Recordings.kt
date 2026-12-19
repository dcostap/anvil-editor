package io.github.dcostap.anvil

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.text.DateFormat
import java.util.Date

// `chat` is the Machine and Terminal whose draft gets the take when it stops. Home has none.
@Composable
internal fun RecordButton(chat: Pair<String, String>? = null) {
    val context = LocalContext.current
    if (RecordingService.take != null || !context.packageManager.hasSystemFeature(PackageManager.FEATURE_MICROPHONE)) return
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            runCatching { RecordingService.start(context, chat) }.onFailure { Toast.makeText(context, "Cannot start recording", Toast.LENGTH_LONG).show() }
        } else Toast.makeText(context, "Microphone access is off", Toast.LENGTH_LONG).show()
    }
    IconButton(onClick = {
        permissions.launch(if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS)
            else arrayOf(Manifest.permission.RECORD_AUDIO))
    }) { Icon(painterResource(R.drawable.ic_mic), "Record audio", Modifier.size(22.dp)) }
}

@Composable
internal fun AudioBar(content: @Composable RowScope.() -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(Modifier.fillMaxWidth().padding(horizontal = 12.dp).padding(top = 4.dp), shape = CircleShape,
        color = colors.surfaceContainer, contentColor = colors.onSurface) {
        Row(verticalAlignment = Alignment.CenterVertically, content = content)
    }
}

@Composable
internal fun RecordingBar() {
    val take = RecordingService.take ?: return
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val paused = take.pausedAt != null
    val ink = if (paused) colors.onSurfaceVariant else colors.error
    AudioBar {
        Icon(painterResource(R.drawable.ic_mic), null, Modifier.padding(15.dp).size(18.dp), tint = ink)
        Text(durationLabel(take.elapsed), Modifier.padding(end = 10.dp), style = MaterialTheme.typography.labelLarge, color = ink)
        Wave(take.bars, 1f, ink, Modifier.weight(1f).height(28.dp))
        IconButton(onClick = { RecordingService.control(context, if (paused) RecordingService.RESUME else RecordingService.PAUSE) }) {
            Icon(painterResource(if (paused) R.drawable.ic_play else R.drawable.ic_pause), if (paused) "Resume recording" else "Pause recording")
        }
        IconButton(onClick = { RecordingService.control(context, RecordingService.STOP) }) {
            Box(Modifier.size(17.dp).background(colors.error, RoundedCornerShape(4.dp)).semantics { contentDescription = "Stop recording" })
        }
    }
}

@Composable
private fun Wave(peaks: ByteArray, progress: Float, color: Color, modifier: Modifier) {
    Canvas(modifier) {
        val step = 4.dp.toPx()
        val count = minOf((size.width / step).toInt(), peaks.size)
        val faint = color.copy(alpha = 0.32f)
        for (i in 0 until count) {
            var peak = 0
            for (j in i * peaks.size / count until (i + 1) * peaks.size / count) peak = maxOf(peak, peaks[j].toInt())
            val x = size.width * (i + 0.5f) / count
            val radius = (size.height - step) * peak / 254f + 0.5f
            drawLine(if (x <= progress * size.width) color else faint, Offset(x, center.y - radius), Offset(x, center.y + radius),
                2.4.dp.toPx(), StrokeCap.Round)
        }
    }
}

private fun age(time: Long): String {
    val minutes = (System.currentTimeMillis() - time) / 60000
    return when {
        minutes < 1 -> "Just now"
        minutes < 60 -> "$minutes min ago"
        else -> DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(time))
    }
}

@Composable
private fun library(): List<File>? {
    val context = LocalContext.current
    val active = RecordingService.take?.file
    return produceState<List<File>?>(null, RecordingService.revision, active) {
        value = withContext(Dispatchers.IO) {
            context.recordings().listFiles().orEmpty().filter { it != active && it.name.matches(recordingName) && it.length() > 0 }
                .sortedByDescending { it.name }
        }
    }.value
}

private val File.time get() = lastModified()

@Composable
internal fun RecordingsButton(swarm: Swarm) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    if (!library().isNullOrEmpty()) IconButton(onClick = { open = true }) {
        Icon(painterResource(R.drawable.ic_wave), "Recordings")
    }
    if (open) RecordingsSheet({ open = false }, { uri ->
        scope.launch {
            try { swarm.shared = Shared("", listOf(context.attachment(uri))) }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { Toast.makeText(context, "Cannot read recording", Toast.LENGTH_LONG).show() }
        }
    })
}

@Composable
internal fun RecentRecording(attach: (Uri) -> Unit) {
    val latest = library()?.firstOrNull() ?: return
    if (System.currentTimeMillis() - latest.time > 10 * 60000) return
    val context = LocalContext.current
    DropdownMenuItem({ Text(age(latest.time), color = MaterialTheme.colorScheme.primary) }, { attach(context.audioUri(latest)) },
        leadingIcon = { Icon(painterResource(R.drawable.ic_plus), null, Modifier.size(20.dp)) })
}

@Composable
internal fun RecordingsSheet(dismiss: () -> Unit, attach: (Uri) -> Unit, preview: File? = null) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var selected by remember { mutableStateOf<File?>(null) }
    var deleting by remember { mutableStateOf<File?>(null) }
    val files = if (preview == null) library() else listOf(preview)
    LaunchedEffect(preview) { if (preview != null) playing = preview.name }
    AppSheet(dismiss) {
        Text("Recordings", Modifier.padding(horizontal = 24.dp, vertical = 10.dp), style = MaterialTheme.typography.titleLarge)
        if (files?.isEmpty() == true) Text("No recordings", Modifier.padding(24.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
        LazyColumn(contentPadding = PaddingValues(bottom = 16.dp)) {
            items(files.orEmpty(), key = { it.name }) { file ->
                Row(Modifier.fillMaxWidth().press(onLongClick = { selected = file }) { dismiss(); attach(context.audioUri(file)) }
                    .padding(horizontal = 12.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Player(file.name, age(file.time), file = file)
                    IconButton(onClick = { selected = file }) { Icon(painterResource(R.drawable.ic_more), "Recording actions") }
                }
            }
        }
    }
    selected?.let { file ->
        MenuSheet(age(file.time), { selected = null }, listOf(
            MenuItem("Share", R.drawable.ic_share) {
                val type = if (file.extension == "ogg") "audio/ogg" else "audio/mp4"
                val intent = Intent(Intent.ACTION_SEND).setType(type).putExtra(Intent.EXTRA_STREAM, context.audioUri(file))
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                context.startActivity(Intent.createChooser(intent, null))
            },
            MenuItem("Delete", R.drawable.ic_delete) { deleting = file }))
    }
    deleting?.let { file ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { Text("Delete recording?") },
            dismissButton = { TextButton({ deleting = null }) { Text("Cancel") } },
            confirmButton = { TextButton({
                deleting = null
                scope.launch {
                    val removed = withContext(Dispatchers.IO) { file.delete().also { if (it) file.peaks().delete() } }
                    if (removed) {
                        RecordingService.revision++
                        if (preview != null) dismiss()
                    } else Toast.makeText(context, "Cannot delete recording", Toast.LENGTH_LONG).show()
                }
            }) { Text("Delete") } })
    }
}

@Composable
internal fun AudioAttachment(file: Attachment, transcribing: String?, transcribe: ((Attachment) -> Unit)?, cancel: () -> Unit, remove: () -> Unit) {
    var actions by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp).padding(top = 8.dp)
        .background(MaterialTheme.colorScheme.surfaceContainerHighest, RoundedCornerShape(18.dp)), verticalAlignment = Alignment.CenterVertically) {
        Player(file.id, file.name, attachment = file)
        if (transcribing == file.id) IconButton(onClick = cancel) {
            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.dp)
            Icon(painterResource(R.drawable.ic_close), "Cancel transcription", Modifier.size(16.dp))
        }
        IconButton(onClick = { actions = true }) { Icon(painterResource(R.drawable.ic_more), "Audio actions") }
    }
    if (actions) MenuSheet(file.name, { actions = false }, buildList {
        if (transcribe != null && transcribing == null) add(MenuItem("Transcribe", R.drawable.ic_mic) { transcribe(file) })
        add(MenuItem("Remove", R.drawable.ic_close, action = remove))
    })
}

// An audio file of a sent message. A recording that this phone still has plays here. Another file shows its name.
@Composable
internal fun SentAudio(id: String, name: String, modifier: Modifier) {
    val context = LocalContext.current
    val file = remember(name, RecordingService.revision) {
        context.recordings().recordingFor(name)
    }
    if (file == null) { FileChip(name, modifier.height(44.dp).widthIn(max = 240.dp)); return }
    Row(modifier.widthIn(max = 320.dp).fillMaxWidth().background(MaterialTheme.colorScheme.surfaceContainerHigh, RoundedCornerShape(18.dp))
        .padding(end = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Player(id, name, file = file)
    }
}

// Release the previous player when another row starts, the row leaves the screen, or recording starts.
private var playing by mutableStateOf<String?>(null)

private class AudioBytes(private val bytes: ByteArray) : MediaDataSource() {
    override fun close() = Unit
    override fun getSize() = bytes.size.toLong()
    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (position !in 0L until bytes.size) return -1
        val n = minOf(size, bytes.size - position.toInt())
        bytes.copyInto(buffer, offset, position.toInt(), position.toInt() + n)
        return n
    }
}

@Composable
private fun RowScope.Player(id: String, title: String, file: File? = null, attachment: Attachment? = null) {
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val info by produceState<Pair<Long, ByteArray>?>(null, id) {
        val source = file ?: attachment?.name?.takeIf { it.matches(recordingName) }?.let { File(context.recordings(), it) }
        if (source != null) value = withContext(Dispatchers.IO) {
            try { java.io.DataInputStream(source.peaks().inputStream().buffered()).use { it.readLong() to it.readBytes() } }
            catch (_: java.io.IOException) { null }
        }
    }
    val peaks = info?.second
    val active = playing == id && RecordingService.take == null && SpeechService.current == null
    var player by remember { mutableStateOf<MediaPlayer?>(null) }
    var position by remember { mutableIntStateOf(0) }
    var duration by remember { mutableIntStateOf(0) }
    LaunchedEffect(active) {
        if (!active) return@LaunchedEffect
        val media = MediaPlayer()
        try {
            withContext(Dispatchers.IO) {
                if (file != null) media.setDataSource(file.path) else media.setDataSource(AudioBytes(attachment!!.readBytes()))
                media.prepare()
            }
            duration = media.duration
            player = media
            if (position > 0) media.seekTo(position)
            media.start()
            while (media.isPlaying) { position = media.currentPosition; delay(100) }
            position = 0
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { Toast.makeText(context, "Cannot play this recording", Toast.LENGTH_LONG).show() }
        finally {
            if (playing == id) playing = null
            player = null
            media.release()
        }
    }
    IconButton(onClick = { SpeechService.stop(); playing = if (active) null else id }, enabled = RecordingService.take == null) {
        Icon(painterResource(if (active) R.drawable.ic_pause else R.drawable.ic_play), if (active) "Pause playback" else "Play recording")
    }
    val fraction = position.toFloat() / duration.coerceAtLeast(1)
    Column(Modifier.weight(1f).padding(vertical = 8.dp, horizontal = 4.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.MiddleEllipsis, fontSize = 14.sp)
            val length = if (duration > 0) duration.toLong() else info?.first ?: 0L
            if (length > 0) Text(durationLabel(if (position > 0) position.toLong() else length), color = colors.onSurfaceVariant, fontSize = 12.sp)
        }
        val track = Modifier.fillMaxWidth().height(24.dp).then(if (player == null) Modifier else Modifier.pointerInput(player) {
            detectTapGestures { player?.seekTo((duration * it.x / size.width).toInt()) }
        })
        if (peaks != null && peaks.isNotEmpty()) Wave(peaks, fraction, colors.primary, track)
        else Box(track, contentAlignment = Alignment.Center) { LinearProgressIndicator({ fraction }, Modifier.fillMaxWidth()) }
    }
}
