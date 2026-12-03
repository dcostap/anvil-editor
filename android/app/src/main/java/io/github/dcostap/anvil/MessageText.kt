package io.github.dcostap.anvil

import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp

// Markdown from Pi, rendered for reading. Syntax markers do not show, list items get bullets and a hanging indent,
// and fenced code shows in a box. Notes keep Live Preview instead, because there the text stays editable.
@Composable
fun MessageText(text: String, modifier: Modifier = Modifier) {
    val colors = MaterialTheme.colorScheme
    val parts = remember(text) { messageParts(text) }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(10.dp)) {
        for ((code, part) in parts) {
            if (code) CodeBlock(part)
            else Paragraph(remember(part, colors) { renderMarkdown(part, colors) })
        }
    }
}

// Paragraphs and fenced code, in order. `true` marks code. An open fence runs to the end, as while Pi still writes.
fun messageParts(text: String): List<Pair<Boolean, String>> {
    val parts = mutableListOf<Pair<Boolean, String>>()
    val lines = mutableListOf<String>()
    var fence: String? = null
    fun flush(code: Boolean) {
        val part = lines.joinToString("\n")
        if (code || part.isNotBlank()) parts += code to part.trim('\n')
        lines.clear()
    }
    for (line in text.lines()) {
        val marker = line.trimStart().takeIf { it.startsWith("```") || it.startsWith("~~~") }?.take(3)
        when {
            fence != null && marker == fence -> { flush(true); fence = null }
            fence != null -> lines += line
            marker != null -> { flush(false); fence = marker }
            line.isBlank() -> flush(false)
            else -> lines += line
        }
    }
    flush(fence != null)
    return parts
}

private val BULLETS = setOf("-", "*", "+")

fun renderMarkdown(text: String, colors: ColorScheme): AnnotatedString {
    val spans = if (text.length <= 100_000) MarkdownStyles.spans(text) else emptyList()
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
    val code = SpanStyle(fontFamily = FontFamily.Monospace, fontSize = 0.86.em, background = colors.surfaceContainerHigh)
    val styles = mapOf(
        MarkdownSpan.BOLD to SpanStyle(fontWeight = FontWeight.SemiBold),
        MarkdownSpan.ITALIC to SpanStyle(fontStyle = FontStyle.Italic),
        MarkdownSpan.STRIKE to SpanStyle(textDecoration = TextDecoration.LineThrough),
        MarkdownSpan.CODE to code,
        MarkdownSpan.CODE_BLOCK to code,
        MarkdownSpan.LINK to SpanStyle(color = colors.primary),
        MarkdownSpan.WIKILINK to SpanStyle(color = colors.primary),
        MarkdownSpan.TAG to SpanStyle(color = colors.primary),
        MarkdownSpan.HIGHLIGHT to SpanStyle(background = colors.tertiaryContainer),
        MarkdownSpan.QUOTE to SpanStyle(color = colors.onSurfaceVariant, fontStyle = FontStyle.Italic),
        MarkdownSpan.LIST_MARKER to SpanStyle(color = colors.onSurfaceVariant),
        MarkdownSpan.TASK_DONE to SpanStyle(color = colors.onSurfaceVariant),
        MarkdownSpan.SYNTAX to SpanStyle(color = colors.onSurfaceVariant),
        MarkdownSpan.TABLE to SpanStyle(fontFamily = FontFamily.Monospace, fontSize = 0.86.em),
    )
    return buildAnnotatedString {
        append(shown)
        for (span in spans) {
            val style = if (span.kind in 1..6) SpanStyle(fontSize = headings[span.kind - 1], fontWeight = FontWeight.SemiBold)
                else styles[span.kind] ?: continue
            if (at[span.end] > at[span.start]) addStyle(style, at[span.start], at[span.end])
        }
    }
}

// One line of a paragraph, or one list item with its marker and the lines that continue it.
private class Line(val depth: Int, val marker: String?, val text: AnnotatedString)

private val ITEM = Regex("""^(\s*)(•|\d{1,3}[.)])\s+""")

private fun lines(text: AnnotatedString): List<Line> {
    val lines = mutableListOf<Line>()
    var start = 0
    for (raw in text.text.split('\n')) {
        val line = text.subSequence(start, start + raw.length)
        start += raw.length + 1
        val item = ITEM.find(raw)
        val previous = lines.lastOrNull()
        lines += when {
            item != null -> Line(item.groupValues[1].length / 2, item.groupValues[2], line.subSequence(item.value.length, line.length))
            // An indented line under an item continues it. Other lines join the text before them.
            previous != null && (previous.marker == null || raw.startsWith(" ")) ->
                Line(previous.depth, previous.marker, previous.text + AnnotatedString("\n") + line).also { lines.removeAt(lines.lastIndex) }
            else -> Line(0, null, line)
        }
    }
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

// Text as written, in a monospace box. Diff lines show in colour.
@Composable
fun CodeBlock(text: String, modifier: Modifier = Modifier) {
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
    Text(styled, modifier.fillMaxWidth().background(colors.surfaceContainer, RoundedCornerShape(10.dp)).padding(10.dp),
        fontFamily = FontFamily.Monospace, fontSize = 12.sp, lineHeight = 17.sp)
}
