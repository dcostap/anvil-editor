package io.github.dcostap.anvil

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.content.MediaType
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.content.hasMediaType
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.layout
import androidx.compose.ui.draw.clipToBounds
import kotlin.math.roundToInt
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.draw.shadow
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.window.PopupProperties
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.BlurEffect
import androidx.compose.ui.graphics.TileMode
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.draw.drawBehind
import android.os.Build
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.filterNotNull
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConversationScreen(link: MachineLink, project: Project, terminal: Terminal, back: () -> Unit,
    incoming: Shared? = null, took: () -> Unit = {}, browse: (path: String, folder: Boolean) -> Unit = { _, _ -> },
    actions: @Composable RowScope.() -> Unit = {}) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val chat = remember(link, terminal.id) { link.chat(terminal.id) }
    var instance by chat::instance
    val messages = chat.messages
    var loaded by chat::loaded
    var partial by chat::partial
    var working by chat::working
    var older by chat::older
    var loading by remember { mutableStateOf(false) }
    var readError by remember { mutableStateOf<String?>(null) }
    var actionError by remember { mutableStateOf<String?>(null) }
    var stopping by remember { mutableStateOf(false) }
    var piContext by chat::piContext
    var contextOpen by remember { mutableStateOf(false) }
    var failureSeen by chat::failureSeen
    var jobs by remember { mutableStateOf(emptyList<BackgroundCommand>()) }
    var inspecting by remember { mutableStateOf<String?>(null) }
    // The next prompt that a Pi extension predicts. Without such an extension, it stays empty.
    var suggestion by remember { mutableStateOf("") }
    val conversation = terminal.id to instance
    val outbox = link.outbox(conversation)
    var revision by remember { mutableIntStateOf(0) }
    val list = chat.list
    val online = link.state == LinkState.Online
    // A Pi that this phone just started needs a few seconds to connect. Until then, a failed read is no error yet.
    // Another session shows the loading skeleton until its first page arrives.
    var patient by remember { mutableStateOf(terminal.starting) }
    LaunchedEffect(Unit) { delay(45_000); patient = false }
    val connecting = instance.isEmpty() && patient
    fun target() = JSONObject().put("terminal", terminal.id).also { if (instance.isNotEmpty()) it.put("instance", instance) }
    // A Machine with `pi.image` names the images of each entry. An older one refuses the option.
    fun reading() = target().put("project", project.path).put("format", "json").put("include_tools", true)
        .also { if ("pi.image" in link.features) it.put("images", true) }
    suspend fun page(cursor: String? = null, value: String = ""): JSONObject {
        val args = reading()
            .put("limit", 24).put("include_partial", cursor != "before").put("max_chars", 32000).put("tool_chars", 4000)
        if (cursor != null) args.put(cursor, value)
        if (cursor != "before" && "pi.background" in link.features) args.put("background", inspecting.orEmpty())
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
            val args = reading().put("entry_id", message.getString("id")).put("offset", offset).put("max_chars", 32000)
            val part = entries(JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8))).single()
            if (offset > 0) part.put("text", text + part.getString("text"))
            // A single entry has no call IDs. Keep the ones from its page.
            message.optJSONArray("tool_call_ids")?.let { part.put("tool_call_ids", it) }
            val index = messages.indexOf(message)
            if (index >= 0) messages[index] = part
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = problem(e) }
    }
    // Sent messages that these entries show leave the outbox.
    fun settle(added: List<JSONObject>) = link.seen(terminal.id to instance,
        added.filter { it.optString("role") == "user" }.map { it.optString("text") to entrySeconds(it) })
    // A sent message can be older than the first page, for example after Pi wrote many entries while the user was
    // away. A search of the transcript finds it.
    suspend fun findSent() {
        for (message in link.outbox(terminal.id to instance)) {
            if (message.state != Delivery.Sent && message.state != Delivery.Unconfirmed) continue
            val words = comparable(message.sent).lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }?.take(200) ?: continue
            try {
                val found = link.call("agent_transcript", reading().put("query", words).put("limit", 1).put("max_chars", 32000))
                settle(entries(JSONObject(found.bytes.toString(Charsets.UTF_8))))
            } catch (e: CancellationException) { throw e } catch (_: Exception) {}
        }
    }
    suspend fun loadOlder() {
        if (older.isEmpty() || loading) return
        loading = true
        val reading = instance
        try {
            val result = page("before", older)
            // Pi started another conversation while the page loaded.
            if (instance != reading) return
            val added = entries(result)
            messages.addAll(0, added); older = result.optString("next_before")
            settle(added)
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { actionError = problem(e) }
        finally { loading = false }
    }
    val shown by remember { derivedStateOf { blocks(messages.toList()) } }
    LaunchedEffect(online, revision) {
        jobs = emptyList()
        inspecting = null
        suggestion = ""
        link.awaitDrafts()
        while (online) {
            try {
                val last = messages.lastOrNull()?.getString("id")
                val result = if (last == null) page() else page("after", last)
                if (instance.isEmpty()) result.getString("instance").let { link.adopt(terminal.id, it); instance = it }
                if (last == null) older = result.optString("next_before")
                // A page can repeat an entry that the list has, for example after a retry.
                val fresh = entries(result)
                val known = if (fresh.isEmpty()) HashSet() else messages.mapTo(HashSet()) { it.optString("id") }
                val added = fresh.filter { known.add(it.optString("id")) }
                messages.addAll(added)
                settle(added)
                if (last == null && older.isNotEmpty()) findSent()
                partial = result.optJSONObject("partial_message")?.optString("text").orEmpty()
                working = result.optBoolean("active_turn")
                jobs = result.backgroundCommands()
                suggestion = result.optString("prompt_suggestion")
                if (jobs.none { it.id == inspecting }) inspecting = null
                PiContext.from(result.optJSONObject("context"))?.let { now ->
                    if (failureSeen != null && now.errorTime > failureSeen!! && now.error != null) actionError = now.error
                    failureSeen = maxOf(failureSeen ?: 0L, now.errorTime)
                    piContext = now
                }
                if (!working) stopping = false
                loaded = true
                readError = null
                if (result.has("next_after")) continue
            } catch (e: CancellationException) { throw e }
            catch (e: MachineError) {
                jobs = emptyList(); inspecting = null; suggestion = ""
                // Pi started another conversation in this Terminal. Show the new one.
                if (e.code != "replaced") readError = problem(e)
                else {
                    messages.clear(); older = ""; partial = ""; loaded = false; readError = null
                    working = false; stopping = false; chat.setup = null; piContext = null; failureSeen = null
                    instance = ""; continue
                }
            }
            catch (e: Exception) { readError = problem(e) }
            delay(1500)
        }
    }
    // The list follows the newest message while it shows the bottom. A scroll up stops that at once, and until the
    // user returns. New content never moves the list while the user scrolls it.
    var follow by remember { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress }.collect { scrolling ->
            if (!scrolling) follow = list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 120
        }
    }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress && (list.firstVisibleItemIndex > 0 || list.firstVisibleItemScrollOffset >= 120) }
            .collect { away -> if (away) follow = false }
    }
    val newest = listOf(shown.lastOrNull()?.key, outbox.size, partial.isNotBlank(), working, connecting)
    LaunchedEffect(newest) { if (follow && !list.isScrollInProgress) list.requestScrollToItem(0) }
    // Earlier messages load when the top of the conversation comes into view.
    val atTop by remember { derivedStateOf {
        val info = list.layoutInfo
        info.totalItemsCount > 0 && (info.visibleItemsInfo.lastOrNull()?.index ?: 0) >= info.totalItemsCount - 2
    } }
    // A load runs to its end. The Machine cannot cancel a read, so a load that restarted each time the list moved would
    // leave many reads open there.
    LaunchedEffect(Unit) { snapshotFlow { older.takeIf { atTop } }.filterNotNull().collect { loadOlder() } }
    val atBottom by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 200 } }
    fun toBottom() { follow = true; scope.launch { list.animateScrollToItem(0) } }
    // Text and files that another app shared go into the draft.
    LaunchedEffect(incoming) {
        if (incoming == null) return@LaunchedEffect
        if (incoming.text.isNotBlank()) link.edit(terminal.id, listOf(link.draft(terminal.id), incoming.text).filter { it.isNotBlank() }.joinToString("\n\n"))
        incoming.attachments.forEach { link.attach(terminal.id, it) }
        took()
    }
    val afterKeyboard = rememberAfterKeyboard()
    // The photo in the editor, and what Done does with the result.
    var editing by remember { mutableStateOf<Pair<android.graphics.Bitmap, (android.graphics.Bitmap) -> Unit>?>(null) }
    fun add(uris: List<Uri>) = scope.launch {
        for (uri in uris) try { link.attach(terminal.id, context.attachment(uri)) }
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
            editing = bitmap to { edited -> link.attach(terminal.id, Attachment(java.util.UUID.randomUUID().toString(), name, "image/jpeg", encode(edited, false))) }
        }
    }
    fun launchCamera() {
        val folder = java.io.File(context.cacheDir, "camera").apply { mkdirs() }
        folder.listFiles()?.forEach { it.delete() }
        val uri = FileProvider.getUriForFile(context, context.packageName + ".files", java.io.File(folder, "photo-${System.currentTimeMillis()}.jpg"))
        shot = uri
        try { camera.launch(uri) } catch (_: android.content.ActivityNotFoundException) { actionError = "This phone has no camera app" }
    }
    val cameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        if (allowed) launchCamera() else actionError = "Camera access is off"
    }
    fun takePhoto() {
        cameraPermission.launch(android.Manifest.permission.CAMERA)
    }
    // A tap on a staged photo edits it in place.
    fun open(file: Attachment) = scope.launch {
        val bitmap = withContext(Dispatchers.IO) { try { decode(file.readBytes()) } catch (_: java.io.IOException) { null } }
        if (bitmap == null) { actionError = "Cannot read the photo"; return@launch }
        editing = bitmap to { edited ->
            val png = file.mime == "image/png"
            link.replace(terminal.id, file.id, Attachment(java.util.UUID.randomUUID().toString(), file.name, file.mime, encode(edited, png)))
        }
    }
    var viewing by remember { mutableStateOf<ImageBitmap?>(null) }
    fun view(file: Attachment) = scope.launch {
        val image = withContext(Dispatchers.IO) { try { decodeSampled(file.readBytes(), 2048) } catch (_: java.io.IOException) { null } }
        if (image == null) actionError = "Cannot read the photo" else viewing = image
    }
    // Pi's model and thinking level. The newest change in the transcript, from here or the desktop, reads them again.
    var setup by chat::setup
    // The draft, which the link keeps as a text field state, so the keyboard can paste images into it.
    val field = link.field(terminal.id)
    var choosing by remember { mutableStateOf(false) }
    val changed by remember { derivedStateOf { messages.lastOrNull { it.optString("role") == "model" || it.optString("role") == "thinking_level" }?.optString("id") } }
    LaunchedEffect(instance, changed, online) {
        if (instance.isEmpty() || !online || "pi.models" !in link.features) return@LaunchedEffect
        try { setup = PiSetup.from(link.request("pi.models", target().put("project", project.path))) }
        catch (e: CancellationException) { throw e }
        catch (_: Exception) {}
    }
    fun configure(model: PiModel?, thinking: String?) {
        val before = setup ?: return
        val after = before.with(model, thinking)
        setup = after
        scope.launch {
            try {
                val args = target().put("project", project.path)
                if (model != null) args.put("provider", model.provider).put("model", model.id)
                // A new model keeps the level when it supports it. Otherwise Pi fits the level to the model.
                if (thinking != null || after.thinking == before.thinking) args.put("thinking", after.thinking)
                link.request("pi.configure", args)
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { setup = before; actionError = problem(e) ?: "Pi did not change its model" }
        }
    }
    // Compacts with Pi's current model, or with `model` through a Pi extension. The transcript reports the progress.
    fun compact(model: PiModel?) {
        scope.launch {
            try {
                val args = target().put("project", project.path)
                if (model != null) args.put("provider", model.provider).put("model", model.id)
                link.request("pi.compact", args)
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { actionError = problem(e) ?: "Pi did not compact" }
        }
    }
    // The session's tokens and cost, from the overview of the transcript.
    suspend fun usage(): JSONObject? = try {
        val args = target().put("project", project.path).put("format", "json").put("overview", true)
        JSONObject(link.call("agent_transcript", args).bytes.toString(Charsets.UTF_8)).optJSONObject("overview")?.optJSONObject("usage")
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    // A draft whose first word names one of Pi's commands, such as "/compact".
    fun isCommand(text: String): Boolean {
        val first = text.trim().split(Regex("""\s"""), 2)[0]
        return first.startsWith("/") && setup?.commands?.any { "/" + it.name == first } == true
    }
    val compactable = !working && "pi.compact" in link.features
    val commands = setup?.commands.orEmpty().filterNot { it.name == "compact" && piContext != null && "pi.compact" in link.features }
    // Keep an existing draft as the arguments of the selected command.
    fun pick(command: PiCommand) {
        val typed = field.text.toString()
        val rest = if (typed.startsWith("/") && typed.none { it.isWhitespace() }) "" else typed.trim()
        val head = "/${command.name} "
        field.edit { replace(0, length, head + rest); selection = TextRange(head.length) }
    }
    // The images of an entry, which Pi saved for this phone.
    @Composable
    fun EntryImages(message: JSONObject) {
        val names = message.images
        if (names.isEmpty()) return
        Row(Modifier.padding(vertical = 4.dp).horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (name in names) key(name) {
                RemoteImage("${link.record.machine}/pi/$name", "Image", { viewing = it }, online) {
                    link.call("pi.image", JSONObject().put("project", project.path).put("terminal", terminal.id).put("name", name)).bytes
                }
            }
        }
    }
    // The Project paths that a text names. A Machine without `files.locate` gives none. In a Project on another Machine,
    // a path can name a file there, and the same path here would open the wrong file.
    @Composable
    fun linksOf(text: String): List<FileLink> {
        if (project.elsewhere || "files.locate" !in link.features) return emptyList()
        val key = remember(project.path, text) { project.path + "\u0000" + text }
        var links by remember(key) { mutableStateOf(link.located[key]) }
        LaunchedEffect(key, online) {
            if (links != null || !online) return@LaunchedEffect
            try { links = link.locate(project.path, text).also { link.located[key] = it } }
            catch (e: CancellationException) { throw e } catch (_: Exception) {}
        }
        return links.orEmpty()
    }
    val tools = rememberFileTools(link, project.path)
    var tapped by remember { mutableStateOf<FileLink?>(null) }
    fun openLink(found: FileLink) {
        val entry = found.entry
        if (!entry.folder && isImage(entry.name)) scope.launch {
            val image = MachineImages.load("file:${link.record.machine}:${found.path}:${entry.modified}:${entry.size}") {
                link.call("files.read", JSONObject().put("path", found.path)).bytes
            }
            if (image != null) viewing = image else tools.openWith(found.path)
        } else browse(found.path, entry.folder)
    }
    // Image files that Pi's text names, such as a chart that it made. A path without a drive is in the Project.
    @Composable
    fun FileImages(text: String) {
        val paths = remember(text) { imagePaths(text) }
        if (project.elsewhere || paths.isEmpty()) return
        Row(Modifier.padding(top = 8.dp).horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (path in paths) key(path) {
                val full = machinePath(project.path, link.separator, path)
                RemoteImage("${link.record.machine}/file/$full", path, { viewing = it }, online, height = 200.dp, file = true) {
                    link.call("files.read", JSONObject().put("path", full)).bytes
                }
            }
        }
    }
    AppScaffold(toolbar = { TopAppBar(expandedHeight = barHeight(), title = { Column {
        Text(terminal.displayTitle, fontSize = 17.sp, fontWeight = FontWeight.Medium, letterSpacing = (-0.2).sp,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(project.name, color = colors.onSurfaceVariant, fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            LinkNote(link.state)
        }
    } }, navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
        colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background), actions = actions) }) { padding ->
        // The composer floats over the end of the list, which scrolls under it and shows around it.
        var dock by remember { mutableStateOf(0.dp) }
        val density = LocalDensity.current
        Box(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding()
            .clip(screenCorners).background(colors.surface)) {
            Box(Modifier.fillMaxSize()) {
                // Each row keeps 14 dp above it. Tool rows in a run sit close together.
                val gap = Modifier.padding(top = 14.dp)
                val reversed = shown.asReversed()
                val conversationList = remember(list) { ConversationList(list) }
                val behind = rememberGraphicsLayer()
                CompositionLocalProvider(LocalConversationList provides conversationList) {
                LazyColumn(Modifier.fillMaxSize().drawWithContent {
                        behind.record { this@drawWithContent.drawContent() }
                        drawLayer(behind)
                    }.fadeTop(), list, reverseLayout = true,
                    verticalArrangement = Arrangement.Bottom,
                    contentPadding = PaddingValues(start = 18.dp, end = 18.dp, top = 6.dp, bottom = 12.dp + dock)) {
                    val compacting = piContext?.compacting == true
                    items(outbox.asReversed(), key = { "out:" + it.id }) { message ->
                        OutgoingRow(message, working, compacting = compacting, starting = instance.isEmpty(),
                            gap, retry = { link.retry(conversation, message.id); toBottom() },
                            takeBack = { link.takeBack(conversation, message.id) }, view = { view(it) })
                    }
                    if (connecting && messages.isEmpty()) item(key = "connecting") { Shimmering("Connecting to Pi", listMotion().then(gap)) }
                    else if (!loaded && readError == null) item(key = "loading") { ConversationSkeleton(listMotion().then(gap)) }
                    if (working && (compacting || partial.isBlank())) item(key = "working") {
                        val status = when {
                            stopping -> "Stopping"
                            compacting -> "Compacting"
                            else -> "Working"
                        }
                        Shimmering(status, listMotion().then(gap))
                    }
                    if (partial.isNotBlank()) item(key = "partial") { MessageText(partial, listMotion().then(gap)) }
                    itemsIndexed(reversed, key = { _, block -> block.key }) { index, block ->
                        val inRun = block is Step && reversed.getOrNull(index + 1) is Step
                        Column(listMotion().padding(top = if (inRun) 0.dp else if (block is Step) 8.dp else 14.dp)) {
                            when (block) {
                                is Step -> StepRow(block, project.folder, live = index == 0 && working, images = { EntryImages(it) }) { readMore(it) }
                                is Prose -> {
                                    val id = block.message.optString("id")
                                    // Text never folds behind a button: when the cut is in the entry's text, the entry
                                    // loads its next part by itself, until it is whole, and again after a reconnect. A
                                    // capped entry has no offsets, so it reads again from the start. When a cut tool
                                    // call ends the entry, its row has "Read more".
                                    val cut = block.message.optBoolean("truncated")
                                    if (cut && block.endsEntry) LaunchedEffect(id, block.message.optInt("next_offset"), online) {
                                        if (online) readMore(block.message)
                                    }
                                    ProseRow(block, null, images = { EntryImages(it) }, files = { FileImages(it) },
                                        links = { linksOf(it) }, open = { tapped = it })
                                    if (block.endsEntry && (block.role == "user" || block.role == "assistant")) Footer(block, link, !cut)
                                }
                            }
                        }
                    }
                    if (loading) item(key = "older") {
                        Box(gap.fillMaxWidth(), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        }
                    }
                }
                }
                Frost(behind, list, dock)
                androidx.compose.animation.AnimatedVisibility(!atBottom, Modifier.align(Alignment.BottomEnd).padding(end = 12.dp, bottom = 12.dp + dock),
                    enter = fadeIn() + scaleIn(initialScale = 0.8f), exit = fadeOut() + scaleOut(targetScale = 0.8f)) {
                    FilledTonalIconButton(onClick = ::toBottom, Modifier.size(40.dp)) {
                        Icon(painterResource(R.drawable.ic_send), "Newest messages", Modifier.rotate(180f))
                    }
                }
            }
            Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().onSizeChanged { dock = with(density) { it.height.toDp() } }) {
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
            if (jobs.isNotEmpty()) RunningCommands(jobs, inspecting) { inspecting = it }
            Composer(field, link.attachments(terminal.id), commands,
                // Pi keeps the old suggestion until it starts on a sent message.
                suggestion = if (working || outbox.isNotEmpty()) "" else suggestion, connecting = connecting,
                transcribing = link.transcribing, cancelTranscription = link::cancelTranscription,
                transcribe = if (online && link.level == "full" && "audio.transcribe" in link.features)
                    { file -> actionError = null; link.transcribe(Swarm.of(context), terminal.id, file) { actionError = it } } else null,
                working = working, stopping = stopping, canStop = link.level == "full" && online,
                canAttach = "files.put_temp" in link.features || link.features.isEmpty(), chat = link.record.machine to terminal.id, setup = setup, choose = { afterKeyboard { choosing = true } },
                context = piContext, openContext = { afterKeyboard { contextOpen = true } },
                paste = { add(it) }, camera = ::takePhoto,
                photos = { photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
                files = { documents.launch(arrayOf("*/*")) }, open = ::open, remove = { link.replace(terminal.id, it.id, null) },
                pick = ::pick,
                send = {
                    actionError = null
                    link.send(project.path, conversation, isCommand(field.text.toString()))
                    // Show the outbox on the next layout, without a scroll or fade before the user sees Sending.
                    follow = true
                    list.requestScrollToItem(0)
                },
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
    }
    editing?.let { (bitmap, done) ->
        BackHandler { editing = null }
        ImageEditor(bitmap, done = { done(it); editing = null }, cancel = { editing = null })
    }
    if (choosing) setup?.let { ModelSheet(it, dismiss = { choosing = false }, choose = ::configure) }
    if (contextOpen) piContext?.let {
        ContextSheet(it, setup, idle = compactable, usage = ::usage, dismiss = { contextOpen = false }, compact = ::compact)
    }
    viewing?.let { ImageViewer(it) { viewing = null } }
    FileLoading(tools)
    tapped?.let { found ->
        MenuSheet(tools.relative(found.path).ifEmpty { found.path }, { tapped = null }, buildList {
            if (found.entry.folder || opensHere(found.entry)) {
                add(MenuItem("Open", if (found.entry.folder) R.drawable.ic_folder else R.drawable.ic_file) { openLink(found) })
            }
            addAll(tools.items(found.path, found.entry.folder))
        })
    }
}

// A path that Pi wrote, on the Machine. A relative path is in the Project.
private fun machinePath(project: String, separator: String, path: String): String {
    val absolute = Regex("""^[A-Za-z]:[\\/]""").containsMatchIn(path) || path.startsWith("/") || path.startsWith("\\")
    val joined = if (absolute) path else project.trimEnd('\\', '/') + separator + path.removePrefix("./").removePrefix(".\\")
    return if (separator == "\\") joined.replace('/', '\\') else joined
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

// Stays above the composer while the transcript scrolls. A command disappears when the extension stops reporting it.
@Composable
private fun RunningCommands(jobs: List<BackgroundCommand>, inspecting: String?, select: (String?) -> Unit) {
    val colors = MaterialTheme.colorScheme
    androidx.compose.foundation.lazy.LazyRow(contentPadding = PaddingValues(horizontal = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        items(jobs, key = { it.id }) { job ->
            Surface(shape = CircleShape, color = colors.surfaceContainerHigh) {
                Row(Modifier.press(CircleShape) { select(job.id) }.padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    CircularProgressIndicator(Modifier.size(12.dp), colors.primary, strokeWidth = 1.5.dp)
                    Text(job.title, Modifier.widthIn(max = 180.dp), fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(duration(job.seconds), color = colors.onSurfaceVariant, fontSize = 12.sp)
                }
            }
        }
    }
    val job = jobs.firstOrNull { it.id == inspecting } ?: return
    AppSheet({ select(null) }) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(job.title, style = MaterialTheme.typography.titleLarge)
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(job.id, color = colors.primary)
                Text(duration(job.seconds), color = colors.onSurfaceVariant)
            }
            if (job.command == null) LinearProgressIndicator(Modifier.fillMaxWidth()) else {
                SelectionContainer { CodeBlock(job.command) }
                Text(job.cwd, fontSize = 13.sp, color = colors.onSurfaceVariant)
                if (job.preview.isNotBlank()) SelectionContainer { CodeBlock(job.preview) }
            }
        }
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
private fun OutgoingRow(message: Outgoing, working: Boolean, compacting: Boolean, starting: Boolean, modifier: Modifier, retry: () -> Unit, takeBack: () -> Unit,
    view: (Attachment) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val problem = message.state == Delivery.Failed || message.state == Delivery.Unconfirmed
    val pending = message.state == Delivery.Waiting || message.state == Delivery.Sending
    val fade by animateFloatAsState(if (pending) 0.6f else 1f, tween(200), label = "pending")
    val edge by animateColorAsState(if (problem) colors.error.copy(alpha = 0.6f) else Color.Transparent, tween(200), label = "edge")
    Column(modifier.fillMaxWidth(), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        val (sounds, others) = message.attachments.partition { it.audio }
        for (file in sounds) key(file.id) { SentAudio("out:${file.id}", file.name, Modifier.padding(start = 48.dp).alpha(fade)) }
        if (others.isNotEmpty()) Row(Modifier.padding(start = 48.dp).alpha(fade).horizontalScroll(rememberScrollState(), reverseScrolling = true),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End)) {
            for (file in others) key(file.id) {
                if (file.image) {
                    val thumbnail = rememberThumbnail(file)
                    thumbnail?.let { Image(it, file.name, Modifier.size(96.dp).clip(RoundedCornerShape(16.dp)).border(1.dp, edge, RoundedCornerShape(16.dp))
                        .press(RoundedCornerShape(16.dp)) { view(file) }, contentScale = ContentScale.Crop) }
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
                    Delivery.Waiting -> Text(if (starting) "Waiting for Pi" else "Waiting for the connection", note, style = LocalTextStyle.current.copy(
                        brush = shimmer(colors.onSurfaceVariant)), fontSize = 12.sp)
                    Delivery.Sending -> Text("Sending", note, style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 12.sp)
                    Delivery.Sent -> Text(when {
                        compacting -> "Queued until compaction finishes"
                        working -> "Queued for Pi"
                        else -> "Sent"
                    }, note, color = colors.onSurfaceVariant, fontSize = 12.sp)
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

// Ease into the blur over about two lines. Older phones use the same fade with a more opaque tint.
private val FROST_FADE = 44.dp
private val BLURS = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S

@Composable
internal fun BoxScope.Frost(behind: GraphicsLayer, list: LazyListState, dock: Dp) {
    val surface = MaterialTheme.colorScheme.surface
    // The keyboard can resize the list without resizing the strip. The layer size does not notify Compose.
    val listHeight by remember(list) { derivedStateOf { list.layoutInfo.viewportSize.height } }
    val strip = Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(dock + FROST_FADE)
    Box(strip.graphicsLayer {
        compositingStrategy = CompositingStrategy.Offscreen
        // Keep the last line sharp until it starts crossing the gap above the composer.
        alpha = if (list.firstVisibleItemIndex == 0) (list.firstVisibleItemScrollOffset / 20.dp.toPx()).coerceAtMost(1f) else 1f
    }.drawWithCache {
        val mask = Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.14f),
            Color.Black.copy(alpha = 0.5f), Color.Black.copy(alpha = 0.86f), Color.Black), endY = FROST_FADE.toPx())
        onDrawWithContent {
            drawContent()
            drawRect(mask, blendMode = BlendMode.DstIn)
        }
    }.graphicsLayer {
        if (BLURS) renderEffect = BlurEffect(6.dp.toPx(), 6.dp.toPx(), TileMode.Clamp)
        clip = true
    }.drawBehind {
        // The strip is opaque, so the sharp list under it does not show through the blurred copy.
        if (BLURS) {
            drawRect(surface)
            translate(top = size.height - listHeight) { drawLayer(behind) }
            drawRect(surface.copy(alpha = 0.6f))
        } else drawRect(surface.copy(alpha = 0.9f))
    })
}

// The draft and its attachments, then a row with the plus button, Pi's model, its context use and one round button.
// With text or files, the button sends; the message steers Pi when Pi works. Without them, while Pi works, the button
// stops Pi. The plus button opens a menu of photos, files and Pi's commands over the keyboard, and the keyboard can
// paste images. A draft that starts with "/" offers the commands that match it. An empty draft offers the suggested prompt.
// While Pi starts, the user can write and send; the message goes when Pi is ready.
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Composer(field: TextFieldState, attachments: List<Attachment>, commands: List<PiCommand>, suggestion: String, connecting: Boolean, working: Boolean,
    transcribing: String?, transcribe: ((Attachment) -> Unit)?, cancelTranscription: () -> Unit,
    stopping: Boolean, canStop: Boolean, canAttach: Boolean, chat: Pair<String, String>, setup: PiSetup?, choose: () -> Unit, context: PiContext?,
    openContext: () -> Unit, paste: (List<Uri>) -> Unit, camera: () -> Unit, photos: () -> Unit, files: () -> Unit, open: (Attachment) -> Unit, remove: (Attachment) -> Unit,
    pick: (PiCommand) -> Unit, send: () -> Unit, stop: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val canSend = field.text.isNotBlank() || attachments.isNotEmpty()
    val stops = working && !canSend && canStop
    // A raised pill: white with a soft shadow in the light theme, a lighter grey with an edge in the dark theme.
    val shape = RoundedCornerShape(26.dp)
    val light = colors.background.luminance() > 0.5f
    Column(Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = 8.dp, bottom = 10.dp)
        .shadow(if (light) 8.dp else 0.dp, shape, ambientColor = Color.Black.copy(alpha = 0.1f), spotColor = Color.Black.copy(alpha = 0.18f))
        .background(if (light) colors.surfaceContainerLowest else colors.surfaceContainerHigh, shape)
        .border(1.dp, colors.outlineVariant.copy(alpha = if (light) 0.7f else 1f), shape).animateContentSize(tween(180))) {
        val typed = field.text.toString()
        val word = typed.removePrefix("/")
        val offered = if (!typed.startsWith("/") || typed.any { it.isWhitespace() }) emptyList()
            else commands.filter { it.name.startsWith(word) }.ifEmpty { commands.filter { word in it.name } }.take(6)
        if (offered.isNotEmpty()) Column(Modifier.fillMaxWidth().padding(top = 6.dp)) {
            for (command in offered) key(command.name) {
                Row(Modifier.fillMaxWidth().press { pick(command) }
                    .padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text("/" + command.name, color = colors.onSurface, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 1)
                    Text(command.description, Modifier.weight(1f), color = colors.onSurfaceVariant, fontSize = 13.sp, maxLines = 1,
                        overflow = TextOverflow.Ellipsis)
                }
            }
        }
        if (suggestion.isNotEmpty() && typed.isEmpty() && attachments.isEmpty()) Text(suggestion,
            Modifier.fillMaxWidth().padding(top = 6.dp).press { field.setTextAndPlaceCursorAtEnd(suggestion) }
                .padding(horizontal = 16.dp, vertical = 8.dp),
            color = colors.primary, fontSize = 14.sp, maxLines = 3, overflow = TextOverflow.Ellipsis)
        val other = attachments.filterNot { it.audio }
        if (other.isNotEmpty()) Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())
            .padding(start = 12.dp, end = 12.dp, top = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (file in other) key(file.id) { AttachmentTile(file, { open(file) }) { remove(file) } }
        }
        if (other.size < attachments.size) Column(Modifier.heightIn(max = 148.dp).verticalScroll(rememberScrollState())) {
            for (file in attachments) if (file.audio) key(file.id) {
                AudioAttachment(file, transcribing, transcribe, cancelTranscription) { remove(file) }
            }
        }
        TextField(field, Modifier.fillMaxWidth().contentReceiver { content ->
                if (!canAttach || !content.hasMediaType(MediaType.Image)) return@contentReceiver content
                val uris = mutableListOf<Uri>()
                content.consume { item -> item.uri?.let { uris += it } != null }.also { paste(uris) }
            }, lineLimits = TextFieldLineLimits.MultiLine(1, 6),
            placeholder = { Text(if (connecting) "Pi is starting" else "Message Pi", color = colors.onSurfaceVariant) },
            colors = TextFieldDefaults.colors(
                focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent,
                disabledContainerColor = Color.Transparent, focusedIndicatorColor = Color.Transparent,
                unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent))
        Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 6.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
            if (canAttach || commands.isNotEmpty()) AttachMenu(canAttach, camera, photos, files, { paste(listOf(it)) }, commands, pick)
            Box(Modifier.weight(1f)) { setup?.let { ModelChip(it, open = choose) } }
            context?.let { ContextMeter(it, Modifier.padding(end = 4.dp), open = openContext) }
            RecordButton(chat.takeIf { canAttach })
            val active = (canSend && attachments.none { it.id == transcribing }) || stops
            val fill by animateColorAsState(if (active) colors.primary else colors.onSurface.copy(alpha = 0.08f), tween(160), label = "fill")
            val ink by animateColorAsState(if (active) colors.onPrimary else colors.onSurface.copy(alpha = 0.38f), tween(160), label = "ink")
            Box(Modifier.size(40.dp).clip(CircleShape).background(fill)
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
            val thumbnail = rememberThumbnail(file)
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

// The plus button and its menu of Camera, Photos, Files and Commands. Commands turns the menu into the list of Pi's
// commands, each with its description. The menu does not take focus, so the keyboard stays open and the draft keeps
// its cursor. A tap outside the menu closes it and also reaches what is under it.
@Composable
private fun AttachMenu(canAttach: Boolean, camera: () -> Unit, photos: () -> Unit, files: () -> Unit, recording: (Uri) -> Unit, commands: List<PiCommand>,
    pick: (PiCommand) -> Unit) {
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }
    var listing by remember { mutableStateOf(false) }
    var picker by remember { mutableStateOf(false) }
    if (picker) RecordingsSheet({ picker = false }, recording)
    val close = { open = false; listing = false }
    // Back reaches the activity, because the menu does not take focus.
    BackHandler(open, close)
    Box {
        IconButton(onClick = { open = true }, Modifier.size(40.dp)) {
            Icon(painterResource(R.drawable.ic_plus), "Attach", Modifier.size(22.dp), tint = colors.onSurfaceVariant)
        }
        DropdownMenu(open, close, Modifier.widthIn(max = 320.dp).heightIn(max = 400.dp), properties = PopupProperties(focusable = false),
            shape = RoundedCornerShape(20.dp)) {
            if (listing) for (command in commands) key(command.name) {
                DropdownMenuItem({
                    Column(Modifier.padding(vertical = 6.dp)) {
                        Text("/" + command.name, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(command.description, color = colors.onSurfaceVariant, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                }, { close(); pick(command) }, Modifier.widthIn(min = 220.dp))
            } else {
                if (canAttach) for ((label, icon, act) in listOf(Triple("Camera", R.drawable.ic_camera, camera),
                    Triple("Photos", R.drawable.ic_image, photos), Triple("Files", R.drawable.ic_file, files))) {
                    DropdownMenuItem({ Text(label) }, { close(); act() }, Modifier.widthIn(min = 180.dp),
                        leadingIcon = { Icon(painterResource(icon), null, Modifier.size(22.dp)) })
                }
                if (canAttach) {
                    DropdownMenuItem({ Text("Recordings") }, { close(); picker = true },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_mic), null, Modifier.size(22.dp)) })
                }
                if (commands.isNotEmpty()) DropdownMenuItem({ Text("Commands") }, { listing = true }, Modifier.widthIn(min = 180.dp),
                    leadingIcon = { Icon(painterResource(R.drawable.ic_slash), null, Modifier.size(22.dp)) })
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
private fun Footer(block: Prose, link: MachineLink, complete: Boolean) {
    val user = block.role == "user"
    Row(Modifier.fillMaxWidth().padding(top = 2.dp), horizontalArrangement = if (user) Arrangement.End else Arrangement.Start,
        verticalAlignment = Alignment.CenterVertically) {
        val time = entryTime(block.message)
        if (!user) CopyButton(block.text)
        if (block.role == "assistant" && complete && link.level == "full" && "audio.speak" in link.features) {
            val context = LocalContext.current
            IconButton(onClick = { SpeechService.read(context, link, block.text) }, modifier = Modifier.size(32.dp),
                enabled = RecordingService.take == null && SpeechService.current == null) {
                Icon(painterResource(R.drawable.ic_speaker), "Read aloud", Modifier.size(18.dp))
            }
        }
        time?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.sp) }
        if (user) CopyButton(block.text)
    }
}

// A message from this phone, or a paste on the desktop, names each file by its path in the Machine's paste folder.
// Returns the text without those lines, and the file names.
private fun splitAttachments(text: String): Pair<String, List<String>> {
    val names = mutableListOf<String>()
    val kept = text.lines().filter { line -> attachmentName(line.trim())?.let { names += it } == null }
    return kept.joinToString("\n").trim() to names
}

// "subagent-updates" shows as "Subagent updates".
private fun label(type: String) = type.replace('-', ' ').replace('_', ' ').replaceFirstChar { it.uppercase() }

@Composable
private fun ProseRow(block: Prose, more: (suspend () -> Unit)?, images: @Composable (JSONObject) -> Unit,
    files: @Composable (String) -> Unit, links: @Composable (String) -> List<FileLink> = { emptyList() }, open: (FileLink) -> Unit = {}) {
    val colors = MaterialTheme.colorScheme
    when (block.role) {
        "user" -> Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val (text, files) = remember(block.text) { splitAttachments(block.text.withoutImageMarks()) }
            Box(Modifier.padding(start = 48.dp)) { images(block.message) }
            files.forEachIndexed { index, name ->
                if (name.isAudioFile()) SentAudio("${block.key}/$index", name, Modifier.padding(start = 48.dp))
                else FileChip(name, Modifier.padding(start = 48.dp).height(44.dp).widthIn(max = 240.dp))
            }
            if (text.isNotEmpty()) SelectionContainer { Text(text, Modifier.padding(start = 48.dp).background(
                colors.surfaceContainerHigh, RoundedCornerShape(20.dp)).padding(horizontal = 16.dp, vertical = 11.dp)) }
            more?.let { ReadMore(it) }
        }
        "assistant" -> {
            SelectionContainer { MessageText(block.text, links = links(block.text), open = open) }
            files(block.text)
            more?.let { ReadMore(it) }
        }
        "model", "thinking_level" -> Text((if (block.role == "model") "" else "Thinking ") + block.text,
            Modifier.fillMaxWidth(), color = colors.onSurfaceVariant, fontSize = 12.sp, textAlign = TextAlign.Center)
        "cache_miss" -> Text(block.text, Modifier.fillMaxWidth(), color = warning(), fontSize = 12.sp, lineHeight = 16.sp,
            textAlign = TextAlign.Center)
        else -> {
            val message = block.message
            val title = when (block.role) {
                "custom" -> when (val type = message.optString("custom_type")) {
                    "anvil-task" -> "Task"; "anvil-steering" -> "Steering"; "anvil-reply" -> "Reply"; "" -> "Message"; else -> label(type)
                } + message.optString("from").let { if (it.isEmpty()) "" else " from $it" }
                "compaction_summary" -> "Context compacted"
                "branch_summary" -> "Branch summary"
                else -> label(block.role)
            }
            val fold = rememberFold()
            val compacted = block.role == "compaction_summary"
            val summary = compacted || block.role == "branch_summary"
            val text = remember(block.text, summary) { if (summary) summaryMarkdown(block.text) else block.text.trim() }
            val preview = remember(block.text, summary, colors) {
                renderMarkdown(if (summary) summaryPreview(text) else block.text.take(400), colors).text.oneLine()
            }
            Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp))
                .background(if (compacted) colors.primary.copy(alpha = 0.08f) else colors.surfaceContainer)
                .press { fold.toggle() }
                .padding(horizontal = 14.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (compacted) Icon(painterResource(R.drawable.ic_check), null, Modifier.size(17.dp), tint = colors.primary)
                    Text(title, Modifier.weight(1f), color = if (compacted) colors.primary else colors.onSurfaceVariant,
                        fontSize = if (compacted) 14.sp else 12.5.sp, fontWeight = FontWeight.Medium)
                    if (compacted) entryTime(message)?.let { Text(it, color = colors.onSurfaceVariant, fontSize = 12.sp) }
                    Chevron(!fold.open, Modifier.size(15.dp))
                }
                val small = LocalTextStyle.current.copy(fontSize = 14.sp, lineHeight = 20.sp)
                CompositionLocalProvider(LocalTextStyle provides small) {
                    Column(fold.body, verticalArrangement = Arrangement.spacedBy(6.dp)) { if (fold.shown) {
                        if (compacted) message.optLong("tokens_before").takeIf { it > 0 }?.let {
                            Text("${formatTokens(it)} tokens before compaction", color = colors.onSurfaceVariant, fontSize = 12.sp)
                        }
                        SelectionContainer { MessageText(text, links = links(text), open = open) }
                        more?.let { ReadMore(it) }
                    } else Text(preview, maxLines = 2, overflow = TextOverflow.Ellipsis) }
                }
            }
        }
    }
}

// The conversation's list. While a row opens or closes, `moving` is above zero and the other rows do not slide.
class ConversationList(val state: LazyListState) {
    var moving by mutableIntStateOf(0)
}

val LocalConversationList = staticCompositionLocalOf<ConversationList?> { null }

// The open part of a row that the user opens and closes. The list grows from the bottom, so a row that grows would
// push its own top up. Each frame sets the part's height and scrolls the list by the same amount, so the row's top
// stays in place in the same frame. `body` shows the open content while `shown` is true, and the closed content,
// possibly nothing, after that.
class Fold(private val list: ConversationList?, private val scope: CoroutineScope) {
    var open by mutableStateOf(false)
        private set
    var shown by mutableStateOf(false)
        private set
    private var height by mutableStateOf<Float?>(null)
    private var full = 0
    private var closed = 0
    private var job: Job? = null

    val body = Modifier.clipToBounds().layout { measurable, constraints ->
        val placeable = measurable.measure(constraints)
        full = placeable.height
        val h = height?.roundToInt()?.coerceAtMost(placeable.height) ?: placeable.height
        // Animate the clip, not the contents. A large summary need not redraw every line on each frame.
        layout(placeable.width, h) { placeable.placeWithLayer(0, 0) }
    }

    fun toggle() {
        job?.cancel()
        open = !open
        val opening = open
        val start = height ?: full.toFloat()
        if (opening && !shown) closed = full
        height = start
        shown = true
        job = scope.launch {
            list?.let { it.moving++ }
            try {
                var began = -1L
                var frames = 0
                while (true) {
                    val now = withFrameNanos { it }
                    // The open content measures in the frame after the tap.
                    if (began < 0 && opening && full == closed && frames++ < 3) continue
                    if (began < 0) began = now
                    val t = ((now - began) / 260_000_000f).coerceAtMost(1f)
                    val target = if (opening) full.toFloat() else closed.toFloat()
                    val next = start + (target - start) * Emphasized.transform(t)
                    val delta = next - (height ?: next)
                    height = next
                    // The scroll measures the list at once. The new height must reach that measure.
                    Snapshot.sendApplyNotifications()
                    list?.state?.dispatchRawDelta(delta)
                    if (t >= 1f) break
                }
                height = null
                if (!opening) shown = false
            } finally {
                list?.let { it.moving-- }
            }
        }
    }
}

@Composable
fun rememberFold(): Fold {
    val list = LocalConversationList.current
    val scope = rememberCoroutineScope()
    return remember(list) { Fold(list, scope) }
}

// One tool call on one line, out in the open as in Pi's terminal: a mark, the tool's name and its first text
// argument. An interruption gets a dash, not an error cross or a success check. A tap shows the
// arguments and the result. Images in the result show under the row at once.
@Composable
private fun StepRow(step: Step, root: String, live: Boolean, images: @Composable (JSONObject) -> Unit, more: suspend (JSONObject) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val fold = rememberFold()
    val output = when (step) { is Call -> step.output; is Output -> step }
    val failed = output?.failed == true
    val interruption = output?.interruption
    val view = remember(step, root) {
        when (step) {
            is Call -> step.view.let { it.copy(summary = it.summary.inside(root)) }
            is Output -> ToolView(step.name.ifEmpty { "Result" }, step.summary.withoutImageMarks())
        }
    }
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().press(RoundedCornerShape(8.dp)) { fold.toggle() }
            .padding(vertical = 5.dp, horizontal = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(14.dp), contentAlignment = Alignment.Center) {
                when {
                    step is Call && output == null && live -> CircularProgressIndicator(Modifier.size(11.dp), colors.primary, strokeWidth = 1.5.dp)
                    failed -> Mark(false, colors.error)
                    interruption != null -> Box(Modifier.size(11.dp, 2.dp).background(warning(), CircleShape)
                        .semantics { contentDescription = interruption })
                    output != null -> Mark(true, success())
                    else -> Box(Modifier.size(5.dp).background(colors.outline, CircleShape))
                }
            }
            Text(view.name, color = if (failed) colors.error else colors.onSurface, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
            Text(view.summary, Modifier.weight(1f), color = colors.onSurfaceVariant, fontSize = 12.5.sp,
                fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        output?.let { images(it.message) }
        Box(fold.body) { if (fold.shown) Column(Modifier.padding(start = 24.dp, top = 2.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (step is Call) {
                for ((field, value) in step.fields()) {
                    if (field.isNotEmpty()) Text(field, color = colors.onSurfaceVariant, fontSize = 12.sp)
                    SelectionContainer { CodeBlock(value) }
                }
                if (step.cut) ReadMore { more(step.entry) }
            }
            if (output != null) {
                val result = output.text.withoutImageMarks()
                if (step is Call || output.seconds != null) Text(listOfNotNull(if (failed) "Error" else interruption ?: "Result", output.seconds?.let { shortDuration(it) })
                    .joinToString(" · "), color = if (failed) colors.error else colors.onSurfaceVariant, fontSize = 12.sp)
                if (result.isNotEmpty()) SelectionContainer { CodeBlock(result) }
                if (output.message.optBoolean("truncated")) ReadMore { more(output.message) }
            }
        } }
    }
}

// A check or a cross, drawn, so it has the same weight in every font.
@Composable
fun Mark(check: Boolean, color: Color, modifier: Modifier = Modifier.size(11.dp)) = Canvas(modifier) {
    val line = Stroke(1.8.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round)
    val (w, h) = size.width to size.height
    if (check) drawPath(Path().apply { moveTo(w * 0.1f, h * 0.55f); lineTo(w * 0.4f, h * 0.85f); lineTo(w * 0.92f, h * 0.18f) }, color, style = line)
    else {
        drawLine(color, Offset(w * 0.15f, h * 0.15f), Offset(w * 0.85f, h * 0.85f), line.width, StrokeCap.Round)
        drawLine(color, Offset(w * 0.85f, h * 0.15f), Offset(w * 0.15f, h * 0.85f), line.width, StrokeCap.Round)
    }
}

// The green of a finished step, as in Pi's terminal.
@Composable
private fun success(): Color = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) Color(0xFF2E8B57) else Color(0xFF6CCB8F)
