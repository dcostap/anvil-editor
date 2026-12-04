package io.github.dcostap.anvil

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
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
fun ConversationScreen(link: MachineLink, project: Project, terminal: Terminal, back: () -> Unit, files: () -> Unit,
    incoming: Shared? = null, took: () -> Unit = {}) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    var instance by remember { mutableStateOf("") }
    val messages = remember { mutableStateListOf<JSONObject>() }
    var loaded by remember { mutableStateOf(false) }
    var partial by remember { mutableStateOf("") }
    var working by remember { mutableStateOf(false) }
    var older by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    var readError by remember { mutableStateOf<String?>(null) }
    var actionError by remember { mutableStateOf<String?>(null) }
    var stopping by remember { mutableStateOf(false) }
    val conversation = terminal.id to instance
    val outbox = link.outbox(conversation)
    var revision by remember { mutableIntStateOf(0) }
    val list = rememberLazyListState()
    val online = link.state == LinkState.Online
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
    // A lost connection is no error here: the header says that the link connects again.
    fun problem(e: Exception) = if (e is MachineError && (e.code == "offline" || e.code == "disconnected")) null
        else e.message ?: "Cannot read the conversation"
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
        catch (e: Exception) { actionError = problem(e) }
    }
    suspend fun loadOlder() {
        if (older.isEmpty() || loading) return
        loading = true
        try {
            val result = page("before", older)
            messages.addAll(0, entries(result)); older = result.optString("next_before")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = problem(e) }
        finally { loading = false }
    }
    val shown by remember { derivedStateOf { blocks(messages.toList()) } }
    // An entry with tool calls shows as several blocks. "Read more" goes under its last text.
    val lastParts by remember { derivedStateOf { shown.filterIsInstance<Prose>().associate { it.message.optString("id") to it.key } } }
    // While Pi works, its newest text does not end the turn yet.
    val unfinished by remember { derivedStateOf {
        shown.lastOrNull { it is Prose && (it.role == "assistant" || it.role == "user") }?.takeIf { (it as Prose).role == "assistant" }?.key
    } }
    LaunchedEffect(online, revision) {
        while (online) {
            try {
                val last = messages.lastOrNull()?.getString("id")
                val result = if (last == null) page() else page("after", last)
                if (instance.isEmpty()) instance = result.getString("instance")
                if (last == null) older = result.optString("next_before")
                // A page can repeat an entry that the list has, for example after a retry.
                val known = messages.mapTo(HashSet()) { it.optString("id") }
                val added = entries(result).filter { known.add(it.optString("id")) }
                messages.addAll(added)
                link.seen(terminal.id to instance, added.filter { it.optString("role") == "user" }.map { it.optString("text") to entrySeconds(it) })
                partial = result.optJSONObject("partial_message")?.optString("text").orEmpty()
                working = result.optBoolean("active_turn")
                if (!working) stopping = false
                loaded = true
                readError = null
                if (result.has("next_after")) continue
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { readError = problem(e) }
            delay(1500)
        }
    }
    // The list follows the newest message while it shows the bottom. A scroll up stops that until the user returns.
    var follow by remember { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress }.collect { scrolling ->
            if (!scrolling) follow = list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 120
        }
    }
    val newest = listOf(shown.lastOrNull()?.key, outbox.size, partial.isNotBlank(), working, connecting)
    LaunchedEffect(newest) { if (follow) list.requestScrollToItem(0) }
    // Earlier messages load when the top of the conversation comes into view.
    val atTop by remember { derivedStateOf {
        val info = list.layoutInfo
        info.totalItemsCount > 0 && (info.visibleItemsInfo.lastOrNull()?.index ?: 0) >= info.totalItemsCount - 2
    } }
    LaunchedEffect(atTop, older) { if (atTop) loadOlder() }
    val atBottom by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 200 } }
    fun toBottom() { follow = true; scope.launch { list.animateScrollToItem(0) } }
    // Text and files that another app shared go into the draft once Pi's conversation is known.
    LaunchedEffect(incoming, instance) {
        if (incoming == null || instance.isEmpty()) return@LaunchedEffect
        if (incoming.text.isNotBlank()) link.edit(conversation, listOf(link.draft(conversation), incoming.text).filter { it.isNotBlank() }.joinToString("\n\n"))
        incoming.attachments.forEach { link.attach(conversation, it) }
        took()
    }
    var attaching by remember { mutableStateOf(false) }
    // The photo in the editor, and what Done does with the result.
    var editing by remember { mutableStateOf<Pair<android.graphics.Bitmap, (android.graphics.Bitmap) -> Unit>?>(null) }
    fun add(uris: List<Uri>) = scope.launch {
        for (uri in uris) try { link.attach(conversation, context.attachment(uri)) }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { actionError = e.message ?: "Cannot read the file" }
    }
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) { add(it) }
    val documents = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { add(it) }
    var shot by rememberSaveable { mutableStateOf<Uri?>(null) }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { taken ->
        val uri = shot ?: return@rememberLauncherForActivityResult
        if (!taken) return@rememberLauncherForActivityResult
        scope.launch {
            val bitmap = withContext(Dispatchers.IO) { context.decode(uri) }
            if (bitmap == null) { actionError = "Cannot read the photo"; return@launch }
            val name = "photo-" + java.text.SimpleDateFormat("yyyyMMdd-HHmmss", java.util.Locale.ROOT).format(java.util.Date()) + ".jpg"
            editing = bitmap to { edited -> link.attach(conversation, Attachment(java.util.UUID.randomUUID().toString(), name, "image/jpeg", encode(edited, false))) }
        }
    }
    fun takePhoto() {
        val folder = java.io.File(context.cacheDir, "camera").apply { mkdirs() }
        folder.listFiles()?.forEach { it.delete() }
        val uri = FileProvider.getUriForFile(context, context.packageName + ".files", java.io.File(folder, "photo-${System.currentTimeMillis()}.jpg"))
        shot = uri
        try { camera.launch(uri) } catch (_: android.content.ActivityNotFoundException) { actionError = "This phone has no camera app" }
    }
    // A tap on a staged photo edits it in place.
    fun open(file: Attachment) {
        val bitmap = decode(file.bytes) ?: return
        editing = bitmap to { edited ->
            val png = file.mime == "image/png"
            link.replace(conversation, file.id, Attachment(java.util.UUID.randomUUID().toString(), file.name, file.mime, encode(edited, png)))
        }
    }
    Scaffold(containerColor = colors.background, topBar = { TopAppBar(title = { Column {
        Text(terminal.displayTitle, fontSize = 17.sp, fontWeight = FontWeight.Medium, letterSpacing = (-0.2).sp,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(project.name, color = colors.onSurfaceVariant, fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            LinkNote(link.state)
        }
    } }, navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
        colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background),
        actions = { IconButton(onClick = files) { Icon(painterResource(R.drawable.ic_folder), "Files") } }) }) { padding ->
        Column(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding()
            .clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)).background(colors.surface)) {
            Box(Modifier.fillMaxWidth().weight(1f)) {
                LazyColumn(Modifier.fillMaxSize().fadeTop(), list, reverseLayout = true,
                    verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.Bottom),
                    contentPadding = PaddingValues(start = 18.dp, end = 18.dp, top = 20.dp, bottom = 12.dp)) {
                    items(outbox.asReversed(), key = { "out:" + it.id }) { message ->
                        OutgoingRow(message, working, listMotion(), retry = { link.retry(conversation, message.id); toBottom() },
                            takeBack = { link.takeBack(conversation, message.id) })
                    }
                    if (connecting && messages.isEmpty()) item(key = "connecting") { Shimmering("Connecting to Pi", listMotion()) }
                    else if (!loaded && readError == null) item(key = "loading") { ConversationSkeleton(listMotion()) }
                    if (working && partial.isBlank()) item(key = "working") {
                        Shimmering(if (stopping) "Stopping" else "Working", listMotion())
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
                    if (loading) item(key = "older") {
                        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        }
                    }
                }
                androidx.compose.animation.AnimatedVisibility(!atBottom, Modifier.align(Alignment.BottomEnd).padding(12.dp),
                    enter = fadeIn() + scaleIn(initialScale = 0.8f), exit = fadeOut() + scaleOut(targetScale = 0.8f)) {
                    FilledTonalIconButton(onClick = ::toBottom, Modifier.size(40.dp)) {
                        Icon(painterResource(R.drawable.ic_send), "Newest messages", Modifier.rotate(180f))
                    }
                }
            }
            val notice = actionError ?: readError?.takeUnless { connecting }
            AnimatedVisibility(notice != null, enter = expandVertically(tween(200)) + fadeIn(tween(200)),
                exit = shrinkVertically(tween(160)) + fadeOut(tween(120))) {
                var last by remember { mutableStateOf("") }
                if (notice != null) last = notice
                Notice(last, Modifier.padding(start = 12.dp, end = 12.dp, top = 6.dp),
                    action = if (readError != null && actionError == null) "Reload" to {
                        messages.clear(); older = ""; partial = ""; loaded = false; readError = null; revision++
                    } else "Dismiss" to { actionError = null })
            }
            Composer(link.draft(conversation), link.attachments(conversation), ready = instance.isNotEmpty(), connecting = connecting,
                working = working, stopping = stopping, canStop = link.level == "full" && online,
                canAttach = "files.put_temp" in link.features || link.features.isEmpty(), edit = { link.edit(conversation, it) },
                attach = { attaching = true }, open = ::open, remove = { link.replace(conversation, it.id, null) },
                send = { actionError = null; link.send(project.path, conversation); toBottom() },
                stop = {
                    stopping = true
                    scope.launch {
                        try { link.interrupt(project.path, terminal.id, instance) }
                        catch (e: CancellationException) { throw e }
                        catch (e: Exception) { stopping = false; actionError = problem(e) ?: "Pi did not stop" }
                    }
                })
        }
    }
    if (attaching) AttachSheet({ attaching = false }, camera = ::takePhoto,
        photos = { photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
        files = { documents.launch(arrayOf("*/*")) })
    editing?.let { (bitmap, done) ->
        BackHandler { editing = null }
        ImageEditor(bitmap, done = { done(it); editing = null }, cancel = { editing = null })
    }
}

