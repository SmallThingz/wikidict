package app.smallthingz.dict

import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import org.json.JSONArray
import org.json.JSONObject

// Construct on an IO worker for one sync pass. A provider restart invalidates the pass.
internal class SyncProvider(context: Context) {
    companion object {
        private const val PROVIDER = "com.smallthingz.centeral"
        private const val AUTHORITY = "$PROVIDER.ipc"
        private const val RESOURCE = "account-only-v1:learning-v1"
        private const val SCOPE = "centeral.access_scope"
        private const val MAX_BYTES = 32 * 1024
        const val PERMISSION = "$PROVIDER.permission.USE_PROVIDER"

        fun installed(context: Context) =
            context.packageManager.resolveContentProvider(AUTHORITY, 0)?.packageName == PROVIDER
        fun granted(context: Context) =
            context.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED && installed(context)
    }

    private val resolver = context.contentResolver
    private val app = context.packageName
    private val uri = Uri.parse("content://$AUTHORITY")
    val account: String
    val device: String
    val devices: List<String>
    private val generation: String

    init {
        if (!granted(context)) throw SecurityException("Sync permission required")
        val identity = request("get_identity", "identity")
        account = identity.getJSONObject("data").getString("public_key")
        generation = identity.getString("provider_generation")
        val validId = Regex("[a-f0-9]{64}")
        check(account.matches(validId) && generation.isNotBlank())
        val roster = request("list_app_data_devices", "devices").getJSONArray("data")
        val active = mutableListOf<String>()
        var current: String? = null
        for (index in 0 until roster.length()) {
            val member = roster.getJSONObject(index)
            val id = member.getString("id")
            val revoked = member.getBoolean("revoked")
            check(id.matches(validId))
            if (member.getBoolean("current")) {
                check(current == null && !revoked)
                current = id
            }
            if (!revoked) active.add(id)
        }
        check(active.size <= 128 && active.distinct().size == active.size)
        device = checkNotNull(current)
        devices = active
    }

    private fun request(operation: String, result: String, args: JSONObject = JSONObject()): JSONObject {
        val bound = operation != "get_identity"
        val extras = Bundle().apply {
            putString("app_id", app)
            putString("request", args.put("operation", operation).toString())
            if (bound) {
                putString("expected_account", account)
                putString("expected_provider_generation", generation)
            }
        }
        val method = if (bound) "request_for_owner" else "request"
        val response = JSONObject(checkNotNull(resolver.call(uri, method, null, extras)?.getString("response")))
        check(response.getString("result") == result) { "Sync provider rejected $operation" }
        if (bound) check(response.getString("provider_generation") == generation) { "Sync provider restarted" }
        return response
    }

    // Delay registration until the caller has checked the local account binding.
    private val resource by lazy {
        val registered = request("register_app", "app", JSONObject()
            .put("display_name", "WikiDict").put("protocols", JSONArray())).getJSONObject("data")
        check(registered.getString("id") == app)
        val record = request("register_resource", "resource", JSONObject()
            .put("id", RESOURCE).put("display_name", "Learning").put("kind", "key_value")
            .put("metadata", JSONObject().put(SCOPE, "account_only_v1"))).getJSONObject("data")
        val key = record.getJSONObject("key")
        check(key.getString("app_id") == app && key.getString("resource_id") == RESOURCE &&
            record.getString("kind") == "key_value" &&
            record.getJSONObject("metadata").getString(SCOPE) == "account_only_v1")
        RESOURCE
    }

    private fun entry(key: String) = JSONObject().put("resource_id", resource).put("key", key)

    fun get(key: String): ByteArray? {
        val data = request("kv_get", "value", entry(key)).get("data")
        if (data === JSONObject.NULL) return null
        check(data is JSONArray && data.length() <= MAX_BYTES)
        return ByteArray(data.length()) { i ->
            val byte = data.get(i)
            check(byte is Int && byte in 0..255)
            byte.toByte()
        }
    }

    fun put(key: String, value: ByteArray) {
        require(value.size <= MAX_BYTES)
        val bytes = JSONArray()
        for (byte in value) bytes.put(byte.toInt() and 255)
        request("kv_put", "applied", entry(key).put("value", bytes))
    }
}
