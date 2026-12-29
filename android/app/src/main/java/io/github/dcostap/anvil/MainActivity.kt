package io.github.dcostap.anvil

import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.ui.platform.LocalContext
import androidx.compose.animation.core.Animatable
import androidx.compose.ui.graphics.graphicsLayer
import kotlinx.coroutines.CoroutineStart
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import kotlinx.coroutines.CoroutineScope
import androidx.compose.ui.platform.Clipboard
import androidx.activity.compose.setContent
import androidx.activity.compose.rememberLauncherForActivityResult
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import androidx.activity.enableEdgeToEdge
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.Crossfade
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.compositeOver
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
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.foundation.layout.fillMaxHeight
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
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.core.content.IntentCompat
import androidx.lifecycle.lifecycleScope

class MainActivity : ComponentActivity() {
    private lateinit var swarm: Swarm
    private var preview by mutableStateOf<java.io.File?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        swarm = Swarm.of(this)
        swarm.reload()
        if (savedInstanceState == null) receive(intent)
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) DarkColors else LightColors) {
                val inset = if (BOTTOM_BARS) Modifier.safeDrawingPadding()
                else if (RecordingService.take != null || SpeechService.current != null || SpeechService.error != null)
                    Modifier.statusBarsPadding() else Modifier
                Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).then(inset)) {
                    if (!BOTTOM_BARS) { RecordingBar(); SpeechBar() }
                    Box(Modifier.weight(1f)) { Companion(swarm) }
                    if (BOTTOM_BARS) { RecordingBar(); SpeechBar() }
                }
                preview?.let { file ->
                    RecordingsSheet({ preview = null }, { receive(Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, it)) }, preview = file)
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receive(intent)
    }

    // Another app shared text, photos or files. They wait on home until the user picks a Pi session.
    // A tap on a Followed Session's notification opens its conversation.
    internal fun receive(intent: Intent?) {
        val action = intent?.action
        if (intent?.component?.className == "$packageName.SavedRecording") {
            val name = intent.data?.lastPathSegment?.takeIf { it.matches(recordingName) } ?: return
            val file = java.io.File(recordings(), name)
            getSystemService(android.app.NotificationManager::class.java).cancel(RecordingService.SAVED)
            if (action == Intent.ACTION_VIEW) preview = file
            else receive(Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, audioUri(file)))
            return
        }
        if (action == FollowService.ACTION_OPEN) {
            val (machine, project, terminal) = intent.data?.pathSegments?.takeIf { it.size == 3 } ?: return
            swarm.opening = swarm.follows.firstOrNull { it.machine == machine && it.terminal == terminal }
                ?: Follow(machine, project, terminal, "Pi", null)
            return
        }
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        val uris = if (action == Intent.ACTION_SEND_MULTIPLE) IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
        // Only content that another app gives. A file path would read with this app's rights, such as its private files.
        val (granted, refused) = uris.partition { it.scheme == "content" }
        val text = listOfNotNull(intent.getStringExtra(Intent.EXTRA_SUBJECT), intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString())
            .filter { it.isNotBlank() }.distinct().joinToString("\n\n")
        lifecycleScope.launch {
            val problems = refused.map { "Anvil cannot read this shared file" }.toMutableList()
            val files = granted.mapNotNull { uri ->
                try { attachment(uri) } catch (e: Exception) { problems += e.message ?: "Cannot read a shared file"; null }
            }
            if (text.isNotBlank() || files.isNotEmpty()) swarm.shared = Shared(text, files)
            problems.firstOrNull()?.let { Toast.makeText(this@MainActivity, it, Toast.LENGTH_LONG).show() }
        }
    }

    // The connections run while the app shows, and for the Followed Sessions.
    override fun onStart() {
        super.onStart()
        swarm.start()
        Updates.show(this, true)
    }

    override fun onStop() {
        swarm.stop()
        Updates.show(this, false)
        super.onStop()
    }

}

// Neutral greys with one blue, the same in both themes. Material's defaults tint every surface purple.
private val LightColors = lightColorScheme(
    primary = Color(0xFF214BE2), onPrimary = Color.White, primaryContainer = Color(0xFFDCE3FF), onPrimaryContainer = Color(0xFF0A2178),
    secondaryContainer = Color(0xFFE6E8F0), onSecondaryContainer = Color(0xFF1B1E2B), tertiaryContainer = Color(0xFFFFF0BF),
    background = Color(0xFFF4F4F6), onBackground = Color(0xFF151519), surface = Color(0xFFFCFCFD), onSurface = Color(0xFF151519),
    onSurfaceVariant = Color(0xFF646470), surfaceContainerLowest = Color.White, surfaceContainerLow = Color(0xFFF7F7F9),
    surfaceContainer = Color(0xFFF0F0F2), surfaceContainerHigh = Color(0xFFEAEAED), surfaceContainerHighest = Color(0xFFE3E3E7),
    surfaceVariant = Color(0xFFE8E8EC), outline = Color(0xFF9A9AA4), outlineVariant = Color(0xFFE1E1E5),
    error = Color(0xFFC0362C), onError = Color.White, errorContainer = Color(0xFFFCE4E1), onErrorContainer = Color(0xFF5C1610),
    inverseSurface = Color(0xFF2A2A30), inverseOnSurface = Color(0xFFF2F2F5), inversePrimary = Color(0xFF9DB2FF),
)

