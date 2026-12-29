package app.smallthingz.dict

import kotlinx.coroutines.CancellationException

/** Opening installed storage and refreshing a catalogue have independent outcomes. */
internal class LibraryFailureState(changed: () -> Unit = {}) {
    private fun <T> state(initial: T, changed: () -> Unit) =
        kotlin.properties.Delegates.observable(initial) { _, before, after -> if (before != after) changed() }
    var initializationError by state<String?>(null, changed)
        private set
    private var operationMessage by state<String?>(null, changed)
    private var catalogueOwnsError = false
    var operationError: String?
        get() = operationMessage
        set(value) {
            operationMessage = value
            catalogueOwnsError = false
        }

    fun publishCatalogueError(message: String?) {
        operationError = message
        catalogueOwnsError = message != null
    }

    fun clearCatalogueError() {
        if (catalogueOwnsError) operationError = null
    }

    suspend fun initialize(
        open: suspend () -> Unit,
        publishFailure: suspend (() -> Unit) -> Unit = { change -> change() },
    ): Boolean = try {
        open()
        true
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        publishFailure {
            initializationError = "Unable to open your library. Restart the app to try again."
        }
        false
    }
}
