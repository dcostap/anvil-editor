package io.github.dcostap.anvil

import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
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
                if (partial.isNotBlank()) item(key = "partial") { Text(partial, listMotion()) }
                items(messages.asReversed(), key = { it.getString("id") }) { message ->
                    val role = message.getString("role")
                    val text = message.optString("text")
                    var expanded by remember { mutableStateOf(false) }
                    Column(listMotion()) {
                        when (role) {
                            "user" -> Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
                                SelectionContainer { Text(text, Modifier.padding(start = 32.dp).background(
                                    MaterialTheme.colorScheme.surfaceContainer, RoundedCornerShape(18.dp)).padding(14.dp)) }
                            }
                            "toolResult" -> Column(Modifier.animateContentSize(spring(stiffness = Spring.StiffnessMediumLow))) {
                                Row(Modifier.fillMaxWidth().press(RoundedCornerShape(8.dp)) { expanded = !expanded }.padding(vertical = 10.dp),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Chevron(!expanded, Modifier.size(15.dp))
                                    Text(message.optString("tool_name") + (if (message.optBoolean("is_error")) " · Failed" else ""),
                                        color = if (message.optBoolean("is_error")) colors.error else colors.onSurfaceVariant, fontSize = 14.sp)
                                }
                                if (expanded) SelectionContainer { Text(text, fontFamily = FontFamily.Monospace) }
                            }
                            "assistant" -> SelectionContainer { Text(remember(text, markdown) { markdown.message(text) }) }
                            else -> SelectionContainer { Text(text, style = MaterialTheme.typography.bodySmall) }
                        }
                        if (message.optBoolean("truncated") && (role != "toolResult" || expanded)) {
                            var busy by remember { mutableStateOf(false) }
                            TextButton(enabled = !busy, onClick = {
                                busy = true
                                scope.launch {
                                    try {
                                        val id = message.getString("id")
                                        val offset = message.optInt("next_offset", 0)
                                        val args = target().put("project", project.path).put("format", "json").put("include_tools", true)
                                            .put("entry_id", id).put("offset", offset).put("max_chars", 32000)
                                        val part = entries(JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8))).single()
                                        if (offset > 0) part.put("text", text + part.getString("text"))
                                        val index = messages.indexOf(message)
                                        if (index >= 0) messages[index] = part
                                    } catch (e: CancellationException) { throw e }
                                    catch (e: Exception) { actionError = e.message }
                                    finally { busy = false }
                                }
                            }) { Text("Read more") }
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