private val DarkColors = darkColorScheme(
    primary = Color(0xFF8FA8FF), onPrimary = Color(0xFF0B1A52), primaryContainer = Color(0xFF25356E), onPrimaryContainer = Color(0xFFDCE3FF),
    secondaryContainer = Color(0xFF2A2D38), onSecondaryContainer = Color(0xFFE2E4EE), tertiaryContainer = Color(0xFF4A3F14),
    background = Color(0xFF0E0E11), onBackground = Color(0xFFECECF1), surface = Color(0xFF151518), onSurface = Color(0xFFECECF1),
    onSurfaceVariant = Color(0xFFA1A1AC), surfaceContainerLowest = Color(0xFF0B0B0D), surfaceContainerLow = Color(0xFF1A1A1E),
    surfaceContainer = Color(0xFF1F1F24), surfaceContainerHigh = Color(0xFF28282E), surfaceContainerHighest = Color(0xFF313138),
    surfaceVariant = Color(0xFF2A2A30), outline = Color(0xFF6E6E78), outlineVariant = Color(0xFF2E2E35),
    error = Color(0xFFF2A49C), onError = Color(0xFF5C1610), errorContainer = Color(0xFF3D1A17), onErrorContainer = Color(0xFFFCDAD5),
    inverseSurface = Color(0xFFECECF1), inverseOnSurface = Color(0xFF1F1F24), inversePrimary = Color(0xFF214BE2),
)

private sealed interface Screen {
    data object Machines : Screen
    data object Pair : Screen
    // `incoming` is what another app shared, when the user picked this session for it.
    data class Chat(val link: MachineLink, val project: Project, val terminal: Terminal, val incoming: Shared? = null) : Screen
    // A Terminal Session's screen, or a new shell in the Project when `terminal` is null.
    data class Shell(val link: MachineLink, val project: Project, val terminal: Terminal?) : Screen
    // `root` is the Project's folder, for relative paths.
    data class Folder(val link: MachineLink, val root: String, val path: String, val name: String) : Screen
    data class Text(val link: MachineLink, val root: String, val path: String) : Screen
    data class Note(val note: io.github.dcostap.anvil.Note) : Screen
}