// The time of a transcript entry in Unix seconds, or 0.
private fun entrySeconds(message: JSONObject) =
    try { Instant.parse(message.optString("timestamp")).epochSecond } catch (_: Exception) { 0L }

// "Reconnecting" while the link connects again, "Offline" while the Machine cannot be reached. Nothing when online.
@Composable
fun LinkNote(state: LinkState) {
    val colors = MaterialTheme.colorScheme
    AnimatedContent(state, transitionSpec = { fadeIn(tween(200)) togetherWith fadeOut(tween(120)) }, label = "link") { shown ->
        when (shown) {
            LinkState.Online -> Spacer(Modifier)
            LinkState.Connecting -> Text("· Reconnecting", style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)),
                fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1)
            is LinkState.Offline -> Text("· Offline", color = colors.error, fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1)
        }
    }
}

@Composable
private fun Shimmering(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier, style = LocalTextStyle.current.copy(brush = shimmer(MaterialTheme.colorScheme.onSurfaceVariant)), fontSize = 14.sp)
}

// Grey bars in the shape of a short exchange, until the first page of the transcript arrives.
@Composable
private fun ConversationSkeleton(modifier: Modifier = Modifier) {
    val bar = Modifier.background(MaterialTheme.colorScheme.onSurface.copy(alpha = placeholderAlpha()), RoundedCornerShape(6.dp))
    Column(modifier.fillMaxWidth().semantics { contentDescription = "Loading the conversation" },
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Box(Modifier.align(Alignment.End).fillMaxWidth(0.55f).height(40.dp).then(bar))
        Box(Modifier.fillMaxWidth(0.9f).height(14.dp).then(bar))
        Box(Modifier.fillMaxWidth(0.75f).height(14.dp).then(bar))
        Box(Modifier.fillMaxWidth(0.4f).height(14.dp).then(bar))
    }
}

