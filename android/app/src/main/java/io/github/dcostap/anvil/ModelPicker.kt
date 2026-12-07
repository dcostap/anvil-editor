package io.github.dcostap.anvil

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.json.JSONObject

// A model that Pi's /model offers, with the thinking levels that it supports.
data class PiModel(val provider: String, val id: String, val name: String, val levels: List<String>)

// A slash command that Pi runs for the phone.
data class PiCommand(val name: String, val description: String)

// Pi's model and thinking level, the models and commands that it offers, whether an extension compacts with a chosen
// model, and its Agent Name (`pi.models`).
data class PiSetup(val provider: String, val model: String, val thinking: String, val models: List<PiModel>,
    val commands: List<PiCommand> = emptyList(), val compactWithModel: Boolean = false, val name: String = "") {
    val current: PiModel? get() = models.firstOrNull { it.provider == provider && it.id == model }
    val label: String get() = (current?.name ?: model) + if (thinking == "off" || thinking.isEmpty()) "" else " · $thinking"

    // The setup after a change. A level that the new model does not support falls to the nearest lower one, as in Pi.
    fun with(model: PiModel? = null, thinking: String? = null): PiSetup {
        val levels = (model ?: current)?.levels ?: listOf(thinking ?: this.thinking)
        val wanted = LEVELS.indexOf(thinking ?: this.thinking)
        val fitted = levels.lastOrNull { LEVELS.indexOf(it) <= wanted } ?: levels.firstOrNull() ?: "off"
        return copy(provider = model?.provider ?: provider, model = model?.id ?: this.model, thinking = fitted)
    }

    companion object {
        val LEVELS = listOf("off", "minimal", "low", "medium", "high", "xhigh", "max")

        fun from(reply: JSONObject): PiSetup {
            val list = reply.optJSONArray("models")
            val models = List(list?.length() ?: 0) { index ->
                val m = list!!.getJSONObject(index)
                val levels = m.optJSONArray("levels")
                PiModel(m.optString("provider"), m.optString("id"), m.optString("name").ifEmpty { m.optString("id") },
                    List(levels?.length() ?: 0) { levels!!.optString(it) })
            }
            val model = reply.optJSONObject("model")
            val named = reply.optJSONArray("commands")
            val commands = List(named?.length() ?: 0) { index ->
                val c = named!!.getJSONObject(index)
                PiCommand(c.optString("name"), c.optString("description"))
            }
            return PiSetup(model?.optString("provider").orEmpty(), model?.optString("id").orEmpty(),
                reply.optString("thinking", "off"), models, commands, reply.optBoolean("compact_with_model"), reply.optString("name"))
        }
    }
}

// The model and thinking level, small, in the composer. A tap opens the picker.
@Composable
fun ModelChip(setup: PiSetup, modifier: Modifier = Modifier, open: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(modifier.widthIn(max = 230.dp).press(RoundedCornerShape(12.dp), onClick = open)
        .padding(start = 8.dp, end = 4.dp, top = 6.dp, bottom = 6.dp)
        .semantics { contentDescription = "Model: ${setup.label}" }, verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(setup.label, Modifier.weight(1f, fill = false), color = colors.onSurfaceVariant, fontSize = 13.sp,
            fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Chevron(false, Modifier.size(14.dp))
    }
}

// The thinking levels of the current model, then its models with a search. A model or a level applies at once.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ModelSheet(setup: PiSetup, dismiss: () -> Unit, choose: (PiModel?, String?) -> Unit) {
    val colors = MaterialTheme.colorScheme
    ModalBottomSheet(onDismissRequest = dismiss, dragHandle = { SheetHandle() }, contentWindowInsets = { WindowInsets.navigationBars }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        val levels = setup.current?.levels.orEmpty()
        if (levels.size > 1) {
            Text("Thinking", Modifier.padding(start = 20.dp, bottom = 8.dp), color = colors.onSurfaceVariant, fontSize = 13.sp)
            FlowRow(Modifier.fillMaxWidth().padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                for (level in levels) {
                    val chosen = level == setup.thinking
                    Text(level, Modifier.clip(RoundedCornerShape(14.dp)).background(if (chosen) colors.primary else colors.surfaceContainer)
                        .press(RoundedCornerShape(14.dp)) { if (!chosen) choose(null, level) }
                        .semantics { selected = chosen }.padding(horizontal = 14.dp, vertical = 8.dp),
                        color = if (chosen) colors.onPrimary else colors.onSurface, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                }
            }
            Spacer(Modifier.size(16.dp))
        }
        ModelList(setup.models, { it.provider == setup.provider && it.id == setup.model }) { model, chosen ->
            dismiss(); if (!chosen) choose(model, null)
        }
    }
}

// Models with a search when the list is long. `chosen` marks the current model.
@Composable
fun ModelList(models: List<PiModel>, chosen: (PiModel) -> Boolean, pick: (PiModel, Boolean) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var query by remember { mutableStateOf("") }
    Column {
        if (models.size > 8) {
            SearchField(query, { query = it }, "Search models")
            Spacer(Modifier.size(4.dp))
        }
        val q = query.trim().lowercase()
        val shown = if (q.isEmpty()) models else models.filter {
            q in it.name.lowercase() || q in it.id.lowercase() || q in it.provider.lowercase() || it.name.lowercase().containsInOrder(q)
        }
        LazyColumn(Modifier.fillMaxWidth().heightIn(max = 560.dp), contentPadding = PaddingValues(top = 4.dp, bottom = 24.dp)) {
            items(shown, key = { it.provider + "/" + it.id }) { model ->
                val chosen = chosen(model)
                Row(Modifier.fillMaxWidth().press { pick(model, chosen) }.semantics { selected = chosen }
                    .padding(horizontal = 20.dp, vertical = 11.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text(model.name, color = colors.onSurface, fontSize = 15.sp, fontWeight = if (chosen) FontWeight.SemiBold else FontWeight.Normal,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(model.provider + " / " + model.id, color = colors.onSurfaceVariant, fontSize = 12.sp, maxLines = 1,
                            overflow = TextOverflow.Ellipsis)
                    }
                    if (chosen) Mark(true, colors.primary, Modifier.size(14.dp))
                }
            }
            if (shown.isEmpty()) item(key = "none") {
                Text("No models match “${query.trim()}”", Modifier.fillMaxWidth().padding(24.dp), color = colors.onSurfaceVariant,
                    textAlign = TextAlign.Center)
            }
        }
    }
}
