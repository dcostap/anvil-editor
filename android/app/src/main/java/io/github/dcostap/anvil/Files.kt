package io.github.dcostap.anvil

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.text.format.DateUtils
import android.text.format.Formatter
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.statusBars
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.Clipboard
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

// An entry of a folder on a Machine. `modified` is in seconds.
class FileEntry(val name: String, val folder: Boolean, val size: Long, val modified: Long)

internal enum class FileSort(val label: String) { Name("Name"), Modified("Date"), Size("Size") }

// How folders list. It applies to every folder until the app stops.
private object Browse {
    var sort by mutableStateOf(FileSort.Name)
    var hidden by mutableStateOf(false)
}

private val IMAGES = setOf("png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif")
private val TEXTS = setOf("txt", "log", "json", "jsonc", "lua", "c", "h", "cpp", "hpp", "cc", "kt", "kts", "java", "js", "cjs",
    "mjs", "ts", "tsx", "jsx", "py", "rs", "go", "zig", "toml", "yaml", "yml", "xml", "html", "htm", "css", "scss", "sh", "bat",
    "cmd", "ps1", "ini", "cfg", "conf", "csv", "tsv", "sql", "gradle", "properties", "cs", "rb", "php", "swift", "glsl", "hlsl",
    "asm", "s", "diff", "patch", "gitignore", "gitattributes", "editorconfig", "env", "lock", "build", "scm", "vue", "svelte")
private val TEXT_NAMES = setOf("makefile", "dockerfile", "license", "readme", "changelog", "authors", "copying")
// Share and Download read a file in parts of this size, from a Machine with `files.read.range`.
private const val PART = 1 shl 20
// Other files up to this size open as text, unless they hold NUL bytes.
private const val TEXT_GUESS = 512 * 1024

private fun extension(name: String) = name.substringAfterLast('.', "").lowercase()
internal fun isNote(name: String) = extension(name) == "md" || extension(name) == "markdown"
internal fun isImage(name: String) = extension(name) in IMAGES
private fun isText(name: String) = extension(name) in TEXTS || name.lowercase() in TEXT_NAMES
internal fun opensHere(entry: FileEntry) = entry.folder || isNote(entry.name) || isImage(entry.name) || isText(entry.name) ||
    entry.size <= TEXT_GUESS

internal fun mimeOf(name: String): String = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension(name))
    ?: if (isText(name) || isNote(name)) "text/plain" else "application/octet-stream"

internal fun MachineLink.child(folder: String, name: String) = folder.trimEnd('/', '\\') + separator + name

internal fun fileName(path: String) = path.substringAfterLast('/').substringAfterLast('\\')

// A path that a text names, which the Machine found with `files.locate`. `text` is the path as written, or the path
// that a Markdown link names (see `linkedPath`). A file `outside` the Projects can only be read.
class FileLink(val text: String, val path: String, val entry: FileEntry, val outside: Boolean = false)

// The paths in `text` that exist in the Machine's Projects, and with Full control also files elsewhere, such as in a
// worktree. A relative path is in `root`. The Machine finds them with
// the rule of desktop Terminal text, so the phone and the desktop link the same paths. That rule reads no Markdown, so
// the paths of Markdown links go first, each quoted on its own line.
internal suspend fun MachineLink.locate(root: String, text: String): List<FileLink> {
    val linked = withContext(Dispatchers.Default) { linkedPaths(text) }
    val asked = (linked.map { "\"$it\"" } + text).joinToString("\n")
    val reply = call("files.locate", JSONObject().put("root", root).put("text", fitRequest(asked)).put("outside", true))
    val list = JSONArray(reply.bytes.toString(Charsets.UTF_8))
    return (0 until list.length()).map { list.getJSONObject(it) }.map {
        val path = it.getString("path")
        FileLink(it.getString("text"), path,
            FileEntry(fileName(path), it.optString("type") == "dir", it.optLong("size"), it.optDouble("modified", 0.0).toLong()), it.optBoolean("outside"))
    }
}

// The start of `text` that fits in a request, which the Machine takes up to 64 KiB of JSON.
private fun fitRequest(text: String): String {
    var bytes = 0
    for (i in text.indices) {
        val c = text[i]
        bytes += if (c == '\\' || c == '"' || c < ' ') 6 else if (c.code < 0x80) 1 else 3
        if (bytes > 56 * 1024) return text.substring(0, i)
    }
    return text
}

