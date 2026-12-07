package io.github.dcostap.anvil

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.Paint
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.border
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.produceState
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.util.UUID
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

// A file that goes with a message. The Machine keeps a copy in its temporary folder (`files.put_temp`), and the
// message names its path, as a pasted file does in a desktop Terminal on a Machine. Images are scaled first.
class Attachment(val id: String, val name: String, val mime: String, val bytes: ByteArray) {
    val image: Boolean get() = mime.startsWith("image/")
}

// The Machine takes files up to 16 MiB. A photo shrinks to this long side, which models read well.
const val MAX_ATTACHMENT = 16 * 1024 * 1024 - 64 * 1024
private const val LONG_SIDE = 2048

class AttachmentError(message: String) : Exception(message)

// Reads a picked or shared file. An image that Android can decode becomes a scaled JPEG, or a PNG for a PNG, such as
// a screenshot with text. Another image goes as it is.
suspend fun Context.attachment(uri: Uri): Attachment = withContext(Dispatchers.IO) {
    val mime = contentResolver.getType(uri) ?: "application/octet-stream"
    val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) else null
    } ?: uri.lastPathSegment?.substringAfterLast('/') ?: "file"
    if (mime.startsWith("image/") && mime != "image/gif" && mime != "image/svg+xml") {
        val bitmap = decode(uri)
        val png = mime == "image/png"
        if (bitmap != null) return@withContext Attachment(UUID.randomUUID().toString(), imageName(name, png),
            if (png) "image/png" else "image/jpeg", encode(bitmap, png))
    }
    val bytes = contentResolver.openInputStream(uri)?.use { input ->
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            out.write(buffer, 0, count)
            if (out.size() > MAX_ATTACHMENT) throw AttachmentError("$name is larger than 16 MB")
        }
        out.toByteArray()
    } ?: throw AttachmentError("Cannot read $name")
    if (bytes.isEmpty()) throw AttachmentError("$name is empty")
    Attachment(UUID.randomUUID().toString(), name, mime, bytes)
}

fun imageName(name: String, png: Boolean) = name.substringBeforeLast('.').ifEmpty { "image" } + if (png) ".png" else ".jpg"

// Decodes an image with its camera rotation applied, at most LONG_SIDE pixels on its long side.
fun Context.decode(uri: Uri): Bitmap? = try {
    if (Build.VERSION.SDK_INT >= 28) {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(contentResolver, uri)) { decoder, info, _ ->
            val scale = min(1f, LONG_SIDE.toFloat() / max(info.size.width, info.size.height))
            decoder.setTargetSize(max(1, (info.size.width * scale).roundToInt()), max(1, (info.size.height * scale).roundToInt()))
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            // Some phones save screenshots without their last bytes. Gallery apps show them, so keep the image: the
            // new encoding is complete, and Pi cannot decode the cut original.
            decoder.setOnPartialImageListener { true }
        }
    } else {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        var sample = 1
        while (max(bounds.outWidth, bounds.outHeight) / (sample * 2) >= LONG_SIDE) sample *= 2
        val bitmap = contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, BitmapFactory.Options().apply { inSampleSize = sample }) }
        val degrees = contentResolver.openInputStream(uri)?.use {
            when (android.media.ExifInterface(it).getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1)) {
                android.media.ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                android.media.ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                android.media.ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                else -> 0f
            }
        } ?: 0f
        bitmap?.let { scaled(rotated(it, degrees)) }
    }
} catch (e: Exception) { android.util.Log.d("AnvilAttachment", "Cannot decode $uri: $e"); null }

fun decode(bytes: ByteArray): Bitmap? = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)

// A small copy of a staged or sent photo, decoded away from the UI thread. Null until it is ready.
@Composable
fun rememberThumbnail(file: Attachment): ImageBitmap? = produceState<ImageBitmap?>(null, file) {
    value = withContext(Dispatchers.Default) { decodeSampled(file.bytes, 384) }
}.value

private fun rotated(bitmap: Bitmap, degrees: Float): Bitmap =
    if (degrees == 0f) bitmap else Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, Matrix().apply { postRotate(degrees) }, true)

private fun scaled(bitmap: Bitmap): Bitmap {
    val scale = LONG_SIDE.toFloat() / max(bitmap.width, bitmap.height)
    return if (scale >= 1f) bitmap else Bitmap.createScaledBitmap(bitmap, (bitmap.width * scale).roundToInt(), (bitmap.height * scale).roundToInt(), true)
}

fun encode(bitmap: Bitmap, png: Boolean): ByteArray = ByteArrayOutputStream().also {
    bitmap.compress(if (png) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 88, it)
}.toByteArray()

