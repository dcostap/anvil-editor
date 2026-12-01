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
    Scaffold(
        topBar = { TopAppBar(title = { Text("Anvil") }, actions = { TextButton(onClick = pair) { Text("Pair a Machine") } }) },
    ) { padding ->
        LazyColumn(Modifier.padding(padding).fillMaxSize().clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp))
            .background(MaterialTheme.colorScheme.surface)) {
            for ((link, section) in sections) {
                item { ListItem(headlineContent = { Text(link.record.host) }, trailingContent = { LinkStateText(link.state) }) }
                section.error?.let { item { Text(it, color = MaterialTheme.colorScheme.error) } }
                for (project in section.projects) {
                    item { ListItem(headlineContent = { Text(project.name) }, trailingContent = { Text("Files ›") },
                        modifier = Modifier.clickable { files(link, project) }) }
                    items(project.terminals) { terminal ->
                        TerminalRow(terminal, section.now, if (terminal.isPi && link.level == "full")
                            Modifier.clickable { chat(link, project, terminal) } else Modifier)
                    }
                }
            }
        }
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

private data class Overview(val projects: List<Project>, val error: String?, val now: Long)

@Composable
private fun overview(link: MachineLink): Overview {
    var projects by remember(link) { mutableStateOf(emptyList<Project>()) }
    var error by remember(link) { mutableStateOf<String?>(null) }
    var now by remember { mutableStateOf(System.currentTimeMillis() / 1000) }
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
            now = System.currentTimeMillis() / 1000
            delay(2000)
        }
    }
    return Overview(projects, error, now)
}

@Composable
private fun TerminalRow(terminal: Terminal, now: Long, modifier: Modifier) {
    val status = terminal.status(now)
    ListItem(
        headlineContent = { Text(terminal.title.ifEmpty { "Terminal" }) },
        supportingContent = status?.let { (text, tone) -> { Text(text, color = toneColor(tone)) } },
        trailingContent = if (terminal.agentModel.isEmpty()) null else ({ Text(terminal.agentModel) }),
        modifier = modifier.padding(start = 16.dp),
    )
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
private fun Terminal.status(now: Long): kotlin.Pair<String, Tone>? {
    val state = agentState.ifEmpty { if (agentStep.isNotEmpty()) "working" else "" }
    fun line(vararg parts: String) = parts.filter { it.isNotEmpty() }.joinToString(" · ")
    return when (state) {
        "blocked" -> line("Waiting for you", agentMessage) to Tone.Warn
        "working" -> line(agentStep.ifEmpty { agentMessage }.ifEmpty { "Working" },
            if (agentSince > 0) duration(now - agentSince) else "") to Tone.Normal
        "done" -> line("Done", agentMessage) to Tone.Result
        "error" -> line("Error", agentMessage) to Tone.Error
        "idle" -> "Idle" to Tone.Normal
        "" -> if (busy == true) "Running" to Tone.Normal else null
        else -> line(state, agentMessage) to Tone.Normal
    }
}

// A short duration such as "8s", "3m 05s" or "1h 20m", as the desktop shows it.
private fun duration(seconds: Long): String {
    val s = maxOf(0L, seconds)
    return when {
        s < 60 -> "${s}s"
        s < 3600 -> "%dm %02ds".format(s / 60, s % 60)
        else -> "%dh %02dm".format(s / 3600, s % 3600 / 60)
    }
}
