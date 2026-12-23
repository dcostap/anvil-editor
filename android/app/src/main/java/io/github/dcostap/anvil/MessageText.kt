package io.github.dcostap.anvil

import android.content.ClipData
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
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
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.res.painterResource
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.net.URLDecoder

// Markdown from Pi, rendered for reading. Syntax markers do not show, list items get bullets and a hanging indent,
// fenced code shows in a box with a copy button, and tables show as tables. Notes keep Live Preview instead, because
// there the text stays editable. Each of `links` shows as a link, and a tap gives it to `open`.
@Composable
fun MessageText(text: String, modifier: Modifier = Modifier, links: List<FileLink> = emptyList(), open: (FileLink) -> Unit = {}) {
    val colors = MaterialTheme.colorScheme
    val parts = remember(text) { messageParts(text) }
    val opening by rememberUpdatedState(open)
    val tap = remember { { link: FileLink -> opening(link) } }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(10.dp)) {
        for (part in parts) when (part) {
            is Part.Text -> {
                val styled = remember(part, colors) { renderMarkdown(part.text, colors) }
                Paragraph(remember(styled, colors, links) { styled.withFileLinks(colors, links, tap) })
            }
            is Part.Code -> CodeBlock(part.code, language = part.language, wrap = false)
            is Part.Table -> Table(part, links, tap)
            Part.Rule -> HorizontalDivider(Modifier.padding(vertical = 4.dp), color = colors.outlineVariant)
        }
    }
}

sealed interface Part {
    data class Text(val text: String) : Part
    data class Code(val code: String, val language: String) : Part
    // Each row has as many cells as the header. `alignments` has one of `start`, `center` or `end` for each column.
    data class Table(val header: List<String>, val alignments: List<String>, val rows: List<List<String>>) : Part
    data object Rule : Part
}

private val DELIMITER = Regex("""^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$""")
private val RULE = Regex("""^\s*([-*_])(\s*\1){2,}\s*$""")

// The cells of one table row. `\|` is a bar inside a cell.
private fun cells(line: String): List<String> {
    var row = line.trim()
    if (row.startsWith("|")) row = row.drop(1)
    if (row.endsWith("|") && !row.endsWith("\\|")) row = row.dropLast(1)
    val cells = mutableListOf<String>()
    val cell = StringBuilder()
    var i = 0
    while (i < row.length) {
        if (row[i] == '\\' && i + 1 < row.length && row[i + 1] == '|') { cell.append('|'); i += 2; continue }
        if (row[i] == '|') { cells += cell.toString().trim(); cell.clear() } else cell.append(row[i])
        i++
    }
    cells += cell.toString().trim()
    return cells
}

// Paragraphs, fenced code, tables and rules, in order. An open fence runs to the end, as while Pi still writes.
fun messageParts(text: String): List<Part> {
    val parts = mutableListOf<Part>()
    val lines = text.lines()
    val paragraph = mutableListOf<String>()
    fun flush() {
        val part = paragraph.joinToString("\n").trim('\n')
        if (part.isNotBlank()) parts += Part.Text(part)
        paragraph.clear()
    }
    var i = 0
    while (i < lines.size) {
        val line = lines[i]
        val trimmed = line.trimStart()
        // The whole run of backticks or tildes. Only a line with at least as many, and nothing after them, closes it, so a
        // four-backtick block can show a three-backtick one.
        val fence = trimmed.takeIf { it.startsWith("```") || it.startsWith("~~~") }?.let { t -> t.takeWhile { it == t[0] } }
        when {
            fence != null -> {
                flush()
                val language = trimmed.trimStart(fence[0]).trim().substringBefore(' ')
                val code = mutableListOf<String>()
                i++
                fun closes(row: String) = row.trimStart().let { it.startsWith(fence) && it.trimStart(fence[0]).isBlank() }
                while (i < lines.size && !closes(lines[i])) code += lines[i++]
                parts += Part.Code(code.joinToString("\n").trim('\n'), language)
            }
            '|' in line && i + 1 < lines.size && '|' in lines[i + 1] && DELIMITER.matches(lines[i + 1]) &&
                cells(lines[i + 1]).size == cells(line).size -> {
                flush()
                val header = cells(line)
                val alignments = cells(lines[i + 1]).map {
                    when { it.startsWith(":") && it.endsWith(":") -> "center"; it.endsWith(":") -> "end"; else -> "start" }
                }
                val rows = mutableListOf<List<String>>()
                i += 2
                while (i < lines.size && '|' in lines[i] && lines[i].isNotBlank()) {
                    val row = cells(lines[i++])
                    rows += List(header.size) { row.getOrElse(it) { "" } }
                }
                parts += Part.Table(header, alignments, rows)
                continue
            }
            RULE.matches(line) && paragraph.isEmpty() -> { flush(); parts += Part.Rule }
            line.isBlank() -> flush()
            else -> paragraph += line
        }
        i++
    }
    flush()
    return parts
}

