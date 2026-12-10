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
import androidx.compose.runtime.mutableLongStateOf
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
import kotlinx.coroutines.delay
import org.json.JSONObject
import java.util.Locale

// Pi's context use, as Pi's footer shows it, from the `context` of each transcript page. `tokens` and `percent` are
// null while Pi does not know them, such as just after a compaction. `error` is the last failed compaction, and
// `errorTime` its time in Unix milliseconds. `limits` comes from a Pi extension that tracks the account's usage limits.
data class PiContext(val tokens: Long?, val window: Long, val percent: Double?, val auto: Boolean, val compacting: Boolean,
    val error: String? = null, val errorTime: Long = 0, val limits: UsageLimits? = null) {
    // "14.1%/400k", as in Pi's footer.
    val label: String get() = (percent?.let { "%.1f%%".format(Locale.ROOT, it) } ?: "?") + "/" + formatTokens(window)

    companion object {
        fun from(json: JSONObject?): PiContext? {
            if (json == null || !json.has("window")) return null
            val error = json.optJSONObject("error")
            return PiContext(if (json.isNull("tokens")) null else json.optLong("tokens"), json.optLong("window"),
                if (json.isNull("percent")) null else json.optDouble("percent"), json.optBoolean("auto"),
                json.optBoolean("compacting"), error?.optString("text"), error?.optLong("time") ?: 0,
                UsageLimits.from(json.optJSONObject("limits")))
        }
    }
}

// The active account's use of its 5-hour and weekly limits, in percent, such as "Codex" or "Claude". The times are Unix
// milliseconds, or 0 when unknown.
data class UsageLimits(val name: String, val windows: List<UsageWindow>, val checkedAt: Long) {
    // The fullest window above 80% that has not reset yet, for the composer.
    fun warning(now: Long): UsageWindow? = windows.filter { it.current(now) && it.percent > 80 }.maxByOrNull { it.percent }

    companion object {
        fun from(json: JSONObject?): UsageLimits? {
            if (json == null) return null
            fun window(label: String, key: String) = if (json.has(key) && !json.isNull(key))
                UsageWindow(label, json.optInt(key), json.optLong("${key}ResetAt")) else null
            val windows = listOfNotNull(window("5-hour", "session"), window("Weekly", "weekly"))
            return if (windows.isEmpty()) null else UsageLimits(json.optString("name", "Usage"), windows, json.optLong("checkedAt"))
        }
    }
}

data class UsageWindow(val label: String, val percent: Int, val resetAt: Long) {
    // A window that has reset no longer tells the use.
    fun current(now: Long) = resetAt == 0L || resetAt > now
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

// A usage limit's colour: a warning above 80%, an error from 95%.
@Composable
private fun UsageWindow.tone(): Color = when {
    percent >= 95 -> MaterialTheme.colorScheme.error
    percent > 80 -> warning()
    else -> MaterialTheme.colorScheme.onSurfaceVariant
}

// The context use, small, in the composer, after the fullest usage limit above 80%. A tap opens the details.
@Composable
fun ContextMeter(context: PiContext, modifier: Modifier = Modifier, open: () -> Unit) {
    val limit = context.limits?.warning(System.currentTimeMillis())
    Row(modifier.press(RoundedCornerShape(12.dp), onClick = open).padding(horizontal = 8.dp, vertical = 6.dp)
        .semantics { contentDescription = "Context: ${context.label}" + (limit?.let { ", ${it.label} limit ${it.percent}%" } ?: "") },
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        limit?.let { Text("${if (it.label == "Weekly") "7d" else "5h"} ${it.percent}%", color = it.tone(), fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold, maxLines = 1) }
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
            context.limits?.let { UsageLimitsBlock(it) }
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

// The account's usage limits, each with its use and its reset.
@Composable
private fun UsageLimitsBlock(limits: UsageLimits) {
    val colors = MaterialTheme.colorScheme
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) { while (true) { delay(30_000); now = System.currentTimeMillis() } }
    Column(Modifier.padding(top = 6.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(verticalAlignment = Alignment.Bottom) {
            Text(limits.name, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            Spacer(Modifier.weight(1f))
            val age = now - limits.checkedAt
            if (limits.checkedAt > 0 && age >= 10 * 60_000) Text("Checked ${span(age)} ago", color = colors.onSurfaceVariant, fontSize = 13.sp)
        }
        for (window in limits.windows) Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            val current = window.current(now)
            Row {
                Text(window.label + (if (current) " ${window.percent}%" else ""), color = if (current) window.tone() else colors.onSurfaceVariant,
                    fontSize = 14.sp, fontWeight = FontWeight.Medium)
                Spacer(Modifier.weight(1f))
                if (window.resetAt > 0) Text(if (current) "Resets ${resetText(window.resetAt, now)}" else "Reset",
                    color = colors.onSurfaceVariant, fontSize = 13.sp)
            }
            LinearProgressIndicator({ if (current) window.percent / 100f else 0f }, Modifier.fillMaxWidth(),
                color = window.tone(), trackColor = colors.surfaceContainerHighest)
        }
    }
}

// "45m", "3h 20m", "2d 4h".
private fun span(ms: Long): String {
    val minutes = (ms / 60_000).coerceAtLeast(1)
    return when {
        minutes < 60 -> "${minutes}m"
        minutes < 24 * 60 -> if (minutes % 60 == 0L) "${minutes / 60}h" else "${minutes / 60}h ${minutes % 60}m"
        else -> if (minutes / 60 % 24 == 0L) "${minutes / 1440}d" else "${minutes / 1440}d ${minutes / 60 % 24}h"
    }
}

// "in 3h 20m" within a day, else the day and time, such as "Fri 14:00".
private fun resetText(resetAt: Long, now: Long): String =
    if (resetAt - now < 24 * 3_600_000L) "in ${span(resetAt - now)}"
    else java.text.SimpleDateFormat("EEE HH:mm", Locale.getDefault()).format(java.util.Date(resetAt))
