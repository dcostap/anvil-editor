package io.github.dcostap.anvil

import android.content.ClipData
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.tween
import androidx.compose.animation.togetherWith
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConversationScreen(link: MachineLink, project: Project, terminal: Terminal, back: () -> Unit, files: () -> Unit) {
    val scope = rememberCoroutineScope()
    val colors = MaterialTheme.colorScheme
    var instance by remember { mutableStateOf("") }
    val messages = remember { mutableStateListOf<JSONObject>() }
    var partial by remember { mutableStateOf("") }
    var working by remember { mutableStateOf(false) }
    var older by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    var readError by remember { mutableStateOf<String?>(null) }
    var actionError by remember { mutableStateOf<String?>(null) }
    val conversation = terminal.id to instance
    val draft = link.draft(conversation)
    var revision by remember { mutableIntStateOf(0) }
    val list = rememberLazyListState()
    // A Pi that just started needs a few seconds to connect. Until then, a failed read is no error yet.
    var patient by remember { mutableStateOf(true) }
    LaunchedEffect(Unit) { delay(45_000); patient = false }
    val connecting = instance.isEmpty() && patient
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
            // A single entry has no call IDs. Keep the ones from its page.
            message.optJSONArray("tool_call_ids")?.let { part.put("tool_call_ids", it) }
            val index = messages.indexOf(message)
            if (index >= 0) messages[index] = part
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = e.message }
    }
    suspend fun loadOlder() {
        if (older.isEmpty() || loading) return
        loading = true
        try {
            val result = page("before", older)
            messages.addAll(0, entries(result)); older = result.optString("next_before")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = e.message }
        finally { loading = false }
    }
    val shown by remember { derivedStateOf { blocks(messages.toList()) } }
    // An entry with tool calls shows as several blocks. "Read more" goes under its last text.
    val lastParts by remember { derivedStateOf { shown.filterIsInstance<Prose>().associate { it.message.optString("id") to it.key } } }
    // While Pi works, its newest text does not end the turn yet.
    val unfinished by remember { derivedStateOf {
        shown.lastOrNull { it is Prose && (it.role == "assistant" || it.role == "user") }?.takeIf { (it as Prose).role == "assistant" }?.key
    } }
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
                working = result.optBoolean("active_turn")
                readError = null
                if (result.has("next_after")) continue
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { readError = e.message ?: "Cannot read conversation" }
            delay(1800)
        }
    }
    // Earlier messages load when the top of the conversation comes into view.
    val atTop by remember { derivedStateOf {
        val info = list.layoutInfo
        info.totalItemsCount > 0 && (info.visibleItemsInfo.lastOrNull()?.index ?: 0) >= info.totalItemsCount - 2
    } }
    LaunchedEffect(atTop, older) { if (atTop) loadOlder() }
    val atBottom by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 200 } }
    Scaffold(containerColor = colors.background, topBar = { TopAppBar(title = { Column {
        Text(terminal.displayTitle, fontSize = 17.sp, fontWeight = FontWeight.Medium, letterSpacing = (-0.2).sp,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(if (link.state == LinkState.Online) project.name else "${project.name} · Offline", color = colors.onSurfaceVariant,
            fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    } }, navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
        colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background),
        actions = { IconButton(onClick = files) { Icon(painterResource(R.drawable.ic_folder), "Files") } }) }) { padding ->
        Column(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding()
            .clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)).background(colors.surface)) {
            Box(Modifier.fillMaxWidth().weight(1f)) {
                LazyColumn(Modifier.fillMaxSize().fadeTop(), list, reverseLayout = true,
                    verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.Bottom),
                    contentPadding = PaddingValues(start = 18.dp, end = 18.dp, top = 20.dp, bottom = 12.dp)) {
                    if (connecting && messages.isEmpty()) item(key = "connecting") {
                        Text("Connecting to Pi", listMotion(), style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 14.sp)
                    }
                    if (working && partial.isBlank()) item(key = "working") {
                        Text("Working", listMotion(), style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 14.sp)
                    }
                    if (partial.isNotBlank()) item(key = "partial") { MessageText(partial, listMotion()) }
                    itemsIndexed(shown.asReversed(), key = { _, block -> block.key }) { index, block ->
                        Column(listMotion()) {
                            when (block) {
                                is Activity -> ActivityRow(block, live = index == 0 && working) { readMore(it) }
                                is Prose -> {
                                    val id = block.message.optString("id")
                                    // A cut tool call has its own "Read more".
                                    val cut = block.message.optBoolean("truncated") && !block.message.optBoolean("capped")
                                    val more: (suspend () -> Unit)? = if (cut && lastParts[id] == block.key) {
                                        { readMore(block.message) }
                                    } else null
                                    ProseRow(block, more)
                                    if (block.last && !(working && block.key == unfinished)) Footer(block)
                                }
                            }
                        }
                    }
                    if (loading) item(key = "loading") {
                        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        }
                    }
                }
                androidx.compose.animation.AnimatedVisibility(!atBottom, Modifier.align(Alignment.BottomEnd).padding(12.dp),
                    enter = fadeIn() + scaleIn(initialScale = 0.8f), exit = fadeOut() + scaleOut(targetScale = 0.8f)) {
                    FilledTonalIconButton(onClick = { scope.launch { list.animateScrollToItem(0) } }, Modifier.size(40.dp)) {
                        Icon(painterResource(R.drawable.ic_send), "Newest messages", Modifier.rotate(180f))
                    }
                }
            }
            (draft.error ?: actionError ?: readError?.takeUnless { connecting })?.let { error ->
                Row(Modifier.fillMaxWidth().padding(horizontal = 18.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(error, Modifier.weight(1f), color = colors.error, fontSize = 13.sp, lineHeight = 17.sp)
                    if (readError != null && !loading && link.state == LinkState.Online) TextButton(onClick = {
                        messages.clear(); older = ""; partial = ""; revision++
                    }) { Text("Reload") }
                }
            }
            Composer(draft, enabled = instance.isNotEmpty() && readError == null && link.state == LinkState.Online,
                edit = { link.edit(conversation, it) }) {
                actionError = null
                link.send(project.path, conversation)
            }
        }
    }
}