@Composable
private fun Companion(swarm: Swarm) {
    // The screens that Back returns to. The last one shows, over the one before it.
    val stack = remember { mutableStateListOf<Screen>(Screen.Machines) }
    val scope = rememberCoroutineScope()
    // How far the top screen moved to the right: 0 shows it, 1 hides it. A new screen comes in from the right. Back
    // and Android's back swipe move it out, and the screen before it shows behind it. Each screen keeps its loaded
    // state in its link, so the screen behind shows at once.
    val shift = remember { Animatable(0f) }
    var leaving by remember { mutableStateOf(false) }
    suspend fun leave(time: Int) {
        leaving = true
        try {
            shift.animateTo(1f, tween(time, easing = Emphasized))
            if (stack.size > 1) stack.removeAt(stack.lastIndex)
            shift.snapTo(0f)
        } finally { leaving = false }
    }
    val back: () -> Unit = { if (stack.size > 1 && !leaving) scope.launch { leave(170) } }
    val open: (Screen) -> Unit = { screen ->
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            shift.snapTo(1f)
            stack.add(screen)
            shift.animateTo(0f, tween(200, easing = Emphasized))
        }
    }
    PredictiveBackHandler(stack.size > 1 && !leaving) { swipe ->
        try {
            swipe.collect { shift.snapTo(it.progress * 0.25f) }
            leave(140)
        } catch (e: CancellationException) {
            scope.launch { shift.animateTo(0f, tween(140, easing = Emphasized)) }
            throw e
        }
    }
    // A share goes to home, where the user picks the Pi session that gets it.
    LaunchedEffect(swarm.shared) {
        if (swarm.shared != null && stack.size > 1) stack.removeRange(1, stack.size)
    }
    val shown = stack.last()
    // The conversation that shows is seen, so its Followed Session gives no alert.
    val viewing = (shown as? Screen.Chat)?.let { "${it.link.record.machine}/${it.terminal.id}" }
    SideEffect { swarm.viewing = viewing }
    // A tap on a Followed Session's notification, or a recording for a conversation, opens that conversation over home.
    LaunchedEffect(swarm.opening) {
        val follow = swarm.opening ?: return@LaunchedEffect
        swarm.opening = null
        val link = swarm.links.firstOrNull { it.record.machine == follow.machine } ?: return@LaunchedEffect
        val top = stack.last()
        if (top is Screen.Chat && top.link == link && top.terminal.id == follow.terminal) return@LaunchedEffect
        if (stack.size > 1) stack.removeRange(1, stack.size)
        if (link.level != "full") return@LaunchedEffect
        val project = link.projects?.firstOrNull { it.path == follow.project } ?: Project(follow.project, false, emptyList())
        val terminal = project.terminals.firstOrNull { it.id == follow.terminal } ?: Terminal(id = follow.terminal,
            title = follow.title, busy = null, agentState = "", agentMessage = "", agentStep = "", agentModel = "", agentSince = 0,
            isPi = true, activity = 0, commandStarted = 0, commandFinished = 0, commandExit = 0)
        open(Screen.Chat(link, project, terminal))
    }
    var folds by rememberSaveable { mutableStateOf(arrayListOf<String>()) }
    // Home keeps its Machine tab and the scroll position of each Machine's list while other screens show.
    var machine by rememberSaveable { mutableStateOf("") }
    val lists = remember { mutableMapOf<String, LazyListState>() }
    val home = @Composable {
        MachinesScreen(swarm, folds, toggle = { key -> folds = ArrayList(if (key in folds) folds - key else folds + key) },
            machine = machine, pick = { machine = it }, lists = lists,
            selected = (shown as? Screen.Chat)?.let { it.link to it.terminal.id }, pair = { open(Screen.Pair) },
            files = { link, project -> open(Screen.Folder(link, project.path, project.path, project.name)) },
            chat = { link, project, terminal ->
                val next = Screen.Chat(link, project, terminal, swarm.shared)
                if (shown is Screen.Chat) stack[stack.lastIndex] = next else open(next)
            }, shell = { link, project, terminal -> open(Screen.Shell(link, project, terminal)) })
    }
    @Composable
    fun Show(screen: Screen) {
        when (screen) {
            Screen.Machines -> home()
            Screen.Pair -> PairScreen(swarm, paired = { back() }, back = back)
            is Screen.Chat -> BoxWithConstraints { val wide = maxWidth >= 720.dp; Row {
                if (wide) Box(Modifier.weight(0.35f)) { home() }
                Box(Modifier.weight(0.65f)) { key(screen.link, screen.terminal.id) {
                ConversationScreen(screen.link, screen.project, screen.terminal, back, incoming = screen.incoming, took = {
                    swarm.shared = null
                    val index = stack.indexOf(screen)
                    if (index >= 0) stack[index] = screen.copy(incoming = null)
                }, browse = { found ->
                    val root = screen.project.path
                    val path = found.path
                    open(when {
                        found.entry.folder -> Screen.Folder(screen.link, root, path, fileName(path))
                        isNote(path) && !found.outside -> Screen.Note(swarm.notes.open(screen.link, path))
                        else -> Screen.Text(screen.link, root, path)
                    })
                }, actions = {
                    ChatActions(screen.link, screen.project, screen.terminal, { link, project, terminal ->
                        open(Screen.Shell(link, project, terminal))
                    }) { link, project ->
                        open(Screen.Folder(link, project.path, project.path, project.name))
                    }
                })
            } } } }
            is Screen.Folder -> FolderScreen(screen.link, screen.root, screen.path, screen.name, back = back,
                openFolder = { path, name -> open(Screen.Folder(screen.link, screen.root, path, name)) },
                openNote = { open(Screen.Note(swarm.notes.open(screen.link, it))) },
                openText = { open(Screen.Text(screen.link, screen.root, it)) })
            is Screen.Text -> TextFileScreen(screen.link, screen.root, screen.path, back)
            is Screen.Shell -> TerminalScreen(screen.link, screen.project, screen.terminal, back)
            is Screen.Note -> NoteScreen(screen.note, back = back)
        }
    }
    // A change of session replaces the conversation in place, without a slide. On a wide screen, the list stays beside it.
    fun keyOf(screen: Screen): Any = if (screen is Screen.Chat) Screen.Chat::class else screen
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val width = constraints.maxWidth.toFloat()
        val moved = shift.value
        val below = stack.getOrNull(stack.lastIndex - 1)
        // The screen behind composes only while the top screen moves, so it does not read its Machine all the time.
        // Both layers come from one keyed loop, so a screen that goes behind or comes back to the top keeps its state,
        // and its animations, such as home's selected row, run instead of starting at their end.
        val layers = if (below != null && moved > 0f) listOf(below, shown) else listOf(shown)
        for ((index, screen) in layers.withIndex()) key(keyOf(screen)) {
            val top = index == layers.lastIndex
            Box(Modifier.fillMaxSize().graphicsLayer {
                if (top) {
                    translationX = moved * width
                    val scale = 1f - 0.24f * moved.coerceAtMost(0.25f)
                    scaleX = scale; scaleY = scale
                    if (moved > 0f) { shape = RoundedCornerShape(24.dp); clip = true }
                } else translationX = -(1f - moved) * width * 0.08f
            }) {
                Show(screen)
                if (!top) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.2f * (1f - moved))))
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MachinesScreen(swarm: Swarm, folds: List<String>, toggle: (String) -> Unit,
    machine: String, pick: (String) -> Unit, lists: MutableMap<String, LazyListState>,
    selected: Pair<MachineLink, String>?, pair: () -> Unit, files: (MachineLink, Project) -> Unit,
    chat: (MachineLink, Project, Terminal) -> Unit, shell: (MachineLink, Project, Terminal?) -> Unit) {
    // Home shows one Machine at a time, and lists only its Projects. The Machine menu needs only each link's state.
    val links = swarm.links
    val shown = links.firstOrNull { it.record.machine == machine } ?: links.firstOrNull()
    val visible = listOfNotNull(shown?.let { link -> link to key(link) { overview(link) } })
    val list = lists.getOrPut(shown?.record?.machine.orEmpty()) { LazyListState() }
    val colors = MaterialTheme.colorScheme
    // The search filters Projects and sessions in place, as the desktop Sidebar does. It opens every group.
    val (query, search) = remember(shown?.record?.machine, selected) { mutableStateOf<String?>(null) }
    val needle = query?.trim()?.lowercase().orEmpty()
    val searching = needle.isNotEmpty()
    val finder = remember { FocusRequester() }
    BackHandler(query != null) { search(null) }
    var menu by remember { mutableStateOf<Menu?>(null) }
    val snackbar = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    fun tell(text: String) { scope.launch { snackbar.currentSnackbarData?.dismiss(); snackbar.showSnackbar(text) } }
    val actions = SessionActions(scope, clipboard, ::tell, files, chat, shell)
    fun open(link: MachineLink, project: Project, terminal: Terminal) = actions.open(link, project, terminal)
    var now by remember { mutableStateOf(System.currentTimeMillis() / 1000) }
    LaunchedEffect(Unit) { while (true) { delay(1000); now = System.currentTimeMillis() / 1000 } }
    AppScaffold(
        snackbarHost = { SnackbarHost(snackbar) },
        toolbar = { TopAppBar(expandedHeight = barHeight(), title = { MachineSwitcher(links, shown, { pick(it.record.machine) }, pair) }, actions = {
            if (selected == null) {
                RecordingsButton(swarm)
                RecordButton()
            }
            if (links.isNotEmpty()) IconButton(onClick = { search(if (query == null) "" else null) }) {
                Icon(painterResource(R.drawable.ic_search), "Search")
            }
        }, colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background)) },
        panel = {
            Updates.asking?.let { UpdateBanner(it, Modifier.padding(bottom = 4.dp)) }
            if (query != null) {
                SearchField(query, { search(it) }, "Search projects and sessions", Modifier.focusRequester(finder).testTag("home search"))
                Spacer(Modifier.height(8.dp))
                LaunchedEffect(Unit) { if (query.isEmpty()) finder.requestFocus() }
            }
        },
    ) { padding ->
        LazyColumn(Modifier.padding(padding).fillMaxSize().clip(screenCorners)
            .background(colors.surface), state = list, contentPadding = PaddingValues(vertical = 10.dp)) {
            swarm.shared?.let { shared -> item(key = "shared") { SharedBanner(shared, listMotion()) { swarm.shared = null } } }
            if (links.isEmpty()) item(key = "pair") {
                Column(Modifier.fillParentMaxSize().padding(bottom = 48.dp), verticalArrangement = Arrangement.Center,
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Box(Modifier.size(80.dp).background(colors.surfaceContainerHigh, CircleShape), contentAlignment = Alignment.Center) {
                        Icon(painterResource(R.drawable.ic_pair), null, Modifier.size(36.dp), tint = colors.primary)
                    }
                    Spacer(Modifier.height(24.dp))
                    Button(onClick = pair, contentPadding = PaddingValues(horizontal = 28.dp, vertical = 14.dp)) { Text("Pair a Machine", fontSize = 16.sp) }
                }
            }
            for ((link, section) in visible) {
                val offline = link.state as? LinkState.Offline
                if (offline != null && section.projects.isEmpty()) { item(key = "offline:${link.record.machine}") { OfflineMachine(link, offline, listMotion()) }; continue }
                if (link.state != LinkState.Online) item(key = "machine:${link.record.machine}") {
                    MachineLine(link, listMotion(), stale = section.projects.isNotEmpty())
                }
                if (section.loading) item(key = "loading:${link.record.machine}") { ProjectSkeleton(folders = false) }
                section.error?.let { item(key = "error:${link.record.machine}") { Notice(it, listMotion().padding(horizontal = 14.dp, vertical = 6.dp)) } }
                if (section.empty) item(key = "empty:${link.record.machine}") { EmptyProjects(link) }
                // The Projects that desktop Windows show, or that run Terminals, come first, the most recently active
                // first. The others fold by their last activity.
                // A Project that matches shows all its sessions. Otherwise it shows the sessions that match.
                val found = if (!searching) section.projects else section.projects.mapNotNull { project ->
                    if (project.name.lowercase().containsInOrder(needle) || needle in project.path.lowercase()) project
                    else project.terminals.filter { it.displayTitle.lowercase().containsInOrder(needle) }
                        .takeIf { it.isNotEmpty() }?.let { project.copy(terminals = it) }
                }
                if (searching && found.isEmpty()) item(key = "none:${link.record.machine}") {
                    Text("No matches", Modifier.fillMaxWidth().padding(24.dp), color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
                }
                val (shownProjects, idle) = found.partition { it.scratch || it.loaded || it.terminals.isNotEmpty() }
                val buckets = idle.groupBy { it.ageBucket(now) }
                val groups = listOf(Triple("", "", shownProjects.sortedWith(compareByDescending<Project> { link.rank(it) }.thenBy { it.path }))) +
                    PROJECT_GROUPS.mapNotNull { (bucket, label) -> buckets[bucket]?.let { Triple(bucket, label, it.sortedByDescending { p -> p.lastActivity }) } }
                for ((bucket, label, members) in groups) {
                    // A group of idle Projects opens when its key is in `folds`.
                    val groupId = "projects:$bucket:${link.record.machine}"
                    if (bucket.isNotEmpty()) {
                        item(key = groupId) { FoldLine(label, groupId !in folds && !searching, members.size, listMotion()) { toggle(groupId) } }
                        if (groupId !in folds && !searching) continue
                    }
                    for (project in members) {
                        val id = "${link.record.machine}/${project.path}"
                        // A Project that the desktop shows has the desktop Sidebar's fold, and a tap folds it there.
                        // Another Project, a Machine before `projects.fold`, or a phone with View access, which the
                        // Machine refuses `projects.fold`, folds on this phone only.
                        val shared = project.loaded && "projects.fold" in link.features && link.level == "full"
                        val folded = if (shared) link.folding[project.path] ?: project.collapsed else project.collapsed != (id in folds)
                        val collapsed = folded && !searching
                        item(key = "project:$id") { ProjectHeader(project, collapsed, listMotion(), { menu = Menu(link, project) }) {
                            when {
                                project.terminals.isEmpty() -> menu = Menu(link, project)
                                shared -> scope.launch {
                                    try { link.fold(project, !folded) }
                                    catch (e: CancellationException) { throw e }
                                    catch (e: Exception) { tell(e.message ?: "The fold did not reach the desktop") }
                                }
                                else -> toggle(id)
                            }
                        } }
                        if (collapsed) continue
                        // Snoozed sessions fold at the end of the Project, as on the desktop.
                        val ages = link.ordered(project.terminals)
                            .groupBy { if (it.snoozedUntil > now) "Snoozed" else it.ageGroup(now) }
                        for (age in listOf("", "Older than a week", "Older than a month", "Snoozed")) {
                            val terminals = ages[age] ?: continue
                            if (age.isNotEmpty()) {
                                val ageId = "age:$age:$id"
                                item(key = ageId) { FoldLine(age, ageId !in folds && !searching, terminals.size, listMotion().padding(start = 24.dp)) { toggle(ageId) } }
                                if (ageId !in folds && !searching) continue
                            }
                            items(terminals, key = { "terminal:$id/${it.id}" }) { terminal ->
                                TerminalRow(terminal, now, selected == (link to terminal.id), swarm.followed(link.record.machine, terminal.id), link.reviving == terminal.id,
                                    listMotion(), { menu = Menu(link, project, terminal) }) { open(link, project, terminal) }
                            }
                        }
                    }
                }
            }
        }
    }
    menu?.let { SessionMenuSheet(it, actions, now) { next -> menu = next } }
}