// A problem that the user can act on, in a soft box above the composer.
@Composable
fun Notice(text: String, modifier: Modifier = Modifier, action: Pair<String, () -> Unit>? = null) {
    val colors = MaterialTheme.colorScheme
    Row(modifier.fillMaxWidth().background(colors.errorContainer.copy(alpha = 0.55f), RoundedCornerShape(14.dp))
        .padding(start = 14.dp, end = 4.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(17.dp), tint = colors.error)
        Text(text, Modifier.weight(1f).padding(vertical = 8.dp), color = colors.onErrorContainer, fontSize = 13.sp, lineHeight = 18.sp)
        action?.let { (label, act) -> TextButton(onClick = act) { Text(label, fontSize = 13.sp) } }
    }
}

// A message that this phone sent and Pi's transcript does not show yet. It shows where it will appear, at the
// bottom, with its delivery under it.
@Composable
private fun OutgoingRow(message: Outgoing, working: Boolean, modifier: Modifier, retry: () -> Unit, takeBack: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val problem = message.state == Delivery.Failed || message.state == Delivery.Unconfirmed
    val pending = message.state == Delivery.Waiting || message.state == Delivery.Sending
    val fade by animateFloatAsState(if (pending) 0.6f else 1f, tween(200), label = "pending")
    val edge by animateColorAsState(if (problem) colors.error.copy(alpha = 0.6f) else Color.Transparent, tween(200), label = "edge")
    Column(modifier.fillMaxWidth(), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (message.attachments.isNotEmpty()) Row(Modifier.padding(start = 48.dp).alpha(fade).horizontalScroll(rememberScrollState(), reverseScrolling = true),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End)) {
            for (file in message.attachments) key(file.id) {
                if (file.image) {
                    val thumbnail = remember(file) { decode(file.bytes)?.asImageBitmap() }
                    thumbnail?.let { Image(it, file.name, Modifier.size(96.dp).clip(RoundedCornerShape(16.dp)).border(1.dp, edge, RoundedCornerShape(16.dp)),
                        contentScale = ContentScale.Crop) }
                } else FileChip(file.name, Modifier.height(48.dp).widthIn(max = 220.dp))
            }
        }
        if (message.text.isNotBlank()) Text(message.text, Modifier.padding(start = 48.dp).alpha(fade).clip(RoundedCornerShape(20.dp))
            .background(colors.surfaceContainerHigh).border(1.dp, edge, RoundedCornerShape(20.dp))
            .padding(horizontal = 16.dp, vertical = 11.dp))
        AnimatedContent(message.state to message.error, transitionSpec = { fadeIn(tween(160)) togetherWith fadeOut(tween(100)) },
            label = "delivery") { (state, error) ->
            Row(horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically) {
                val note = Modifier.padding(end = 4.dp)
                when (state) {
                    Delivery.Waiting -> Text("Waiting for the connection", note, style = LocalTextStyle.current.copy(
                        brush = shimmer(colors.onSurfaceVariant)), fontSize = 12.sp)
                    Delivery.Sending -> Text("Sending", note, style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 12.sp)
                    Delivery.Sent -> Text(if (working) "Queued for Pi" else "Sent", note, color = colors.onSurfaceVariant, fontSize = 12.sp)
                    Delivery.Failed, Delivery.Unconfirmed -> {
                        Text(if (state == Delivery.Failed) error ?: "Not sent" else "Delivery not confirmed",
                            Modifier.weight(1f, fill = false), color = colors.error, fontSize = 12.sp, lineHeight = 16.sp,
                            textAlign = TextAlign.End)
                        TextButton(onClick = takeBack, contentPadding = PaddingValues(horizontal = 8.dp)) { Text("Edit", fontSize = 12.5.sp) }
                        TextButton(onClick = retry, contentPadding = PaddingValues(horizontal = 8.dp)) { Text("Retry", fontSize = 12.5.sp) }
                    }
                }
            }
        }
    }
}

