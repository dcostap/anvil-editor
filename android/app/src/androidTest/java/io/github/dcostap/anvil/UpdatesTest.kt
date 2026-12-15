package io.github.dcostap.anvil

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith

// The app updates only to a newer stable release whose APK GitHub finished uploading, with its digest.
@RunWith(AndroidJUnit4::class)
class UpdatesTest {
    private val hash = "E933F3FCBB3B5B9A7708EF206FD5364F8E3F2F3834C3B0EDB941B73ED47F0D8F"

    private fun apk(tag: String) = JSONObject().put("name", "anvil-companion.apk").put("state", "uploaded").put("size", 68895490)
        .put("digest", "sha256:$hash").put("browser_download_url", "https://github.com/dcostap/anvil-editor/releases/download/$tag/anvil-companion.apk")

    private fun release(tag: String = "v1.11.0", apk: JSONObject = apk(tag)) = JSONObject().put("tag_name", tag)
        .put("draft", false).put("prerelease", false)
        .put("assets", JSONArray().put(JSONObject().put("name", "anvil.exe").put("state", "uploaded")).put(apk))

    @Test
    fun takesANewerRelease() {
        val found = newerRelease(release().toString(), 1_010_000)
        assertEquals(Release("1.11.0", 1_011_000, "https://github.com/dcostap/anvil-editor/releases/download/v1.11.0/anvil-companion.apk",
            hash.lowercase(), 68895490), found)
    }

    @Test
    fun ignoresTheInstalledOrAnOlderRelease() {
        assertNull(newerRelease(release().toString(), 1_011_000))
        assertNull(newerRelease(release().toString(), 1_012_000))
        // A local debug build, version code 1, takes any release.
        assertEquals("1.11.0", newerRelease(release().toString(), 1)?.version)
    }

    @Test
    fun ignoresDraftsAndPrereleases() {
        assertNull(newerRelease(release().put("draft", true).toString(), 1))
        assertNull(newerRelease(release().put("prerelease", true).toString(), 1))
        assertNull(newerRelease(release().apply { remove("draft") }.toString(), 1))
        assertNull(newerRelease(release("v1.11.0-rc1").toString(), 1))
    }

    @Test
    fun waitsForACompleteApk() {
        assertNull(newerRelease(release(apk = apk("v1.11.0").put("state", "starter")).toString(), 1))
        assertNull(newerRelease(release(apk = apk("v1.11.0").apply { remove("digest") }).toString(), 1))
        assertNull(newerRelease(release(apk = apk("v1.11.0").put("digest", "sha1:abc")).toString(), 1))
        assertNull(newerRelease(release(apk = apk("v1.11.0").put("size", 0)).toString(), 1))
        // An APK from another release or another host.
        assertNull(newerRelease(release(apk = apk("v1.10.0")).toString(), 1))
        assertNull(newerRelease(release().put("assets", JSONArray()).toString(), 1))
    }
}
