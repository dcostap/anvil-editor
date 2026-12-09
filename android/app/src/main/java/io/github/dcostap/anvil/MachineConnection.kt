package io.github.dcostap.anvil

import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedTrustManager
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

// An error reply of the Machine, or a connection fault. `offline`: the request was not sent. `disconnected`: its
// reply did not arrive, so the Machine can have done it. The other codes come from the server, such as
// `unauthorized`, `pairing_ended`, `forbidden` or `conflict`. `details` is the server's error object, and `bytes`
// are the bytes of its reply, such as the current text of a file after a `conflict`.
class MachineError(
    val code: String, message: String, val details: JSONObject = JSONObject(), val bytes: ByteArray = ByteArray(0),
) : Exception(message)

// A reply's `result` and the bytes after its JSON.
class MachineReply(val result: JSONObject, val bytes: ByteArray)

// One connection to a Machine's server (`anvil serve`). `open` sends `hello`, then requests wait for their replies.
// `pin` is the SHA-256 fingerprint of the Machine's TLS certificate, or null on a connection without TLS. `tcp` is
// the plain socket under a TLS `socket`, or the same socket.
class MachineConnection private constructor(private val socket: Socket, private val tcp: Socket, val pin: String?) : AutoCloseable {
    private val output = socket.getOutputStream()
    private val pending = ConcurrentHashMap<Int, CompletableDeferred<MachineFrames.Frame>>()
    private val ids = AtomicInteger(0)

    // Completes when the connection ends.
    val closed = CompletableDeferred<Unit>()

    // When the last bytes arrived, in `SystemClock.elapsedRealtime` milliseconds.
    @Volatile var heard = SystemClock.elapsedRealtime()
        private set
    // While a request writes, and when its last piece went out. A write that moves no bytes for long means a dead
    // connection; a slow one still moves.
    @Volatile var writing = false
        private set
    @Volatile var wrote = SystemClock.elapsedRealtime()
        private set

    init {
        thread(name = "machine-reader", isDaemon = true) { read() }
    }

    // Sends one request and returns its `result`. A result that is not an object, such as `true`, gives an
    // empty object.
    suspend fun request(method: String, params: JSONObject = JSONObject()): JSONObject = call(method, params).result

    // Sends one request with `bytes` after its JSON, and returns the reply with its bytes.
    suspend fun call(method: String, params: JSONObject = JSONObject(), bytes: ByteArray = ByteArray(0)): MachineReply {
        val json = JSONObject().put("method", method).put("params", params).toString().toByteArray()
        // The server closes a connection that sends more than it accepts, so such a request does not go out.
        if (json.size > MAX_REQUEST_JSON) throw MachineError("too_large", "The request is larger than the Machine accepts (64 KiB)")
        if (bytes.size > MAX_BYTES) throw MachineError("too_large", "The file is larger than the Machine accepts (16 MiB)")
        val id = ids.incrementAndGet()
        val reply = CompletableDeferred<MachineFrames.Frame>()
        pending[id] = reply
        try {
            withContext(Dispatchers.IO) {
                synchronized(output) {
                    writing = true
                    try {
                        output.write(MachineFrames.header(MachineFrames.REQUEST, id, json.size, bytes.size))
                        output.write(json)
                        wrote = SystemClock.elapsedRealtime()
                        var at = 0
                        while (at < bytes.size) {
                            val count = minOf(PIECE, bytes.size - at)
                            output.write(bytes, at, count)
                            at += count
                            wrote = SystemClock.elapsedRealtime()
                        }
                        output.flush()
                    } finally {
                        writing = false
                    }
                }
            }
        } catch (e: IOException) {
            pending.remove(id)
            close()
            throw MachineError("offline", "The Machine is not connected")
        }
        // A reply can arrive before the reader saw the close. A close fails the requests that still wait.
        if (closed.isCompleted) pending.remove(id)?.completeExceptionally(disconnected())
        val frame = reply.await()
        val body = try { JSONObject(String(frame.json)) } catch (e: org.json.JSONException) {
            close()
            throw MachineError("invalid_reply", "The Machine sent a reply that is not JSON")
        }
        body.optJSONObject("error")?.let {
            throw MachineError(it.optString("code", "error"), it.optString("message", "The Machine refused the request"),
                it, frame.bytes)
        }
        return MachineReply(body.optJSONObject("result") ?: JSONObject(), frame.bytes)
    }

