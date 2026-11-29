package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

class LocalFragmentNavigationStateTest {
    private fun failGeneric(state: LocalFragmentNavigationState) {
        state.begin("#unavailable", LocalFragmentKind.Source)(LocalFragmentOutcome.Unavailable)
        assertTrue(state.genericFailed)
    }

    @Test fun pendingRetriesNeverEraseExistingFailure() {
        val state = LocalFragmentNavigationState()
        failGeneric(state)
        val complete = state.begin("#folded", LocalFragmentKind.Source)
        repeat(3) { complete(LocalFragmentOutcome.Pending); assertTrue(state.genericFailed) }
        complete(LocalFragmentOutcome.Unavailable)
        assertTrue(state.genericFailed)
    }

    @Test fun pendingIsNotCompletedSuccess() {
        val state = LocalFragmentNavigationState()
        val complete = state.begin("#heading", LocalFragmentKind.Source)
        complete(LocalFragmentOutcome.Pending)
        assertFalse(state.genericFailed)
        complete(LocalFragmentOutcome.Unavailable)
        assertTrue(state.genericFailed)
    }

    @Test fun sameTargetCitationRecoveryClearsOnlyItsRelatedNoticeAfterCompletion() {
        val state = LocalFragmentNavigationState()
        val failed = state.begin("#citation", LocalFragmentKind.Citation)
        state.failCitation("#citation")
        failed(LocalFragmentOutcome.Refused)
        state.failSource("#other-source")
        failGeneric(state)
        val complete = state.begin("#citation", LocalFragmentKind.Citation)
        complete(LocalFragmentOutcome.Pending)
        assertTrue(state.citationFailed)
        assertTrue(state.genericFailed)
        complete(LocalFragmentOutcome.Revealed)
        assertFalse(state.citationFailed)
        assertFalse(state.genericFailed)
        assertTrue(state.sourceFailed)
    }

    @Test fun sameTargetSourceRecoveryClearsOnlyItsRelatedNoticeAfterCompletion() {
        val state = LocalFragmentNavigationState()
        val failed = state.begin("#heading", LocalFragmentKind.Source)
        state.failSource("#heading")
        failed(LocalFragmentOutcome.Refused)
        state.failCitation("#other-citation")
        failGeneric(state)
        val complete = state.begin("#heading", LocalFragmentKind.Source)
        complete(LocalFragmentOutcome.Pending)
        assertTrue(state.sourceFailed)
        complete(LocalFragmentOutcome.Revealed)
        assertFalse(state.sourceFailed)
        assertFalse(state.genericFailed)
        assertTrue(state.citationFailed)
    }

    @Test fun unrelatedTargetSuccessPreservesBothSpecificNotices() {
        val state = LocalFragmentNavigationState()
        state.failSource("#source")
        state.failCitation("#citation")
        failGeneric(state)
        state.begin("#other", LocalFragmentKind.Source)(LocalFragmentOutcome.Revealed)
        assertFalse(state.genericFailed)
        assertTrue(state.sourceFailed)
        assertTrue(state.citationFailed)
    }

    @Test fun sameSpellingDifferentOwnerKindDoesNotClearSpecificNotice() {
        val state = LocalFragmentNavigationState()
        state.failSource("#same")
        state.begin("#same", LocalFragmentKind.Citation)(LocalFragmentOutcome.Revealed)
        assertTrue(state.sourceFailed)
        state.clearSource()
        state.failCitation("#same")
        state.begin("#same", LocalFragmentKind.Source)(LocalFragmentOutcome.Revealed)
        assertTrue(state.citationFailed)
    }

    @Test fun refusalPreservesGenericAndSpecificFailuresAndIsTerminal() {
        val state = LocalFragmentNavigationState()
        failGeneric(state)
        val complete = state.begin("#citation", LocalFragmentKind.Citation)
        state.failCitation("#citation")
        complete(LocalFragmentOutcome.Refused)
        complete(LocalFragmentOutcome.Revealed)
        assertTrue(state.genericFailed)
        assertTrue(state.citationFailed)
    }

    @Test fun specificRefusalDoesNotManufactureGenericAbsence() {
        val state = LocalFragmentNavigationState()
        val complete = state.begin("#hidden", LocalFragmentKind.Source)
        state.failSource("#hidden")
        complete(LocalFragmentOutcome.Refused)
        assertTrue(state.sourceFailed)
        assertFalse(state.genericFailed)
    }

    @Test fun explicitCancellationKeepsNoticesAndIgnoresLateSuccess() {
        val state = LocalFragmentNavigationState()
        state.failSource("#heading")
        failGeneric(state)
        val complete = state.begin("#heading", LocalFragmentKind.Source)
        complete(LocalFragmentOutcome.Pending)
        state.cancel()
        complete(LocalFragmentOutcome.Revealed)
        assertTrue(state.sourceFailed)
        assertTrue(state.genericFailed)
    }

    @Test fun cancelledOutcomeIsTerminalWithoutErasingNotices() {
        val state = LocalFragmentNavigationState()
        state.failCitation("#citation")
        failGeneric(state)
        val complete = state.begin("#citation", LocalFragmentKind.Citation)
        complete(LocalFragmentOutcome.Cancelled)
        complete(LocalFragmentOutcome.Revealed)
        assertTrue(state.citationFailed)
        assertTrue(state.genericFailed)
    }

    @Test fun staleSuccessCannotClearNewerSameTargetFailure() {
        val state = LocalFragmentNavigationState()
        val old = state.begin("#heading", LocalFragmentKind.Source)
        val current = state.begin("#heading", LocalFragmentKind.Source)
        state.failSource("#heading")
        current(LocalFragmentOutcome.Refused)
        old(LocalFragmentOutcome.Revealed)
        assertTrue(state.sourceFailed)
    }

    @Test fun staleFailureCannotOverwriteNewerCompletedRecovery() {
        val state = LocalFragmentNavigationState()
        failGeneric(state)
        val old = state.begin("#old", LocalFragmentKind.Source)
        state.begin("#new", LocalFragmentKind.Source)(LocalFragmentOutcome.Revealed)
        old(LocalFragmentOutcome.Unavailable)
        assertFalse(state.genericFailed)
    }

    @Test fun unknownSpecificOwnerCannotBeClearedByInventedTarget() {
        val state = LocalFragmentNavigationState()
        state.failSource(null)
        state.failCitation(null)
        state.begin("#heading", LocalFragmentKind.Source)(LocalFragmentOutcome.Revealed)
        state.begin("#citation", LocalFragmentKind.Citation)(LocalFragmentOutcome.Revealed)
        assertTrue(state.sourceFailed)
        assertTrue(state.citationFailed)
    }

    @Test fun newEntryStateDoesNotReuseOldFailureOrAttempt() {
        val old = LocalFragmentNavigationState()
        failGeneric(old)
        val complete = old.begin("#heading", LocalFragmentKind.Source)
        old.cancel()
        val fresh = LocalFragmentNavigationState()
        complete(LocalFragmentOutcome.Unavailable)
        assertFalse(fresh.genericFailed)
        assertFalse(fresh.sourceFailed)
        assertFalse(fresh.citationFailed)
    }
}