private suspend fun MachineLink.listFolder(path: String): List<FileEntry> {
    val reply = call("files.list_dir", JSONObject().put("path", path))
    // A Machine from before the fix sends an empty folder as an empty object.
    val list = String(reply.bytes).let { if (it.trim() == "{}") JSONArray() else JSONArray(it) }
    return (0 until list.length()).map { list.getJSONObject(it) }.map {
        FileEntry(it.getString("name"), it.optString("type") == "dir", it.optLong("size"), it.optDouble("modified", 0.0).toLong())
    }
}

// The request for a file that a link can name, also outside the Projects.
internal fun readRequest(path: String): JSONObject = JSONObject().put("path", path).put("outside", true)

internal suspend fun MachineLink.readFile(path: String): ByteArray = call("files.read", readRequest(path)).bytes

// The path from `root`, or empty for `root` itself and for a path outside it.
internal fun relativePath(root: String, path: String): String {
    val base = root.trimEnd('/', '\\')
    if (!path.startsWith(base) || path.getOrNull(base.length) !in listOf('/', '\\')) return ""
    return path.substring(base.length).trimStart('/', '\\')
}

// The actions on a file or folder that do not change it: open it in another app, share it, save it on this phone,
// and copy its path. Open With streams the file from a Machine with `files.read.range`. Otherwise, and for Share and
// Download, the file comes over the link whole, so the Machine's limit of 16 MiB applies.
internal class FileTools(private val context: Context, private val scope: CoroutineScope, private val clipboard: Clipboard,
    private val link: MachineLink, private val root: String) {
    fun tell(text: String) = Toast.makeText(context, text, Toast.LENGTH_SHORT).show()

    fun relative(path: String) = relativePath(root, path)

    fun copy(text: String, done: String) = scope.launch {
        clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Anvil", text)))
        tell(done)
    }

    // The file that loads for Share or Download, or that opens for another app. A large file takes seconds over the
    // link. `size` is 0 until the Machine gives it.
    class Loading(val name: String, val done: Long = 0, val size: Long = 0)
    var loading by mutableStateOf<Loading?>(null)
        private set
    private var load: Job? = null

    fun cancel() {
        load?.cancel()
        loading = null
    }

    // Gets the file into this phone's cache, then gives it to `use`. The cache keeps files for a day.
    private fun fetch(path: String, use: suspend (File) -> Unit) {
        load?.cancel()
        load = scope.launch { fetching(path, use) }
    }

    private suspend fun fetching(path: String, use: suspend (File) -> Unit) {
        val name = fileName(path)
        loading = Loading(name)
        val file = withContext(Dispatchers.IO) {
            val cache = File(context.cacheDir, "open")
            cache.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - DateUtils.DAY_IN_MILLIS }
                ?.forEach { it.deleteRecursively() }
            File(File(cache, System.nanoTime().toString()).apply { mkdirs() }, name)
        }
        try {
            if ("files.read.range" in link.features) readParts(path, file)
            else link.readFile(path).let { withContext(Dispatchers.IO) { file.writeBytes(it) } }
            loading = null
            use(file)
        } catch (e: Exception) {
            withContext(NonCancellable + Dispatchers.IO) { file.parentFile?.deleteRecursively() }
            if (e is CancellationException) throw e
            tell(e.message ?: "The file did not load")
        } finally {
            if (load == currentCoroutineContext()[Job]) loading = null
        }
    }

    // Reads the file in parts, so the progress shows and a file of any size loads.
    private suspend fun readParts(path: String, file: File) {
        val out = withContext(Dispatchers.IO) { file.outputStream() }
        try {
            var offset = 0L
            while (true) {
                val reply = link.call("files.read", readRequest(path).put("offset", offset).put("length", PART))
                val size = reply.result.optLong("size")
                withContext(Dispatchers.IO) { out.write(reply.bytes) }
                offset += reply.bytes.size
                loading = Loading(file.name, offset, size)
                if (reply.bytes.isEmpty() || offset >= size) break
            }
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { out.close() }
        }
    }

    private fun uri(file: File): Uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)

    fun openWith(path: String) {
        if ("files.read.range" !in link.features) return fetch(path) { file -> view(uri(file), file.name) }
        load?.cancel()
        load = scope.launch {
            loading = Loading(fileName(path))
            try { view(MachineFiles.open(context, link, path), fileName(path)) }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { tell(e.message ?: "The file did not open") }
            finally { if (load == currentCoroutineContext()[Job]) loading = null }
        }
    }

    private fun view(uri: Uri, name: String) {
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mimeOf(name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try { context.startActivity(view) } catch (_: ActivityNotFoundException) { tell("No app on this phone opens $name") }
    }

    fun share(path: String) = fetch(path) { file ->
        val send = Intent(Intent.ACTION_SEND).setType(mimeOf(file.name)).putExtra(Intent.EXTRA_STREAM, uri(file))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        context.startActivity(Intent.createChooser(send, file.name))
    }

    fun download(path: String) {
        fetch(path) { file -> tell("Saved to ${withContext(Dispatchers.IO) { save(file) }}") }
    }

    // Puts the file in Downloads/Anvil. Android adds a number to a name that is already there.
    private fun save(file: File): String {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeOf(file.name))
            put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Anvil")
        }
        val resolver = context.contentResolver
        val target = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: error("Android did not save the file")
        resolver.openOutputStream(target)!!.use { out -> file.inputStream().use { it.copyTo(out) } }
        return "Downloads/Anvil"
    }

    fun items(path: String, folder: Boolean): List<MenuItem> = buildList {
        if (!folder) {
            add(MenuItem("Open With", R.drawable.ic_open) { openWith(path) })
            add(MenuItem("Share", R.drawable.ic_share) { share(path) })
            add(MenuItem("Download", R.drawable.ic_download) { download(path) })
        }
        add(MenuItem("Copy Path", R.drawable.ic_copy) { copy(path, "Copied the path") })
        relative(path).takeIf { it.isNotEmpty() }?.let { add(MenuItem("Copy Relative Path", R.drawable.ic_copy) { copy(it, "Copied the relative path") }) }
        add(MenuItem("Copy Name", R.drawable.ic_copy) { copy(fileName(path), "Copied the name") })
    }
}

