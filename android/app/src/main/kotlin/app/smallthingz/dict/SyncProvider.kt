package app.smallthingz.dict

import android.content.Context
import android.content.pm.PackageManager
import com.smallthingz.mysync.client.Call
import com.smallthingz.mysync.client.Identity
import com.smallthingz.mysync.client.MySyncClient
import com.smallthingz.mysync.client.ProviderTrust
import com.smallthingz.mysync.client.Result
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal class SyncAccountChanged : Exception()
internal class SyncProviderFailure(val status: String) : Exception(status)

// Retain the existing learning account. Older installations recorded only the account;
// capture the local device once, and only after matching that account.
internal suspend fun learningIdentity(account: String?, device: String?, inspect: suspend () -> Identity): Identity {
    fun canonical(value: String) = value.length == 64 &&
        value.all { it in '0'..'9' || it in 'a'..'f' }
    if ((account == null && device != null) || (account != null && !canonical(account)) ||
        (device != null && !canonical(device))) throw SyncAccountChanged()
    // Epoch belongs to this pass, never to the durable learning identity. The shared
    // client verifies this same epoch before every operation, including publication.
    val identity = inspect()
    if ((account != null && account != identity.account) ||
        (device != null && device != identity.local)) throw SyncAccountChanged()
    return identity
}

private suspend fun <T> Call<T>.awaitResult(): Result<T> = suspendCancellableCoroutine { continuation ->
    continuation.invokeOnCancellation { cancel() }
    completion.whenComplete { result, error ->
        if (error != null) continuation.resumeWithException(error)
        else if (result != null) continuation.resume(result)
        else continuation.resumeWithException(SyncProviderFailure("Invalid sync response"))
    }
}

internal fun <T> Result<T>.learningValue(): T = when (this) {
    is Result.Ok -> value
    Result.AccountChanged -> throw SyncAccountChanged()
    Result.OwnerChanged -> throw SyncProviderFailure("Sync provider changed")
    Result.Rejected -> throw SyncProviderFailure("Sync request rejected")
    Result.Unavailable -> throw SyncProviderFailure("Sync provider unavailable")
    Result.TimedOut -> throw SyncProviderFailure("Sync timed out")
    Result.Cancelled -> throw SyncProviderFailure("Sync cancelled")
    Result.Unknown -> throw SyncProviderFailure("Sync outcome unknown")
    Result.Absent -> throw SyncProviderFailure("Invalid sync response")
}

private const val MAX_BYTES = 32 * 1024
internal fun Result<ByteArray>.learningBytes(): ByteArray? =
    if (this === Result.Absent) null else learningValue().also {
        if (it.size > MAX_BYTES) throw SyncProviderFailure("Learning data exceeds 32 KiB")
    }

// Application adapter only: provider discovery, authentication, IPC framing,
// cancellation and effect status are supplied by the common MySync AAR.
internal class SyncProvider private constructor(
    private val client: MySyncClient,
    val devices: List<String>,
) {
    companion object {
        private const val PROVIDER = "com.smallthingz.centeral"
        private const val RESOURCE = "learning-v1"
        private val trust = ProviderTrust(PROVIDER,
            "3866bc43d3dd58bc0cfa9c716a93aaa6f34abdfaa7315a3b924079397d1decfe")

        // The installed package may not yet support the protocol. The typed client
        // checks the actual provider authority, package UID and certificate on each call.
        fun installed(context: Context): Boolean = try {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(PROVIDER, 0)
            true
        } catch (_: PackageManager.NameNotFoundException) { false }

        suspend fun inspect(context: Context): Identity =
            MySyncClient.inspect(context, trust).awaitResult().learningValue()

        suspend fun connect(context: Context, identity: Identity): SyncProvider {
            val client = MySyncClient(context, identity, trust)
            return SyncProvider(client, client.roster().awaitResult().learningValue())
        }
    }

    val account get() = client.identity.account
    val device get() = client.identity.local
    private var registered = false

    // The sync pass verifies and retains its local account before the first operation.
    private suspend fun ensureRegistered() {
        if (registered) return
        client.register(RESOURCE, "Learning").awaitResult().learningValue()
        registered = true
    }

    suspend fun get(key: String): ByteArray? {
        ensureRegistered()
        return client.get(RESOURCE, key).awaitResult().learningBytes()
    }

    suspend fun put(key: String, value: ByteArray) {
        require(value.size <= MAX_BYTES)
        ensureRegistered()
        // UNKNOWN must abort the current pass; never immediately replay a write.
        client.put(RESOURCE, key, value).awaitResult().learningValue()
    }
}
