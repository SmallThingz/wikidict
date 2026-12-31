package app.smallthingz.dict

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

data class SavedWord(
    val key: String, val title: String, val language: String?, val kind: String, val clue: String,
    val savedAt: Long = 0, val lastViewed: Long = 0, val views: Int = 1,
    val dictionary: String? = null, val recordKey: String? = null, val contextDictionary: String? = null, val edition: String? = null,
)
data class StudyStat(val right: Int = 0, val wrong: Int = 0, val last: Long = 0)
data class AppSettings(
    val darkMode: String = "system",
    val historyEnabled: Boolean = true,
    val historyLimit: Int = 100_000,
    val quizLength: Int = 10,
    val randomPool: String = "all",
    val collapsePronunciation: Boolean = true,
    val collapseEtymology: Boolean = true,
    val collapseHeadwords: Boolean = true,
    val collapseSynonyms: Boolean = true,
    val collapseAntonyms: Boolean = true,
    val collapseDetails: Boolean = true,
    val onlineImages: Boolean = false,
    val collapseReferences: Boolean = true,
    val collapseTranslations: Boolean = true,
    val collapseRelated: Boolean = true,
    val collapseUsage: Boolean = true,
    val collapseDerived: Boolean = true,
    val collapseForms: Boolean = true,
)
data class LearningData(
    val history: List<SavedWord> = emptyList(),
    val bookmarks: List<SavedWord> = emptyList(),
    val study: Map<String, StudyStat> = emptyMap(),
    val settings: AppSettings = AppSettings(),
)
class LearningStore private constructor(context: Context) {
    companion object {
        @Volatile private var instance: LearningStore? = null
        fun get(context: Context): LearningStore = instance ?: synchronized(this) {
            instance ?: LearningStore(context.applicationContext).also { instance = it }
        }
    }
    private val prefs = context.getSharedPreferences("dict.learning.v1", Context.MODE_PRIVATE)
    @Volatile private var state = LearningSnapshot(
        LearningPersistence.load(prefs), prefs.getString("merged", "").orEmpty(),
        prefs.getLong("changed", 0), prefs.getLong("cleared", 0), prefs.getLong("reset", 0))
    val data get() = state.data

    fun record(entry: Entry) {
        update(data.recordEntry(entry, System.currentTimeMillis()))
    }

    fun toggleBookmark(entry: Entry) {
        val word = entry.saved(System.currentTimeMillis())
        val exists = data.bookmarks.any { it.key == word.key }
        update(data.copy(bookmarks = if (exists) data.bookmarks.filterNot { it.key == word.key }
        else listOf(word.copy(savedAt = System.currentTimeMillis())) + data.bookmarks))
    }

    fun removeHistory(key: String) = update(data.copy(history = data.history.filterNot { it.key == key }))
    fun removeBookmark(key: String) = update(data.copy(bookmarks = data.bookmarks.filterNot { it.key == key }))
    fun clearHistory() = update(data.copy(history = emptyList()), clear = true)
    fun clearStudy() = update(data.copy(study = emptyMap()), reset = true)
    fun answer(key: String, right: Boolean) {
        val old = data.study[key] ?: StudyStat()
        val next = old.copy(
            right = old.right + if (right) 1 else 0,
            wrong = old.wrong + if (right) 0 else 1,
            last = System.currentTimeMillis(),
        )
        update(data.copy(study = data.study + (key to next)))
    }

    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        val before = data
        val transformed = transform(before.settings)
        val next = transformed.copy(
            historyLimit = transformed.historyLimit.coerceIn(1, 100_000),
            quizLength = transformed.quizLength.coerceIn(3, 50),
        )
        val history = if (before.history.size <= next.historyLimit) before.history else before.history.take(next.historyLimit)
        update(before.copy(settings = next, history = history))
    }

    fun isBookmarked(entry: Entry) = data.bookmarks.any { it.key == entry.key }

    fun pool(entries: List<Entry>): List<SavedWord> {
        val source = when (data.settings.randomPool) {
            "bookmarks" -> data.bookmarks
            "history" -> data.history
            else -> data.bookmarks + data.history + entries.map { it.saved(0) }
        }
        return source.distinctBy { it.key }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val pending = Channel<LearningSnapshot>(Channel.CONFLATED)
    private val writes = Mutex()
    private val sync = LearningSync(context, prefs)
    private val requested = Channel<Unit>(Channel.CONFLATED)
    val syncStatus = MutableStateFlow("")
    val syncRevision = MutableStateFlow(0)

    init {
        scope.launch { for (next in pending) persist(next) }
        scope.launch {
            for (request in requested) {
                delay(800)
                requested.tryReceive()
                try {
                    val before = state
                    val result = sync.merge(before) { state === before }
                    if (result != null) {
                        val merged = result.state
                        val accepted = withContext(Dispatchers.Main) {
                            if (state !== before) return@withContext false
                            state = merged
                            if (before.data !== merged.data) syncRevision.value++
                            true
                        }
                        if (!accepted) continue
                        if (!persist(merged)) {
                            check(state !== merged) { "Cannot save merged learning data" }
                            continue
                        }
                        result.publish { state === merged }
                    }
                    syncStatus.value = "Synced"
                } catch (e: CancellationException) {
                    throw e
                } catch (e: SyncProviderFailure) {
                    syncStatus.value = e.status
                } catch (_: SyncAccountChanged) {
                    syncStatus.value = "Account or device changed"
                } catch (_: Exception) {
                    syncStatus.value = "Unavailable"
                }
            }
        }
    }

    fun requestSync() { requested.trySend(Unit) }

    private suspend fun persist(next: LearningSnapshot) = writes.withLock {
        state === next && LearningPersistence.persist(prefs, next)
    }

    private fun update(value: LearningData, clear: Boolean = false, reset: Boolean = false) {
        val before = state
        // Explicit clear/reset carry a new synchronization tombstone even
        // when already empty. Ordinary unchanged actions do not write or sync.
        if (!clear && !reset && before.data == value) return
        val now = maxOf(System.currentTimeMillis(), before.changed + 1)
        state = before.copy(data = value, changed = now,
            cleared = if (clear) now else before.cleared, reset = if (reset) now else before.reset)
        pending.trySend(state)
        requestSync()
    }
}

