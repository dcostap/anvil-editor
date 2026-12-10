package io.github.dcostap.anvil

import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

class MachineRoutesTest {
    @Test fun reconnectsWithOneGrant() = runBlocking(Dispatchers.Main) {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val args = InstrumentationRegistry.getArguments()
        assumeTrue("Run through tests/lua/companion/machines.lua", args.getString("host") != null)
        val port = args.getString("port")!!.toInt()
        val host = args.getString("host")!!
        val code = args.getString("code")!!
        val pin = args.getString("pin")!!
        val store = MachineStore(ctx)
        val swarm = Swarm.of(ctx)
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
            // A restart reads the saved record, whose first route no longer answers.
            store.save(listOf(second.copy(port = 1)))
            swarm.reload().join()
            swarm.start()
            withTimeout(30000) { while (swarm.links.single().state != LinkState.Online) delay(50) }
        } finally {
            swarm.stop()
            store.save(emptyList())
            swarm.reload().join()
        }
    }
}