private val BULLETS = setOf("-", "*", "+")

// Only send the words in the selected reply. Keep link labels, not destinations or list markers.
internal fun speechText(text: String): String {
    fun plain(value: String): String {
        val drop = BooleanArray(value.length)
        for (span in MarkdownStyles.spans(value)) {
            if (span.kind == MarkdownSpan.MARKER || span.kind == MarkdownSpan.LIST_MARKER) drop.fill(true, span.start, span.end)
        }
        return value.filterIndexed { index, _ -> !drop[index] }.trim()
    }
    return messageParts(text).mapNotNull { part ->
        when (part) {
            is Part.Text -> plain(part.text)
            is Part.Code -> part.code.takeIf { it.length <= 160 && it.lines().size <= 3 }
            is Part.Table -> (listOf(part.header) + part.rows).joinToString("\n") { plain(it.joinToString(", ")) }
            Part.Rule -> null
        }
    }.joinToString("\n\n").trim()
}

// The annotation of a link's label. Its item is the web address or the `linkedPath` that the link names.
private const val TARGET = "target"
private const val MAX_STYLED = 100_000
private val WEB = Regex("^(https?://|mailto:)", RegexOption.IGNORE_CASE)
private val LINE_SUFFIX = Regex("""(#L\d+.*|(:\d+){1,2})$""")

// The path that a Markdown link's destination names, without its line, such as "C:/a b.c" for "file:///C:/a%20b.c#L3".
internal fun linkedPath(destination: String): String {
    var path = destination.removeSurrounding("<", ">").replace(LINE_SUFFIX, "")
    if (path.startsWith("file://", ignoreCase = true)) {
        path = path.substring(7)
        if (path.getOrNull(0) == '/' && path.getOrNull(2) == ':') path = path.substring(1)
    }
    // A name can hold a percent sign that is not an escape.
    return try { URLDecoder.decode(path.replace("+", "%2B"), "UTF-8") } catch (_: IllegalArgumentException) { path }
}

// The paths that the Markdown links of `text` name.
internal fun linkedPaths(text: String): List<String> {
    if ("](" !in text) return emptyList()
    return messageParts(text).flatMap { part ->
        when (part) {
            is Part.Text -> listOf(part.text)
            is Part.Table -> part.header + part.rows.flatten()
            else -> emptyList()
        }
    }.filter { "](" in it && it.length <= MAX_STYLED }.flatMap { source ->
        MarkdownStyles.spans(source).filter { it.kind == MarkdownSpan.TARGET }.map { source.substring(it.start, it.end) }
    }.filter { !WEB.containsMatchIn(it.removePrefix("<")) }.map(::linkedPath).filter { it.isNotBlank() && '"' !in it }.distinct()
}

private fun linkStyles(colors: ColorScheme) =
    TextLinkStyles(SpanStyle(color = colors.primary, textDecoration = TextDecoration.Underline))

