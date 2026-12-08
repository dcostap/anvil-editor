package io.github.dcostap.anvil

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView

// A Terminal Session of a Machine, or a new shell in the Project when `terminal` is null. The phone watches the
// session at its Controller's size; a tap opens the keyboard and takes control.
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun TerminalScreen(link: MachineLink, project: Project, terminal: Terminal?, back: () -> Unit) {
    val remote = remember(link, terminal?.id) { RemoteTerminal(link, project.path, terminal?.id) }
    LaunchedEffect(remote) { remote.run() }
    val sticky = remember { StickyKeys() }
    var view by remember { mutableStateOf<TerminalView?>(null) }
    val full = link.level == "full"
    val colors = MaterialTheme.colorScheme
    val phase = remote.phase
    val listed = link.projects?.firstOrNull { it.path == project.path }?.terminals?.firstOrNull { it.id == remote.id }
    val note = when {
        phase == TerminalPhase.Connecting -> "Connecting"
        phase == TerminalPhase.Reconnecting -> "Reconnecting"
        phase is TerminalPhase.Live && remote.viewer && remote.controller.isNotEmpty() -> remote.controller
        else -> project.name
    }
    Scaffold(containerColor = colors.background, topBar = { TopAppBar(expandedHeight = barHeight(), title = { Column {
        Text((listed ?: terminal)?.displayTitle ?: "Terminal", fontSize = 17.sp, fontWeight = FontWeight.Medium,
            letterSpacing = (-0.2).sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(note, color = colors.onSurfaceVariant, fontSize = 12.5.sp, lineHeight = 16.sp, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            LinkNote(link.state)
        }
    } }, navigationIcon = { IconButton(onClick = back) { Icon(painterResource(R.drawable.ic_back), "Back") } },
        colors = TopAppBarDefaults.topAppBarColors(containerColor = colors.background), actions = {
            if (full && phase is TerminalPhase.Live && remote.viewer) TextButton(onClick = { view?.showKeyboard() }) { Text("Take Control") }
        }) }) { padding ->
        Column(Modifier.padding(padding).consumeWindowInsets(padding).fillMaxSize().imePadding()
            .clip(RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)).background(Color(TerminalView.BACKGROUND))) {
            Box(Modifier.weight(1f).fillMaxWidth().padding(top = 8.dp)) {
                AndroidView({ context -> TerminalView(context, remote, sticky, full).also { view = it } },
                    Modifier.fillMaxSize().testTag("terminal"))
                if (phase is TerminalPhase.Ended) Text(phase.message, Modifier.align(Alignment.Center).padding(24.dp)
                    .background(colors.surfaceContainerHigh, RoundedCornerShape(14.dp)).padding(horizontal = 16.dp, vertical = 12.dp),
                    color = colors.onSurface, textAlign = TextAlign.Center)
            }
            if (full && WindowInsets.isImeVisible) KeyBar(sticky) { view }
        }
    }
}

// Keys that a phone keyboard lacks. Ctrl and Alt apply to the next key.
@Composable
private fun KeyBar(sticky: StickyKeys, view: () -> TerminalView?) {
    Row(Modifier.fillMaxWidth().height(44.dp).background(Color(0xFF15161C)).horizontalScroll(rememberScrollState())
        .padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        @Composable
        fun Key(label: String, active: Boolean = false, action: () -> Unit) {
            // The keys must not take focus from the hidden input, or the keyboard closes.
            Box(Modifier.focusProperties { canFocus = false }.padding(horizontal = 2.dp).height(36.dp)
                .clip(RoundedCornerShape(8.dp)).background(if (active) Color(0xFF3A4A7A) else Color.Transparent)
                .clickable(onClick = action).padding(horizontal = 12.dp), contentAlignment = Alignment.Center) {
                Text(label, color = Color(0xFFDDE3EE), fontSize = 15.sp)
            }
        }
        Key("Esc") { view()?.press(TerminalNative.KEY_ESCAPE) }
        Key("Tab") { view()?.press(TerminalNative.KEY_TAB) }
        Key("Ctrl", sticky.ctrl) { sticky.ctrl = !sticky.ctrl }
        Key("Alt", sticky.alt) { sticky.alt = !sticky.alt }
        Key("←") { view()?.press(TerminalNative.KEY_LEFT) }
        Key("↓") { view()?.press(TerminalNative.KEY_DOWN) }
        Key("↑") { view()?.press(TerminalNative.KEY_UP) }
        Key("→") { view()?.press(TerminalNative.KEY_RIGHT) }
        Key("Home") { view()?.press(TerminalNative.KEY_HOME) }
        Key("End") { view()?.press(TerminalNative.KEY_END) }
        Key("PgUp") { view()?.press(TerminalNative.KEY_PAGE_UP) }
        Key("PgDn") { view()?.press(TerminalNative.KEY_PAGE_DOWN) }
        Key("Paste") { view()?.paste() }
    }
}