// The newest messages scroll out under a soft edge, not a hard cut at the sheet's corners.
private fun Modifier.fadeTop() = graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
    drawContent()
    drawRect(Brush.verticalGradient(0f to Color.Transparent, 24.dp.toPx() / size.height to Color.Black), blendMode = BlendMode.DstIn)
}

/// The draft, its attachments and one round button. With text or files, the button sends; the message steers Pi when
// Pi works. Without them, while Pi works, the button stops Pi. The plus button adds photos and files.
@Composable
private fun Composer(draft: String, attachments: List<Attachment>, ready: Boolean, connecting: Boolean, working: Boolean,
    stopping: Boolean, canStop: Boolean, canAttach: Boolean, edit: (String) -> Unit, attach: () -> Unit, open: (Attachment) -> Unit,
    remove: (Attachment) -> Unit, send: () -> Unit, stop: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val canSend = ready && (draft.isNotBlank() || attachments.isNotEmpty())
    val stops = working && !canSend && canStop
    Column(Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = 8.dp, bottom = 10.dp)
        .background(colors.surfaceContainer, RoundedCornerShape(26.dp)).animateContentSize(tween(180))) {
        if (attachments.isNotEmpty()) Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())
            .padding(start = 12.dp, end = 12.dp, top = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (file in attachments) key(file.id) { AttachmentTile(file, { open(file) }) { remove(file) } }
        }
        Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 6.dp), verticalAlignment = Alignment.Bottom) {
            if (canAttach) IconButton(onClick = attach, Modifier.padding(bottom = 8.dp).size(40.dp), enabled = ready) {
                Icon(painterResource(R.drawable.ic_plus), "Attach", Modifier.size(22.dp), tint = colors.onSurfaceVariant)
            }
            TextField(draft, edit, Modifier.weight(1f), readOnly = !ready, maxLines = 6,
                placeholder = { Text(if (connecting) "Pi is starting" else "Message Pi", color = colors.onSurfaceVariant) },
                colors = TextFieldDefaults.colors(
                    focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent,
                    disabledContainerColor = Color.Transparent, focusedIndicatorColor = Color.Transparent,
                    unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent))
            val active = canSend || stops
            val fill by animateColorAsState(if (active) colors.primary else colors.onSurface.copy(alpha = 0.08f), tween(160), label = "fill")
            val ink by animateColorAsState(if (active) colors.onPrimary else colors.onSurface.copy(alpha = 0.38f), tween(160), label = "ink")
            Box(Modifier.padding(bottom = 8.dp).size(40.dp).clip(CircleShape).background(fill)
                .then(if (active) Modifier.press(CircleShape) { if (stops) { if (!stopping) stop() } else send() } else Modifier)
                .semantics { contentDescription = if (stops) "Stop" else "Send" }, contentAlignment = Alignment.Center) {
                AnimatedContent(stops, transitionSpec = {
                    (fadeIn(tween(150)) + scaleIn(tween(150), initialScale = 0.7f)) togetherWith fadeOut(tween(100))
                }, label = "button") { stopButton ->
                    if (stopButton && stopping) CircularProgressIndicator(Modifier.size(18.dp), color = ink, strokeWidth = 2.dp)
                    else if (stopButton) Box(Modifier.size(12.dp).background(ink, RoundedCornerShape(2.5.dp)))
                    else Icon(painterResource(R.drawable.ic_send), null, Modifier.size(20.dp), tint = ink)
                }
            }
        }
    }
}