// The actions of the long-press menu of a Project or Terminal Session. Home and the tabs of a conversation share them.
private class SessionActions(val scope: CoroutineScope, val clipboard: Clipboard, val tell: (String) -> Unit,
    val files: (MachineLink, Project) -> Unit, val chat: (MachineLink, Project, Terminal) -> Unit,
    val shell: (MachineLink, Project, Terminal?) -> Unit) {
    fun copy(text: String, done: String) {
        scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Anvil", text))); tell(done) }
    }
    // A tap prefers the conversation. The Terminal menu item always opens the shell, including Pi's TUI.
    fun open(link: MachineLink, project: Project, terminal: Terminal?, asTerminal: Boolean = false) {
        if (link.reviving != null) return
        if (terminal?.deferred == true) {
            if (link.state != LinkState.Online) return tell("The Machine is not connected")
            if (link.level != "full") return tell("To resume a session, pair again with a Full control code.")
            if ("terminal.revive" !in link.features) return tell("Update Anvil on ${link.record.name} to resume sessions here.")
            scope.launch {
                try { open(link, project, link.revive(project, terminal), asTerminal) }
                catch (e: CancellationException) { throw e }
                catch (e: Exception) { tell(e.message ?: "The session did not resume") }
            }
        } else if (terminal?.isPi == true && !asTerminal) {
            if (link.level != "full") tell("This phone has View access. To open Pi, pair again with a Full control code.")
            else chat(link, project, terminal)
        } else if ((if (terminal == null) "terminal.start" else "terminal.attach") !in link.features) {
            tell("Update Anvil on ${link.record.name} to open its Terminals here.")
        } else shell(link, project, terminal)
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
            link.interrupt(project.path, terminal.id)
            tell("Stopped ${terminal.displayTitle}")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { tell(e.message ?: "Pi did not stop") }
    }
}

