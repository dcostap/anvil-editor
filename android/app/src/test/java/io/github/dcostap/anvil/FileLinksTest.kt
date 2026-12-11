package io.github.dcostap.anvil

import org.junit.Assert.assertEquals
import org.junit.Test

// A path that the Machine found links where it shows as a whole path in the text, not inside a longer word.
class FileLinksTest {
    private fun link(text: String) = FileLink(text, "C:\\p\\$text", FileEntry(text, false, 0, 0))

    private fun shown(text: String, vararg links: String) =
        linkRanges(text, links.map(::link)).sortedBy { it.second.first }.map { text.substring(it.second) }

    @Test
    fun linksEachWholePath() {
        assertEquals(listOf("C:\\p\\clip.mp4", "clip.mp4"),
            shown("C:\\p\\clip.mp4 plays. Open clip.mp4.", "C:\\p\\clip.mp4", "clip.mp4"))
    }

    @Test
    fun skipsAPathInsideALongerWord() {
        assertEquals(listOf("main.c"), shown("main.cpp, src/main.c and main.c", "main.c"))
    }

    @Test
    fun keepsALineNumberWithItsPath() {
        assertEquals(listOf("notes.md:3", "notes.md"), shown("See notes.md:3 and notes.md", "notes.md", "notes.md:3"))
    }
}
