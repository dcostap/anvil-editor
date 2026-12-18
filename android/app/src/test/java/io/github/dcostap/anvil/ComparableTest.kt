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

    // A sent recording plays from the phone's original M4A, also after the Machine converted it to MP3.
    @Test
    fun findsThePhoneRecordingOfASentAudioFile() {
        assertEquals("voice-1797597451718.m4a", recordingFor(attachmentName("[Audio: voice-1797597451718.mp3 #0123456789ab]")!!))
        assertEquals("voice-1797597451718.m4a", recordingFor("voice-1797597451718.m4a"))
        assertEquals(null, recordingFor("note.mp3"))
        assertEquals(null, recordingFor("voice-12.wav"))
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
