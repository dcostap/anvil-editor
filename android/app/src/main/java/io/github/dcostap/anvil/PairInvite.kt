package io.github.dcostap.anvil

import org.json.JSONObject

data class PairInvite(val host: String, val port: Int, val code: String, val pin: String, val alternate: String?) {
    companion object {
        private val hostname = Regex("[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}")
        fun parse(text: String): PairInvite? {
            if (text.length > 1024) return null
            return try {
                val json = JSONObject(text)
                val host = json.getString("host")
                val port = json.getInt("port")
                val code = json.getString("code")
                val pin = json.getString("pin")
                val alt = json.optString("alternate").ifEmpty { null }
                if (json.getInt("anvil") != 1 || !hostname.matches(host) || port !in 1..65535 ||
                    !code.matches(Regex("[0-9]{6}")) || !pin.matches(Regex("[a-f0-9]{64}")) || alt != null && !hostname.matches(alt)) null
                else PairInvite(host, port, code, pin, alt)
            } catch (_: org.json.JSONException) { null }
        }
    }
}
