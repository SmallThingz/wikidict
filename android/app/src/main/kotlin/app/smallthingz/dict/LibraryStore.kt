package app.smallthingz.dict

import android.app.DownloadManager
import android.net.Uri
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.*
import java.net.URI
import java.security.MessageDigest
import java.util.UUID

private val blobKinds = listOf("language", "thesaurus", "citations", "reconstruction", "rhymes", "sign_gloss", "supplemental", "alias")
internal fun blobKind(tag: Int): String = blobKinds.getOrNull(tag - 1) ?: error("Invalid blob kind")

// A failed commit may already have removed the process-local preference values.
// Keep the exact owned record until clearing is durable, even if restoration throws.
internal class DownloadClearOwner {
    private var pending: Map<String, Any?>? = null
    fun id(current: Long): Long {
        if (current >= 0) {
            if (pending?.get("downloadId") != current) pending = null
            return current
        }
        return pending?.get("downloadId") as? Long ?: -1L
    }
    fun clear(id: Long, lock: Any, current: () -> Long, snapshot: () -> Map<String, Any?>,
        retain: (Boolean) -> Unit, commit: () -> Boolean, restore: (Map<String, Any?>) -> Boolean) = synchronized(lock) {
        if (this.id(current()) != id) return@synchronized
        val saved = pending ?: snapshot()
        check(saved["downloadId"] == id)
        pending = saved
        retain(true)
        val message = "Could not confirm download removal. Saved state is uncertain; keep the app open and retry cancellation."
        val failure = try {
            if (commit()) { pending = null; retain(current() >= 0); return@synchronized }
            IOException(message)
        } catch (original: Exception) { IOException(message, original) }
        if (this.id(current()) == id) {
            try {
                if (!restore(saved)) failure.addSuppressed(IOException("Could not persist restored download metadata; saved state is uncertain."))
            } catch (restoration: Exception) { failure.addSuppressed(restoration) }
        }
        retain(this.id(current()) >= 0)
        throw failure
    }
}

// Android's sqlite3_bind_text16 interprets an initial U+FEFF as a byte-order mark.
// Prefix query parameters and remove only that sentinel on the constant SQL side.
private fun sqlText(value: String) = "x$value"

data class DictionaryInfo(val id: String, val language: String, val code: String, val kind: String, val count: Int, val bytes: Long, val edition: String = "")
/** An installed language label may name a fragment's owner; the action itself stays untouched. */
data class WordHit(val dictionary: String, val title: String, val language: String, val kind: String, val offset: Long, val length: Int,
    val recordKey: String = title, val contextDictionary: String? = null, val edition: String = "") {
    val key get() = "$dictionary\u0000${contextDictionary.orEmpty()}\u0000$recordKey"
}
data class CatalogItem(val url: String, val label: String, val bytes: Long? = null, val sha256: String? = null, val offset: Long = 0, val packed: Long = 0,
                       val sectionOffset: Long? = null, val sectionHash: String? = null)
object Catalog {
    const val ROOT = "https://github.com/SmallThingz/wikidict/releases/download/wiktionaries-kaikki-20261030/"
    const val DEFAULT = ROOT + "dictionaries.list"
    const val LIMIT = 12*1024*1024
    private val archive = Regex("[a-z0-9_-]+wiktionary-[0-9]{8}[.](zip|wdb)")
    private val checksum = Regex("[a-f0-9]{64}")
    fun parse(text: String, allowSections: Boolean = true): List<CatalogItem> {
        require(text.toByteArray().size <= LIMIT)
        val sections = text.startsWith("WikiDict/3\n")
        val indexed = sections || text.startsWith("WikiDict/2\n")
        if (indexed || text.startsWith("WikiDict/1\n")) return text.lineSequence().drop(1).filter(String::isNotEmpty).map {
            val f = it.split('\t')
            require(f.size == (if (sections) 8 else 6) && archive.matches(f[0]) && checksum.matches(f[4]))
            val offset = f[1].toLong()
            val packed = f[2].toLong()
            val size = f[3].toLong()
            require(f[0].endsWith(".wdb") == indexed)
            if (indexed) require(packed == size) else require(offset > 0)
            require(offset in 0..Int.MAX_VALUE.toLong() && packed in 1..Int.MAX_VALUE.toLong() && size in 1..Int.MAX_VALUE.toLong())
            val item = CatalogItem(ROOT + f[0], f[5], size, f[4], offset, packed)
            if (!sections || !allowSections) item else {
                val start = f[6].toLong()
                require(start in 0..(32L * 1024 * 1024 * 1024 - 504) && checksum.matches(f[7]))
                item.copy(sectionOffset = start, sectionHash = f[7])
            }
        }.take(50001).toList().also { require(it.size <= 50000) }
        return text.lineSequence().map(String::trim).filter { it.isNotEmpty() && !it.startsWith('#') }.map { line ->
            val fields = line.split('\t'); require(fields.size in 1..4) { "Invalid catalogue row" }
            val uri = URI(fields[0]); require(uri.scheme == "https") { "Catalogue links must use HTTPS" }
            require(uri.host != null && uri.userInfo == null && uri.fragment == null)
            val size = fields.getOrNull(2)?.takeIf { it.isNotBlank() }?.toLong()?.also { require(it > 0) }
            val hash = fields.getOrNull(3)?.takeIf { it.isNotBlank() }?.lowercase()?.also { require(it.matches(Regex("[a-f0-9]{64}"))) }
            CatalogItem(fields[0], fields.getOrNull(1)?.takeIf { it.isNotBlank() } ?: uri.path.substringAfterLast('/').removeSuffix(".wikblb"), size, hash)
        }.take(10001).toList().also { require(it.size <= 10000); require(it.map { x -> x.url }.distinct().size == it.size) }
    }
}
internal suspend fun hashImportedDictionary(input: InputStream): String {
    val digest = MessageDigest.getInstance("SHA-256")
    val buffer = ByteArray(256*1024)
    while (true) {
        currentCoroutineContext().ensureActive()
        val count = input.read(buffer)
        if (count < 0) break
        digest.update(buffer, 0, count)
    }
    currentCoroutineContext().ensureActive()
    return digest.digest().joinToString("") { "%02x".format(it) }
}

// A watcher owns the ID it started with, not whichever download is current later.
internal fun removeOwnedDownload(id: Long, lock: Any, currentId: () -> Long, remove: (Long) -> Unit, clear: () -> Unit) {
    remove(id)
    synchronized(lock) { if (currentId() == id) clear() }
}

