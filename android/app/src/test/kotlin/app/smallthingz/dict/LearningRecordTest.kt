package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

class LearningRecordTest {
    private fun entry(title: String) = Entry(
        WordHit("synthetic", title, "English", "language", 0, 0),
        listOf(Section("synthetic", listOf(Line(2, "clue")))),
    )

    private fun saved(title: String, views: Int = 1, at: Long = 1): SavedWord {
        val e = entry(title)
        return SavedWord(e.key, e.origin.title, e.origin.language, e.origin.kind, e.clue,
            savedAt = at, lastViewed = at, views = views, dictionary = e.origin.dictionary,
            recordKey = e.origin.recordKey, edition = e.origin.edition, contextDictionary = e.origin.contextDictionary)
    }

    private fun former(data: LearningData, e: Entry, now: Long): LearningData {
        val word = SavedWord(e.key, e.origin.title, e.origin.language, e.origin.kind, e.clue,
            lastViewed = now, dictionary = e.origin.dictionary, recordKey = e.origin.recordKey,
            edition = e.origin.edition, contextDictionary = e.origin.contextDictionary)
        val bookmarks = data.bookmarks.map { if (it.key == word.key) word.copy(savedAt = it.savedAt) else it }
        if (!data.settings.historyEnabled) return data.copy(bookmarks = bookmarks)
        val views = data.history.firstOrNull { it.key == word.key }?.views ?: 0
        return data.copy(bookmarks = bookmarks, history = (listOf(word.copy(views = views + 1)) +
            data.history.filterNot { it.key == word.key }).take(data.settings.historyLimit))
    }

    @Test fun retainedOrderAndMetadataMatchFormerBehavior() {
        val history = listOf(saved("a", 4), saved("b"), saved("c"), saved("a", 2), saved("d"))
        val bookmarks = listOf(saved("a", at = 17), saved("c", at = 23), saved("a", at = 42))
        for (limit in listOf(0, 1, 2, 5, 100_000)) {
            for (enabled in listOf(true, false)) {
                val data = LearningData(history, bookmarks, mapOf("test" to StudyStat(3, 2, 19)),
                    AppSettings(historyEnabled = enabled, historyLimit = limit))
                for (title in listOf("a", "b", "d", "new", "café")) {
                    val e = entry(title)
                    assertEquals(former(data, e, 99), data.recordEntry(e, 99))
                }
            }
        }
    }

    @Test fun noBookmarkHitAndDisabledHistoryAvoidCopies() {
        val data = LearningData(listOf(saved("a")), listOf(saved("b")),
            settings = AppSettings(historyEnabled = false))
        assertSame(data, data.recordEntry(entry("c"), 99))
        val enabled = data.copy(settings = AppSettings(historyLimit = 1))
        val result = enabled.recordEntry(entry("c"), 99)
        assertSame(enabled.bookmarks, result.bookmarks)
        assertEquals(listOf("c"), result.history.map { it.title })
    }
}
