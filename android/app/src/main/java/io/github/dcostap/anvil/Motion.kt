package io.github.dcostap.anvil

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.delay
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import kotlinx.coroutines.launch
import kotlinx.coroutines.Job
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.first
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.material3.LocalRippleConfiguration
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Scaffold
import androidx.compose.foundation.combinedClickable
import androidx.compose.ui.unit.dp
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.lazy.LazyItemScope
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.LinearGradientShader
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.Shader
import androidx.compose.ui.graphics.ShaderBrush
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.IntOffset

// Quick, quiet motion that the screens share. Nothing here waits for an animation before it acts.

val Emphasized = CubicBezierEasing(0.2f, 0f, 0f, 1f)

// A row that dips a little under the finger and shows a ripple inside its shape. A long press gives a light tick.
@Composable
fun Modifier.press(shape: Shape = RectangleShape, onLongClick: (() -> Unit)? = null, onClick: () -> Unit): Modifier {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val haptics = LocalHapticFeedback.current
    val scale by animateFloatAsState(if (pressed) 0.985f else 1f, spring(stiffness = Spring.StiffnessMedium), label = "press")
    return graphicsLayer { scaleX = scale; scaleY = scale }.clip(shape).combinedClickable(source, ripple(),
        onLongClick = onLongClick?.let { long -> { haptics.performHapticFeedback(HapticFeedbackType.LongPress); long() } },
        onClick = onClick)
}

// Set false to put the toolbars and the app-wide media controls back at the top.
internal const val BOTTOM_BARS = true
internal val screenCorners = if (BOTTOM_BARS) RoundedCornerShape(bottomStart = 24.dp, bottomEnd = 24.dp)
    else RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)

// Search and other panels sit on the content side of the toolbar at either edge.
@Composable
internal fun AppScaffold(toolbar: @Composable () -> Unit, panel: @Composable () -> Unit = {},
    snackbarHost: @Composable () -> Unit = {}, content: @Composable (PaddingValues) -> Unit) {
    Scaffold(containerColor = MaterialTheme.colorScheme.background, snackbarHost = snackbarHost,
        topBar = { if (!BOTTOM_BARS) Column { toolbar(); panel() } },
        bottomBar = { if (BOTTOM_BARS) Column { panel(); toolbar() } }, content = content)
}

// Bars are lower on a short window, such as a phone in landscape, so the content keeps more of the height.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun barHeight(): Dp = if (LocalConfiguration.current.screenHeightDp < 480) 52.dp else TopAppBarDefaults.TopAppBarExpandedHeight

// Keep Material's drag gestures and accessible handle actions, without a rectangular ripple on the handle.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AppSheet(dismiss: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    val ripple = LocalRippleConfiguration.current
    CompositionLocalProvider(LocalRippleConfiguration provides null) {
        ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            containerColor = MaterialTheme.colorScheme.surface) {
            CompositionLocalProvider(LocalRippleConfiguration provides ripple) { content() }
        }
    }
}

// Runs `open`, which shows a sheet or a screen, after the keyboard has closed, so the two do not slide at the same time.
// Taps while the keyboard closes do nothing more, so a screen does not open twice.
@Composable
fun rememberAfterKeyboard(): (() -> Unit) -> Unit {
    val keyboard = LocalSoftwareKeyboardController.current
    val ime = WindowInsets.ime
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    return remember(keyboard, ime, density, scope) {
        var waiting: Job? = null
        val after: (() -> Unit) -> Unit = after@{ open ->
            if (waiting?.isActive == true) return@after
            if (ime.getBottom(density) == 0) { open(); return@after }
            waiting = scope.launch {
                keyboard?.hide()
                withTimeoutOrNull(600) { snapshotFlow { ime.getBottom(density) }.first { it == 0 } }
                open()
            }
        }
        after
    }
}

// Rows fade in and out, and the rows below slide, when a fold opens or closes. While a conversation row opens or
// closes, it moves the other rows itself, so they do not slide.
@Composable
fun LazyItemScope.listMotion(): Modifier = Modifier.animateItem(fadeInSpec = tween(180), fadeOutSpec = tween(120),
    placementSpec = if ((LocalConversationList.current?.moving ?: 0) > 0) null
        else spring(stiffness = Spring.StiffnessMediumLow, visibilityThreshold = IntOffset(1, 1)))

// Points down when open and right when folded.
@Composable
fun Chevron(collapsed: Boolean, modifier: Modifier = Modifier) {
    val angle by animateFloatAsState(if (collapsed) -90f else 0f, tween(180, easing = Emphasized), label = "chevron")
    Icon(painterResource(R.drawable.ic_chevron), null, modifier.rotate(angle), tint = MaterialTheme.colorScheme.onSurfaceVariant)
}

// The light that moves along a working status. As on the desktop Sidebar, the letters under it take the accent colour,
// which stands out from grey text in both themes.
@Composable
fun shimmer(base: Color): Brush {
    val position by rememberInfiniteTransition("shimmer").animateFloat(-0.5f, 1.5f,
        infiniteRepeatable(tween(1600, easing = LinearEasing)), label = "shimmer")
    // Outside the band the letters dim toward the background, so the accent stands out by brightness, not only hue.
    val light = MaterialTheme.colorScheme.primary
    val dim = lerp(base, MaterialTheme.colorScheme.background, 0.4f)
    val half = lerp(dim, light, 0.6f)
    return object : ShaderBrush() {
        override fun createShader(size: Size): Shader {
            val x = size.width * position
            val band = maxOf(size.width * 0.3f, 60f)
            return LinearGradientShader(Offset(x - band, 0f), Offset(x + band, 0f), listOf(dim, half, light, half, dim),
                listOf(0f, 0.3f, 0.5f, 0.7f, 1f))
        }
    }
}

// The alpha of a placeholder bar, which breathes while the data loads.
@Composable
fun placeholderAlpha(): Float {
    val alpha by rememberInfiniteTransition("placeholder").animateFloat(0.05f, 0.11f,
        infiniteRepeatable(tween(850), RepeatMode.Reverse), label = "placeholder")
    return alpha
}

// A working Pi's Terminal title starts with a spinner glyph. The Machine sends the frame of its last list, so the
// glyph turns here between lists.
private const val SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"

@Composable
fun spinning(title: String): String {
    if (title.isEmpty() || title[0] !in '\u2800'..'\u28FF') return title
    var frame by remember { mutableIntStateOf(0) }
    LaunchedEffect(Unit) { while (true) { delay(80); frame = (frame + 1) % SPINNER.length } }
    return SPINNER[frame] + title.substring(1)
}
