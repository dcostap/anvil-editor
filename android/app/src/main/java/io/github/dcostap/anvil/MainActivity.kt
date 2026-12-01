package io.github.dcostap.anvil

import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.ui.Alignment
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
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
    val back: () -> Unit = { stack.removeAt(stack.lastIndex) }
    BackHandler(stack.size > 1, back)
    val shown = stack.last()
    val home = @Composable {
        MachinesScreen(swarm, pair = { stack.add(Screen.Pair) },
            files = { link, project -> stack.add(Screen.Folder(link, project.path, project.name)) },
            chat = { link, project, terminal ->
                val next = Screen.Chat(link, project, terminal)
                if (shown is Screen.Chat) stack[stack.lastIndex] = next else stack.add(next)
            })
    }
    when (shown) {
        Screen.Machines -> home()
        Screen.Pair -> PairScreen(swarm, paired = { back() }, back = back)
        is Screen.Chat -> BoxWithConstraints {
            val wide = maxWidth >= 720.dp
            Row {
                if (wide) Box(Modifier.weight(0.35f)) { home() }
                Box(Modifier.weight(0.65f)) { key(shown.link, shown.terminal.id) {
                    ConversationScreen(shown.link, shown.project, shown.terminal, back) {
                        stack.add(Screen.Folder(shown.link, shown.project.path, shown.project.name))
                    }
                } }
            }
        }
        is Screen.Folder -> FolderScreen(shown.link, shown.path, shown.name, back = back,
            openFolder = { path, name -> stack.add(Screen.Folder(shown.link, path, name)) },
            openNote = { stack.add(Screen.Note(swarm.notes.open(shown.link, it))) })
        is Screen.Note -> NoteScreen(shown.note, back = back)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MachinesScreen(swarm: Swarm, pair: () -> Unit, files: (MachineLink, Project) -> Unit,
    chat: (MachineLink, Project, Terminal) -> Unit) {
    val sections = swarm.links.map { link -> link to key(link) { overview(link) } }
    val colors = MaterialTheme.colorScheme
    var projectsOpen by remember { mutableStateOf(false) }
    val noSessions = sections.none { (_, section) -> section.projects.any { p -> p.terminals.any { it.isPi } } }
    Scaffold(
        containerColor = colors.background,
        topBar = { TopAppBar(title = { Text("Anvil", fontWeight = FontWeight.SemiBold, letterSpacing = (-0.8).sp) }, actions = {
            if (sections.isNotEmpty()) IconButton(onClick = pair) {
                Icon(painterResource(R.drawable.ic_pair), "Pair a Machine")
            }
        }, colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background)) },
        floatingActionButton = { if (sections.isNotEmpty()) ExtendedFloatingActionButton(onClick = { projectsOpen = true },
            icon = { Icon(painterResource(R.drawable.ic_folder), "Projects") }, text = { Text("Projects") },
            containerColor = colors.primary, contentColor = colors.onPrimary) },
    ) { padding ->
        LazyColumn(Modifier.padding(padding).fillMaxSize().clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp))
            .background(colors.surface), contentPadding = PaddingValues(top = 10.dp, bottom = 84.dp)) {
            if (sections.isEmpty()) item { Button(onClick = pair, modifier = Modifier.padding(18.dp)) { Text("Pair a Machine") } }
            for ((link, section) in sections) {
                if (link.state != LinkState.Online) item { ListItem(headlineContent = { Text(link.record.host) }, supportingContent = { LinkStateText(link.state) }) }
                if (section.loading) item { ProjectSkeleton(folders = false) }
                section.error?.let { item { Text(it, color = colors.error) } }
                if (section.empty) item { EmptyProjects(link) }
                for (project in section.projects) {
                    if (noSessions) item { ProjectRow(project) { files(link, project) } }
                    items(project.terminals.filter { it.isPi }, key = { "${link.record.machine}/${it.id}" }) { terminal ->
                        TerminalRow(terminal, project, link.record.host, if (link.level == "full")
                            Modifier.clickable { chat(link, project, terminal) } else Modifier)
                    }
                }
            }
        }
    }
    if (projectsOpen) ModalBottomSheet(onDismissRequest = { projectsOpen = false }, containerColor = colors.surface) {
        LazyColumn(contentPadding = PaddingValues(bottom = 16.dp)) {
            for ((link, section) in sections) {
                item { ListItem(headlineContent = { Text(link.record.host, fontWeight = FontWeight.SemiBold) }, trailingContent = { LinkStateText(link.state) }) }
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
    val bar = Modifier.background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.08f), RoundedCornerShape(4.dp))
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
    Row(Modifier.fillMaxWidth().clickable(onClick = open).padding(horizontal = 18.dp, vertical = 13.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(painterResource(R.drawable.ic_folder), null, Modifier.size(19.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(project.name, fontSize = 16.sp)
    }
}

@Composable
private fun LinkStateText(state: LinkState) {
    when (state) {
        LinkState.Connecting -> Text("Connecting")
        LinkState.Online -> Text("Online", color = MaterialTheme.colorScheme.primary)
        is LinkState.Offline -> Text(state.reason, color = MaterialTheme.colorScheme.error)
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
private fun TerminalRow(terminal: Terminal, project: Project, host: String, modifier: Modifier) {
    val status = terminal.status()
    val colors = MaterialTheme.colorScheme
    Column(modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 11.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
            Icon(painterResource(R.drawable.ic_folder), null, Modifier.size(15.dp), tint = colors.onSurfaceVariant)
            Text(project.name, Modifier.weight(1f), fontSize = 14.sp, lineHeight = 18.sp, color = colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            status?.let { (label, tone) -> Text(label, fontSize = 13.sp, lineHeight = 18.sp, color = toneColor(tone)) }
        }
        Text(terminal.displayTitle, color = colors.onSurface, fontSize = 17.sp, lineHeight = 22.sp,
            fontWeight = FontWeight.Medium, letterSpacing = (-0.2).sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
        Text(listOf(terminal.agentMessage.takeIf { terminal.agentState == "blocked" }.orEmpty(), terminal.agentModel, host)
            .filter { it.isNotBlank() }.joinToString(" · "), fontSize = 13.sp, lineHeight = 18.sp, color = colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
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
        "blocked" -> "Waiting for you" to Tone.Warn
        "working" -> "Working" to Tone.Result
        "done" -> "Done" to Tone.Normal
        "error" -> "Error" to Tone.Error
        "idle" -> "Idle" to Tone.Normal
        "" -> if (busy == true) "Running" to Tone.Normal else null
        else -> state to Tone.Normal
    }
}
