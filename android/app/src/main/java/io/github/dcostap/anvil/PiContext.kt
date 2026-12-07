package io.github.dcostap.anvil

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.json.JSONObject
import java.util.Locale

// Pi's context use, as Pi's footer shows it, from the `context` of each transcript page. `tokens` and `percent` are
// null while Pi does not know them, such as just after a compaction. `error` is the last failed compaction, and
// `errorTime` its time in Unix milliseconds.
data class PiContext(val tokens: Long?, val window: Long, val percent: Double?, val auto: Boolean, val compacting: Boolean,
    val error: String? = null, val errorTime: Long = 0) {
    // "14.1%/400k", as in Pi's footer.
    val label: String get() = (percent?.let { "%.1f%%".format(Locale.ROOT, it) } ?: "?") + "/" + formatTokens(window)

    companion object {
        fun from(json: JSONObject?): PiContext? {
            if (json == null || !json.has("window")) return null
            val error = json.optJSONObject("error")
            return PiContext(if (json.isNull("tokens")) null else json.optLong("tokens"), json.optLong("window"),
                if (json.isNull("percent")) null else json.optDouble("percent"), json.optBoolean("auto"),
                json.optBoolean("compacting"), error?.optString("text"), error?.optLong("time") ?: 0)
        }
    }
}

// A token count as Pi writes it: "999", "1.2k", "85k", "1.5M".
fun formatTokens(count: Long): String = when {
    count < 1000 -> count.toString()
    count < 10_000 -> "%.1fk".format(Locale.ROOT, count / 1000.0)
    count < 1_000_000 -> "${Math.round(count / 1000.0)}k"
    count < 10_000_000 -> "%.1fM".format(Locale.ROOT, count / 1_000_000.0)
    else -> "${Math.round(count / 1_000_000.0)}M"
}

// Pi's notice for a cache miss (`cache_miss` of a transcript entry), such as
// "Cache miss after 12m idle: 85k tokens re-billed (~$0.42)".
fun cacheMissText(miss: JSONObject): String {
    val idle = miss.optLong("idle_ms")
    val cost = miss.optDouble("cost", 0.0)
    val label = when {
        miss.optBoolean("model_changed") -> "Cache miss after model switch"
        idle >= 5 * 60_000 -> "Cache miss after ${Math.round(idle / 60_000.0)}m idle"
        else -> "Cache miss"
    }
    val price = if (cost >= 0.01) " (~$" + "%.2f".format(Locale.ROOT, cost) + ")" else ""
    return "$label: ${formatTokens(miss.optLong("tokens"))} tokens re-billed$price"
}

// Pi's warning colour, for a cache miss and a context that fills up.
@Composable
fun warning(): Color = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) Color(0xFFA86500) else Color(0xFFE0B15A)

// The colour of the context use: a warning above 70%, an error above 90%, as in Pi's footer.
@Composable
private fun PiContext.tone(): Color = when {
    (percent ?: 0.0) > 90 -> MaterialTheme.colorScheme.error
    (percent ?: 0.0) > 70 -> warning()
    else -> MaterialTheme.colorScheme.onSurfaceVariant
}

// The context use, small, in the composer. A tap opens the details.
@Composable
fun ContextMeter(context: PiContext, modifier: Modifier = Modifier, open: () -> Unit) {
    Box(modifier.press(RoundedCornerShape(12.dp), onClick = open).padding(horizontal = 8.dp, vertical = 6.dp)
        .semantics { contentDescription = "Context: ${context.label}" }) {
        if (context.compacting) Text("Compacting", style = LocalTextStyle.current.copy(brush = shimmer(MaterialTheme.colorScheme.onSurfaceVariant)),
            fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1)
        else Text(context.label, color = context.tone(), fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1)
    }
}

// The context in detail, the session's tokens and cost as in Pi's footer, and the compactions. Pi compacts only while
// it is idle. "Compact with model" shows when a Pi extension compacts with a chosen model.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextSheet(context: PiContext, setup: PiSetup?, idle: Boolean, usage: suspend () -> JSONObject?, picking: Boolean = false,
    dismiss: () -> Unit, compact: (PiModel?) -> Unit) {
    val colors = MaterialTheme.colorScheme
    @Suppress("NAME_SHADOWING") var picking by remember { mutableStateOf(picking) }
    var totals by remember { mutableStateOf<JSONObject?>(null) }
    LaunchedEffect(Unit) { totals = usage() }
    ModalBottomSheet(onDismissRequest = dismiss, dragHandle = { SheetHandle() }, contentWindowInsets = { WindowInsets.navigationBars }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        if (picking && setup != null) {
            Text("Compact with model", Modifier.padding(start = 20.dp, bottom = 8.dp), color = colors.onSurfaceVariant, fontSize = 13.sp)
            ModelList(setup.models, { false }) { model, _ -> dismiss(); if (idle) compact(model) }
            return@ModalBottomSheet
        }
        Column(Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, bottom = 28.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Row(verticalAlignment = Alignment.Bottom) {
                Text(context.percent?.let { "%.1f%%".format(Locale.ROOT, it) } ?: "?", color = context.tone(), fontSize = 28.sp,
                    fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.weight(1f))
                Text("${context.tokens?.let(::formatTokens) ?: "?"} of ${formatTokens(context.window)} tokens",
                    color = colors.onSurfaceVariant, fontSize = 13.sp)
            }
            LinearProgressIndicator({ ((context.percent ?: 0.0) / 100).toFloat().coerceIn(0f, 1f) }, Modifier.fillMaxWidth(),
                color = context.tone(), trackColor = colors.surfaceContainerHighest)
            Text(if (context.auto) "Automatic compaction is on" else "Automatic compaction is off", color = colors.onSurfaceVariant,
                fontSize = 13.sp)
            totals?.let { Text(footerTotals(it), color = colors.onSurfaceVariant, fontSize = 13.sp) }
            if (context.compacting) Text("Compacting", style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 14.sp)
            else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilledTonalButton({ dismiss(); compact(null) }, Modifier.weight(1f), enabled = idle) { Text("Compact") }
                if (setup?.compactWithModel == true && setup.models.isNotEmpty()) {
                    OutlinedButton({ picking = true }, Modifier.weight(1f), enabled = idle) { Text("Compact with model", maxLines = 1) }
                }
            }
        }
    }
}

// The session's tokens and cost from `agent_transcript`'s overview, as Pi's footer writes them: "↑1.2M ↓85k R10M W900k $12.345".
private fun footerTotals(usage: JSONObject): String = listOfNotNull(
    usage.optLong("input").takeIf { it > 0 }?.let { "↑" + formatTokens(it) },
    usage.optLong("output").takeIf { it > 0 }?.let { "↓" + formatTokens(it) },
    usage.optLong("cache_read").takeIf { it > 0 }?.let { "R" + formatTokens(it) },
    usage.optLong("cache_write").takeIf { it > 0 }?.let { "W" + formatTokens(it) },
    usage.optDouble("cost", 0.0).takeIf { it > 0 }?.let { "$" + "%.3f".format(Locale.ROOT, it) },
).joinToString(" ")