// One pen stroke, in the image's pixels.
private class PenStroke(val color: Color, val width: Float, val points: MutableList<Offset> = mutableStateListOf())

private val PENS = listOf(Color(0xFFFF453A), Color(0xFFFFD60A), Color.White, Color(0xFF0A84FF))

// Crop, rotate and draw on a photo before it goes out. Drag the corners or edges to crop and drag inside to move the
// crop. With the pen, a drag draws. Nothing changes the source until Done.
@Composable
fun ImageEditor(source: Bitmap, done: (Bitmap) -> Unit, cancel: () -> Unit) {
    var bitmap by remember { mutableStateOf(source) }
    var crop by remember { mutableStateOf(Rect(0f, 0f, source.width.toFloat(), source.height.toFloat())) }
    val strokes = remember { mutableStateListOf<PenStroke>() }
    var pen by remember { mutableStateOf<Color?>(null) }
    var cropping by remember { mutableStateOf(false) }
    // Turns the image a quarter to the left. The crop and the strokes turn with it.
    fun rotate() {
        val width = bitmap.width.toFloat()
        fun turn(p: Offset) = Offset(p.y, width - p.x)
        bitmap = rotated(bitmap, -90f)
        val a = turn(crop.topLeft); val b = turn(crop.bottomRight)
        crop = Rect(min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
        val turned = strokes.map { stroke -> PenStroke(stroke.color, stroke.width, stroke.points.map(::turn).toMutableList()) }
        strokes.clear(); strokes.addAll(turned)
    }
    fun finish() {
        val result = Bitmap.createBitmap(crop.width.roundToInt().coerceAtLeast(1), crop.height.roundToInt().coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        val canvas = android.graphics.Canvas(result)
        canvas.translate(-crop.left, -crop.top)
        canvas.drawBitmap(bitmap, 0f, 0f, null)
        for (stroke in strokes) {
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = stroke.color.toArgb(); style = Paint.Style.STROKE; strokeWidth = stroke.width
                strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
            }
            val path = android.graphics.Path()
            stroke.points.forEachIndexed { i, p -> if (i == 0) path.moveTo(p.x, p.y) else path.lineTo(p.x, p.y) }
            if (stroke.points.size == 1) path.lineTo(stroke.points[0].x + 0.1f, stroke.points[0].y)
            canvas.drawPath(path, paint)
        }
        done(result)
    }
    Column(Modifier.fillMaxSize().background(Color.Black).systemBarsPadding()) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = cancel) { Icon(painterResource(R.drawable.ic_close), "Cancel", tint = Color.White) }
            Spacer(Modifier.weight(1f))
            if (strokes.isNotEmpty()) TextButton(onClick = { strokes.removeAt(strokes.lastIndex) }) { Text("Undo", color = Color.White) }
            TextButton(onClick = {
                bitmap = source; strokes.clear(); crop = Rect(0f, 0f, source.width.toFloat(), source.height.toFloat())
            }) { Text("Reset", color = Color.White) }
            TextButton(onClick = ::finish) { Text("Done", color = Color(0xFF8FA8FF), fontSize = 16.sp) }
        }
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth().padding(24.dp)) {
            val box = Size(constraints.maxWidth.toFloat(), constraints.maxHeight.toFloat())
            val scale = min(box.width / bitmap.width, box.height / bitmap.height)
            val shown = Size(bitmap.width * scale, bitmap.height * scale)
            val origin = Offset((box.width - shown.width) / 2, (box.height - shown.height) / 2)
            fun toImage(p: Offset) = Offset(((p.x - origin.x) / scale).coerceIn(0f, bitmap.width.toFloat()),
                ((p.y - origin.y) / scale).coerceIn(0f, bitmap.height.toFloat()))
            val image = remember(bitmap) { bitmap.asImageBitmap() }
            val reach = 28.dp.value * (constraints.maxWidth / maxWidth.value) / scale
            Canvas(Modifier.fillMaxSize().semantics { contentDescription = "Photo" }.pointerInput(bitmap, pen) {
                // The crop edges that a drag moves: left, top, right, bottom. All four move the whole crop.
                var edges = BooleanArray(4)
                var stroke: PenStroke? = null
                detectDragGestures(onDragStart = { at ->
                    val p = toImage(at)
                    val current = pen
                    if (current != null) {
                        stroke = PenStroke(current, max(bitmap.width, bitmap.height) / 110f).also { it.points += p; strokes += it }
                        return@detectDragGestures
                    }
                    cropping = true
                    edges = booleanArrayOf(abs(p.x - crop.left) < reach, abs(p.y - crop.top) < reach,
                        abs(p.x - crop.right) < reach, abs(p.y - crop.bottom) < reach)
                    if (edges.none { it }) edges = if (crop.contains(p)) BooleanArray(4) { true } else BooleanArray(4)
                }, onDragEnd = { cropping = false; stroke = null }, onDragCancel = { cropping = false; stroke = null }) { change, drag ->
                    change.consume()
                    stroke?.let { it.points += toImage(change.position); return@detectDragGestures }
                    val d = Offset(drag.x / scale, drag.y / scale)
                    val least = min(bitmap.width, bitmap.height) / 8f
                    crop = if (edges.all { it }) {
                        val dx = d.x.coerceIn(-crop.left, bitmap.width - crop.right)
                        val dy = d.y.coerceIn(-crop.top, bitmap.height - crop.bottom)
                        crop.translate(dx, dy)
                    } else Rect(
                        if (edges[0]) (crop.left + d.x).coerceIn(0f, crop.right - least) else crop.left,
                        if (edges[1]) (crop.top + d.y).coerceIn(0f, crop.bottom - least) else crop.top,
                        if (edges[2]) (crop.right + d.x).coerceIn(crop.left + least, bitmap.width.toFloat()) else crop.right,
                        if (edges[3]) (crop.bottom + d.y).coerceIn(crop.top + least, bitmap.height.toFloat()) else crop.bottom)
                }
            }) {
                drawImage(image, dstOffset = IntOffset(origin.x.roundToInt(), origin.y.roundToInt()),
                    dstSize = IntSize(shown.width.roundToInt(), shown.height.roundToInt()))
                fun screen(p: Offset) = Offset(origin.x + p.x * scale, origin.y + p.y * scale)
                for (stroke in strokes) {
                    val path = Path()
                    stroke.points.forEachIndexed { i, p -> val s = screen(p); if (i == 0) path.moveTo(s.x, s.y) else path.lineTo(s.x, s.y) }
                    if (stroke.points.size == 1) { val s = screen(stroke.points[0]); path.lineTo(s.x + 0.1f, s.y) }
                    drawPath(path, stroke.color, style = Stroke(stroke.width * scale, cap = StrokeCap.Round, join = StrokeJoin.Round))
                }
                val r = Rect(screen(crop.topLeft), screen(crop.bottomRight))
                val dim = Color.Black.copy(alpha = 0.6f)
                drawRect(dim, Offset(origin.x, origin.y), Size(shown.width, r.top - origin.y))
                drawRect(dim, Offset(origin.x, r.bottom), Size(shown.width, origin.y + shown.height - r.bottom))
                drawRect(dim, Offset(origin.x, r.top), Size(r.left - origin.x, r.height))
                drawRect(dim, Offset(r.right, r.top), Size(origin.x + shown.width - r.right, r.height))
                drawRect(Color.White, r.topLeft, r.size, style = Stroke(1.5.dp.toPx()))
                if (cropping) for (i in 1..2) {
                    drawLine(Color.White.copy(alpha = 0.5f), Offset(r.left + r.width * i / 3, r.top), Offset(r.left + r.width * i / 3, r.bottom), 1.dp.toPx())
                    drawLine(Color.White.copy(alpha = 0.5f), Offset(r.left, r.top + r.height * i / 3), Offset(r.right, r.top + r.height * i / 3), 1.dp.toPx())
                }
                if (pen == null) {
                    val arm = 18.dp.toPx(); val w = 4.dp.toPx()
                    for ((corner, sx, sy) in listOf(Triple(r.topLeft, 1, 1), Triple(r.topRight, -1, 1), Triple(r.bottomLeft, 1, -1), Triple(r.bottomRight, -1, -1))) {
                        drawLine(Color.White, corner, corner + Offset(arm * sx, 0f), w, StrokeCap.Round)
                        drawLine(Color.White, corner, corner + Offset(0f, arm * sy), w, StrokeCap.Round)
                    }
                }
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 14.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp)) {
            TextButton(onClick = ::rotate) { Text("Rotate", color = Color.White) }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { pen = null }) { Text("Crop", color = if (pen == null) Color(0xFF8FA8FF) else Color.White) }
            for (color in PENS) Box(Modifier.size(28.dp).clip(CircleShape).background(color)
                .border(if (pen == color) 3.dp else 1.dp, if (pen == color) Color(0xFF8FA8FF) else Color.White.copy(alpha = 0.4f), CircleShape)
                .semantics { contentDescription = "Pen" }
                .pointerInput(color) { detectTapGestures { pen = if (pen == color) null else color } })
        }
    }
}