// The file that loads, in a bar beside the toolbar, with its progress. The screen stays usable. Back or the cross stops
// the load.
@Composable
internal fun FileLoading(tools: FileTools) {
    val loading = tools.loading ?: return
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    val density = LocalDensity.current
    BackHandler { tools.cancel() }
    val gap = with(density) { (barHeight() + 4.dp).roundToPx() }
    val offset = if (BOTTOM_BARS) -gap else WindowInsets.statusBars.getTop(density) + gap
    Popup(if (BOTTOM_BARS) Alignment.BottomCenter else Alignment.TopCenter, IntOffset(0, offset), properties = PopupProperties(focusable = false)) {
        Surface(Modifier.padding(horizontal = 16.dp).fillMaxWidth().testTag("file loading"), RoundedCornerShape(16.dp),
            color = colors.surfaceContainerHighest, shadowElevation = 6.dp) {
            Row(Modifier.padding(start = 16.dp, end = 4.dp, top = 10.dp, bottom = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(loading.name, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                    if (loading.size > 0) {
                        LinearProgressIndicator({ loading.done.toFloat() / loading.size }, Modifier.fillMaxWidth())
                        Text(Formatter.formatShortFileSize(context, loading.done) + " / " + Formatter.formatShortFileSize(context, loading.size),
                            fontSize = 12.sp, color = colors.onSurfaceVariant)
                    } else LinearProgressIndicator(Modifier.fillMaxWidth())
                }
                IconButton(onClick = tools::cancel) { Icon(painterResource(R.drawable.ic_close), "Cancel") }
            }
        }
    }
}

@Composable
internal fun rememberFileTools(link: MachineLink, root: String): FileTools {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    return remember(link, root) { FileTools(context, scope, clipboard, link, root) }
}

// A name that is one entry of a folder, not a path.
private fun isLeaf(name: String) = name.isNotBlank() && name.trim() != "." && name.trim() != ".." && '/' !in name && '\\' !in name

// The name and bytes of a file that another app gives. The provider's name and size can be wrong, so the name must be
// one entry and the read stops after the Machine's limit.
private fun Context.readUpload(uri: Uri): kotlin.Pair<String, ByteArray> {
    val given = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
        ?.use { if (it.moveToFirst()) it.getString(0) else null }
    val name = given?.substringAfterLast('/')?.substringAfterLast('\\')?.trim()?.takeIf(::isLeaf) ?: "upload"
    val bytes = contentResolver.openInputStream(uri)?.use { input ->
        val out = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            out.write(buffer, 0, count)
            if (out.size() > MAX_ATTACHMENT) error("$name is larger than 16 MiB")
        }
        out.toByteArray()
    } ?: error("Android did not give the file")
    return name to bytes
}

