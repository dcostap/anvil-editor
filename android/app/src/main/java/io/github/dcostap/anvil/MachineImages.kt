package io.github.dcostap.anvil

import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

// Images that the Machine sends: images in Pi's conversation (`pi.image`), and image files that Pi names (`files.read`).
// The cache keeps the images shown lately, and remembers the ones that the Machine does not have.
object MachineImages {
    private val cache = object : LruCache<String, ImageBitmap>(48 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ImageBitmap) = value.width * value.height * 4
    }
    private val missing = HashSet<String>()

    fun cached(key: String): ImageBitmap? = cache.get(key)

    suspend fun load(key: String, fetch: suspend () -> ByteArray): ImageBitmap? {
        cache.get(key)?.let { return it }
        if (key in missing) return null
        return try {
            val bytes = fetch()
            withContext(Dispatchers.Default) { decodeSampled(bytes, 2048) }?.also { cache.put(key, it) }
                ?: null.also { missing += key }
        } catch (e: CancellationException) { throw e }
        catch (e: MachineError) { if (e.code != "offline" && e.code != "disconnected") missing += key; null }
        catch (_: Exception) { missing += key; null }
    }
}

// An image with at most `side` pixels on its long side.
private fun decodeSampled(bytes: ByteArray, side: Int): ImageBitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= side) sample *= 2
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })?.asImageBitmap()
}

// An image from the Machine, at its own aspect, at most `height` tall. It takes no room until it loads, and none when
// the Machine does not have it. A tap opens it.
@Composable
fun RemoteImage(key: String, description: String, open: (ImageBitmap) -> Unit, modifier: Modifier = Modifier,
    height: Dp = 220.dp, fetch: suspend () -> ByteArray) {
    var image by remember(key) { mutableStateOf(MachineImages.cached(key)) }
    LaunchedEffect(key) { if (image == null) image = MachineImages.load(key, fetch) }
    val shown = image ?: return
    val shape = RoundedCornerShape(14.dp)
    Image(shown, description, modifier.heightIn(max = height).widthIn(max = 320.dp).clip(shape)
        .background(MaterialTheme.colorScheme.surfaceContainerHigh)
        .pointerInput(shown) { detectTapGestures { open(shown) } }, contentScale = ContentScale.Fit)
}

// An image over the whole screen. Pinch or double tap to zoom; drag to move. Back or the cross closes it.
@Composable
fun ImageViewer(image: ImageBitmap, close: () -> Unit) {
    BackHandler(onBack = close)
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    Box(Modifier.fillMaxSize().background(Color.Black).semantics { contentDescription = "Image" }
        .pointerInput(Unit) {
            detectTransformGestures { _, pan, zoom, _ ->
                scale = (scale * zoom).coerceIn(1f, 6f)
                offset = if (scale == 1f) Offset.Zero else offset + pan
            }
        }
        .pointerInput(Unit) { detectTapGestures(onDoubleTap = { if (scale > 1f) { scale = 1f; offset = Offset.Zero } else scale = 2.5f }) }) {
        Image(image, null, Modifier.fillMaxSize().graphicsLayer {
            scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y
        }, contentScale = ContentScale.Fit)
        Box(Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(12.dp).size(40.dp).clip(CircleShape)
            .background(Color.White.copy(alpha = 0.16f)).press(CircleShape, onClick = close)
            .semantics { contentDescription = "Close" }, contentAlignment = Alignment.Center) {
            Icon(painterResource(R.drawable.ic_close), null, Modifier.size(18.dp), tint = Color.White)
        }
    }
}
