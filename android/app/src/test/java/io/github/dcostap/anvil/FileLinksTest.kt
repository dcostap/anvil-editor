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
    fun readsThePathOfALinkDestination() {
        assertEquals("C:/p/day rain.jpg", linkedPath("<C:/p/day rain.jpg>"))
        assertEquals("C:/p/día 1.c", linkedPath("file:///C:/p/d%C3%ADa%201.c#L12-L14"))
        assertEquals("/home/a/c++.md", linkedPath("file:///home/a/c++.md"))
        assertEquals("C:\\p\\main.c", linkedPath("C:\\p\\main.c:42:7"))
        assertEquals("100% done.md", linkedPath("100% done.md"))
    }

    @Test
    fun leavesTheLabelOfAnotherLink() {
        assertEquals(emptyList<Any>(), linkRanges("See main.c", listOf(link("main.c")), listOf(4 until 10)))
    }

    @Test
    fun namesAPathFromItsProjectOnly() {
        assertEquals("tmp\\demo.mp4", relativePath("D:\\p\\roses", "D:\\p\\roses\\tmp\\demo.mp4"))
        assertEquals("src/a.c", relativePath("/", "/src/a.c"))
        assertEquals("", relativePath("D:\\p\\roses", "D:\\p\\roses"))
        // A worktree beside the Project, whose name starts with the Project's name.
        assertEquals("", relativePath("D:\\p\\roses", "D:\\p\\roses-tooltips\\tmp\\demo.mp4"))
    }

    @Test
    fun keepsALineNumberWithItsPath() {
        assertEquals(listOf("notes.md:3", "notes.md"), shown("See notes.md:3 and notes.md", "notes.md", "notes.md:3"))
    }
}