@Composable
private fun SessionMenuSheet(shown: Menu, actions: SessionActions, now: Long, change: (Menu?) -> Unit) {
    val context = LocalContext.current
    val swarm = remember { Swarm.of(context) }
    with(actions) {
        val (link, project, terminal) = shown
        val full = link.level == "full"
        if (terminal != null && shown.snoozing) MenuSheet("Snooze ${terminal.displayTitle}", { change(null) },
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
        else MenuSheet(terminal?.displayTitle ?: project.name, { change(null) }, buildList {
            if (terminal == null) {
                // This Machine has no folder for a Project on another Machine, so nothing can start or open there.
                if (!project.elsewhere) {
                    if (full && "pi.new" in link.features) add(MenuItem("New Pi", R.drawable.agent_pi) { newPi(link, project) })
                    if (full && "terminal.start" in link.features) add(MenuItem("New Terminal", R.drawable.ic_code) { open(link, project, null) })
                    add(MenuItem("Files", R.drawable.ic_folder) { files(link, project) })
                }
                add(MenuItem("Copy Path", R.drawable.ic_copy) { copy(project.folder, "Copied the path") })
            } else {
                if (terminal.deferred && !shown.opened) add(MenuItem("Resume", R.drawable.ic_play) { open(link, project, terminal) })
                else if (terminal.isPi && !shown.opened) add(MenuItem("Open", R.drawable.ic_chat) { open(link, project, terminal) })
                if (!terminal.deferred || terminal.isPi || shown.opened)
                    add(MenuItem("Terminal", R.drawable.ic_code) { open(link, project, terminal, asTerminal = true) })
                if (terminal.isPi && full && terminal.working) add(MenuItem("Stop", R.drawable.ic_stop) { stop(link, project, terminal) })
                if (terminal.isPi && !terminal.deferred) {
                    if (swarm.followed(link.record.machine, terminal.id)) add(MenuItem("Stop notifying", R.drawable.ic_notify_off) {
                        swarm.unfollow(link.record.machine, terminal.id)
                    })
                    else add(MenuItem("Notify me", R.drawable.ic_notify) {
                        // Without the permission, Android hides the notifications, but the session is still followed.
                        if (Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
                            android.content.pm.PackageManager.PERMISSION_GRANTED)
                            (context as? android.app.Activity)?.requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 1)
                        swarm.follow(link, project, terminal)
                    })
                }
                if (full && "terminal.snooze" in link.features) {
                    add(MenuItem("Snooze", R.drawable.ic_snooze, keep = true) { change(shown.copy(snoozing = true)) })
                    if (terminal.snoozedUntil > now) add(MenuItem("Remove Snooze", R.drawable.ic_snooze) { snooze(link, project, terminal, null) })
                }
                if (full && "terminal.close" in link.features) add(MenuItem("Close", R.drawable.ic_close) { close(link, project, terminal) })
                if (terminal.isPi && terminal.agentName.isNotEmpty()) add(MenuItem("Copy Agent Address", R.drawable.ic_copy) {
                    copy(JSONObject().put("type", "anvil-agent-address").put("project", "anvil-machine://${link.record.machine}/${project.path}")
                        .put("terminal", terminal.id).put("name", terminal.agentName).toString(), "Copied the Agent Address")
                })
                // An agent reads and types in a shell through this address, as with the desktop's Copy Terminal Address.
                if (!terminal.isPi && !terminal.deferred) add(MenuItem("Copy Terminal Address", R.drawable.ic_copy) {
                    copy(JSONObject().put("type", "anvil-terminal-address").put("project", "anvil-machine://${link.record.machine}/${project.path}")
                        .put("terminal", terminal.id).put("title", terminal.title.ifBlank { "Terminal" }).toString(), "Copied the Terminal Address")
                })
            }
        })
    }
}

