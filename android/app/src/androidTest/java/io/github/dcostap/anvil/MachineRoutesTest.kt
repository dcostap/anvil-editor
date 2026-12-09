package io.github.dcostap.anvil

import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MachineRoutesTest {
    @Test fun reconnectsWithOneGrant() = runBlocking(Dispatchers.Main) {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val args = InstrumentationRegistry.getArguments()
        val port = args.getString("port")!!.toInt()
        val host = args.getString("host")!!
        val code = args.getString("code")!!
        val pin = args.getString("pin")!!
        val store = MachineStore(ctx)
        val swarm = Swarm(ctx)
        try {
            val rows = args.getString("qr")!!.split(',')
            val matrix = com.google.zxing.common.BitMatrix(rows.size)
            rows.forEachIndexed { y, row -> row.forEachIndexed { x, module -> if (module == '1') matrix.set(x, y) } }
            val payload = JSONObject(com.google.zxing.qrcode.decoder.Decoder().decode(matrix).text)
            val qr = PairInvite.parse(payload.toString())!!
            assertNull(PairInvite.parse(payload.put("pin", "").toString()))
            val refused = runCatching { swarm.pair(host, port, code, "Test", "0".repeat(64)) }
            assertEquals("certificate", (refused.exceptionOrNull() as? MachineError)?.code)
            val first = swarm.pair(qr.host, qr.port, qr.code, "Test", qr.pin).record
            val (owner, _) = MachineConnection.open(host, port, first.credentials(), pin)
            val renewal = try { owner.request("pairing.start", JSONObject().put("level", "view")).getString("code") }
                finally { owner.close() }
            assertEquals(first.device, swarm.pair(host, port, renewal, "Test", qr.pin).record.device)
            val second = swarm.pair("127.0.0.1", port, "", "Test").record
            assertEquals(first.token, second.token)
            assertEquals(first.device, second.device)
            assertEquals(listOf(MachineRoute("127.0.0.1", port), MachineRoute(host, port)), second.routes)
            assertEquals(second, store.load().single { it.machine == first.machine })
            store.save(listOf(second.copy(port = 1)))
        } finally { swarm.close() }
        val restarted = Swarm(ctx)
        try {
            restarted.start()
            withTimeout(30000) { while (restarted.links.single().state != LinkState.Online) delay(50) }
        } finally { restarted.close(); store.save(emptyList()) }
    }
}