// A rename of `entry`, or a new folder without it.
private class Naming(val entry: FileEntry?)

// One folder of a Project. A tap opens a folder, note, image or text file; a long press opens the actions of the entry.
// The folder shows its last listing at once, also offline, and then the Machine's current one.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun FolderScreen(link: MachineLink, root: String, path: String, name: String, back: () -> Unit,
    openFolder: (path: String, name: String) -> Unit, openNote: (String) -> Unit, openText: (String) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val tools = rememberFileTools(link, root)
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val full = link.level == "full"
    var entries by remember(path) { mutableStateOf(link.folders[path]) }
    var error by remember(path) { mutableStateOf<String?>(null) }
    var version by remember { mutableIntStateOf(0) }
    LaunchedEffect(path, link.state, version) {
        if (link.state != LinkState.Online) return@LaunchedEffect
        try {
            entries = link.listFolder(path).also { link.folders[path] = it }
            error = null
        } catch (e: MachineError) { error = e.message }
    }
    var query by remember { mutableStateOf<String?>(null) }
    var options by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf<FileEntry?>(null) }
    var naming by remember { mutableStateOf<Naming?>(null) }
    var deleting by remember { mutableStateOf<FileEntry?>(null) }
    var viewing by remember { mutableStateOf<ImageBitmap?>(null) }
    fun change(done: String?, action: suspend () -> Unit) = scope.launch {
        try { action(); done?.let { tools.tell(it) } }
        catch (e: CancellationException) { throw e }
        catch (e: Exception) { tools.tell(e.message ?: "The change failed") }
        version++
    }
    val upload = rememberLauncherForActivityResult(ActivityResultContracts.GetMultipleContents()) { uris ->
        if (uris.isNotEmpty()) change(if (uris.size == 1) "Uploaded 1 file" else "Uploaded ${uris.size} files") {
            for (uri in uris) {
                val (file, bytes) = withContext(Dispatchers.IO) { context.readUpload(uri) }
                link.call("files.write", JSONObject().put("path", link.child(path, file)), bytes)
            }
        }
    }
    fun open(entry: FileEntry) {
        val child = link.child(path, entry.name)
        when {
            entry.folder -> openFolder(child, entry.name)
            isNote(entry.name) -> openNote(child)
            isImage(entry.name) -> scope.launch {
                val image = MachineImages.load("file:${link.record.machine}:$child:${entry.modified}:${entry.size}") { link.readFile(child) }
                if (image != null) viewing = image else tools.openWith(child)
            }
            opensHere(entry) -> openText(child)
            else -> menu = entry
        }
    }
    val shown = remember(entries, query, Browse.sort, Browse.hidden) {
        val filter = query?.trim().orEmpty()
        entries.orEmpty().filter { (Browse.hidden || !it.name.startsWith(".")) && it.name.contains(filter, ignoreCase = true) }
            .sortedWith(compareBy<FileEntry> { !it.folder }.then(when (Browse.sort) {
                FileSort.Name -> compareBy { it.name.lowercase() }
                FileSort.Modified -> compareByDescending { it.modified }
                FileSort.Size -> compareByDescending { it.size }
            }))
    }
    Box(Modifier.fillMaxSize()) {
        AppScaffold(toolbar = {
            TopAppBar(expandedHeight = barHeight(), title = { PathTitle(name, tools.relative(path)) },
                navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background),
                actions = {
                    IconButton(onClick = { query = if (query == null) "" else null }) { Icon(painterResource(R.drawable.ic_search), "Filter") }
                    Box {
                        IconButton(onClick = { options = true }) { Icon(painterResource(R.drawable.ic_more), "More") }
                        DropdownMenu(options, { options = false }) {
                            for (sort in FileSort.entries) DropdownMenuItem({ Text("Sort by ${sort.label}") },
                                onClick = { Browse.sort = sort; options = false },
                                trailingIcon = if (Browse.sort == sort) ({ Icon(painterResource(R.drawable.ic_check), null) }) else null)
                            DropdownMenuItem({ Text(if (Browse.hidden) "Hide Hidden Files" else "Show Hidden Files") },
                                onClick = { Browse.hidden = !Browse.hidden; options = false })
                            if (full) {
                                DropdownMenuItem({ Text("New Folder") }, leadingIcon = { Icon(painterResource(R.drawable.ic_new_folder), null) },
                                    onClick = { options = false; naming = Naming(null) })
                                DropdownMenuItem({ Text("Upload") }, leadingIcon = { Icon(painterResource(R.drawable.ic_upload), null) },
                                    onClick = { options = false; upload.launch("*/*") })
                            }
                            for (item in tools.items(path, true)) DropdownMenuItem({ Text(item.label) },
                                leadingIcon = { Icon(painterResource(item.icon), null) }, onClick = { options = false; item.action() })
                        }
                    }
                })
        }, panel = {
            query?.let {
                SearchField(it, { text -> query = text }, "Filter $name")
                Spacer(Modifier.height(8.dp))
            }
        }) { padding ->
            LazyColumn(Modifier.padding(padding).fillMaxSize().clip(screenCorners)
                .background(colors.surface), contentPadding = PaddingValues(vertical = 8.dp)) {
                val note = when {
                    error != null -> error
                    entries == null -> linkNote(link) ?: "Loading"
                    shown.isEmpty() -> if (query.isNullOrBlank()) "Empty folder" else "No match"
                    else -> null
                }
                note?.let { item(key = "note") {
                    Text(it, Modifier.fillMaxWidth().padding(24.dp), color = if (it == error) colors.error else colors.onSurfaceVariant,
                        textAlign = TextAlign.Center)
                } }
                items(shown, key = { it.name }) { entry -> FileRow(entry, Modifier.animateItem(), { menu = entry }) { open(entry) } }
            }
        }
        viewing?.let { ImageViewer(it) { viewing = null } }
    }
    FileLoading(tools)
    menu?.let { entry ->
        val child = link.child(path, entry.name)
        MenuSheet(entry.name, { menu = null }, buildList {
            if (opensHere(entry)) add(MenuItem("Open", if (entry.folder) R.drawable.ic_folder else R.drawable.ic_file) { open(entry) })
            addAll(tools.items(child, entry.folder))
            if (full) {
                add(MenuItem("Rename", R.drawable.ic_edit) { naming = Naming(entry) })
                add(MenuItem("Delete", R.drawable.ic_delete) { deleting = entry })
            }
        })
    }
    naming?.let { target ->
        var text by remember(target) { mutableStateOf(target.entry?.name.orEmpty()) }
        val valid = isLeaf(text) && text.trim() != target.entry?.name
        AlertDialog(onDismissRequest = { naming = null },
            title = { Text(if (target.entry == null) "New Folder" else "Rename") },
            text = { OutlinedTextField(text, { text = it }, singleLine = true) },
            confirmButton = {
                TextButton(enabled = valid, onClick = {
                    naming = null
                    val to = link.child(path, text.trim())
                    val entry = target.entry
                    if (entry == null) change(null) { link.request("files.mkdir", JSONObject().put("path", to)) }
                    else change(null) { link.request("files.move", JSONObject().put("from", link.child(path, entry.name)).put("to", to)) }
                }) { Text(if (target.entry == null) "Create" else "Rename") }
            },
            dismissButton = { TextButton(onClick = { naming = null }) { Text("Cancel") } })
    }
    deleting?.let { entry ->
        val trash = link.separator == "\\"
        AlertDialog(onDismissRequest = { deleting = null },
            title = { Text(if (trash) "Delete ${entry.name}?" else "Permanently delete ${entry.name}?") },
            confirmButton = {
                TextButton(onClick = {
                    deleting = null
                    change("Deleted ${entry.name}") {
                        link.request("files.delete", JSONObject().put("paths", JSONArray().put(link.child(path, entry.name))).put("trash", trash))
                    }
                }) { Text("Delete", color = colors.error) }
            },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("Cancel") } })
    }
}

