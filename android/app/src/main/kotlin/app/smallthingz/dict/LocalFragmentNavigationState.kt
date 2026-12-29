package app.smallthingz.dict

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

internal enum class LocalFragmentOutcome { Pending, Revealed, Unavailable, Refused, Cancelled }
internal enum class LocalFragmentKind { Source, Citation }

/** Notices are entry-scoped; only the current attempt may complete a local open. */
internal class LocalFragmentNavigationState {
    var genericFailed by mutableStateOf(false)
        private set
    var sourceFailed by mutableStateOf(false)
        private set
    var citationFailed by mutableStateOf(false)
        private set

    private var sourceTarget: String? = null
    private var citationTarget: String? = null
    private var currentAttempt: Any? = null

    fun failSource(target: String?) {
        sourceTarget = target
        sourceFailed = true
    }

    fun failCitation(target: String?) {
        citationTarget = target
        citationFailed = true
    }

    // Existing untracked navigation retains its explicit reset points.
    fun clearSource() { sourceFailed = false; sourceTarget = null }
    fun clearCitation() { citationFailed = false; citationTarget = null }

    fun cancel() { currentAttempt = null }

    fun begin(target: String, kind: LocalFragmentKind): (LocalFragmentOutcome) -> Unit {
        val attempt = Any()
        currentAttempt = attempt
        return { outcome ->
            if (currentAttempt === attempt) when (outcome) {
                LocalFragmentOutcome.Pending -> Unit
                LocalFragmentOutcome.Revealed -> {
                    genericFailed = false
                    if (kind == LocalFragmentKind.Source && sourceTarget == target) clearSource()
                    if (kind == LocalFragmentKind.Citation && citationTarget == target) clearCitation()
                    currentAttempt = null
                }
                LocalFragmentOutcome.Unavailable -> { genericFailed = true; currentAttempt = null }
                LocalFragmentOutcome.Refused, LocalFragmentOutcome.Cancelled -> currentAttempt = null
            }
        }
    }
}