internal object LearningPersistence {
    fun persist(prefs: SharedPreferences, state: LearningSnapshot): Boolean {
        val value = state.data
        val root = JSONObject()
        root.put("history", JSONArray(value.history.map(::wordJson)))
        root.put("bookmarks", JSONArray(value.bookmarks.map(::wordJson)))
        val study = JSONObject()
        value.study.forEach { (key, stat) -> study.put(key, JSONObject().put("right", stat.right).put("wrong", stat.wrong).put("last", stat.last)) }
        root.put("study", study)
        root.put("settings", settingsJson(value.settings))
        return prefs.edit().putString("state", root.toString()).putString("merged", state.merged)
            .putLong("changed", state.changed).putLong("cleared", state.cleared).putLong("reset", state.reset).commit()
    }

    fun settingsJson(value: AppSettings) = JSONObject()
        .put("darkMode", value.darkMode)
        .put("historyEnabled", value.historyEnabled)
        .put("historyLimit", value.historyLimit)
        .put("quizLength", value.quizLength)
        .put("randomPool", value.randomPool)
        .put("collapsePronunciation", value.collapsePronunciation)
        .put("collapseEtymology", value.collapseEtymology)
        .put("collapseHeadwords", value.collapseHeadwords)
        .put("collapseSynonyms", value.collapseSynonyms)
        .put("collapseAntonyms", value.collapseAntonyms)
        .put("collapseDetails", value.collapseDetails)
        .put("onlineImages", value.onlineImages)
        .put("collapseReferences", value.collapseReferences)
        .put("collapseTranslations", value.collapseTranslations)
        .put("collapseRelated", value.collapseRelated)
        .put("collapseUsage", value.collapseUsage)
        .put("collapseDerived", value.collapseDerived)
        .put("collapseForms", value.collapseForms)

    fun load(prefs: SharedPreferences): LearningData = runCatching {
        val raw = prefs.getString("state", null) ?: return@runCatching LearningData()
        val root = JSONObject(raw)
        val settings = root.optJSONObject("settings") ?: JSONObject()
        val ids = mutableMapOf<String, String>()
        fun saved(name: String) = words(root.optJSONArray(name)).map { word ->
            val id = learningKey(word.title, word.language)
            if (word.key != id) ids[word.key] = id
            word.copy(key = id)
        }.distinctBy { it.key }
        LearningData(
            history = saved("history").take(100_000),
            bookmarks = saved("bookmarks"),
            study = study(root.optJSONObject("study")).mapKeys { ids[it.key] ?: it.key },
            settings = parseSettings(settings),
        )
    }.getOrDefault(LearningData())