// The newest messages scroll out under a soft edge, not a hard cut at the sheet's corners.
private fun Modifier.fadeTop() = graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
    drawContent()
    drawRect(Brush.verticalGradient(0f to Color.Transparent, 24.dp.toPx() / size.height to Color.Black), blendMode = BlendMode.DstIn)
}

@Composable
private fun Composer(draft: PiDraft, enabled: Boolean, edit: (String) -> Unit, send: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = 6.dp, bottom = 10.dp)
        .background(colors.surfaceContainer, RoundedCornerShape(26.dp)).padding(start = 6.dp, end = 6.dp),
        verticalAlignment = Alignment.Bottom) {
        TextField(draft.text, edit, Modifier.weight(1f), readOnly = draft.sending || !enabled, maxLines = 6,
            placeholder = { Text("Message Pi") }, colors = TextFieldDefaults.colors(
                focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent,
                disabledContainerColor = Color.Transparent, focusedIndicatorColor = Color.Transparent,
                unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent))
        FilledIconButton(send, Modifier.padding(bottom = 8.dp).size(40.dp),
            enabled = enabled && !draft.sending && draft.text.isNotBlank(),
            colors = IconButtonDefaults.filledIconButtonColors(disabledContainerColor = colors.primary.copy(alpha = 0.16f),
                disabledContentColor = colors.surface)) {
            if (draft.sending) CircularProgressIndicator(Modifier.size(18.dp), color = colors.surface, strokeWidth = 2.dp)
            else Icon(painterResource(R.drawable.ic_send), "Send")
        }
    }
}

@Composable
private fun ReadMore(load: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    TextButton(enabled = !busy, onClick = { busy = true; scope.launch { try { load() } finally { busy = false } } },
        contentPadding = PaddingValues(horizontal = 0.dp)) { Text("Read more", fontSize = 13.sp) }
}

// The time of an entry: only the time today, the date and time before today.
@Composable
private fun entryTime(message: JSONObject): String? {
    val context = LocalContext.current
    return remember(message) {
        val instant = try { Instant.parse(message.optString("timestamp")) } catch (_: Exception) { return@remember null }
        val local = instant.atZone(ZoneId.systemDefault())
        val time = android.text.format.DateFormat.getTimeFormat(context).format(java.util.Date.from(instant))
        if (local.toLocalDate() == LocalDate.now()) time else local.format(DateTimeFormatter.ofPattern("MMM d")) + ", " + time
    }
}

// Time and copy under the user's messages and under the text that ends each reply.
@Composable
private fun Footer(block: Prose) {
    val user = block.role == "user"
    Row(Modifier.fillMaxWidth().padding(top = 2.dp), horizontalArrangement = if (user) Arrangement.End else Arrangement.Start,
        verticalAlignment = Alignment.CenterVertically) {
        val time = entryTime(block.message)
        if (!user) CopyButton(block.text)
        time?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.sp) }
        if (user) CopyButton(block.text)
    }
}