// A web link opens in the browser. `withFileLinks` links the files. Another link has no link colour, because a tap
// would do nothing.
fun renderMarkdown(text: String, colors: ColorScheme): AnnotatedString {
    val spans = if (text.length <= MAX_STYLED) MarkdownStyles.spans(text) else emptyList()
    val drop = BooleanArray(text.length)
    val bullet = BooleanArray(text.length)
    for (span in spans) when (span.kind) {
        MarkdownSpan.MARKER -> for (i in span.start until span.end) drop[i] = true
        MarkdownSpan.LIST_MARKER -> {
            val start = (span.start until span.end).firstOrNull { !text[it].isWhitespace() } ?: continue
            if (text.substring(start, span.end).trim() in BULLETS) bullet[start] = true
        }
    }
    val shown = StringBuilder(text.length)
    val at = IntArray(text.length + 1)
    for (i in text.indices) {
        at[i] = shown.length
        if (!drop[i]) shown.append(if (bullet[i]) '•' else text[i])
    }
    at[text.length] = shown.length
    val headings = listOf(1.3.em, 1.18.em, 1.08.em, 1.0.em, 1.0.em, 1.0.em)
    val code = SpanStyle(fontFamily = FontFamily.Monospace, fontSize = 0.86.em, background = codeBackground(colors.onSurface))
    val styles = mapOf(
        MarkdownSpan.BOLD to SpanStyle(fontWeight = FontWeight.SemiBold),
        MarkdownSpan.ITALIC to SpanStyle(fontStyle = FontStyle.Italic),
        MarkdownSpan.STRIKE to SpanStyle(textDecoration = TextDecoration.LineThrough),
        MarkdownSpan.CODE to code,
        MarkdownSpan.CODE_BLOCK to code,
        MarkdownSpan.WIKILINK to SpanStyle(color = colors.primary),
        MarkdownSpan.TAG to SpanStyle(color = colors.primary),
        MarkdownSpan.HIGHLIGHT to SpanStyle(background = HighlightBackground),
        MarkdownSpan.QUOTE to SpanStyle(color = colors.onSurfaceVariant, fontStyle = FontStyle.Italic),
        MarkdownSpan.LIST_MARKER to SpanStyle(color = colors.onSurfaceVariant),
        MarkdownSpan.TASK_DONE to SpanStyle(color = colors.onSurfaceVariant),
        MarkdownSpan.SYNTAX to SpanStyle(color = colors.onSurfaceVariant),
    )
    return buildAnnotatedString {
        append(shown)
        for (span in spans) {
            val style = if (span.kind in 1..6) SpanStyle(fontSize = headings[span.kind - 1], fontWeight = FontWeight.SemiBold)
                else styles[span.kind] ?: continue
            if (at[span.end] > at[span.start]) addStyle(style, at[span.start], at[span.end])
        }
        for (span in spans) {
            if (span.kind != MarkdownSpan.TARGET) continue
            val label = spans.getOrNull(span.owner) ?: continue
            val start = at[label.start]
            val end = at[label.end]
            if (end <= start) continue
            val target = text.substring(span.start, span.end).removeSurrounding("<", ">")
            val web = WEB.containsMatchIn(target)
            addStringAnnotation(TARGET, if (web) target else linkedPath(target), start, end)
            if (web) addLink(LinkAnnotation.Url(target, linkStyles(colors)), start, end)
        }
    }
}

// File locations arrive after the text. Reuse its Markdown styles and only rebuild paragraphs containing a link.
private fun AnnotatedString.withFileLinks(colors: ColorScheme, links: List<FileLink>, open: (FileLink) -> Unit): AnnotatedString {
    if (links.isEmpty()) return this
    // A label links to its own target, not to a file that the label's text names.
    val labels = getStringAnnotations(TARGET, 0, length)
    val ranges = labels.mapNotNull { label -> links.find { it.text == label.item }?.let { it to (label.start until label.end) } } +
        linkRanges(text, links, labels.map { it.start until it.end })
    if (ranges.isEmpty()) return this
    val link = linkStyles(colors)
    return buildAnnotatedString {
        append(this@withFileLinks)
        for ((found, range) in ranges) {
            addLink(LinkAnnotation.Clickable(found.path, link) { open(found) }, range.first, range.last + 1)
        }
    }
}

// Characters that can continue a path. A link starts and ends where none of them touch it, so "a.c" does not link
// inside "data.cpp". A period after a link can end a sentence.
private fun Char.inPath() = isLetterOrDigit() || this in "_-/\\"

