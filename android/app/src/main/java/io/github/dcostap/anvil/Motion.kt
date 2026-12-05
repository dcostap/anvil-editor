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
import androidx.compose.foundation.combinedClickable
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

// Rows fade in and out, and the rows below slide, when a fold opens or closes.
fun LazyItemScope.listMotion(): Modifier = Modifier.animateItem(fadeInSpec = tween(180), fadeOutSpec = tween(120),
    placementSpec = spring(stiffness = Spring.StiffnessMediumLow, visibilityThreshold = IntOffset(1, 1)))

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
    val light = MaterialTheme.colorScheme.primary
    val half = lerp(base, light, 0.55f)
    return object : ShaderBrush() {
        override fun createShader(size: Size): Shader {
            val x = size.width * position
            val band = maxOf(size.width * 0.3f, 60f)
            return LinearGradientShader(Offset(x - band, 0f), Offset(x + band, 0f), listOf(base, half, light, half, base),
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
