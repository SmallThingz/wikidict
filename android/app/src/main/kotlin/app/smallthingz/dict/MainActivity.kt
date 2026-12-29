package app.smallthingz.dict

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class ReaderStores(val library: LibraryStore, val learning: LearningStore)

// Retain accepted URIs across recreation while the disk-backed stores open.
class ReaderStartup internal constructor(
    application: Application,
    private val savedState: SavedStateHandle,
    private val openStores: () -> ReaderStores
) : AndroidViewModel(application) {
    constructor(application: Application, savedState: SavedStateHandle) : this(
        application, savedState,
        { ReaderStores(LibraryStore.get(application), LearningStore.get(application)) }
    )

    internal val changes = kotlinx.coroutines.flow.MutableStateFlow(0)
    private fun <T> observed(value: T) = kotlin.properties.Delegates.observable(value) { _, _, _ -> changes.value++ }
    internal var stores by observed<ReaderStores?>(null); private set
    internal var failed by observed(false); private set
    private var importNavigationSequence = savedState.get<Long>("importNavigationSequence") ?: 0L
    internal var importNavigationRequest by observed(savedState.get<Long>("importNavigationRequest") ?: 0L); private set
    private var opening: Job? = null
    private val resolver = application.contentResolver

    init { retry() }

    internal fun retry() {
        if (stores != null || opening?.isActive == true) return
        failed = false
        opening = viewModelScope.launch {
            try {
                stores = withContext(Dispatchers.IO) { openStores() }
                drainImports()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failed = true }
        }
    }

    internal fun import(uri: Uri, showLibrary: Boolean = false) {
        if (showLibrary) {
            importNavigationSequence++
            savedState["importNavigationSequence"] = importNavigationSequence
            savedState["importNavigationRequest"] = importNavigationSequence
            importNavigationRequest = importNavigationSequence
        }
        val pending = savedState.get<ArrayList<Uri>>("pendingImports").orEmpty()
        savedState["pendingImports"] = ArrayList(pending + uri)
        drainImports()
    }

    internal fun importEdition(uri: Uri) {
        // Keep only the read grant the user selected; never release another import's grant.
        try { resolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        catch (_: SecurityException) { /* Some providers offer only the current read grant. */ }
        importNavigationSequence++
        savedState["importNavigationSequence"] = importNavigationSequence
        savedState["importNavigationRequest"] = importNavigationSequence
        importNavigationRequest = importNavigationSequence
        val pending = savedState.get<ArrayList<Uri>>("pendingEditionImports").orEmpty()
        savedState["pendingEditionImports"] = ArrayList(pending + uri)
        drainImports()
    }

    internal fun consumeImportNavigation(request: Long) {
        if (request != importNavigationRequest) return
        savedState["importNavigationRequest"] = 0L
        importNavigationRequest = 0L
    }

    private fun drainImports() {
        val library = stores?.library ?: return
        while (true) {
            val pending = savedState.get<ArrayList<Uri>>("pendingImports").orEmpty()
            val uri = pending.firstOrNull() ?: break
            savedState["pendingImports"] = ArrayList(pending.drop(1))
            library.importFile(name = {
                resolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) c.getString(0).orEmpty() else ""
                }.orEmpty()
            }) { requireNotNull(resolver.openInputStream(uri)) { "Cannot open dictionary" } }
        }
        while (true) {
            val pending = savedState.get<ArrayList<Uri>>("pendingEditionImports").orEmpty()
            val uri = pending.firstOrNull() ?: return
            savedState["pendingEditionImports"] = ArrayList(pending.drop(1))
            library.importEdition(uri)
        }
    }
}

class MainActivity : ComponentActivity() {
    private lateinit var startup: ReaderStartup
    private lateinit var reader: ReaderHost
    private var syncResult: ((Boolean) -> Unit)? = null
    private val syncPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        val callback = syncResult
        syncResult = null
        callback?.invoke(allowed && SyncProvider.granted(this))
    }

    internal fun requestSyncAccess(onDenied: () -> Unit = {}, onGranted: () -> Unit) {
        when {
            SyncProvider.granted(this) -> onGranted()
            !SyncProvider.installed(this) -> onDenied()
            syncResult == null -> {
                syncResult = { if (it) onGranted() else onDenied() }
                syncPermission.launch(SyncProvider.PERMISSION)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> uri?.let { startup.import(it) } }
        val editionPicker = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri -> uri?.let { startup.importEdition(it) } }
        startup = ViewModelProvider(this)[ReaderStartup::class.java]
        reader = ReaderHost(this, startup, { editionPicker.launch(null) }) {
                picker.launch(arrayOf("application/octet-stream", "application/x-wikblb", "*/*"))
        }
        if (savedInstanceState == null) handle(intent)
        if (intent.action == Intent.ACTION_MAIN && SyncProvider.installed(this) && !SyncProvider.granted(this)) {
            val prefs = getPreferences(MODE_PRIVATE)
            if (!prefs.getBoolean("requestedSyncAccess", false)) {
                prefs.edit().putBoolean("requestedSyncAccess", true).apply()
                requestSyncAccess { startup.stores?.learning?.requestSync() }
            }
        }
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }
    private fun handle(intent: Intent) {
        if (intent.action == Intent.ACTION_PROCESS_TEXT) {
            val word = intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()?.trim().orEmpty()
            if (word.length in 1..256 && word.none(Char::isWhitespace)) reader.define(word)
            else finish()
            return
        }
        if (intent.action == Intent.ACTION_VIEW) intent.data?.let { startup.import(it, showLibrary = true) }
        if (intent.action == Intent.ACTION_SEND) intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { startup.import(it, showLibrary = true) }
    }
}