// Where each link shows in `text`, outside the `taken` ranges. A longer path wins over a shorter one that it holds.
fun linkRanges(text: String, links: List<FileLink>, taken: List<IntRange> = emptyList()): List<kotlin.Pair<FileLink, IntRange>> {
    val found = mutableListOf<kotlin.Pair<FileLink, IntRange>>()
    for (link in links.sortedByDescending { it.text.length }) {
        if (link.text.isEmpty()) continue
        var at = text.indexOf(link.text)
        while (at >= 0) {
            val end = at + link.text.length
            val before = text.getOrNull(at - 1)
            val after = text.getOrNull(end)
            val free = (before == null || !before.inPath() && before != '.') &&
                (after == null || !after.inPath() && (after != '.' || text.getOrNull(end + 1)?.inPath() != true))
            val range = at until end
            fun overlaps(other: IntRange) = range.first <= other.last && other.first <= range.last
            if (free && taken.none(::overlaps) && found.none { overlaps(it.second) }) found += link to range
            at = text.indexOf(link.text, end)
        }
    }
    return found
}

// One line of a paragraph, or one list item with its marker and the lines that continue it.
private class Line(val depth: Int, val marker: String?, val text: AnnotatedString)

private val ITEM = Regex("""^(\s*)(•|\d{1,3}[.)])\s+""")

private fun lines(text: AnnotatedString): List<Line> {
    val lines = mutableListOf<Line>()
    var offset = 0
    var start = 0
    var depth = 0
    var marker: String? = null
    for (raw in text.text.splitToSequence('\n')) {
        val item = ITEM.find(raw)
        // Slice once per item, not once per continuation line. Keep spans across line breaks intact.
        if (item != null || marker != null && !raw.startsWith(" ")) {
            if (offset > 0) lines += Line(depth, marker, text.subSequence(start, offset - 1))
            depth = (item?.groupValues?.get(1)?.length ?: 0) / 2
            marker = item?.groupValues?.get(2)
            start = offset + (item?.value?.length ?: 0)
        }
        offset += raw.length + 1
    }
    lines += Line(depth, marker, text.subSequence(start, text.length))
    return lines
}

