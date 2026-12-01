package io.github.dcostap.anvil

import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.sp
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConversationScreen(link: MachineLink, project: Project, terminal: Terminal, back: () -> Unit, files: () -> Unit) {
    val scope = rememberCoroutineScope()
    val colors = MaterialTheme.colorScheme
    val markdown = remember(colors) { LivePreview(MarkdownColors(colors.primary, colors.onSurfaceVariant,
        colors.surfaceVariant, colors.tertiaryContainer)) }
    var instance by remember { mutableStateOf("") }
    val messages = remember { mutableStateListOf<JSONObject>() }
    var partial by remember { mutableStateOf("") }
    var older by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    var readError by remember { mutableStateOf<String?>(null) }
    var actionError by remember { mutableStateOf<String?>(null) }
    val conversation = terminal.id to instance
    val draft = link.draft(conversation)
    var revision by remember { mutableIntStateOf(0) }
    fun target() = JSONObject().put("terminal", terminal.id).also { if (instance.isNotEmpty()) it.put("instance", instance) }
    suspend fun page(cursor: String? = null, value: String = ""): JSONObject {
        val args = target().put("project", project.path).put("format", "json").put("include_tools", true)
            .put("limit", 24).put("include_partial", cursor != "before").put("max_chars", 32000).put("tool_chars", 4000)
        if (cursor != null) args.put(cursor, value)
        return JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8))
    }
    fun entries(page: JSONObject): List<JSONObject> = page.getJSONArray("messages").let { rows ->
        List(rows.length()) { rows.getJSONObject(it) }
    }
    // Fetches the rest of a cut entry and puts it in place of the entry.
    suspend fun readMore(message: JSONObject) {
        try {
            val text = message.optString("text")
            val offset = message.optInt("next_offset", 0)
            val args = target().put("project", project.path).put("format", "json").put("include_tools", true)
                .put("entry_id", message.getString("id")).put("offset", offset).put("max_chars", 32000)
            val part = entries(JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8))).single()
            if (offset > 0) part.put("text", text + part.getString("text"))
            val index = messages.indexOf(message)
            if (index >= 0) messages[index] = part
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = e.message }
    }
    val shown by remember { derivedStateOf { blocks(messages.toList()) } }
    // An entry with tool calls shows as several blocks. "Read more" goes under its last text.
    val lastParts by remember { derivedStateOf { shown.filterIsInstance<Prose>().associate { it.message.optString("id") to it.key } } }
    LaunchedEffect(link.state, revision) {
        while (link.state == LinkState.Online) {
            try {
                val last = messages.lastOrNull()?.getString("id")
                val result = if (last == null) page() else page("after", last)
                if (instance.isEmpty()) {
                    instance = result.getString("instance")
                }
                if (last == null) older = result.optString("next_before")
                messages.addAll(entries(result))
                partial = result.optJSONObject("partial_message")?.optString("text").orEmpty()
                readError = null
                if (result.has("next_after")) continue
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { readError = e.message ?: "Cannot read conversation" }
            delay(1800)
        }
    }
    Scaffold(containerColor = colors.background, topBar = { TopAppBar(title = { Column {
        Text(terminal.displayTitle, fontSize = 19.sp, letterSpacing = (-0.3).sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text("${project.name} · ${link.record.host}", color = colors.onSurfaceVariant, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    } }, navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
        colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background),
        actions = { IconButton(onClick = files) { Icon(painterResource(R.drawable.ic_folder), "Files") } }) }) { padding ->
        Column(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding().clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp))
            .background(MaterialTheme.colorScheme.surface).padding(horizontal = 16.dp)) {
            LazyColumn(Modifier.fillMaxWidth().weight(1f), reverseLayout = true,
                verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.Bottom), contentPadding = PaddingValues(vertical = 14.dp)) {
                if (partial.isNotBlank()) item(key = "partial") { Text(remember(partial, markdown) { markdown.message(partial) }, listMotion()) }
                itemsIndexed(shown.asReversed(), key = { _, block -> block.key }) { index, block ->
                    Column(listMotion()) {
                        when (block) {
                            is Activity -> ActivityRow(block, newest = index == 0 && partial.isBlank()) { readMore(it) }
                            is Prose -> {
                                ProseRow(block, markdown)
                                val id = block.message.optString("id")
                                if (block.message.optBoolean("truncated") && lastParts[id] == block.key) ReadMore { readMore(block.message) }
                            }
                        }
                    }
                }
                if (older.isNotEmpty()) item { TextButton(enabled = !loading, onClick = {
                    loading = true
                    scope.launch {
                        try {
                            val result = page("before", older)
                            messages.addAll(0, entries(result)); older = result.optString("next_before")
                        } catch (e: CancellationException) { throw e }
                        catch (e: Exception) { actionError = e.message }
                        finally { loading = false }
                    }
                }) { Text("Earlier messages") } }
            }
            if (link.state != LinkState.Online) Text("Disconnected")
            (draft.error ?: actionError ?: readError)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (readError != null && !loading && link.state == LinkState.Online) TextButton(onClick = {
                messages.clear(); older = ""; partial = ""; revision++
            }) { Text("Reload conversation") }
            OutlinedTextField(draft.text, { link.edit(conversation, it) }, modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp),
                colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = colors.outlineVariant,
                    unfocusedContainerColor = colors.background, focusedContainerColor = colors.background),
                shape = RoundedCornerShape(28.dp), placeholder = { Text("Message Pi") }, maxLines = 5,
                readOnly = draft.sending || instance.isEmpty(), trailingIcon = { FilledIconButton(enabled = !draft.sending && draft.text.isNotBlank() &&
                    instance.isNotEmpty() && readError == null && link.state == LinkState.Online, onClick = {
                    actionError = null
                    link.send(project.path, conversation)
                }) { Icon(painterResource(R.drawable.ic_send), "Send") } })
        }
    }
}