// Shows a check mark for a moment after a copy. A second tap copies again and restarts the moment.
@Composable
private fun CopyButton(text: String) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copies by remember { mutableIntStateOf(0) }
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copies) { if (copies > 0) { copied = true; delay(1500); copied = false } }
    IconButton(onClick = { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Pi", text))); copies++ } },
        Modifier.size(32.dp)) {
        AnimatedContent(copied, transitionSpec = {
            (fadeIn(tween(150)) + scaleIn(tween(150), initialScale = 0.6f)) togetherWith fadeOut(tween(100))
        }, label = "copy") { done ->
            if (done) Icon(painterResource(R.drawable.ic_check), "Copied", Modifier.size(16.dp), tint = MaterialTheme.colorScheme.primary)
            else Icon(painterResource(R.drawable.ic_copy), "Copy", Modifier.size(15.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

// "subagent-updates" shows as "Subagent updates".
private fun label(type: String) = type.replace('-', ' ').replace('_', ' ').replaceFirstChar { it.uppercase() }

@Composable
private fun ProseRow(block: Prose, more: (suspend () -> Unit)?) {
    val colors = MaterialTheme.colorScheme
    when (block.role) {
        "user" -> Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End) {
            SelectionContainer { Text(block.text, Modifier.padding(start = 48.dp).background(
                colors.surfaceContainerHigh, RoundedCornerShape(20.dp)).padding(horizontal = 16.dp, vertical = 11.dp)) }
            more?.let { ReadMore(it) }
        }
        "assistant" -> {
            SelectionContainer { MessageText(block.text) }
            more?.let { ReadMore(it) }
        }
        "model", "thinking_level" -> Text((if (block.role == "model") "" else "Thinking ") + block.text,
            Modifier.fillMaxWidth(), color = colors.onSurfaceVariant, fontSize = 12.sp, textAlign = TextAlign.Center)
        else -> {
            val message = block.message
            val title = when (block.role) {
                "custom" -> when (val type = message.optString("custom_type")) {
                    "anvil-task" -> "Task"; "anvil-steering" -> "Steering"; "anvil-reply" -> "Reply"; "" -> "Message"; else -> label(type)
                } + message.optString("from").let { if (it.isEmpty()) "" else " from $it" }
                "compaction_summary", "branch_summary" -> "Summary"
                else -> label(block.role)
            }
            var open by remember { mutableStateOf(false) }
            Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(colors.surfaceContainer)
                .animateContentSize(spring(stiffness = Spring.StiffnessMediumLow)).press { open = !open }
                .padding(horizontal = 14.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f), color = colors.onSurfaceVariant, fontSize = 12.5.sp, fontWeight = FontWeight.Medium)
                    Chevron(!open, Modifier.size(15.dp))
                }
                val small = LocalTextStyle.current.copy(fontSize = 14.sp, lineHeight = 20.sp)
                CompositionLocalProvider(LocalTextStyle provides small) {
                    if (open) { MessageText(block.text.trim()); more?.let { ReadMore(it) } }
                    else Text(remember(block.text, colors) { renderMarkdown(block.text.take(400), colors).text.oneLine() },
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

// A group of tool calls folds into one line, as "3 tool calls · 1m 20s". Open, each call is one row: a mark, its
// name, its first text argument and its time. A tap on a call shows its arguments and its result.
@Composable
private fun ActivityRow(activity: Activity, live: Boolean, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().animateContentSize(spring(stiffness = Spring.StiffnessMediumLow))) {
        Row(Modifier.press(RoundedCornerShape(8.dp)) { open = !open }.padding(vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            val count = if (activity.calls > 0) activity.calls else activity.steps.size
            val noun = if (activity.calls > 0) "tool call" else "tool result"
            Text("$count $noun" + (if (count == 1) "" else "s") + (activity.seconds?.takeIf { it > 0 }?.let { " · ${duration(it)}" } ?: ""),
                color = colors.onSurfaceVariant, fontSize = 13.5.sp)
            if (activity.failed > 0) Text("· ${activity.failed} failed", color = colors.error, fontSize = 13.5.sp)
            Chevron(!open, Modifier.size(15.dp))
        }
        if (!open && live) activity.steps.lastOrNull()?.let { StepRow(it, live = true, more) }
        if (open) Column(Modifier.padding(top = 2.dp)) {
            for (step in activity.steps) key(step.key) { StepRow(step, live = live && step === activity.steps.last(), more) }
        }
    }
}

@Composable
private fun StepRow(step: Step, live: Boolean, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    val output = when (step) { is Call -> step.output; is Output -> step }
    val failed = output?.failed == true
    val name = when (step) { is Call -> step.name; is Output -> step.name.ifEmpty { "Result" } }
    val summary = when (step) { is Call -> step.summary; is Output -> step.summary }
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().press(RoundedCornerShape(8.dp)) { open = !open }.padding(vertical = 7.dp, horizontal = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(9.dp), verticalAlignment = Alignment.CenterVertically) {
            val mark = when {
                failed -> colors.error
                step is Call && output == null && live -> colors.primary
                else -> colors.outline
            }
            Box(Modifier.size(7.dp).background(mark, CircleShape))
            Text(name, color = if (failed) colors.error else colors.onSurface, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1)
            Text(if (open) "" else summary, Modifier.weight(1f), color = colors.onSurfaceVariant, fontSize = 12.5.sp,
                fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.Ellipsis)
            output?.seconds?.let { Text(shortDuration(it), color = colors.onSurfaceVariant, fontSize = 12.sp) }
        }
        if (open) Column(Modifier.padding(start = 18.dp, top = 2.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (step is Call) {
                for ((field, value) in step.fields()) {
                    if (field.isNotEmpty()) Text(field, color = colors.onSurfaceVariant, fontSize = 12.sp)
                    SelectionContainer { CodeBlock(value) }
                }
                if (step.cut) ReadMore { more(step.entry) }
            }
            if (output != null) {
                if (step is Call) Text(if (failed) "Error" else "Result", color = if (failed) colors.error else colors.onSurfaceVariant, fontSize = 12.sp)
                SelectionContainer { CodeBlock(output.text) }
                if (output.message.optBoolean("truncated")) ReadMore { more(output.message) }
            }
        }
    }
}