// A list item wraps under its text, not under its bullet or number.
@Composable
private fun Paragraph(text: AnnotatedString) {
    val lines = remember(text) { lines(text) }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        for (line in lines) {
            if (line.marker == null) Text(line.text)
            else Row(Modifier.padding(start = (minOf(line.depth, 4) * 16).dp)) {
                Text(line.marker, Modifier.widthIn(min = 16.dp).padding(end = 6.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(line.text)
            }
        }
    }
}

// A column is as wide as its widest cell, up to a limit; longer cells wrap. When the table is wider than the screen,
// the columns with long text give up width first, down to their longest word. Only then does the table scroll
// sideways.
@Composable
private fun Table(table: Part.Table, links: List<FileLink>, open: (FileLink) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val styled = remember(table, colors) {
        (listOf(table.header) + table.rows).map { row -> row.map { renderMarkdown(it, colors) } }
    }
    val rows = remember(styled, colors, links) {
        if (links.isEmpty()) styled else styled.map { row -> row.map { it.withFileLinks(colors, links, open) } }
    }
    val line = colors.outlineVariant
    val shape = RoundedCornerShape(10.dp)
    BoxWithConstraints(Modifier.fillMaxWidth()) {
    val fit = constraints.maxWidth - 2
    Box(Modifier.horizontalScroll(rememberScrollState())) {
        Layout({
            rows.forEachIndexed { r, row ->
                row.forEachIndexed { c, cell ->
                    val align = when (table.alignments.getOrNull(c)) { "center" -> TextAlign.Center; "end" -> TextAlign.End; else -> TextAlign.Start }
                    Text(cell, Modifier.background(if (r == 0) colors.surfaceContainer else Color.Transparent)
                        .drawBehind { if (r < rows.lastIndex) drawLine(line, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx()) }
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                        fontSize = 14.sp, lineHeight = 19.sp, textAlign = align, fontWeight = if (r == 0) FontWeight.SemiBold else null)
                }
            }
        }, Modifier.clip(shape).border(1.dp, line, shape)) { measurables, _ ->
            val columns = table.header.size
            val cap = 260.dp.roundToPx()
            val least = IntArray(columns)
            val widths = IntArray(columns) { c ->
                val column = measurables.filterIndexed { i, _ -> i % columns == c }
                least[c] = column.maxOf { it.minIntrinsicWidth(Constraints.Infinity) }.coerceAtMost(cap)
                maxOf(column.maxOf { it.maxIntrinsicWidth(Constraints.Infinity) }.coerceAtMost(cap), least[c])
            }
            val excess = widths.sum() - fit
            val room = (0 until columns).sumOf { widths[it] - least[it] }
            if (excess > 0 && room > 0) for (c in 0 until columns) {
                widths[c] -= ((widths[c] - least[c]).toLong() * minOf(excess, room) / room).toInt()
            }
            val heights = IntArray(measurables.size / columns) { r ->
                (0 until columns).maxOf { c -> measurables[r * columns + c].maxIntrinsicHeight(widths[c]) }
            }
            val placeables = measurables.mapIndexed { i, it -> it.measure(Constraints.fixed(widths[i % columns], heights[i / columns])) }
            layout(widths.sum(), heights.sum()) {
                var y = 0
                for (r in heights.indices) {
                    var x = 0
                    for (c in 0 until columns) { placeables[r * columns + c].place(x, y); x += widths[c] }
                    y += heights[r]
                }
            }
        }
    }
    }
}

// Text as written, in a monospace box with a copy button. Diff lines show in colour. Without `wrap`, long lines
// scroll sideways, as code does in an editor.
@Composable
fun CodeBlock(text: String, modifier: Modifier = Modifier, language: String = "", wrap: Boolean = true) {
    val colors = MaterialTheme.colorScheme
    val dark = isSystemInDarkTheme()
    val shown = text.trimEnd()
    val styled = remember(shown, dark) {
        if (!shown.looksLikeDiff()) AnnotatedString(shown) else buildAnnotatedString {
            val added = SpanStyle(color = if (dark) Color(0xFF8FD19E) else Color(0xFF1E7B34))
            val removed = SpanStyle(color = if (dark) Color(0xFFF29B9B) else Color(0xFFB3261E))
            val hunk = SpanStyle(color = colors.primary)
            shown.lines().forEachIndexed { index, line ->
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
    Box(modifier.fillMaxWidth().background(colors.surfaceContainer, RoundedCornerShape(10.dp))) {
        val code = Modifier.padding(start = 12.dp, end = if (language.isEmpty()) 36.dp else 12.dp, top = if (language.isEmpty()) 10.dp else 32.dp, bottom = 10.dp)
        if (wrap) Text(styled, code, fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 17.sp)
        else Box(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
            Text(styled, code, fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 17.sp, softWrap = false)
        }
        if (language.isNotEmpty()) Text(language, Modifier.padding(start = 12.dp, top = 9.dp), color = colors.onSurfaceVariant,
            fontSize = 11.5.sp, fontFamily = FontFamily.Monospace)
        CopyButton(shown, Modifier.align(Alignment.TopEnd))
    }
}

// Shows a check mark for a moment after a copy. A second tap copies again and restarts the moment.
@Composable
fun CopyButton(text: String, modifier: Modifier = Modifier) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copies by remember { mutableIntStateOf(0) }
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copies) { if (copies > 0) { copied = true; delay(1500); copied = false } }
    IconButton(onClick = { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Pi", text))); copies++ } },
        modifier.size(32.dp)) {
        AnimatedContent(copied, transitionSpec = {
            (fadeIn(tween(150)) + scaleIn(tween(150), initialScale = 0.6f)) togetherWith fadeOut(tween(100))
        }, label = "copy") { done ->
            if (done) Icon(painterResource(R.drawable.ic_check), "Copied", Modifier.size(16.dp), tint = MaterialTheme.colorScheme.primary)
            else Icon(painterResource(R.drawable.ic_copy), "Copy", Modifier.size(15.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}
