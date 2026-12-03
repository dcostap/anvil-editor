package io.github.dcostap.anvil

import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.Crossfade
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.LocalTextStyle
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.ui.Alignment
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import android.content.ClipData
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import org.json.JSONObject
import java.util.UUID

class MainActivity : ComponentActivity() {
    private lateinit var swarm: Swarm

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        swarm = Swarm(this)
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme(
                primary = Color(0xFF214BE2), background = Color(0xFFF4F4F6), surface = Color(0xFFFCFCFD),
                surfaceContainer = Color(0xFFF0F0F2), outlineVariant = Color(0xFFE1E1E5),
                onSurface = Color(0xFF151519), onSurfaceVariant = Color(0xFF646470),
            )) {
                Companion(swarm)
            }
        }
    }

    // The connections run only while the app shows.
    override fun onStart() {
        super.onStart()
        swarm.start()
    }

    override fun onStop() {
        swarm.stop()
        super.onStop()
    }

    override fun onDestroy() {
        swarm.close()
        super.onDestroy()
    }
}

private sealed interface Screen {
    data object Machines : Screen
    data object Pair : Screen
    data class Chat(val link: MachineLink, val project: Project, val terminal: Terminal) : Screen
    data class Folder(val link: MachineLink, val path: String, val name: String) : Screen
    data class Note(val note: io.github.dcostap.anvil.Note) : Screen
}