    fun parseSettings(settings: JSONObject) = AppSettings(
        darkMode = settings.optString("darkMode", "system").takeIf { it in setOf("system", "light", "dark") } ?: "system",
        collapsePronunciation = settings.optBoolean("collapsePronunciation", true),
        collapseEtymology = settings.optBoolean("collapseEtymology", true),
        collapseHeadwords = settings.optBoolean("collapseHeadwords", true),
        collapseSynonyms = settings.optBoolean("collapseSynonyms", true),
        collapseAntonyms = settings.optBoolean("collapseAntonyms", true),
        collapseDetails = settings.optBoolean("collapseDetails", true),
        onlineImages = settings.optBoolean("onlineImages", false),
        collapseReferences = settings.optBoolean("collapseReferences", true),
        collapseTranslations = settings.optBoolean("collapseTranslations", true),
        collapseRelated = settings.optBoolean("collapseRelated", true),
        collapseUsage = settings.optBoolean("collapseUsage", true),
        historyEnabled = settings.optBoolean("historyEnabled", true),
        historyLimit = settings.optInt("historyLimit", 100_000).coerceIn(1, 100_000),
        quizLength = settings.optInt("quizLength", 10).coerceIn(3, 50),
        randomPool = settings.optString("randomPool", "all").takeIf { it in setOf("all", "history", "bookmarks") } ?: "all",
        collapseDerived = settings.optBoolean("collapseDerived", true),
        collapseForms = settings.optBoolean("collapseForms", true),
    )

    private fun wordJson(word: SavedWord) = JSONObject()
        .put("key", word.key).put("title", word.title).put("language", word.language)
        .put("kind", word.kind).put("clue", word.clue).put("savedAt", word.savedAt)
        .put("lastViewed", word.lastViewed).put("views", word.views)
        .put("dictionary",word.dictionary).put("recordKey",word.recordKey).put("contextDictionary",word.contextDictionary).put("edition",word.edition)

    private fun words(array: JSONArray?): List<SavedWord> = if (array == null) emptyList() else
        (0 until array.length()).mapNotNull { index -> runCatching {
            val value = array.getJSONObject(index)
            SavedWord(
                key = value.getString("key"), title = value.getString("title"),
                language = if (value.isNull("language") || !value.has("language")) null else value.optString("language").takeIf { it.isNotBlank() },
                kind = value.optString("kind", "language"), clue = value.optString("clue"),
                savedAt = value.optLong("savedAt"), lastViewed = value.optLong("lastViewed"),
                views = value.optInt("views", 1),
                dictionary = value.optString("dictionary").takeIf { it.isNotEmpty() },
                recordKey = value.optString("recordKey").takeIf { it.isNotEmpty() },
                contextDictionary = value.optString("contextDictionary").takeIf { it.isNotEmpty() },
                edition = value.optString("edition").takeIf { it.isNotEmpty() },
            )
        }.getOrNull() }

    private fun study(value: JSONObject?): Map<String, StudyStat> = if (value == null) emptyMap() else
        value.keys().asSequence().mapNotNull { key -> runCatching {
            val stat = value.getJSONObject(key)
            key to StudyStat(stat.optInt("right").coerceAtLeast(0), stat.optInt("wrong").coerceAtLeast(0), stat.optLong("last").coerceAtLeast(0))
        }.getOrNull() }.toMap()
}

internal fun LearningData.recordEntry(entry: Entry, now: Long): LearningData {
    val word = entry.saved(now)
    val bookmarks = if (bookmarks.any { it.key == word.key })
        bookmarks.map { if (it.key == word.key) word.copy(savedAt = it.savedAt) else it }
    else bookmarks
    if (!settings.historyEnabled) return if (bookmarks === this.bookmarks) this else copy(bookmarks = bookmarks)
    val limit = settings.historyLimit
    require(limit >= 0)
    if (limit == 0) return copy(bookmarks = bookmarks, history = emptyList())
    val views = history.firstOrNull { it.key == word.key }?.views ?: 0
    // Build just the retained history once. The former filter, concatenate
    // and take sequence allocated up to three full-size lists for each lookup.
    val retained = ArrayList<SavedWord>(minOf(history.size, limit - 1) + 1)
    retained.add(word.copy(views = views + 1))
    for (previous in history) {
        if (retained.size == limit) break
        if (previous.key != word.key) retained.add(previous)
    }
    return copy(bookmarks = bookmarks, history = retained)
}

private fun Entry.saved(now: Long) = SavedWord(key, origin.title, origin.language, origin.kind, clue,
    lastViewed = now, dictionary = origin.dictionary, recordKey = origin.recordKey, edition = origin.edition,
    contextDictionary = origin.contextDictionary)
