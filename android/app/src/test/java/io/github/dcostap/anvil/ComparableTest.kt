package io.github.dcostap.anvil

import org.junit.Assert.assertEquals
import org.junit.Test

// A sent message and Pi's entry for it compare equal, so the sent message leaves the outbox.
class ComparableTest {
    @Test
    fun audioOnlyMessagesMatchTheirPiLabelWithoutMatchingOtherRecordings() {
        val path = "C:\\Users\\Test User\\Temp\\anvil-pastes\\abc\\note.mp3"
        val sent = "@\"$path\""
        val shown = "[Audio: note.mp3 #0123456789ab]"
        assertEquals(comparable(sent), comparable(shown))
        assertEquals(comparable(sent), comparable("[Audio unavailable: note.mp3]"))
        assertEquals("Check this\n\nnote.mp3", comparable("Check this\n\n$sent"))
        assertEquals("note.mp3", comparable(shown))
    }

    // Both generations of recordings play from the original, even after conversion to MP3.
    @Test
    fun findsThePhoneRecordingOfASentAudioFile() {
        val folder = kotlin.io.path.createTempDirectory().toFile()
        try {
            for (name in listOf("voice-1.m4a", "voice-2.ogg")) {
                val file = folder.resolve(name).apply { createNewFile() }
                val sent = attachmentName("[Audio: ${file.nameWithoutExtension}.mp3 #0123456789ab]")!!
                assertEquals(file, folder.recordingFor(sent))
                assertEquals(file, folder.recordingFor(name))
            }
            assertEquals(null, folder.recordingFor("voice-3.mp3"))
            assertEquals(null, folder.recordingFor("voice-1.wav"))
            assertEquals(null, folder.recordingFor("./voice-2.ogg"))
        } finally { folder.deleteRecursively() }
    }

    // Pi turns a pasted image path into an image and adds a note when it makes the image smaller.
    @Test
    fun ignoresAPastedImageAndItsSizeNote() {
        val sent = "Look at this\n\nC:\\Users\\me\\AppData\\Local\\Temp\\anvil-pastes\\abc\\shot.png"
        val shown = "Look at this\n\n[image]\n\n[Image: original 2048x975, displayed at 2000x952. " +
            "Multiply coordinates by 1.02 to map to original image.]"
        assertEquals(comparable(sent), comparable(shown))
    }

    @Test
    fun hidesTheSizeNote() {
        val shown = "Look at this\n[image]\n[Image: original 2048x975, displayed at 2000x952. " +
            "Multiply coordinates by 1.02 to map to original image.]"
        assertEquals("Look at this", shown.withoutImageMarks())
    }
}