    private fun read() {
        val buffer = ByteArray(64 * 1024)
        try {
            FrameDecoder(MAX_JSON, MAX_BYTES).use { decoder ->
                val input = socket.getInputStream()
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    heard = SystemClock.elapsedRealtime()
                    decoder.feed(buffer, count)
                    while (true) {
                        val frame = decoder.next() ?: break
                        if (frame.type != MachineFrames.REPLY) throw IOException("The Machine sent a request")
                        pending.remove(frame.id)?.complete(frame)
                    }
                }
            }
        } catch (e: Exception) {
            Log.d(TAG, "Machine connection ended: $e")
        }
        close()
        // The TLS socket sends its close message, which is network work, so this thread and not `close` frees it.
        try {
            socket.close()
        } catch (_: IOException) {
        }
    }

    // Closes the plain socket, which needs no network and stops a write that hangs. Safe on the main thread.
    override fun close() {
        try {
            tcp.close()
        } catch (_: IOException) {
        }
        closed.complete(Unit)
        // The reader thread and the app can close at the same time. A copy of the keys would fail when the other removes
        // one; the map's own iterator allows it.
        for (id in pending.keys) pending.remove(id)?.completeExceptionally(disconnected())
    }

    private fun disconnected() = MachineError("disconnected", "The Machine connection ended")

    companion object {
        const val PROTOCOL = 1
        private const val TAG = "AnvilMachine"
        // Over Tailscale, a direct or relayed connection opens in a second or two.
        private const val CONNECT_TIMEOUT_MS = 5_000
        private const val MAX_JSON = 1 shl 20
        private const val MAX_BYTES = 16 shl 20
        // The server's limit for the JSON of one request.
        private const val MAX_REQUEST_JSON = 64 shl 10
        private const val PIECE = 64 shl 10

        // Connects and logs in. The connect and the `hello` reply must finish in 10 seconds, because a forwarder,
        // such as Tailscale Serve, can accept a connection that no server answers. Returns the `hello` result.
        // With `pin`, the connection uses TLS and accepts only the certificate with that fingerprint. An empty pin
        // accepts any certificate, for a pairing; the connection's `pin` then tells which one it was.
        suspend fun open(host: String, port: Int, credentials: JSONObject, pin: String? = null,
            afterHandshake: ((String?) -> JSONObject)? = null): Pair<MachineConnection, JSONObject> {
            val trust = pin?.let { Pinning(it) }
            val connection = withContext(Dispatchers.IO) {
                val socket = Socket()
                try {
                    socket.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
                    socket.tcpNoDelay = true
                    if (trust == null) return@withContext MachineConnection(socket, socket, null)
                    val context = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }
                    val tls = context.socketFactory.createSocket(socket, host, port, true) as SSLSocket
                    tls.soTimeout = CONNECT_TIMEOUT_MS
                    tls.startHandshake()
                    tls.soTimeout = 0
                    MachineConnection(tls, socket, trust.seen)
                } catch (e: IOException) {
                    Log.d(TAG, "Cannot connect to $host:$port: $e")
                    socket.close()
                    if (trust?.refused == true) throw MachineError("certificate", "The Machine at $host has another certificate. Pair it again.")
                    throw MachineError("offline", "Cannot reach $host:$port")
                }
            }
            try {
                val hello = withTimeout(CONNECT_TIMEOUT_MS.toLong()) {
                    connection.request("hello", JSONObject((afterHandshake?.invoke(connection.pin) ?: credentials).toString()).put("protocol", PROTOCOL))
                }
                return connection to hello
            } catch (e: Throwable) {
                connection.close()
                if (e is kotlinx.coroutines.TimeoutCancellationException) {
                    throw MachineError("offline", "The Machine at $host:$port did not answer")
                }
                throw e
            }
        }
    }
}

// Accepts only the Machine certificate with the SHA-256 fingerprint `pin`, or any certificate for an empty pin. The
// Machine makes its own certificate, so no authority signs it: the fingerprint identifies it.
private class Pinning(private val pin: String) : X509ExtendedTrustManager() {
    // The fingerprint of the certificate that the Machine sent, and whether it was not the pinned one.
    @Volatile var seen: String? = null
    @Volatile var refused = false

    private fun check(chain: Array<out X509Certificate>?) {
        val certificate = chain?.firstOrNull() ?: throw CertificateException("The Machine sent no certificate")
        val found = MessageDigest.getInstance("SHA-256").digest(certificate.encoded).joinToString("") { "%02x".format(it) }
        if (pin.isNotEmpty() && found != pin) {
            refused = true
            throw CertificateException("The Machine's certificate is not the paired one")
        }
        seen = found
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = check(chain)
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = throw CertificateException("Not a server")
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = throw CertificateException("Not a server")
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = throw CertificateException("Not a server")
    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
