package io.github.dcostap.anvil

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelFileDescriptor
import android.os.ProxyFileDescriptorCallback
import android.os.SystemClock
import android.os.storage.StorageManager
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.OsConstants
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import java.io.FileNotFoundException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

// Files on a Machine that another app reads while they arrive, so a video plays at once. The app gets a content URI,
// and each read asks the Machine for the part that it needs (`files.read` with `offset`). The Machine's link stays
// connected while the file is open, also while Anvil is in the background.
class MachineFiles : ContentProvider() {
    private class Remote(val link: MachineLink, val path: String, val size: Long) {
        val name get() = fileName(path)
    }

    override fun onCreate() = true

    override fun getType(uri: Uri): String? = remote(uri)?.let { mimeOf(it.name) }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?,
        sortOrder: String?): Cursor? {
        val file = remote(uri) ?: return null
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns, 1).apply {
            addRow(columns.map { when (it) { OpenableColumns.DISPLAY_NAME -> file.name; OpenableColumns.SIZE -> file.size; else -> null } })
        }
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val file = remote(uri) ?: throw FileNotFoundException(uri.toString())
        if (mode != "r") throw SecurityException("Machine files are read only")
        val context = requireNotNull(context)
        val thread = HandlerThread("machine-file").apply { start() }
        val swarm = Swarm.of(context)
        swarm.hold(file.link)
        return try {
            context.getSystemService(StorageManager::class.java).openProxyFileDescriptor(ParcelFileDescriptor.MODE_READ_ONLY,
                Reader(file) { thread.quitSafely(); swarm.release(file.link) }, Handler(thread.looper))
        } catch (e: Exception) {
            thread.quitSafely()
            swarm.release(file.link)
            throw e
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?) = 0

    // Reads one open file in blocks and keeps the last few, because players read in small, nearby pieces.
    private class Reader(private val file: Remote, private val released: () -> Unit) : ProxyFileDescriptorCallback() {
        private val blocks = object : LinkedHashMap<Long, ByteArray>(KEPT, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Long, ByteArray>) = size > KEPT
        }

        override fun onGetSize() = file.size

        override fun onRead(offset: Long, size: Int, data: ByteArray): Int {
            var done = 0
            while (done < size && offset + done < file.size) {
                val at = offset + done
                val block = blocks.getOrPut(at / BLOCK) { fetch(at / BLOCK) }
                val start = (at % BLOCK).toInt()
                val count = minOf(size - done, block.size - start)
                if (count <= 0) break
                System.arraycopy(block, start, data, done, count)
                done += count
            }
            return done
        }

        // A link that connects again, as after the phone changed networks, gets some seconds before the read fails.
        private fun fetch(index: Long): ByteArray = runBlocking {
            val params = JSONObject().put("path", file.path).put("offset", index * BLOCK).put("length", BLOCK)
            val deadline = SystemClock.elapsedRealtime() + PATIENCE
            var reply: MachineReply? = null
            while (reply == null) {
                try { reply = file.link.call("files.read", params) }
                catch (e: MachineError) {
                    val waits = e.code == "offline" || e.code == "disconnected"
                    if (!waits || SystemClock.elapsedRealtime() > deadline) throw ErrnoException("read", OsConstants.EIO)
                    delay(250)
                }
            }
            checkNotNull(reply).bytes
        }

        override fun onRelease() = released()
    }

    companion object {
        private const val BLOCK = 1 shl 20
        private const val KEPT = 8
        private const val PATIENCE = 20_000
        private val files = ConcurrentHashMap<String, Remote>()

        private fun remote(uri: Uri) = uri.pathSegments.firstOrNull()?.let { files[it] }

        // The content URI of the Machine's file at `path`. The first read checks that the file is there and gets its size.
        suspend fun open(context: Context, link: MachineLink, path: String): Uri {
            val size = link.call("files.read", JSONObject().put("path", path).put("offset", 0).put("length", 1)).result.getLong("size")
            val token = UUID.randomUUID().toString()
            files[token] = Remote(link, path, size)
            return Uri.Builder().scheme("content").authority(context.packageName + ".machine")
                .appendPath(token).appendPath(fileName(path)).build()
        }
    }
}