@Composable
private fun ReadMore(load: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    TextButton(enabled = !busy, onClick = { busy = true; scope.launch { try { load() } finally { busy = false } } }) { Text("Read more") }
}

@Composable
private fun ProseRow(block: Prose, markdown: LivePreview) {
    val colors = MaterialTheme.colorScheme
    when (block.role) {
        "user" -> Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
            SelectionContainer { Text(block.text, Modifier.padding(start = 32.dp).background(
                colors.surfaceContainer, RoundedCornerShape(18.dp)).padding(14.dp)) }
        }
        "assistant" -> SelectionContainer { Text(remember(block.text, markdown) { markdown.message(block.text) }) }
        "model", "thinking_level" -> Text((if (block.role == "model") "Model: " else "Thinking: ") + block.text,
            Modifier.fillMaxWidth(), color = colors.onSurfaceVariant, fontSize = 12.sp, textAlign = TextAlign.Center)
        else -> {
            val message = block.message
            val label = when (block.role) {
                "custom" -> when (val type = message.optString("custom_type")) {
                    "anvil-task" -> "Task"; "anvil-steering" -> "Steering"; "anvil-reply" -> "Reply"; else -> type.ifEmpty { "Message" }
                } + message.optString("from").let { if (it.isEmpty()) "" else " from $it" }
                "compaction_summary", "branch_summary" -> "Summary"
                else -> block.role
            }
            var open by remember { mutableStateOf(false) }
            Column(Modifier.fillMaxWidth().animateContentSize(spring(stiffness = Spring.StiffnessMediumLow))
                .press(RoundedCornerShape(14.dp)) { open = !open }.background(colors.surfaceContainer).padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(label, color = colors.onSurfaceVariant, fontSize = 12.sp, fontWeight = FontWeight.Medium)
                Text(block.text.trim(), fontSize = 14.sp, lineHeight = 19.sp, maxLines = if (open) Int.MAX_VALUE else 3,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

// A group of tool steps folds into one line, as "3 tool calls · 1m 20s". Open, each call shows its name and first
// text argument, and each result shows its first line. A tap on a step shows all of it.
@Composable
private fun ActivityRow(activity: Activity, newest: Boolean, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().animateContentSize(spring(stiffness = Spring.StiffnessMediumLow))) {
        Row(Modifier.press(RoundedCornerShape(8.dp)) { open = !open }.padding(vertical = 6.dp, horizontal = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            val count = if (activity.calls > 0) activity.calls else activity.steps.size
            val noun = if (activity.calls > 0) "tool call" else "tool result"
            Text("$count $noun" + (if (count == 1) "" else "s") + (activity.seconds?.takeIf { it > 0 }?.let { " · ${duration(it)}" } ?: ""),
                color = colors.onSurfaceVariant, fontSize = 14.sp)
            if (activity.failed > 0) Text("· ${activity.failed} failed", color = colors.error, fontSize = 14.sp)
            Chevron(!open, Modifier.size(15.dp))
        }
        if (!open && newest) (activity.steps.lastOrNull { it is Call } as? Call)?.let {
            StepLine(it.name, it.summary, colors.onSurface, Modifier.padding(start = 2.dp, bottom = 4.dp))
        }
        if (open) {
            val rail = colors.outlineVariant
            Column(Modifier.padding(start = 9.dp, top = 2.dp).drawBehind {
                drawLine(rail, Offset(0f, 0f), Offset(0f, size.height), 1.5.dp.toPx())
            }.padding(start = 10.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                for (step in activity.steps) key(step.key) {
                    when (step) {
                        is Call -> CallStep(step)
                        is Output -> OutputStep(step, more)
                    }
                }
            }
        }
    }
}

@Composable
private fun StepLine(label: String, detail: String, labelColor: Color, modifier: Modifier = Modifier) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, color = labelColor, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1)
        Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.5.sp, fontFamily = FontFamily.Monospace,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun CallStep(call: Call) {
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth()) {
        StepLine(call.name, if (open) "" else call.summary, MaterialTheme.colorScheme.onSurface,
            Modifier.fillMaxWidth().press(RoundedCornerShape(6.dp)) { open = !open }.padding(vertical = 6.dp, horizontal = 4.dp))
        if (open) Column(Modifier.padding(start = 4.dp, bottom = 6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            for ((name, value) in call.fields()) {
                if (name.isNotEmpty()) Text(name, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.sp)
                CodeBlock(value)
            }
        }
    }
}

@Composable
private fun OutputStep(output: Output, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    val preview = output.text.lineSequence().firstOrNull { it.isNotBlank() }?.trim().orEmpty()
    Column(Modifier.fillMaxWidth()) {
        StepLine(if (output.failed) "Failed" else "Result", if (open) "" else preview,
            if (output.failed) colors.error else colors.onSurfaceVariant,
            Modifier.fillMaxWidth().press(RoundedCornerShape(6.dp)) { open = !open }.padding(vertical = 6.dp, horizontal = 4.dp))
        if (open) Column(Modifier.padding(start = 4.dp, bottom = 6.dp)) {
            CodeBlock(output.text)
            if (output.message.optBoolean("truncated")) ReadMore { more(output.message) }
        }
    }
}

// Text as written, in a monospace block. Diff lines show in colour.
@Composable
private fun CodeBlock(text: String) {
    val colors = MaterialTheme.colorScheme
    val dark = isSystemInDarkTheme()
    val styled = remember(text, dark) {
        if (!text.looksLikeDiff()) AnnotatedString(text) else buildAnnotatedString {
            val added = SpanStyle(color = if (dark) Color(0xFF8FD19E) else Color(0xFF1E7B34))
            val removed = SpanStyle(color = if (dark) Color(0xFFF29B9B) else Color(0xFFB3261E))
            val hunk = SpanStyle(color = colors.primary)
            text.lines().forEachIndexed { index, line ->
                if (index > 0) append('\n')
                val style = when {
                    line.startsWith("@@") -> hunk
                    line.startsWith("+") && !line.startsWith("+++") -> added
                    line.startsWith("-") && !line.startsWith("---") -> removed
                    else -> null
                }
                if (style == null) append(line) else withStyle(style) { append(line) }
            }
        }
    }
    SelectionContainer {
        Text(styled, Modifier.fillMaxWidth().background(colors.surfaceContainer, RoundedCornerShape(10.dp)).padding(10.dp),
            fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 17.sp)
    }
}