// A search field at the top of a picker. A cross clears it.
@Composable
fun SearchField(query: String, change: (String) -> Unit, placeholder: String, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.padding(horizontal = 16.dp).fillMaxWidth().background(colors.surfaceContainer, RoundedCornerShape(14.dp))
        .padding(start = 14.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(painterResource(R.drawable.ic_search), null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
        BasicTextField(query, change, modifier.weight(1f).padding(vertical = 13.dp), singleLine = true,
            textStyle = LocalTextStyle.current.copy(color = colors.onSurface, fontSize = 16.sp), cursorBrush = SolidColor(colors.primary),
            decorationBox = { field ->
                if (query.isEmpty()) Text(placeholder, color = colors.onSurfaceVariant, fontSize = 16.sp)
                field()
            })
        AnimatedVisibility(query.isNotEmpty(), enter = fadeIn(tween(120)), exit = fadeOut(tween(120))) {
            IconButton(onClick = { change("") }, Modifier.size(36.dp)) {
                Icon(painterResource(R.drawable.ic_close), "Clear", Modifier.size(16.dp), tint = colors.onSurfaceVariant)
            }
        }
    }
}

fun String.containsInOrder(letters: String): Boolean {
    var at = 0
    for (letter in letters) { at = indexOf(letter, at); if (at < 0) return false; at++ }
    return true
}

// Idle Projects fold into these groups by their last activity, as on the desktop Sidebar.
private val PROJECT_GROUPS = listOf("week" to "Last week", "month" to "Last month", "older" to "Older")

private fun Project.ageBucket(now: Long): String {
    val activity = lastActivity
    return when {
        activity <= 0 -> "older"
        now - activity < 7 * DAY -> "week"
        now - activity < 30 * DAY -> "month"
        else -> "older"
    }
}

// What another app shared, until the user taps a Pi session for it.
@Composable
private fun SharedBanner(shared: Shared, modifier: Modifier, cancel: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val count = shared.attachments.size
    val what = when {
        count == 0 -> "the text"
        shared.attachments.all { it.image } -> if (count == 1) "the photo" else "$count photos"
        else -> if (count == 1) "the file" else "$count files"
    }
    Row(modifier.padding(horizontal = 12.dp, vertical = 6.dp).fillMaxWidth().background(colors.primaryContainer, RoundedCornerShape(16.dp))
        .padding(start = 16.dp, end = 4.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text("Tap a Pi session to send $what", Modifier.weight(1f).padding(vertical = 10.dp), color = colors.onPrimaryContainer,
            fontSize = 14.sp, fontWeight = FontWeight.Medium)
        TextButton(onClick = cancel) { Text("Cancel") }
    }
}

@Composable
private fun UpdateBanner(version: String, modifier: Modifier) {
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    Row(modifier.padding(horizontal = 12.dp, vertical = 6.dp).fillMaxWidth().background(colors.primaryContainer, RoundedCornerShape(16.dp))
        .padding(start = 16.dp, end = 4.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text("Anvil $version is ready", Modifier.weight(1f).padding(vertical = 10.dp), color = colors.onPrimaryContainer,
            fontSize = 14.sp, fontWeight = FontWeight.Medium)
        TextButton(onClick = { Updates.confirm(context.applicationContext) }) { Text("Install") }
    }
}

@Composable
private fun EmptyProjects(link: MachineLink) {
    Text("No projects on ${link.record.name}", Modifier.padding(18.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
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

// The title names the current Machine, with the dot of its link. A tap opens a menu with each paired Machine and, last,
// Pair a Machine. Before the first pairing, the title is the app's name, and home shows Pair a Machine.
@Composable
private fun MachineSwitcher(links: List<MachineLink>, current: MachineLink?, pick: (MachineLink) -> Unit, pair: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    if (links.isEmpty()) return Text("Anvil", fontWeight = FontWeight.SemiBold, letterSpacing = (-0.4).sp)
    var open by remember { mutableStateOf(false) }
    @Composable
    fun Dot(link: MachineLink) {
        val dot by animateColorAsState(when (link.state) {
            LinkState.Online -> Color(0xFF34A853)
            LinkState.Connecting -> colors.outline
            is LinkState.Offline -> colors.error
        }, tween(200), label = "dot")
        Box(Modifier.size(8.dp).background(dot, CircleShape))
    }
    // The press area reaches past the text, so the text lines up with the title's place.
    Box(Modifier.offset(x = (-10).dp)) {
        Row(Modifier.press(RoundedCornerShape(12.dp)) { open = true }.padding(horizontal = 10.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(current?.record?.name ?: "No Machine", Modifier.weight(1f, fill = false), fontWeight = FontWeight.SemiBold,
                letterSpacing = (-0.4).sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            current?.let { Dot(it) }
            Icon(painterResource(R.drawable.ic_chevron), "Machines", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
        }
        DropdownMenu(open, { open = false }) {
            for (link in links) DropdownMenuItem({ Text(link.record.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                { open = false; pick(link) }, leadingIcon = { Dot(link) },
                trailingIcon = { if (link == current) Icon(painterResource(R.drawable.ic_check), "Shown", Modifier.size(18.dp)) })
            if (links.isNotEmpty()) HorizontalDivider()
            DropdownMenuItem({ Text("Pair a Machine") }, { open = false; pair() },
                leadingIcon = { Icon(painterResource(R.drawable.ic_pair), null, Modifier.size(20.dp)) })
        }
    }
}

// A Machine's name with a dot for its link: green online, grey while it connects, red while it cannot connect. With
// `stale`, the list below is the last one that the Machine sent.
@Composable
private fun MachineLine(link: MachineLink, modifier: Modifier = Modifier, stale: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    val state = link.state
    val dot by animateColorAsState(when (state) {
        LinkState.Online -> Color(0xFF34A853)
        LinkState.Connecting -> colors.outline
        is LinkState.Offline -> colors.error
    }, tween(200), label = "dot")
    Row(modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Box(Modifier.size(8.dp).background(dot, CircleShape))
        Text(link.record.name, fontSize = 15.sp, fontWeight = FontWeight.Medium, maxLines = 1)
        val moving = LocalTextStyle.current.copy(brush = shimmer(colors.onSurfaceVariant))
        when (state) {
            LinkState.Online -> {}
            LinkState.Connecting -> Text(if (stale) "Reconnecting" else "Connecting", style = moving, fontSize = 14.sp, maxLines = 1)
            is LinkState.Offline -> {
                Text(state.reason ?: "Offline", Modifier.weight(1f, fill = false), color = colors.onSurfaceVariant, fontSize = 14.sp,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("Retrying", style = moving, fontSize = 14.sp, maxLines = 1)
            }
        }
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
    var invite by remember { mutableStateOf<PairInvite?>(null) }
    val scan = rememberLauncherForActivityResult(ScanContract()) { result ->
        result.contents?.let { text ->
            val parsed = PairInvite.parse(text)
            if (parsed == null) error = "This is not an Anvil pairing code."
            else {
                invite = parsed
                host = parsed.host
                port = parsed.port.toString()
                code = parsed.code
                error = null
            }
        }
    }
    val scope = rememberCoroutineScope()
    val portNumber = port.toIntOrNull()?.takeIf { it in 1..65535 }
    AppScaffold(
        toolbar = {
            TopAppBar(expandedHeight = barHeight(), title = { Text("Pair a Machine") }, navigationIcon = { TextButton(onClick = back) { Text("Back") } })
        },
    ) { padding ->
        Column(
            Modifier.padding(padding).verticalScroll(rememberScrollState()).padding(16.dp).fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (LocalContext.current.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY))
                TextButton(enabled = !pairing, onClick = { scan.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                .setBeepEnabled(false).setBarcodeImageEnabled(false).setPrompt("Scan the code on the PC")) }) { Text("Scan QR code") }
            OutlinedTextField(host, { host = it.trim(); invite = null }, label = { Text("Host") }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                modifier = Modifier.fillMaxWidth().testTag("host"))
            OutlinedTextField(port, { port = it.filter(Char::isDigit); invite = null }, label = { Text("Port") }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                modifier = Modifier.fillMaxWidth().testTag("port"))
            OutlinedTextField(code, { code = it.filter(Char::isDigit).take(6) }, label = { Text("Pairing code") },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                modifier = Modifier.fillMaxWidth().testTag("code"))
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Button(
                enabled = !pairing && host.isNotEmpty() && portNumber != null && (code.length == 6 || code.isEmpty() && swarm.links.any { !it.record.pin.isNullOrEmpty() }),
                onClick = {
                    pairing = true
                    error = null
                    scope.launch {
                        try {
                            val qr = invite
                            val link = try { swarm.pair(host, portNumber!!, code, Build.MODEL, qr?.pin.orEmpty(), qr?.alternate) }
                            catch (e: MachineError) {
                                if (e.code != "offline" || qr?.alternate == null) throw e
                                swarm.pair(qr.alternate, qr.port, code, Build.MODEL, qr.pin, qr.host)
                            }
                            paired(link)
                        } catch (e: MachineError) {
                            error = e.message
                        } catch (e: Exception) {
                            Log.w("AnvilMachine", "The pairing failed", e)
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
    // The link keeps the last list, so home shows it at once after a conversation and lists again behind it.
    val projects = link.projects
    val error = link.listError
    DisposableEffect(link) {
        link.watch()
        onDispose { link.unwatch() }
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
    Row(modifier.fillMaxWidth().press(onLongClick = longClick, onClick = click).padding(start = 16.dp, end = 16.dp, top = 14.dp, bottom = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        ProjectBadge(project, 23.dp)
        Text(project.name, Modifier.weight(1f), fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        AnimatedVisibility(collapsed, enter = fadeIn(tween(160)), exit = fadeOut(tween(120))) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("${project.terminals.size}", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp)
                Chevron(true, Modifier.size(15.dp))
            }
        }
    }
}

// The first letter of the Project's name on a tint that its name picks, as on the desktop Sidebar.
@Composable
private fun ProjectBadge(project: Project, size: androidx.compose.ui.unit.Dp) {
    val color = remember(project.name) {
        val hash = project.name.toByteArray().fold(0) { n, b -> (n * 31 + (b.toInt() and 255)) % 65521 }
        badgeColors[hash % badgeColors.size]
    }
    Box(Modifier.size(size).background(color.copy(alpha = 0.18f), RoundedCornerShape(size * 0.26f)), contentAlignment = Alignment.Center) {
        Text(project.name.take(1).uppercase(), color = if (isSystemInDarkTheme()) Color.White else color,
            fontSize = (size.value * 0.6f).sp, lineHeight = (size.value * 0.74f).sp, fontWeight = FontWeight.Bold)
    }
}

@Composable
private fun TerminalRow(terminal: Terminal, now: Long, selected: Boolean, followed: Boolean, reviving: Boolean, modifier: Modifier, longClick: () -> Unit,
    open: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val mark = terminal.mark
    // The open session's fill fades in and out.
    val fill by animateColorAsState(if (selected) colors.primary.copy(alpha = 0.1f) else colors.primary.copy(alpha = 0f),
        tween(250, easing = Emphasized), label = "selected")
    Row(modifier.padding(start = 24.dp, end = 8.dp).fillMaxWidth().press(RoundedCornerShape(10.dp), longClick, open).background(fill)
        .padding(horizontal = 8.dp, vertical = 7.dp), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
        if (mark == null) Text("›_", Modifier.size(18.dp), fontSize = 12.sp, color = colors.onSurfaceVariant)
        else Icon(painterResource(mark), terminal.agentModel.ifBlank { "Pi" }, Modifier.padding(top = 2.dp).size(18.dp),
            tint = if (mark == R.drawable.agent_openai || mark == R.drawable.agent_pi) colors.onSurface else Color.Unspecified)
        Column(Modifier.weight(1f)) {
            val title = terminal.title.ifBlank { if (terminal.isPi) "Pi" else "Terminal" }
            if (terminal.deferred) RowTitle(title.trimStart { it in '\u2800'..'\u28ff' }.trimStart(), colors.onSurfaceVariant)
            else RowTitle(title, colors.onSurface)
            val status = if (reviving) "Resuming…" to Tone.Normal else terminal.status()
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
        if (followed) Icon(painterResource(R.drawable.ic_notify), "Notifies", Modifier.padding(top = 3.dp).size(14.dp),
            tint = colors.onSurfaceVariant)
    }
}

// Its own scope, so a turning spinner redraws only the title.
@Composable
private fun RowTitle(title: String, color: Color) {
    Text(spinning(title), color = color, fontSize = 15.sp, lineHeight = 20.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
}

// The mark of a Pi session's model maker, or null for another Terminal Session.
internal val Terminal.mark: Int? get() = when {
    !isPi -> null
    agentModel.contains("gpt", true) -> R.drawable.agent_openai
    agentModel.contains("claude", true) || agentModel.contains("fable", true) -> R.drawable.agent_claude
    agentModel.contains("deepseek", true) -> R.drawable.agent_deepseek
    agentModel.contains("gemini", true) -> R.drawable.agent_google
    else -> R.drawable.agent_pi
}

// The conversation's toolbar: the Project's files, and the menu of home's session row.
@Composable
private fun ChatActions(link: MachineLink, project: Project, terminal: Terminal, shell: (MachineLink, Project, Terminal?) -> Unit,
    files: (MachineLink, Project) -> Unit) {
    val found = overview(link).projects.firstOrNull { it.path == project.path } ?: project
    val listed = found.terminals.firstOrNull { it.id == terminal.id } ?: terminal
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    val tell: (String) -> Unit = { android.widget.Toast.makeText(context, it, android.widget.Toast.LENGTH_SHORT).show() }
    val actions = SessionActions(scope, clipboard, tell, files, { _, _, _ -> }, shell)
    var menu by remember { mutableStateOf<Menu?>(null) }
    var now by remember { mutableStateOf(System.currentTimeMillis() / 1000) }
    val afterKeyboard = rememberAfterKeyboard()
    if (!found.elsewhere) IconButton(onClick = { afterKeyboard { files(link, found) } }) { Icon(painterResource(R.drawable.ic_folder), "Files") }
    IconButton(onClick = { afterKeyboard {
        now = System.currentTimeMillis() / 1000
        // The list can lack the Agent Name that the open conversation already knows.
        val named = if (listed.agentName.isNotEmpty()) listed else listed.copy(agentName = link.chat(listed.id).setup?.name.orEmpty())
        menu = Menu(link, found, named, opened = true)
    } }) { Icon(painterResource(R.drawable.ic_more), "More") }
    menu?.let { SessionMenuSheet(it, actions, now) { next -> menu = next } }
}

// As on the desktop, a step means work, such as Pi that waits for its subagents after its turn. A question does not.
internal val Terminal.working: Boolean get() = agentState != "blocked" && (agentState == "working" || agentStep.isNotEmpty())

// The long-press menu of a Project, or of one of its Terminal Sessions. `opened` is the menu of the open conversation.
private data class Menu(val link: MachineLink, val project: Project, val terminal: Terminal? = null, val snoozing: Boolean = false,
    val opened: Boolean = false)

// The Sidebar's Snooze times.
private val SNOOZE_HOURS = listOf(0.5, 1.0, 2.0, 3.0, 4.0, 12.0, 24.0, 48.0, 72.0, 120.0, 240.0)

// `keep` leaves the sheet open, for an item that opens another sheet.
internal class MenuItem(val label: String, val icon: Int, val keep: Boolean = false, val action: () -> Unit)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun MenuSheet(title: String, dismiss: () -> Unit, items: List<MenuItem>) {
    val colors = MaterialTheme.colorScheme
    AppSheet(dismiss) {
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

internal enum class Tone { Normal, Warn, Error, Result }

@Composable
private fun toneColor(tone: Tone): Color = when (tone) {
    Tone.Normal -> MaterialTheme.colorScheme.onSurfaceVariant
    Tone.Warn -> Color(0xFFE08A00)
    Tone.Error -> MaterialTheme.colorScheme.error
    Tone.Result -> MaterialTheme.colorScheme.primary
}

// What the Terminal's agent does, as the desktop Sidebar's agent line says it. Without an agent, a running command
// shows as Running. Returns null when there is nothing to say.
internal fun Terminal.status(): kotlin.Pair<String, Tone>? {
    if (deferred) return "Offloaded" to Tone.Normal
    val state = agentState.ifEmpty { if (agentStep.isNotEmpty()) "working" else "" }
    if (agentStep.isNotBlank() && state != "blocked") return agentStep to Tone.Normal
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