// Why the link shows nothing new, or null while it is online.
private fun linkNote(link: MachineLink): String? = when (val state = link.state) {
    LinkState.Online -> null
    LinkState.Connecting -> "Connecting"
    is LinkState.Offline -> state.reason ?: "Offline"
}

@Composable
private fun PathTitle(name: String, relative: String) {
    Column {
        Text(name, fontSize = 17.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (relative.isNotEmpty() && relative != name) Text(relative, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.5.sp,
            maxLines = 1, overflow = TextOverflow.StartEllipsis)
    }
}

@Composable
private fun FileRow(entry: FileEntry, modifier: Modifier, longClick: () -> Unit, open: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    val icon = when {
        entry.folder -> R.drawable.ic_folder
        isImage(entry.name) -> R.drawable.ic_image
        isText(entry.name) -> R.drawable.ic_code
        else -> R.drawable.ic_file
    }
    Row(modifier.fillMaxWidth().press(onLongClick = longClick, onClick = open).padding(horizontal = 18.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(painterResource(icon), null, Modifier.size(22.dp), tint = if (entry.folder) colors.primary else colors.onSurfaceVariant)
        Column(Modifier.weight(1f)) {
            Text(entry.name, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            val details = listOfNotNull(
                if (entry.folder) null else Formatter.formatShortFileSize(context, entry.size),
                if (entry.modified > 0) DateUtils.getRelativeTimeSpanString(entry.modified * 1000).toString() else null,
            ).joinToString(" · ")
            if (details.isNotEmpty()) Text(details, color = colors.onSurfaceVariant, fontSize = 12.5.sp, maxLines = 1)
        }
    }
}

// A text file, read only, with line numbers. A file that holds NUL bytes is not text; it offers another app.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TextFileScreen(link: MachineLink, root: String, path: String, back: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val tools = rememberFileTools(link, root)
    var lines by remember(path) { mutableStateOf<List<String>?>(null) }
    var problem by remember(path) { mutableStateOf<String?>(null) }
    var binary by remember(path) { mutableStateOf(false) }
    var options by remember { mutableStateOf(false) }
    LaunchedEffect(path, link.state) {
        if (link.state != LinkState.Online || lines != null || binary) return@LaunchedEffect
        try {
            val bytes = link.readFile(path)
            val text = withContext(Dispatchers.Default) {
                if ((0 until minOf(bytes.size, 8192)).any { bytes[it] == 0.toByte() }) null
                else String(bytes).replace("\r\n", "\n").split('\n')
            }
            if (text == null) { binary = true; problem = "This file is not text" } else { lines = text; problem = null }
        } catch (e: MachineError) { problem = e.message }
    }
    AppScaffold(toolbar = {
        TopAppBar(expandedHeight = barHeight(), title = { PathTitle(fileName(path), tools.relative(path)) },
            navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background),
            actions = {
                Box {
                    IconButton(onClick = { options = true }) { Icon(painterResource(R.drawable.ic_more), "More") }
                    DropdownMenu(options, { options = false }) {
                        for (item in tools.items(path, false)) DropdownMenuItem({ Text(item.label) },
                            leadingIcon = { Icon(painterResource(item.icon), null) }, onClick = { options = false; item.action() })
                    }
                }
            })
    }) { padding ->
        Box(Modifier.padding(padding).fillMaxSize().clip(screenCorners).background(colors.surface)) {
            val text = lines
            if (text != null) {
                val gutter = (text.size.toString().length * 8 + 12).dp
                SelectionContainer {
                    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(start = 8.dp, end = 14.dp, top = 12.dp, bottom = 24.dp)) {
                        itemsIndexed(text) { index, line ->
                            Row {
                                Text("${index + 1}", Modifier.width(gutter).padding(end = 10.dp), color = colors.onSurfaceVariant.copy(alpha = 0.6f),
                                    fontFamily = FontFamily.Monospace, fontSize = 12.sp, textAlign = TextAlign.End)
                                Text(line, fontFamily = FontFamily.Monospace, fontSize = 12.5.sp, lineHeight = 17.sp)
                            }
                        }
                    }
                }
            } else Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text(problem ?: linkNote(link) ?: "Loading", color = if (problem != null && !binary) colors.error else colors.onSurfaceVariant,
                    textAlign = TextAlign.Center)
                if (binary) TextButton(onClick = { tools.openWith(path) }) { Text("Open With") }
            }
        }
    }
    FileLoading(tools)
}