// A photo as a thumbnail, another file as its name. The small cross removes it; a tap on a photo edits it.
@Composable
private fun AttachmentTile(file: Attachment, open: () -> Unit, remove: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Box {
        if (file.image) {
            val thumbnail = remember(file) { decode(file.bytes)?.asImageBitmap() }
            Box(Modifier.size(64.dp).clip(RoundedCornerShape(14.dp)).background(colors.surfaceContainerHighest)
                .press(RoundedCornerShape(14.dp), onClick = open).semantics { contentDescription = file.name }) {
                thumbnail?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
            }
        } else FileChip(file.name, Modifier.height(64.dp).widthIn(max = 200.dp))
        Box(Modifier.align(Alignment.TopEnd).padding(3.dp).size(22.dp).clip(CircleShape).background(colors.inverseSurface.copy(alpha = 0.75f))
            .press(CircleShape, onClick = remove).semantics { contentDescription = "Remove ${file.name}" }, contentAlignment = Alignment.Center) {
            Icon(painterResource(R.drawable.ic_close), null, Modifier.size(12.dp), tint = colors.inverseOnSurface)
        }
    }
}

// A file's name with a file mark, in a soft box.
@Composable
fun FileChip(name: String, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    Row(modifier.clip(RoundedCornerShape(14.dp)).background(colors.surfaceContainerHighest).padding(start = 12.dp, end = 28.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Icon(painterResource(R.drawable.ic_file), null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
        Text(name, fontSize = 13.sp, lineHeight = 17.sp, maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
    }
}

// Camera, Photos and Files, as three large buttons.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AttachSheet(dismiss: () -> Unit, camera: () -> Unit, photos: () -> Unit, files: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    ModalBottomSheet(onDismissRequest = dismiss, containerColor = colors.surface) {
        Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 28.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            for ((label, icon, act) in listOf(Triple("Camera", R.drawable.ic_camera, camera), Triple("Photos", R.drawable.ic_image, photos),
                Triple("Files", R.drawable.ic_file, files))) {
                Column(Modifier.weight(1f).clip(RoundedCornerShape(18.dp)).background(colors.surfaceContainer)
                    .press(RoundedCornerShape(18.dp)) { dismiss(); act() }.padding(vertical = 18.dp),
                    horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Icon(painterResource(icon), null, Modifier.size(26.dp), tint = colors.primary)
                    Text(label, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                }
            }
        }
    }
}

@Composable
private fun ReadMore(load: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    TextButton(enabled = !busy, onClick = { busy = true; scope.launch { try { load() } finally { busy = false } } },
        contentPadding = PaddingValues(horizontal = 0.dp)) { Text(if (busy) "Loading" else "Read more", fontSize = 13.sp) }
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

// A message from this phone, or a paste on the desktop, names each file by its path in the Machine's paste folder
// (`files.put_temp`). Returns the text without those lines, and the file names.
private val PASTE = Regex("""^"?(?:[A-Za-z]:)?[\\/].*[\\/]anvil-pastes[\\/][^\\/]+[\\/]([^\\/"]+)"?$""")

private fun splitAttachments(text: String): Pair<String, List<String>> {
    val names = mutableListOf<String>()
    val kept = text.lines().filter { line -> PASTE.find(line.trim())?.let { names += it.groupValues[1] } == null }
    return kept.joinToString("\n").trim() to names
}

// "subagent-updates" shows as "Subagent updates".
private fun label(type: String) = type.replace('-', ' ').replace('_', ' ').replaceFirstChar { it.uppercase() }

@Composable
private fun ProseRow(block: Prose, more: (suspend () -> Unit)?) {
    val colors = MaterialTheme.colorScheme
    when (block.role) {
        "user" -> Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val (text, files) = remember(block.text) { splitAttachments(block.text) }
            for (name in files) FileChip(name, Modifier.padding(start = 48.dp).height(44.dp).widthIn(max = 240.dp))
            if (text.isNotEmpty()) SelectionContainer { Text(text, Modifier.padding(start = 48.dp).background(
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
                    if (open) { SelectionContainer { MessageText(block.text.trim()) }; more?.let { ReadMore(it) } }
                    else Text(remember(block.text, colors) { renderMarkdown(block.text.take(400), colors).text.oneLine() },
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

// A group of tool calls sits in a soft box, apart from Pi's text. Folded, it is one line, as "3 tool calls · 1m 20s".
// Open, each call is one row: a mark, its name, its first text argument and its time. A tap on a call shows its
// arguments and its result.
@Composable
private fun ActivityRow(activity: Activity, live: Boolean, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(colors.surfaceContainerLow)
        .border(1.dp, colors.outlineVariant.copy(alpha = 0.6f), RoundedCornerShape(14.dp))
        .animateContentSize(spring(stiffness = Spring.StiffnessMediumLow))) {
        Row(Modifier.fillMaxWidth().press { open = !open }.padding(horizontal = 12.dp, vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(R.drawable.ic_tool), null, Modifier.size(15.dp), tint = colors.onSurfaceVariant)
            val count = if (activity.calls > 0) activity.calls else activity.steps.size
            val noun = if (activity.calls > 0) "tool call" else "tool result"
            Text("$count $noun" + (if (count == 1) "" else "s") + (activity.seconds?.takeIf { it > 0 }?.let { " · ${duration(it)}" } ?: ""),
                color = colors.onSurfaceVariant, fontSize = 13.sp)
            if (activity.failed > 0) Text("· ${activity.failed} failed", color = colors.error, fontSize = 13.sp)
            Spacer(Modifier.weight(1f))
            Chevron(!open, Modifier.size(15.dp))
        }
        val steps = if (open) activity.steps else if (live) listOfNotNull(activity.steps.lastOrNull()) else emptyList()
        if (steps.isNotEmpty()) Column(Modifier.padding(start = 6.dp, end = 6.dp, bottom = 6.dp)) {
            for (step in steps) key(step.key) { StepRow(step, live = live && step === activity.steps.last(), more) }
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
        Row(Modifier.fillMaxWidth().press(RoundedCornerShape(8.dp)) { open = !open }.padding(vertical = 7.dp, horizontal = 6.dp),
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
        if (open) Column(Modifier.padding(start = 22.dp, end = 4.dp, top = 2.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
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