@Composable
private fun Companion(swarm: Swarm) {
    // The screens that Back returns to. The last one shows.
    val stack = remember { mutableStateListOf<Screen>(Screen.Machines) }
    // A new screen slides in from the right; Back slides it out to the right.
    var forward by remember { mutableStateOf(true) }
    val back: () -> Unit = { forward = false; stack.removeAt(stack.lastIndex) }
    val open: (Screen) -> Unit = { forward = true; stack.add(it) }
    BackHandler(stack.size > 1, back)
    val shown = stack.last()
    var folds by rememberSaveable { mutableStateOf(arrayListOf<String>()) }
    val home = @Composable {
        MachinesScreen(swarm, folds, toggle = { key -> folds = ArrayList(if (key in folds) folds - key else folds + key) },
            selected = (shown as? Screen.Chat)?.let { it.link to it.terminal.id }, pair = { open(Screen.Pair) },
            files = { link, project -> open(Screen.Folder(link, project.path, project.name)) },
            chat = { link, project, terminal ->
                val next = Screen.Chat(link, project, terminal)
                if (shown is Screen.Chat) stack[stack.lastIndex] = next else open(next)
            })
    }
    // A wide screen keeps the list beside the conversation, so a change of session does not slide the screen.
    AnimatedContent(shown, contentKey = { if (it is Screen.Chat) Screen.Chat::class else it }, transitionSpec = {
        val side = if (forward) 1 else -1
        (slideInHorizontally(tween(280, easing = Emphasized)) { side * it / 5 } + fadeIn(tween(200, 40))) togetherWith
            (slideOutHorizontally(tween(280, easing = Emphasized)) { -side * it / 12 } + fadeOut(tween(120)))
    }, label = "screen") { screen ->
        when (screen) {
            Screen.Machines -> home()
            Screen.Pair -> PairScreen(swarm, paired = { back() }, back = back)
            is Screen.Chat -> BoxWithConstraints {
                val wide = maxWidth >= 720.dp
                Row {
                    if (wide) Box(Modifier.weight(0.35f)) { home() }
                    Box(Modifier.weight(0.65f)) { key(screen.link, screen.terminal.id) {
                        ConversationScreen(screen.link, screen.project, screen.terminal, back) {
                            open(Screen.Folder(screen.link, screen.project.path, screen.project.name))
                        }
                    } }
                }
            }
            is Screen.Folder -> FolderScreen(screen.link, screen.path, screen.name, back = back,
                openFolder = { path, name -> open(Screen.Folder(screen.link, path, name)) },
                openNote = { open(Screen.Note(swarm.notes.open(screen.link, it))) })
            is Screen.Note -> NoteScreen(screen.note, back = back)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MachinesScreen(swarm: Swarm, folds: List<String>, toggle: (String) -> Unit,
    selected: Pair<MachineLink, String>?, pair: () -> Unit, files: (MachineLink, Project) -> Unit,
    chat: (MachineLink, Project, Terminal) -> Unit) {
    val sections = swarm.links.map { link -> link to key(link) { overview(link) } }
    val colors = MaterialTheme.colorScheme
    var projectsOpen by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf<Menu?>(null) }
    val snackbar = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    fun tell(text: String) { scope.launch { snackbar.currentSnackbarData?.dismiss(); snackbar.showSnackbar(text) } }
    fun copy(text: String, done: String) {
        scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Anvil", text))); tell(done) }
    }
    fun open(link: MachineLink, project: Project, terminal: Terminal) = when {
        !terminal.isPi -> tell("The Companion opens Pi sessions only.")
        link.level != "full" -> tell("This phone has View access. To open Pi, pair again with a Full control code.")
        else -> chat(link, project, terminal)
    }
    // Opens a Pane with Pi in the Project on the desktop, then its conversation here.
    fun newPi(link: MachineLink, project: Project) = scope.launch {
        tell("Starting Pi in ${project.name}")
        try {
            val terminal = link.request("pi.new", JSONObject().put("project", project.path)).getString("terminal")
            chat(link, project, Terminal.started(terminal))
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { tell(e.message ?: "Pi did not start") }
    }
    // Snoozes the session's Pane on the desktop for `seconds`, or wakes it without.
    fun snooze(link: MachineLink, project: Project, terminal: Terminal, seconds: Long?) = scope.launch {
        try {
            val args = JSONObject().put("project", project.path).put("terminal", terminal.id)
            if (seconds != null) args.put("seconds", seconds)
            link.request("terminal.snooze", args)
            tell(if (seconds == null) "Woke ${terminal.displayTitle}" else "Snoozed ${terminal.displayTitle}")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { tell(e.message ?: "The Snooze did not change") }
    }
    // Closes the session's View on the desktop. A busy session waits for the desktop's confirmation.
    fun close(link: MachineLink, project: Project, terminal: Terminal) = scope.launch {
        try {
            val status = link.request("terminal.close", JSONObject().put("project", project.path).put("terminal", terminal.id)).optString("status")
            tell(if (status == "closed") "Closed ${terminal.displayTitle}" else "${terminal.displayTitle} is busy. Confirm the Close on the desktop")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { tell(e.message ?: "The session did not close") }
    }
    // Interrupts the Terminal's current Pi conversation. Pi keeps its Terminal Session.
    fun stop(link: MachineLink, project: Project, terminal: Terminal) = scope.launch {
        try {
            val target = JSONObject().put("project", project.path).put("terminal", terminal.id)
            val read = JSONObject(link.call("agent_read", JSONObject(target.toString()).put("include_activity", false)).bytes.toString(Charsets.UTF_8))
            link.call("agent_interrupt", target.put("instance", read.getString("instance")).put("request_id", UUID.randomUUID().toString()))
            tell("Stopped ${terminal.displayTitle}")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { tell(e.message ?: "Pi did not stop") }
    }
    var now by remember { mutableStateOf(System.currentTimeMillis() / 1000) }
    LaunchedEffect(Unit) { while (true) { delay(1000); now = System.currentTimeMillis() / 1000 } }
    Scaffold(
        containerColor = colors.background,
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = { TopAppBar(title = { Text("Anvil", fontWeight = FontWeight.SemiBold, letterSpacing = (-0.8).sp) }, actions = {
            if (sections.isNotEmpty()) IconButton(onClick = { projectsOpen = true }) {
                Icon(painterResource(R.drawable.ic_folder), "Projects")
            }
            if (sections.isNotEmpty()) IconButton(onClick = pair) {
                Icon(painterResource(R.drawable.ic_pair), "Pair a Machine")
            }
        }, colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background)) },
    ) { padding ->
        LazyColumn(Modifier.padding(padding).fillMaxSize().clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp))
            .background(colors.surface), contentPadding = PaddingValues(vertical = 10.dp)) {
            if (sections.isEmpty()) item { Button(onClick = pair, modifier = Modifier.padding(18.dp)) { Text("Pair a Machine") } }
            for ((link, section) in sections) {
                val offline = link.state as? LinkState.Offline
                if (offline != null && section.projects.isEmpty()) { item(key = "offline:${link.record.machine}") { OfflineMachine(link, offline, listMotion()) }; continue }
                if (sections.size > 1 || link.state != LinkState.Online) item(key = "machine:${link.record.machine}") { MachineLine(link, listMotion()) }
                if (section.loading) item { ProjectSkeleton(folders = false) }
                section.error?.let { item { Text(it, color = colors.error) } }
                if (section.empty) item { EmptyProjects(link) }
                for (project in section.projects.sortedByDescending { it.scratch }) {
                    val id = "${link.record.machine}/${project.path}"
                    val collapsed = id in folds
                    item(key = "project:$id") { ProjectHeader(project, collapsed, listMotion(), { menu = Menu(link, project) }) {
                        if (project.terminals.isEmpty()) files(link, project) else toggle(id)
                    } }
                    if (collapsed) continue
                    // Snoozed sessions fold at the end of the Project, as on the desktop.
                    val groups = project.terminals.groupBy { if (it.snoozedUntil > now) "Snoozed" else it.ageGroup(now) }
                    for (group in listOf("", "Older than a week", "Older than a month", "Snoozed")) {
                        val terminals = groups[group] ?: continue
                        if (group.isNotEmpty()) {
                            val groupId = "age:$group:$id"
                            item(key = groupId) { FoldLine(group, groupId !in folds, terminals.size, listMotion().padding(start = 24.dp)) { toggle(groupId) } }
                            if (groupId !in folds) continue
                        }
                        items(terminals, key = { "terminal:${link.record.machine}/${it.id}" }) { terminal ->
                            TerminalRow(terminal, now, selected == (link to terminal.id), listMotion(),
                                { menu = Menu(link, project, terminal) }) { open(link, project, terminal) }
                        }
                    }
                }
            }
        }
    }
    menu?.let { shown ->
        val (link, project, terminal) = shown
        val full = link.level == "full"
        if (terminal != null && shown.snoozing) MenuSheet("Snooze ${terminal.displayTitle}", { menu = null },
            SNOOZE_HOURS.map { hours ->
                val label = when {
                    hours < 1 -> "${(hours * 60).toInt()} Minutes"
                    hours == 1.0 -> "1 Hour"
                    hours == 24.0 -> "1 Day"
                    hours >= 48 -> "${(hours / 24).toInt()} Days"
                    else -> "${hours.toInt()} Hours"
                }
                MenuItem(label, R.drawable.ic_snooze) { snooze(link, project, terminal, (hours * 3600).toLong()) }
            })
        else MenuSheet(terminal?.displayTitle ?: project.name, { menu = null }, buildList {
            if (terminal == null) {
                if (full && "pi.new" in link.features) add(MenuItem("New Pi", R.drawable.agent_pi) { newPi(link, project) })
                add(MenuItem("Files", R.drawable.ic_folder) { files(link, project) })
                add(MenuItem("Copy Path", R.drawable.ic_copy) { copy(project.path, "Copied the path") })
            } else {
                if (terminal.isPi) add(MenuItem("Open", R.drawable.ic_chat) { open(link, project, terminal) })
                if (terminal.isPi && full && terminal.working) add(MenuItem("Stop", R.drawable.ic_stop) { stop(link, project, terminal) })
                if (full && "terminal.snooze" in link.features) {
                    add(MenuItem("Snooze", R.drawable.ic_snooze, keep = true) { menu = shown.copy(snoozing = true) })
                    if (terminal.snoozedUntil > now) add(MenuItem("Remove Snooze", R.drawable.ic_snooze) { snooze(link, project, terminal, null) })
                }
                if (full && "terminal.close" in link.features) add(MenuItem("Close", R.drawable.ic_close) { close(link, project, terminal) })
                if (terminal.isPi && terminal.agentName.isNotEmpty()) add(MenuItem("Copy Agent Address", R.drawable.ic_copy) {
                    copy(JSONObject().put("type", "anvil-agent-address").put("project", "anvil-machine://${link.record.machine}/${project.path}")
                        .put("terminal", terminal.id).put("name", terminal.agentName).toString(), "Copied the Agent Address")
                })
            }
        })
    }
    if (projectsOpen) ModalBottomSheet(onDismissRequest = { projectsOpen = false }, containerColor = colors.surface) {
        LazyColumn(contentPadding = PaddingValues(bottom = 16.dp)) {
            for ((link, section) in sections) {
                item { MachineLine(link) }
                if (section.loading) item { ProjectSkeleton(folders = true) }
                section.error?.let { item { Text(it, color = colors.error) } }
                if (section.empty) item { EmptyProjects(link) }
                items(section.projects) { project -> ProjectRow(project) { projectsOpen = false; files(link, project) } }
            }
        }
    }
}

@Composable
private fun EmptyProjects(link: MachineLink) {
    Text("No projects on ${link.record.host}", Modifier.padding(18.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
private fun ProjectSkeleton(folders: Boolean) {
    val bar = Modifier.background(MaterialTheme.colorScheme.onSurface.copy(alpha = placeholderAlpha()), RoundedCornerShape(4.dp))
    Column(Modifier.fillMaxWidth().semantics { contentDescription = if (folders) "Loading project folders" else "Loading projects" }) {
        repeat(3) { index ->
            Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 13.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(Modifier.size(16.dp).then(bar))
                    Box(Modifier.fillMaxWidth(if (folders) 0.45f else 0.24f).height(11.dp).then(bar))
                }
                if (!folders) {
                    Box(Modifier.fillMaxWidth(if (index == 1) 0.62f else 0.78f).height(16.dp).then(bar))
                    Box(Modifier.fillMaxWidth(0.42f).height(10.dp).then(bar))
                }
            }
        }
    }
}

@Composable
private fun ProjectRow(project: Project, open: () -> Unit) {
    Row(Modifier.fillMaxWidth().press(onClick = open).semantics { contentDescription = "Open files in ${project.name}" }.padding(horizontal = 18.dp, vertical = 13.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(painterResource(R.drawable.ic_folder), null, Modifier.size(19.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(project.name, fontSize = 16.sp)
    }
}

// A Machine's name with a dot for its link: green online, grey while it connects, red while it cannot connect.
@Composable
private fun MachineLine(link: MachineLink, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    val (dot, word) = when (val state = link.state) {
        LinkState.Online -> Color(0xFF34A853) to null
        LinkState.Connecting -> colors.outline to "Connecting"
        is LinkState.Offline -> colors.error to (state.reason ?: "Offline")
    }
    Row(modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Box(Modifier.size(8.dp).background(dot, CircleShape))
        Text(link.record.name, fontSize = 15.sp, fontWeight = FontWeight.Medium, maxLines = 1)
        word?.let { Text(it, color = colors.onSurfaceVariant, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
}

// The whole list while a Machine with no loaded Projects cannot connect. The link tries again by itself.
@Composable
private fun OfflineMachine(link: MachineLink, state: LinkState.Offline, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    Column(modifier.fillMaxWidth().padding(start = 32.dp, end = 32.dp, top = 120.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Icon(painterResource(R.drawable.ic_pair), null, Modifier.padding(bottom = 10.dp).size(36.dp), tint = colors.onSurfaceVariant)
        Text("Can’t reach ${link.record.name}", fontSize = 18.sp, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center)
        state.reason?.let { Text(it, color = colors.onSurfaceVariant, fontSize = 14.sp, textAlign = TextAlign.Center) }
        Text("Reconnecting", style = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant)), fontSize = 14.sp)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PairScreen(swarm: Swarm, paired: (MachineLink) -> Unit, back: () -> Unit) {
    var host by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("7690") }
    var code by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var pairing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val portNumber = port.toIntOrNull()?.takeIf { it in 1..65535 }
    Scaffold(
        topBar = {
            TopAppBar(title = { Text("Pair a Machine") }, navigationIcon = { TextButton(onClick = back) { Text("Back") } })
        },
    ) { padding ->
        Column(
            Modifier.padding(padding).padding(16.dp).fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            OutlinedTextField(host, { host = it.trim() }, label = { Text("Host") }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                modifier = Modifier.fillMaxWidth().testTag("host"))
            OutlinedTextField(port, { port = it.filter(Char::isDigit) }, label = { Text("Port") }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                modifier = Modifier.fillMaxWidth().testTag("port"))
            OutlinedTextField(code, { code = it.filter(Char::isDigit).take(6) }, label = { Text("Pairing code") },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                modifier = Modifier.fillMaxWidth().testTag("code"))
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Button(
                enabled = !pairing && host.isNotEmpty() && portNumber != null && code.length == 6,
                onClick = {
                    pairing = true
                    error = null
                    scope.launch {
                        try {
                            paired(swarm.pair(host, portNumber!!, code, Build.MODEL))
                        } catch (e: MachineError) {
                            error = e.message
                        } catch (e: Exception) {
                            error = "The pairing failed: ${e.message}"
                        } finally {
                            pairing = false
                        }
                    }
                },
            ) { Text(if (pairing) "Pairing" else "Pair") }
        }
    }
}

private data class Overview(val projects: List<Project>, val error: String?, val loading: Boolean, val empty: Boolean)

@Composable
private fun overview(link: MachineLink): Overview {
    var projects by remember(link) { mutableStateOf<List<Project>?>(null) }
    var error by remember(link) { mutableStateOf<String?>(null) }
    // The Machine sends no change events for Terminal Sessions, so the screen lists them again every 2 seconds,
    // as the desktop does.
    LaunchedEffect(link, link.state) {
        while (link.state == LinkState.Online) {
            try {
                projects = link.overview()
                error = null
            } catch (e: MachineError) {
                error = e.message
            }
            delay(2000)
        }
    }
    return Overview(projects.orEmpty(), error,
        loading = projects == null && error == null && link.state !is LinkState.Offline,
        empty = projects?.isEmpty() == true && error == null && link.state == LinkState.Online)
}

@Composable
private fun FoldLine(label: String, collapsed: Boolean, count: Int?, modifier: Modifier = Modifier,
    longClick: (() -> Unit)? = null, click: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(modifier.fillMaxWidth().press(onLongClick = longClick, onClick = click).padding(horizontal = 14.dp, vertical = 13.dp),
        horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
        Chevron(collapsed, Modifier.size(15.dp))
        Text(label.uppercase(), fontSize = 12.sp, letterSpacing = 0.6.sp, color = colors.onSurfaceVariant)
        HorizontalDivider(Modifier.weight(1f), color = colors.outlineVariant)
        count?.let { Text(it.toString(), fontSize = 12.sp, color = colors.onSurfaceVariant) }
    }
}

private val badgeColors = listOf(Color(0xffaf4f52), Color(0xff40865c), Color(0xffa56b20), Color(0xff526bc4), Color(0xff8c5cb7), Color(0xff237e85))

@Composable
private fun ProjectHeader(project: Project, collapsed: Boolean, modifier: Modifier, longClick: () -> Unit, click: () -> Unit) {
    if (project.scratch) { FoldLine("Scratch", collapsed, null, modifier, longClick, click); return }
    val color = remember(project.name) {
        val hash = project.name.toByteArray().fold(0) { n, b -> (n * 31 + (b.toInt() and 255)) % 65521 }
        badgeColors[hash % badgeColors.size]
    }
    Row(modifier.fillMaxWidth().press(onLongClick = longClick, onClick = click).padding(start = 16.dp, end = 16.dp, top = 14.dp, bottom = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(23.dp).background(color.copy(alpha = 0.18f), RoundedCornerShape(6.dp)), contentAlignment = Alignment.Center) {
            Text(project.name.take(1).uppercase(), color = if (isSystemInDarkTheme()) Color.White else color,
                fontSize = 14.sp, lineHeight = 17.sp, fontWeight = FontWeight.Bold)
        }
        Text(project.name, Modifier.weight(1f), fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        AnimatedVisibility(collapsed, enter = fadeIn(tween(160)), exit = fadeOut(tween(120))) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("${project.terminals.size}", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp)
                Chevron(true, Modifier.size(15.dp))
            }
        }
    }
}

@Composable
private fun TerminalRow(terminal: Terminal, now: Long, selected: Boolean, modifier: Modifier, longClick: () -> Unit, open: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val mark = when {
        !terminal.isPi -> null
        terminal.agentModel.contains("gpt", true) -> R.drawable.agent_openai
        terminal.agentModel.contains("claude", true) || terminal.agentModel.contains("fable", true) -> R.drawable.agent_claude
        terminal.agentModel.contains("deepseek", true) -> R.drawable.agent_deepseek
        else -> R.drawable.agent_pi
    }
    val fill by animateColorAsState(if (selected) colors.primary.copy(alpha = 0.1f) else colors.primary.copy(alpha = 0f),
        tween(200), label = "selected")
    Row(modifier.padding(start = 24.dp, end = 8.dp).fillMaxWidth().press(RoundedCornerShape(10.dp), longClick, open).background(fill)
        .padding(horizontal = 8.dp, vertical = 7.dp), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
        if (mark == null) Text("›_", Modifier.size(18.dp), fontSize = 12.sp, color = colors.onSurfaceVariant)
        else Icon(painterResource(mark), terminal.agentModel.ifBlank { "Pi" }, Modifier.padding(top = 2.dp).size(18.dp),
            tint = if (mark == R.drawable.agent_claude || mark == R.drawable.agent_deepseek) Color.Unspecified else colors.onSurface)
        Column(Modifier.weight(1f)) {
            Text(terminal.title.ifBlank { if (terminal.isPi) "Pi" else "Terminal" }, color = colors.onSurface,
                fontSize = 15.sp, lineHeight = 20.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
            val status = terminal.status()
            val timestamp = terminal.timeNote(now)
            if (status != null || timestamp != null) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                val working = terminal.working
                Crossfade(status, Modifier.weight(1f), tween(180), label = "status") { shownStatus ->
                    val color = toneColor(shownStatus?.second ?: Tone.Normal)
                    val base = LocalTextStyle.current
                    Text(shownStatus?.first.orEmpty(), style = if (working) base.copy(brush = shimmer(color)) else base.copy(color = color),
                        fontSize = 13.sp, lineHeight = 18.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                timestamp?.let { Text(it, fontSize = 13.sp, lineHeight = 18.sp, color = colors.onSurfaceVariant) }
            }
        }
    }
}

internal val Terminal.working: Boolean get() = agentState == "working" || (agentState.isEmpty() && agentStep.isNotEmpty())

// The long-press menu of a Project, or of one of its Terminal Sessions.
private data class Menu(val link: MachineLink, val project: Project, val terminal: Terminal? = null, val snoozing: Boolean = false)

// The Sidebar's Snooze times.
private val SNOOZE_HOURS = listOf(0.5, 1.0, 2.0, 3.0, 4.0, 12.0, 24.0, 48.0, 72.0, 120.0, 240.0)

// `keep` leaves the sheet open, for an item that opens another sheet.
private class MenuItem(val label: String, val icon: Int, val keep: Boolean = false, val action: () -> Unit)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MenuSheet(title: String, dismiss: () -> Unit, items: List<MenuItem>) {
    val colors = MaterialTheme.colorScheme
    ModalBottomSheet(onDismissRequest = dismiss, containerColor = colors.surface) {
        Text(title, Modifier.padding(horizontal = 24.dp).padding(bottom = 8.dp), fontSize = 15.sp, fontWeight = FontWeight.SemiBold,
            color = colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
        for (item in items) Row(Modifier.fillMaxWidth().press { if (!item.keep) dismiss(); item.action() }.padding(horizontal = 24.dp, vertical = 15.dp),
            horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(painterResource(item.icon), null, Modifier.size(20.dp), tint = colors.onSurfaceVariant)
            Text(item.label, fontSize = 16.sp)
        }
        Spacer(Modifier.height(16.dp))
    }
}

internal val Terminal.displayTitle: String get() {
    val name = title.substringAfter("π - ").substringAfter("π – ").trim()
    if (agentState == "done" && agentMessage.isNotBlank() && name.startsWith("$agentMessage - ")) return agentMessage
    return name.ifEmpty { "Pi" }
}

private enum class Tone { Normal, Warn, Error, Result }

@Composable
private fun toneColor(tone: Tone): Color = when (tone) {
    Tone.Normal -> MaterialTheme.colorScheme.onSurfaceVariant
    Tone.Warn -> Color(0xFFE08A00)
    Tone.Error -> MaterialTheme.colorScheme.error
    Tone.Result -> MaterialTheme.colorScheme.primary
}

// What the Terminal's agent does, as the desktop Sidebar's agent line says it. Without an agent, a running command
// shows as Running. Returns null when there is nothing to say.
private fun Terminal.status(): kotlin.Pair<String, Tone>? {
    val state = agentState.ifEmpty { if (agentStep.isNotEmpty()) "working" else "" }
    return when (state) {
        "blocked" -> (if (agentMessage.isBlank()) "Needs you" else "Needs you: $agentMessage") to Tone.Warn
        "working" -> agentStep.ifBlank { "Working" } to Tone.Normal
        "done" -> "Done" to Tone.Normal
        "error" -> (if (agentMessage.isBlank()) "Error" else "Error: $agentMessage") to Tone.Error
        "idle" -> "Idle" to Tone.Normal
        "" -> when { commandStarted > 0 && commandFinished > 0 -> if (commandExit == 0) "Done" to Tone.Normal else "Failed" to Tone.Error
            commandStarted > 0 || busy == true -> "Running" to Tone.Normal; else -> null }
        else -> state to Tone.Normal
    }
}

private const val DAY = 86400L

private fun Terminal.ageGroup(now: Long): String = when {
    activity <= 0 || agentState == "blocked" || agentState == "working" || agentStep.isNotBlank() -> ""
    now - activity >= 30 * DAY -> "Older than a month"
    now - activity >= 7 * DAY -> "Older than a week"
    else -> ""
}

private fun Terminal.timeNote(now: Long): String? {
    val command = agentState.isEmpty() && agentStep.isEmpty() && commandStarted > 0
    val since = if (command) commandStarted else if (agentSince > 0) agentSince else activity
    if (since <= 0) return null
    val s = ((if (command && commandFinished > 0) commandFinished else now) - since).coerceAtLeast(0)
    if (command || agentState in listOf("working", "blocked") || agentStep.isNotEmpty()) return when {
        s < 60 -> "${s}s"; s < 3600 -> "%dm %02ds".format(s / 60, s % 60); else -> "%dh %02dm".format(s / 3600, s / 60 % 60)
    }
    val age = when { s < 60 -> return "now"; s < 3600 -> "${s / 60}m"; s < DAY -> "${s / 3600}h"
        s < 7 * DAY -> "${s / DAY}d"; s < 30 * DAY -> "${s / (7 * DAY)}w"; s < 365 * DAY -> "${s / (30 * DAY)}mo"; else -> "${s / (365 * DAY)}y" }
    return if (agentState.isEmpty()) age else "$age ago"
}