internal fun failOwnedDownload(failure: Exception, cleanup: () -> Unit): Nothing {
    if (failure is CancellationException) throw failure
    try { cleanup() }
    catch (cancelled: CancellationException) { throw cancelled }
    catch (cleanupFailure: Exception) { if (cleanupFailure !== failure) failure.addSuppressed(cleanupFailure) }
    throw failure
}

internal fun cancelOwnedDownload(remove: () -> Unit, cancelOperation: () -> Unit,
    cancelOnRemovalFailure: Boolean = false): Exception? {
    var failure: Exception? = null
    try { remove() }
    catch (cancelled: CancellationException) { throw cancelled }
    catch (removalFailure: Exception) { failure = removalFailure }
    if (failure == null || cancelOnRemovalFailure) {
        try { cancelOperation() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (cancelFailure: Exception) {
            if (failure == null) failure = cancelFailure
            else if (failure !== cancelFailure) failure.addSuppressed(cancelFailure)
        }
    }
    return failure
}

// A failed disk commit still leaves SharedPreferences ownership in memory.
// Compensate the exact new ID; a failed removal must keep Cancel available.
internal fun enqueueOwnedDownload(lock: Any, enqueue: () -> Long, commit: (Long) -> Boolean, remove: (Long) -> Unit): Long {
    val (id, committed) = synchronized(lock) {
        val id = enqueue()
        id to commit(id)
    }
    if (committed) return id
    try { remove(id) }
    catch (cancelled: CancellationException) { throw cancelled }
    catch (failure: Exception) {
        throw IOException("Could not save the download and cancellation failed. Keep the app open and use Cancel to retry.", failure)
    }
    throw IOException("Could not save the download. The download was cancelled.")
}

internal fun committedDictionaryRegistration(db: SQLiteDatabase, id: String): Boolean? {
    if (db.inTransaction()) return null
    // A fresh writer transaction cannot succeed while an earlier native write
    // transaction remains unresolved, even if the Java stack was already cleared.
    db.beginTransaction()
    return try {
        db.rawQuery("SELECT id FROM dictionaries WHERE id=?", arrayOf(id)).use { it.moveToFirst() }
    } finally { db.endTransaction() }
}

// An endTransaction exception does not establish whether COMMIT succeeded.
// registered must observe committed state; null means the outcome is unresolved.
internal inline fun finishDictionaryInstall(
    failure: Throwable?, placedFile: File?, endTransaction: () -> Unit,
    registered: () -> Boolean?, refresh: () -> Unit
) {
    var primary = failure
    try { endTransaction() }
    catch (endFailure: Exception) {
        if (primary == null) primary = endFailure
        else if (primary !== endFailure) primary.addSuppressed(endFailure)
    }
    val error = primary
    if (error == null) {
        refresh()
        return
    }
    if (error is Error) return // Preserve fatal body failures without recovery work.
    if (placedFile != null) {
        try {
            when (registered()) {
                false -> if (!placedFile.delete() && placedFile.exists()) {
                    throw IOException("Cannot remove unregistered dictionary")
                }
                true -> refresh()
                null -> Unit
            }
        } catch (cleanupFailure: Exception) {
            if (cleanupFailure !== error) error.addSuppressed(cleanupFailure)
        }
    }
    if (failure == null) throw error
}

// A release error may follow a committed deletion. Reconcile before changing its
// payload, and publish confirmed removal even when payload cleanup also fails.
internal inline fun finishDictionaryRemoval(
    failure: Throwable?, endTransaction: () -> Unit, registered: () -> Boolean?,
    removeFile: () -> Unit, refresh: () -> Unit
) {
    var primary = failure
    try { endTransaction() }
    catch (endFailure: Exception) {
        if (primary == null) primary = endFailure
        else if (primary !== endFailure) primary.addSuppressed(endFailure)
    }
    if (primary is Error) return
    val removed = if (primary == null) true else try { registered() == false }
        catch (queryFailure: Exception) {
            if (primary !== queryFailure) primary.addSuppressed(queryFailure)
            false
        }
    if (removed) {
        try { removeFile() }
        catch (cleanupFailure: Exception) {
            if (primary == null) primary = cleanupFailure
            else if (primary !== cleanupFailure) primary.addSuppressed(cleanupFailure)
        }
        try { refresh() }
        catch (refreshFailure: Exception) {
            if (primary == null) primary = refreshFailure
            else if (primary !== refreshFailure) primary.addSuppressed(refreshFailure)
        }
    }
    if (failure == null) primary?.let { throw it }
}

// Queued operations must not replace the job that currently owns the library.
internal class LibraryOperationOwner(private val mutex: Mutex, private val ownershipLock: Any = Any()) {
    // One coherent capture owns both the job and its operation epoch. Keep the
    // epoch after completion so an old Cancel cannot overwrite a newer result.
    internal class Snapshot internal constructor(val job: Job?, internal val epoch: Any,
        val ownedDownloadId: Long? = null, val cancellationRequested: Boolean = false)
    @Volatile private var state = Snapshot(null, Any())
    val active: Job? get() = state.job
    fun capture(): Snapshot = state
    // Record intent while the caller captures the persisted ID under this same lock.
    // Cleanup remains asynchronous; an action must not enqueue behind that request.
    fun requestCancellation(): Snapshot = synchronized(ownershipLock) {
        Snapshot(state.job, state.epoch, state.ownedDownloadId, true).also { state = it }
    }
    fun checkEnqueue(owner: Snapshot) = synchronized(ownershipLock) {
        val job = owner.job ?: throw CancellationException("No active download operation")
        if (state.job !== job || state.epoch !== owner.epoch || state.cancellationRequested)
            throw CancellationException("Download operation no longer accepts enqueue")
        job.ensureActive()
    }
    // Enqueue publishes its ID under the same lock as persisted download ownership.
    // A late callback from a previous job cannot tag the current operation.
    fun claimDownload(owner: Snapshot, id: Long) = synchronized(ownershipLock) {
        if (id >= 0 && owner.job != null && state.job === owner.job && state.epoch === owner.epoch)
            state = Snapshot(owner.job, owner.epoch, id, state.cancellationRequested)
    }
    fun cancelCaptured(captured: Snapshot, id: Long, remove: () -> Unit): Exception? =
        cancelOwnedDownload(remove, { captured.job?.cancel() }, captured.ownedDownloadId != id)
    fun publishIfCurrent(captured: Snapshot, publish: () -> Unit): Unit = synchronized(ownershipLock) {
        if (state.epoch === captured.epoch) publish()
    }

    suspend fun run(
        start: suspend () -> Unit = {},
        finish: suspend () -> Unit = {},
        ownedDownloadId: () -> Long? = { null },
        action: suspend () -> Unit,
    ) = mutex.withLock {
        val owner = currentCoroutineContext().job
        val owned = synchronized(ownershipLock) { Snapshot(owner, Any(), ownedDownloadId()).also { state = it } }
        try {
            // Publication can complete before cancellation wins its return dispatch.
            // Own cleanup before entering that first cancellable boundary.
            try { start(); action() }
            finally { finish() }
        } finally { synchronized(ownershipLock) {
            if (state.epoch === owned.epoch) state = Snapshot(null, owned.epoch)
        } }
    }
}

private fun readDictionarySnapshot(db: SQLiteDatabase): List<DictionaryInfo> =
    db.rawQuery("SELECT * FROM dictionaries ORDER BY language", null).use { c -> buildList {
        while (c.moveToNext()) add(DictionaryInfo(c.getString(0), c.getString(1), c.getString(2), c.getString(3), c.getInt(4), c.getLong(5), c.getString(6)))
    } }

// A committed mutation must become visible before its cancelled owner releases the mutex.
private suspend fun <T> publishCommittedSnapshot(value: T, publish: (T) -> Unit) {
    withContext(NonCancellable + Dispatchers.Main) { publish(value) }
    currentCoroutineContext().ensureActive()
}
internal suspend fun publishLibrarySnapshot(db: SQLiteDatabase, publish: (List<DictionaryInfo>) -> Unit) =
    publishCommittedSnapshot(readDictionarySnapshot(db), publish)

class LibraryStore private constructor(private val context: Context) {
    companion object {
        @Volatile private var instance: LibraryStore? = null
        fun get(context: Context) = instance ?: synchronized(this) { instance ?: LibraryStore(context.applicationContext).also { instance = it } }
    }
    private val directory = File(context.filesDir, "dictionaries").apply { mkdirs() }
    @Volatile private var snapshot = LibraryIndexSnapshot<IndexedBlob>(emptyList(), emptyMap())
    private val helper = LibraryDatabase(context).apply { setWriteAheadLoggingEnabled(true) }
    private val mutex = Mutex()
    private val downloadLock = Any()
    private val operations = LibraryOperationOwner(mutex, downloadLock)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val changes = kotlinx.coroutines.flow.MutableStateFlow(0L)
    private fun <T> observed(value: T) = kotlin.properties.Delegates.observable(value) { _, old, next ->
        if (old != next) changes.value++
    }
    val dictionaries: List<DictionaryInfo> get() = snapshot.dictionaries
    var emptyEditions by observed<List<EmptyEditionInfo>>(emptyList()); private set
    var busy by observed<String?>(null); private set
    val transfer = kotlinx.coroutines.flow.MutableStateFlow(0f to (null as String?))
    private var progress: Float
        get() = transfer.value.first
        set(value) { transfer.value = value to transfer.value.second }
    private var transferDetail: String?
        get() = transfer.value.second
        set(value) { transfer.value = progress to value }
    private val failures = LibraryFailureState { changes.value++ }
    val initializationError get() = failures.initializationError
    var error: String?
        get() = failures.operationError
        private set(value) { failures.operationError = value }
    var revision by observed(0); private set
    var catalog by observed<List<CatalogItem>>(emptyList()); private set
    private val prefs = context.getSharedPreferences("library", Context.MODE_PRIVATE)
    private val downloadRecordKeys = listOf("downloadId", "downloadUrl", "downloadLabel", "downloadBytes", "downloadHash")
    private val downloadClear = DownloadClearOwner()
    var hasRetainedDownload by observed(downloadId() >= 0); private set
    var sources by observed((setOf(Catalog.DEFAULT) + (prefs.getStringSet("sources", emptySet()).orEmpty() - setOf(Catalog.ROOT + "dictionaries-v2.list", Catalog.ROOT + "dictionaries-v3.list"))).toList()); private set
    init { scope.launch {
        val opened = mutex.withLock {
            failures.initialize(open = {
                val installed=helper.readableDatabase.rawQuery("SELECT id FROM dictionaries",null).use{c->buildSet{while(c.moveToNext())add(c.getString(0)+".wikblb")}}
                directory.listFiles()?.filter { it.name.endsWith(".sections.part") }?.forEach { it.deleteRecursively() }
                directory.listFiles()?.filter{it.extension=="part" || (it.extension=="wikblb" && it.name !in installed)}?.forEach{it.delete()}
                refresh()
            }, publishFailure = { change -> withContext(Dispatchers.Main) { change() } })
        }
        if (opened) resumeDownload()
    } }
    private suspend fun refresh() {
        val db = helper.readableDatabase
        val empty = readEmptyEditions(db)
        val values = readDictionarySnapshot(db)
        val next = libraryIndexSnapshot(values, snapshot.indexes) { id ->
            val file = File(directory, "$id.wikblb")
            if (file.isFile) IndexedBlob.open(file) else null
        }
        // Publish matching dictionary metadata and mapped indexes in one
        // volatile assignment before notifying any reader of the revision.
        publishCommittedSnapshot(next) { value ->
            snapshot = value; emptyEditions = empty; revision++
        }
    }
    fun addSource(url: String) {
        val uri = URI(url.trim()); require((uri.scheme == "https" && uri.host != null && uri.userInfo == null)) { "Use an HTTPS catalogue URL" }
        sources = (sources + uri.toString()).distinct(); prefs.edit().putStringSet("sources", sources.toSet()).apply()
    }
    fun removeSource(url: String) { sources = sources - url; prefs.edit().putStringSet("sources", sources.toSet()).apply(); refreshCatalogs() }
    fun cancel() {
        val (id, operation) = synchronized(downloadLock) { downloadId() to operations.requestCancellation() }
        scope.launch {
            val failure = operations.cancelCaptured(operation, id) { if (id >= 0) removeDownload(id) }
            withContext(Dispatchers.Main) { operations.publishIfCurrent(operation) {
                error = failure?.let { "Could not cancel download: ${it.message ?: "Try again"}" }
            } }
        }
    }
    private val manager get() = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
    private fun downloadId() = synchronized(downloadLock) { downloadClear.id(prefs.getLong("downloadId", -1)) }
    private fun restoreDownloadRecord(record: Map<String, Any?>): Boolean {
        val edit = prefs.edit()
        downloadRecordKeys.forEach { edit.remove(it) }
        record.forEach { (key, value) -> when (value) {
            is String -> edit.putString(key, value)
            is Long -> edit.putLong(key, value)
            is Int -> edit.putInt(key, value)
            is Boolean -> edit.putBoolean(key, value)
            is Float -> edit.putFloat(key, value)
            is Set<*> -> {
                if (value.any { it !is String }) throw IOException("Could not restore saved download metadata type")
                edit.putStringSet(key, value.map { it as String }.toSet())
            }
            else -> throw IOException("Could not restore saved download metadata type")
        } }
        return edit.commit()
    }
    private fun clearDownload(id: Long) = downloadClear.clear(id, downloadLock,
        { prefs.getLong("downloadId", -1) },
        { prefs.all.filterKeys { it in downloadRecordKeys }.mapValues { (_, value) -> if (value is Set<*>) value.toSet() else value } },
        { hasRetainedDownload = it },
        { prefs.edit().apply { downloadRecordKeys.forEach { remove(it) } }.commit() },
        ::restoreDownloadRecord)
    private fun removeDownload(id: Long) = removeOwnedDownload(id, downloadLock,
        { downloadId() }, { manager.remove(it) }, { clearDownload(id) })
    private fun resumeDownload() {
        if (downloadId() >= 0) {
            val item = CatalogItem(prefs.getString("downloadUrl", "")!!, prefs.getString("downloadLabel", "Dictionary")!!,
                prefs.getLong("downloadBytes", -1).takeIf { it > 0 }, prefs.getString("downloadHash", null))
            operation("Downloading ${item.label}", ownsDownload = true) { watchDownload(item) }
        }
    }
    private suspend fun watchDownload(item: CatalogItem) {
        val id = downloadId()
        try { while (true) {
            currentCoroutineContext().ensureActive()
            val state = manager.query(DownloadManager.Query().setFilterById(id)).use { c ->
                if (!c.moveToFirst()) { clearDownload(id); error("Download was removed. Tap download to try again.") }
                longArrayOf(c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON)))
            }
            val total = item.bytes ?: state[2]
            require(state[1] <= 32L*1024*1024*1024 && (item.bytes == null || state[1] <= item.bytes)) { "Invalid download size" }
            withContext(Dispatchers.Main) {
                progress = if (total > 0) (state[1].toFloat()/total).coerceIn(0f,1f) else 0f
                transferDetail = "${android.text.format.Formatter.formatShortFileSize(context,state[1])}" +
                    (if(total>0) " / ${android.text.format.Formatter.formatShortFileSize(context,total)} · ${(progress*100).toInt()}%" else "") +
                    (if(state[0].toInt()==DownloadManager.STATUS_PAUSED) " · Waiting for network / retry" else "")
            }
            when (state[0].toInt()) {
                DownloadManager.STATUS_SUCCESSFUL -> {
                    val temp = File(directory,"${UUID.randomUUID()}.part")
                    try {
                        withContext(Dispatchers.Main) { busy = "Verifying ${item.label}"; transferDetail = null; progress = 0f }
                        val digest = MessageDigest.getInstance("SHA-256")
                        var size = 0L
                        manager.openDownloadedFile(id).use { descriptor ->
                            android.os.ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
                                temp.outputStream().buffered(256*1024).use { out ->
                                    val buffer=ByteArray(256*1024)
                                    while(true) { currentCoroutineContext().ensureActive(); val n=input.read(buffer); if(n<0)break
                                        size+=n; require(size<=32L*1024*1024*1024); out.write(buffer,0,n); digest.update(buffer,0,n) }
                                }
                            }
                        }
                        val hash=digest.digest().joinToString(""){"%02x".format(it)}
                        require(item.bytes==null || size==item.bytes) { "Incomplete download" }
                        require(item.sha256==null || hash==item.sha256) { "Dictionary checksum does not match" }
                        withContext(Dispatchers.Main) { busy="Indexing ${item.label}" }
                        install(temp,hash,URI(item.url).path.substringAfterLast('/'))
                        removeDownload(id)
                    } finally { temp.delete() }
                    return
                }
                DownloadManager.STATUS_FAILED -> { removeDownload(id); error("Download failed (${state[3]}). Tap download to retry.") }
            }
            delay(400)
        } } catch (e: CancellationException) { throw e }
        catch (e: Exception) { failOwnedDownload(e) { removeDownload(id) } }
    }
    private fun operation(label: String, ownsDownload: Boolean = false,
        stillCurrent: () -> Boolean = { true }, action: suspend () -> Unit): Job = scope.launch {
        operations.run(
            start = { withContext(Dispatchers.Main) {
                // A removed catalogue must not publish a queued busy state or erase an import error.
                if (!stillCurrent()) throw CancellationException("Catalogue sources changed")
                busy = label; error = null; progress = 0f; transferDetail = null
            } },
            finish = { withContext(NonCancellable + Dispatchers.Main) { busy = null; transferDetail = null } },
            ownedDownloadId = { if (ownsDownload) downloadId().takeIf { it >= 0 } else null },
        ) {
            try { action() } catch (e: CancellationException) { throw e } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    if (stillCurrent()) error = e.message ?: "Could not complete this operation"
                }
            }
        }
    }
    private val updates = File(context.filesDir, UpdateIndex.FILE)
    @Volatile private var refreshing: Job? = null

    private fun loadCatalog(data: ByteArray): List<CatalogItem> {
        val magic = "WikiDict\n".encodeToByteArray()
        require(data.take(magic.size).toByteArray().contentEquals(magic))
        val pairs = StringBuilder("WikiDict/3\n")
        val stage = File.createTempFile("updates", ".part", context.filesDir)
        try {
            val raw = ByteArray(16 * 1024 * 1024)
            val size = java.util.zip.InflaterInputStream(data.inputStream(magic.size, data.size - magic.size)).use { input ->
                var n = 0
                while (n < raw.size) {
                    val count = input.read(raw, n, raw.size - n)
                    if (count < 0) break
                    n += count
                }
                require(input.read() == -1)
                n
            }
            stage.bufferedWriter().use { index ->
                index.appendLine("WikiDictUpdates/1")
                raw.inputStream(0, size).bufferedReader().forEachLine { line ->
                    val f = line.split('\t', limit = 15)
                    require(f.size == 14)
                    pairs.appendLine(listOf(f[8], f[9], f[10], f[10], f[0], f[11], f[12], f[13]).joinToString("\t"))
                    index.appendLine(f.take(8).joinToString("\t"))
                }
            }
            val items = Catalog.parse(pairs.toString())
            stage.inputStream().use { UpdateIndex.read(it) }
            check(stage.renameTo(updates))
            return items
        } finally { stage.delete() }
    }

    internal suspend fun sectionUpdates(plan: SectionDownload, tags: Set<Int>, retry: Boolean = false): SectionDownload {
        val hash = plan.item.sha256 ?: return plan
        if (retry) try { loadCatalog(Network.read(Catalog.DEFAULT, Catalog.LIMIT)) }
        catch (e: CancellationException) { throw e }
        catch (_: Exception) { // Keep the last verified index when offline.
        }
        val index = try { updates.inputStream().use { UpdateIndex.read(it, hash) } }
            catch (_: Exception) { null }
        return plan.withUpdates(index, tags, context.cacheDir)
    }

    internal fun pendingUpdates() = refreshing?.takeIf { it.isActive }

    fun refreshCatalogs(): Job {
        val requestedSources = sources
        if (requestedSources.isEmpty()) {
            catalog = emptyList()
            failures.clearCatalogueError()
            return Job().apply { complete() }
        }
        return operation("Reading catalogues", stillCurrent = { sources === requestedSources }) {
            val entries = ArrayList<CatalogItem>()
            val failures = ArrayList<String>()
            for(source in requestedSources) {
                try {
                    val raw = Network.read(source, Catalog.LIMIT)
                    entries += if (source == Catalog.DEFAULT) loadCatalog(raw)
                        else Catalog.parse(raw.decodeToString(throwOnInvalidSequence=true), false)
                } catch(e:CancellationException) { throw e }
                catch(e:Exception) { failures += "${URI(source).host}: ${e.message ?: "Unavailable"}" }
            }
            withContext(Dispatchers.Main) {
                if (sources === requestedSources) {
                    catalog=entries.distinctBy { it.url to it.offset }
                    this@LibraryStore.failures.publishCatalogueError(failures.takeIf{it.isNotEmpty()}?.joinToString("\n"))
                }
            }
        }.also { refreshing = it }
    }
    internal fun canManage(id: String) = id in snapshot.indexes

    internal fun installedSections(d: DictionaryInfo, available: List<CatalogItem>): InstalledSections {
        val hash = d.id.substringBefore('-')
        val label = "${d.language} (${d.code} → ${d.edition.substringBefore("wiktionary")})"
        val saved = helper.readableDatabase.rawQuery("SELECT mask,source,header FROM section_choices WHERE id=?", arrayOf(d.id)).use {
            if (it.moveToFirst()) Triple(it.getInt(0), it.getString(1), it.getBlob(2)) else null
        }
        val item = saved?.second?.let { Catalog.parse(it).single() }
            ?: available.firstOrNull { it.sectionHash != null && it.sha256 == hash }
            ?: available.firstOrNull { it.sectionHash != null && it.label == label && it.url.endsWith("/${d.edition}.wdb") }
            ?: CatalogItem("", d.language)
        val tags = sectionTags(saved?.first ?: BlobDecoder.sectionMask(File(directory, "${d.id}.wikblb").absolutePath))
        val plan = saved?.third?.let { bytes -> SectionDownload.load(item) { _, _, _ -> bytes.inputStream() } }
            ?: SectionDownload.local(item, tags)
        // Index preexisting downloads once. Keep the original source even when the catalog is offline.
        if (saved == null || saved.second == null && item.sectionHash != null) {
            helper.writableDatabase.execSQL(
                "INSERT OR REPLACE INTO section_choices SELECT id,?,?,NULL FROM dictionaries WHERE id=?",
                arrayOf<Any?>(tags.sectionMask(), plan.source(), d.id))
        }
        return InstalledSections(d, plan, tags)
    }

    internal fun download(plan: SectionDownload, tags: Set<Int>, installed: InstalledSections? = null): Job {
        val item = plan.item
        if (installed == null && plan.whole(tags)) return downloadWhole(item, plan)
        val fetch = installed == null || installed.additions(tags).isNotEmpty()
        return operation(if (fetch) "Downloading ${item.label}" else "Updating ${item.label}") {
            val prior = installed?.dictionary
            if (prior != null) require(canManage(prior.id)) { "Dictionary changed" }
            val stage = File(directory, "${UUID.randomUUID()}.sections.part")
            require(stage.mkdir()) { "Cannot stage dictionary" }
            try {
                val output = if (fetch) item.packed else requireNotNull(prior).bytes
                require(plan.bytes(tags, installed) + output + 32L*1024*1024 <= stage.usableSpace) { "Insufficient space" }
                var last = 0L
                plan.fetch(stage, tags, installed = installed) { received, total ->
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - last >= 70 || received == total) {
                        last = now
                        fun bytes(n: Long) = android.text.format.Formatter.formatShortFileSize(context, n)
                        transfer.value = received.toFloat() / total to "${bytes(received)} / ${bytes(total)}"
                    }
                }
                withContext(Dispatchers.Main) { busy = "Indexing ${item.label}"; transfer.value = 0f to null }
                val ok = if (installed == null) BlobDecoder.assembleNative(stage.absolutePath)
                    else BlobDecoder.reselect(stage.absolutePath, File(directory, "${installed.dictionary.id}.wikblb").absolutePath,
                        installed.tags.sectionMask(), tags.sectionMask())
                require(ok) { "Cannot assemble dictionary" }
                currentCoroutineContext().ensureActive()
                val file = File(stage, "out.wikblb")
                val hash = file.inputStream().use { hashImportedDictionary(it) }
                install(file, hash, item.url.substringAfterLast('/'), plan, tags, prior)
            } finally { stage.deleteRecursively() }
        }
    }
    fun download(item: CatalogItem) = downloadWhole(item, null)
    private fun downloadWhole(item: CatalogItem, plan: SectionDownload?) = operation("Downloading ${item.label}", ownsDownload = item.packed == 0L) {
        if (item.packed == 0L) {
            require(URI(item.url).let { it.scheme == "https" && it.host != null && it.userInfo == null })
            require(item.bytes == null || item.bytes in 1..32L*1024*1024*1024) { "Dictionary is too large" }
            val existing = downloadId()
            if (existing >= 0 && prefs.getString("downloadUrl", null) != item.url) {
                error("Finish or cancel the current download first")
            }
            if (existing < 0) {
                val request = DownloadManager.Request(Uri.parse(item.url)).setTitle(item.label)
                    .setDescription("Wikidict dictionary")
                    .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                    .setDestinationInExternalFilesDir(context, "downloads", "${UUID.randomUUID()}.wikblb")
                val owner = operations.capture()
                enqueueOwnedDownload(downloadLock, {
                    operations.checkEnqueue(owner)
                    manager.enqueue(request)
                }, { id ->
                    operations.claimDownload(owner, id)
                    val committed = prefs.edit().putLong("downloadId",id).putString("downloadUrl",item.url).putString("downloadLabel",item.label)
                        .putLong("downloadBytes",item.bytes ?: -1).putString("downloadHash",item.sha256).commit()
                    hasRetainedDownload = true
                    committed
                }, { removeDownload(it) })
            }
            watchDownload(item)
            return@operation
        }
        val temp = File(directory, "${UUID.randomUUID()}.part")
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0L
            val max = minOf(directory.usableSpace - 32*1024*1024, 32L*1024*1024*1024)
            require(requireNotNull(item.bytes) <= max) { "Insufficient space" }
            val stream = Network.open(item.url, item.offset, item.packed)
            val inflater = if (item.url.endsWith(".wdb")) null else java.util.zip.Inflater(true)
            val input = if (inflater == null) stream else java.util.zip.InflaterInputStream(stream, inflater, 65536)
            try { input.use { source -> temp.outputStream().buffered(256*1024).use { out ->
                val buffer = ByteArray(256*1024); var update = 0L
                while (true) {
                    currentCoroutineContext().ensureActive()
                    val n = source.read(buffer); if (n < 0) break
                    size += n; require(size <= max && (item.bytes == null || size <= item.bytes)) { "Insufficient space or invalid download size" }
                    out.write(buffer, 0, n); digest.update(buffer, 0, n)
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - update >= 70 || size == item.bytes) {
                        update = now
                        val received = inflater?.bytesRead ?: size
                        val fraction = received.toFloat() / item.packed
                        fun bytes(n: Long) = android.text.format.Formatter.formatShortFileSize(context, n)
                        transfer.value = fraction to "${bytes(received)} / ${bytes(item.packed)}"
                    }
                }
            } }
            if (inflater != null) require(inflater.finished() && inflater.bytesRead == item.packed) { "Incomplete dictionary" }
            } finally { inflater?.end() }
            val hash = digest.digest().joinToString("") { "%02x".format(it) }
            require(item.bytes == null || item.bytes == size) { "Incomplete download" }
            require(item.sha256 == null || item.sha256 == hash) { "Dictionary checksum does not match" }
            withContext(Dispatchers.Main) { busy = "Indexing ${item.label}"; transfer.value = 0f to null }
            install(temp, hash, URI(item.url).path.orEmpty().substringAfterLast('/'), plan)
        } finally { temp.delete() }
    }
    fun importFile(name: () -> String = { "" }, input: () -> InputStream) = operation("Importing dictionary") {
        val temp = File(directory, "${UUID.randomUUID()}.part")
        try {
            coroutineScope {
                // Acquire only while this operation owns the mutex; keep the resource in
                // this scope even if cancellation arrives while the provider opens it.
                val source = input()
                var reader: Deferred<Unit>? = null
                var failure: Throwable? = null
                try {
                    reader = async(Dispatchers.IO) {
                        try {
                            temp.outputStream().use { out ->
                                val buffer = ByteArray(256*1024); var total = 0L; val max = directory.usableSpace - 32*1024*1024
                                while (true) { currentCoroutineContext().ensureActive(); val n = source.read(buffer); if (n < 0) break; total += n; require(total <= max) { "Not enough space to import this dictionary" }; out.write(buffer,0,n) }
                            }
                        } catch (readFailure: IOException) {
                            // Closing our provider FD wakes a blocked read with an I/O
                            // error. Preserve the user's cancellation in that case.
                            currentCoroutineContext().ensureActive()
                            throw readFailure
                        }
                    }
                    reader.await()
                } catch (error: Throwable) {
                    failure = error
                    throw error
                } finally {
                    // This must run inside coroutineScope, before it waits for children.
                    // The owned Android resolver stream signals blocked FD reads on close.
                    withContext(NonCancellable + Dispatchers.IO) {
                        try { source.close() }
                        catch (closeFailure: Throwable) {
                            val primary = failure
                            if (primary == null) throw closeFailure
                            if (closeFailure !== primary) primary.addSuppressed(closeFailure)
                        } finally { reader?.cancelAndJoin() }
                    }
                }
            }
            val hash = temp.inputStream().use { hashImportedDictionary(it) }
            install(temp, hash, name())
        } finally { temp.delete() }
    }
    fun importEdition(tree: Uri) = operation("Reading edition folder") {
        val edition = coroutineScope {
            val job = currentCoroutineContext()
            val access = SafReleaseAccess(context.contentResolver, tree) { job.ensureActive() }
            val reader = async(Dispatchers.IO) { CompletedEmptyEdition.read(access.open(), tree.toString()) }
            var failure: Throwable? = null
            try { reader.await() } catch (error: Throwable) { failure = error; throw error }
            finally {
                // Close owned provider streams before coroutineScope waits for the cancelled reader.
                withContext(NonCancellable + Dispatchers.IO) {
                    try { access.close() } catch (error: Throwable) {
                        val original = failure
                        if (original == null) throw error else original.addSuppressed(error)
                    } finally { reader.cancelAndJoin() }
                }
            }
        }
        mutateEmptyEditions(helper.writableDatabase, ::refresh) {
            registerEmptyEdition(helper.writableDatabase, edition)
        }
    }
    fun removeEmptyEdition(edition: String) = operation("Removing edition summary") {
        mutateEmptyEditions(helper.writableDatabase, ::refresh) {
            helper.writableDatabase.delete("empty_editions", "edition=?", arrayOf(edition))
        }
    }
    private suspend fun install(temp: File, hash: String, filename: String, plan: SectionDownload? = null,
                                tags: Set<Int>? = null, prior: DictionaryInfo? = null) {
        val db = helper.writableDatabase
        val index = IndexedBlob.open(temp)
        val edition = prior?.edition ?: if (index != null && filename.endsWith(".wdb"))
            dictionaryEdition(filename.removeSuffix(".wdb") + "-$hash.wikblb") else dictionaryEdition(filename)
        val id = if (edition.isEmpty()) hash else "$hash-$edition"
        val alreadyInstalled = db.rawQuery("SELECT id FROM dictionaries WHERE id=?", arrayOf(id)).use { it.moveToFirst() }
        var count = 0; var language = ""; var code = ""; var kind = ""
        val final = File(directory, "$id.wikblb")
        var placedFile = false
        var failure: Throwable? = null
        db.beginTransaction()
        try {
            if (prior != null) {
                require(index != null && index.code == prior.code && index.language == prior.language && index.count == prior.count)
                require(!alreadyInstalled || id == prior.id) { "Dictionary already installed" }
            }
            if (plan != null) {
                val mask = (tags ?: plan.parts.map { it.tag }.filter { it in 3..15 }.toSet()).sectionMask()
                db.execSQL("INSERT OR REPLACE INTO section_choices VALUES(?,?,?,?)", arrayOf<Any?>(id, mask, plan.source(), plan.header))
            }
            if (index != null) {
                if (alreadyInstalled && final.isFile) {
                    db.setTransactionSuccessful()
                    return
                }
                val coroutine = currentCoroutineContext()
                index.validate { coroutine.ensureActive() }
                kind = "language"
                count = index.count
                code = index.code
                language = index.language
            } else BlobSource(temp).use { source ->
            CountingInput(source.stream().buffered(256*1024)).use { input ->
                require(input.bytes(8).contentEquals("WIKBLB08".toByteArray())) { "Choose a Wikidict dictionary file (.wikblb or .wikblb.xz)." }
                kind = blobKind(input.read()); require(kind == "language") { "Choose a Kaikki dictionary" }
                code = input.nul(); language = input.nul(); require(language.isNotBlank())
                validateDictionaryFilename(filename,kind,language)
                if (alreadyInstalled && final.isFile) return
                var previous: ByteArray? = null
                val statement = if (alreadyInstalled) null else db.compileStatement("INSERT INTO words VALUES(?,CAST(? AS TEXT),CAST(? AS TEXT),?,?,CAST(? AS TEXT),?)")
                statement.use {
                    while (input.position < source.length) {
                        currentCoroutineContext().ensureActive()
                        val title = input.nul(); require(title.isNotEmpty())
                        val raw = title.toByteArray(); previous?.let { require(compareUtf8(it,raw) < 0) { "Dictionary titles are not sorted" } }; previous = raw
                        val length = input.varuint(); require(length in 4..128L*1024*1024 && length <= source.length-input.position) { "Invalid record size" }
                        val offset = input.position
                        BlobDecoder.validate(input.bytes(length.toInt()))
                        val lookup = title
                        if (statement != null) {
                            statement.bindString(1,id); statement.bindBlob(2,lookup.toByteArray(Charsets.UTF_8)); statement.bindBlob(3,foldSearchKey(lookup).toByteArray(Charsets.UTF_8)); statement.bindLong(4,offset); statement.bindLong(5,length)
                            statement.bindBlob(6,title.toByteArray(Charsets.UTF_8)); statement.bindString(7,kind); statement.executeInsert()
                        }
                        count++
                        if (count % 2048 == 0) transfer.value = (input.position.toFloat() / source.length) to "%,d words".format(count)
                    }
                }
                require(input.read() == -1) { "Trailing dictionary data" }
            }
            }
            require(count > 0) { "Dictionary has no entries" }
            currentCoroutineContext().ensureActive()
            // The ID hashes the complete staged bytes. A missing payload may be
            // restored after full validation without replacing its registered rows.
            if (alreadyInstalled) require(!final.exists()) { "Dictionary file changed during repair; try importing again" }
            require(temp.renameTo(final)) { "Cannot install dictionary" }
            placedFile = true
            if (prior != null && id != prior.id) {
                db.delete("section_choices", "id=?", arrayOf(prior.id))
                require(db.delete("dictionaries", "id=?", arrayOf(prior.id)) == 1) { "Dictionary changed" }
            }
            if (!alreadyInstalled) {
                db.execSQL("INSERT INTO dictionaries VALUES(?,CAST(? AS TEXT),CAST(? AS TEXT),?,?,?,?)", arrayOf<Any>(id,language.toByteArray(Charsets.UTF_8),code.toByteArray(Charsets.UTF_8),kind,count,final.length(),edition))
            }
            if (edition.isNotEmpty()) db.delete("empty_editions", "edition=?", arrayOf(edition))
            db.setTransactionSuccessful()
        } catch (e: Throwable) {
            failure = e
            throw e
        } finally {
            finishDictionaryInstall(
                failure, final.takeIf { placedFile }, { db.endTransaction() },
                registered = { committedDictionaryRegistration(db, id) },
                refresh = {
                    if (prior != null && id != prior.id) File(directory, "${prior.id}.wikblb").delete()
                    refresh()
                }
            )
        }
    }
    private fun variants(query: String): List<ByteArray> {
        if (query.isEmpty()) return listOf(ByteArray(0))
        val lower = query.lowercase()
        return linkedSetOf(query, lower, lower.replaceFirstChar { it.titlecase() }, query.uppercase()).map { it.toByteArray() }
    }

    suspend fun search(query: String, limit: Int = 80): List<WordHit> = withContext(Dispatchers.IO) {
        matching(query).take(limit.coerceIn(1, 500)).toList()
    }

    // Resume the same ordered merge for each page. No open SQLite cursor between pages.
    internal fun matching(query: String): Sequence<WordHit> = sequence {
        val text = query.trim()
        val current = snapshot
        val index = current.indexes
        val active = current.dictionaries
        class Range(var head: WordHit, val rest: Iterator<WordHit>)
        val order = compareBy<Range>({ it.head.title != text }, { it.head.title.length != text.length }, { it.head.title }, { it.head.language })
        val queue = java.util.PriorityQueue(order)
        fun enqueue(rows: Iterator<WordHit>) {
            if (rows.hasNext()) queue.add(Range(rows.next(), rows))
        }
        if (active.any { it.id !in index }) enqueue(sequence {
            var offset = 0
            do {
                val rows = sqlSearch(text, 80, offset)
                yieldAll(rows)
                offset += rows.size
            } while (rows.size == 80)
        }.iterator())
        val keys = variants(text)
        for (dict in active) {
            val blob = index[dict.id] ?: continue
            for (key in keys) enqueue(blob.matches(key, dict).iterator())
        }
        while (queue.isNotEmpty()) {
            val range = queue.remove()
            yield(range.head)
            if (range.rest.hasNext()) {
                range.head = range.rest.next()
                queue.add(range)
            }
        }
    }
    private fun sqlSearch(query: String, limit: Int, offset: Int): List<WordHit> {
        val q = foldSearchKey(query.trim())
        val upper = searchPrefixUpperBound(q)
        val range = if (upper == null) "normalized >= substr(?,2)"
            else "normalized >= substr(?,2) AND normalized < substr(?,2)"
        val count = limit.coerceIn(1,500).toString()
        val arguments = if (upper == null) arrayOf(sqlText(q), count)
            else arrayOf(sqlText(q), sqlText(upper), count)
        return helper.readableDatabase.rawQuery("SELECT $hitColumns FROM word_choices WHERE $range ORDER BY normalized,title,language,dictionary,record_key LIMIT ? OFFSET ?", arguments + offset.toString()).use { c -> buildList {
            while(c.moveToNext()) add(hit(c))
        } }
    }
    suspend fun random(): WordHit? = withContext(Dispatchers.IO) {
        val current=snapshot
        val choices=current.dictionaries; val total=choices.sumOf{it.count.toLong()}
        if(total==0L) return@withContext null
        var pick=kotlin.random.Random.nextLong(total)
        val dictionary=choices.first { if(pick<it.count) true else {pick-=it.count;false} }
        current.indexes[dictionary.id]?.let { return@withContext it.hit(pick.toInt(), dictionary) }
        val db=helper.readableDatabase
        val first=db.rawQuery("SELECT MIN(rowid) FROM words WHERE dictionary=?",arrayOf(dictionary.id)).use{it.moveToFirst();it.getLong(0)}
        db.rawQuery("SELECT $hitColumns FROM word_choices WHERE wordid=? AND dictionary=? ORDER BY language LIMIT 1",arrayOf((first+pick).toString(),dictionary.id)).use{c ->
            if(c.moveToFirst()) hit(c) else null
        }
    }
    suspend fun exact(title: String, language: String? = null, edition: String? = null): WordHit? = withContext(Dispatchers.IO) {
        val current = snapshot
        val index = current.indexes
        val active = current.dictionaries
        val candidates = active.filter { edition == null || it.edition == edition }.sortedBy { it.language != language }
        val keys = variants(title)
        for (dict in candidates) {
            val blob = index[dict.id] ?: continue
            for (key in keys) blob.exact(key, dict)?.let { return@withContext it }
        }
        if (active.all { it.id in index }) return@withContext null
        helper.readableDatabase.rawQuery("SELECT $hitColumns FROM word_choices WHERE normalized=substr(?,2) AND (?='0' OR edition=?) ORDER BY CASE WHEN language=substr(?,2) THEN 0 ELSE 1 END, CASE WHEN title=substr(?,2) THEN 0 ELSE 1 END, dictionary LIMIT 1",arrayOf(sqlText(foldSearchKey(title)),if(edition==null) "0" else "1",edition.orEmpty(),sqlText(language.orEmpty()),sqlText(title))).use{c ->
            if(c.moveToFirst()) hit(c) else null
        }
    }
    private val hitColumns = "dictionary,title,language,kind,payload,length,record_key,context_dictionary,edition"
    private fun hit(c: Cursor) = WordHit(c.getString(0),c.getString(1),c.getString(2),c.getString(3),c.getLong(4),c.getInt(5),c.getString(6),if(c.isNull(7)) null else c.getString(7),c.getString(8))
    private fun payload(hit: WordHit): ByteArray = BlobSource(File(directory,"${hit.dictionary}.wikblb")).use { it.read(hit.offset,hit.length) }
    suspend fun read(hit: WordHit): Entry = withContext(Dispatchers.IO) {
        val raw = if (hit.length == 0) snapshot.indexes.getValue(hit.dictionary).read(hit.offset.toInt()) else payload(hit)
        BlobDecoder.decode(raw, hit)
    }
    suspend fun savedWord(word: SavedWord): WordHit? = withContext(Dispatchers.IO) {
        if (word.dictionary == null) return@withContext null
        val current = snapshot
        current.indexes[word.dictionary]?.let { blob ->
            val dict = current.dictionaries.firstOrNull { it.id == word.dictionary } ?: return@withContext null
            return@withContext blob.exact((word.recordKey ?: word.title).toByteArray(), dict)
        }
        helper.readableDatabase.rawQuery("SELECT $hitColumns FROM word_choices WHERE dictionary=? AND record_key=substr(?,2) AND COALESCE(context_dictionary,'')=? LIMIT 1",
            arrayOf(word.dictionary,sqlText(word.recordKey.orEmpty()),word.contextDictionary.orEmpty())).use { c -> if(c.moveToFirst()) hit(c) else null }
    } ?: exact(word.title, word.language)
    fun remove(id: String) = operation("Removing dictionary") {
        val db = helper.writableDatabase
        var failure: Throwable? = null
        db.beginTransaction()
        try {
            db.delete("section_choices", "id=?", arrayOf(id))
            db.delete("words", "dictionary=?", arrayOf(id))
            db.delete("dictionaries", "id=?", arrayOf(id))
            db.setTransactionSuccessful()
        } catch (error: Throwable) {
            failure = error
            throw error
        } finally {
            finishDictionaryRemoval(failure, { db.endTransaction() },
                registered = { committedDictionaryRegistration(db, id) },
                removeFile = {
                    val payload = File(directory, "$id.wikblb")
                    if (!payload.delete() && payload.exists()) throw IOException("Cannot remove dictionary payload")
                },
                refresh = { refresh() })
        }
    }
}
private fun compareUtf8(a: ByteArray,b: ByteArray): Int { for(i in 0 until minOf(a.size,b.size)){val d=(a[i].toInt() and 255)-(b[i].toInt() and 255);if(d!=0)return d};return a.size-b.size }
internal class CountingInput(input: InputStream): FilterInputStream(input) {
    var position=0L;private set
    override fun read():Int = super.read().also { if(it>=0)position++ }
    fun bytes(n:Int):ByteArray {
        val b=ByteArray(n)
        var offset=0
        while(offset<n) {
            val count=`in`.read(b,offset,n-offset)
            require(count>=0) { "Truncated dictionary" }
            if(count==0) {
                val x=read()
                require(x>=0) { "Truncated dictionary" }
                b[offset++]=x.toByte()
            } else {
                position+=count
                offset+=count
            }
        }
        return b
    }
    fun nul():String { val b=ByteArrayOutputStream();while(true){val x=read();require(x>=0 && b.size()<65536){"Invalid title"};if(x==0)break;b.write(x)};return b.toByteArray().decodeToString(throwOnInvalidSequence=true) }
    fun varuint():Long { var value=0L;var shift=0;while(true){val x=read();require(x>=0 && shift<63);value=value or ((x and 127).toLong() shl shift);if(x and 128==0){require(shift==0||x!=0);return value};shift+=7} }
    fun skipFully(n:Long){var left=n;while(left>0){val skipped=`in`.skip(left);if(skipped==0L){require(read()>=0);left--}else{position+=skipped;left-=skipped}}}
}
