package app.smallthingz.dict

import android.content.Context
import android.content.SharedPreferences
import java.util.Base64
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.zip.DeflaterOutputStream
import java.util.zip.InflaterInputStream

private const val PAGE = 24576
private const val MAX_PACKED = 32 shl 20
private const val MAX_RAW = 128 shl 20
private val tags = listOf("Details", "Etymology", "Pronunciation", "Headwords", "Synonyms", "Antonyms",
    "Usage", "Related", "Derived", "Translations", "Forms", "References").map { "collapse$it" }

private fun String.base64() = Base64.getEncoder().encodeToString(encodeToByteArray())
private fun String.unbase64() = Base64.getDecoder().decode(this).decodeToString(throwOnInvalidSequence = true)
private fun ByteArray.digest() = MessageDigest.getInstance("SHA-256").digest(this).joinToString("") { "%02x".format(it) }

internal data class LearningSnapshot(
    val data: LearningData, val merged: String, val changed: Long, val cleared: Long, val reset: Long,
) {
    fun rows() = buildString {
        fun appendWord(type: Char, word: SavedWord, time: Long) {
            append(type).append(word.key).append(' ').append(time).append(' ')
                .append(word.views).append(':').append(word.clue.base64()).append('\n')
        }
        for (word in data.history) appendWord('H', word, word.lastViewed)
        for (word in data.bookmarks) appendWord('B', word, word.savedAt)
        // Old scores with no surviving history entry have no portable word ID.
        for ((key, score) in data.study) if ('\u0000' !in key) append("S$key ${score.last} ${score.right}:${score.wrong}\n")
        if (cleared > 0) append("XH $cleared 1\n")
        if (reset > 0) append("XS $reset 1\n")
        val settings = LearningPersistence.settingsJson(data.settings)
        val defaults = LearningPersistence.settingsJson(AppSettings())
        for (name in settings.keys()) {
            val tag = tags.indexOf(name)
            val key = if (tag < 0) name else "collapse${tag + 3}"
            val value = settings.get(name)
            append("P$key ${if (value == defaults.get(name)) 0 else 1} $value\n")
        }
    }

    fun applyRows(raw: String): LearningSnapshot {
        val known = (data.bookmarks.asSequence() + data.history.asSequence()).associateBy { it.key }
        val history = mutableListOf<SavedWord>()
        val bookmarks = mutableListOf<SavedWord>()
        val study = mutableMapOf<String, StudyStat>()
        val preferences = JSONObject()
        var clearAt = 0L
        var resetAt = 0L
        for (line in raw.lineSequence()) {
            if (line.isEmpty()) continue
            val (id, timestamp, value) = line.split(' ', limit = 3)
            val time = timestamp.toLong()
            if (value == "-") continue
            val key = id.substring(1)
            when (id.first()) {
                'H', 'B' -> {
                    val local = known[key] ?: SavedWord(key, key.substringBefore('.').unbase64(),
                        key.substringAfter('.').unbase64(), "language", "")
                    val word = local.copy(clue = value.substringAfter(':').unbase64(),
                        views = value.substringBefore(':').toInt())
                    if (id.first() == 'H') history += word.copy(lastViewed = time)
                    else bookmarks += word.copy(savedAt = time)
                }
                'S' -> {
                    val word = key.substringBefore('@')
                    val old = study[word] ?: StudyStat()
                    study[word] = StudyStat(Math.addExact(old.right, value.substringBefore(':').toInt()),
                        Math.addExact(old.wrong, value.substringAfter(':').toInt()), maxOf(time, old.last))
                }
                'P' -> {
                    val name = if (key.startsWith("collapse")) tags[key.drop(8).toInt() - 3] else key
                    preferences.put(name, value)
                }
                'X' -> if (key == "H") clearAt = time else if (key == "S") resetAt = time
            }
        }
        for ((key, score) in data.study) if ('\u0000' in key && score.last > resetAt) study[key] = score
        history.sortByDescending { it.lastViewed }
        bookmarks.sortByDescending { it.savedAt }
        val result = LearningData(history, bookmarks, study, LearningPersistence.parseSettings(preferences))
        return copy(data = if (data == result) data else result, merged = raw, cleared = clearAt, reset = resetAt)
    }
}

internal class SyncResult(val state: LearningSnapshot, val publish: suspend (() -> Boolean) -> Unit)

internal class LearningSync(private val context: Context, private val prefs: SharedPreferences) {
    private var heads = emptyMap<String, String>()
    private var applied: LearningSnapshot? = null

    suspend fun merge(state: LearningSnapshot, current: () -> Boolean): SyncResult? {
        val account = prefs.getString("syncAccount", null)
        val device = prefs.getString("syncDevice", null)
        val identity = learningIdentity(account, device) { SyncProvider.inspect(context) }
        if (!current()) return null
        val client = SyncProvider.connect(context, identity)
        if (!current()) return null
        if (account == null || device == null) {
            check(prefs.edit().putString("syncAccount", identity.account)
                .putString("syncDevice", identity.local).commit())
        }
        val own = "v1/${client.device}"
        val remote = mutableMapOf<String, String>()
        for (device in client.devices) {
            if (!current()) return null
            val key = "v1/$device"
            client.get(key)?.let { remote[key] = it.decodeToString() }
        }
        if (state === applied && heads == remote) return null
        val input = ByteArrayOutputStream()
        input.write("${client.device} ${state.changed}\n".encodeToByteArray())
        input.write(state.merged.encodeToByteArray())
        input.write(0)
        input.write(state.rows().encodeToByteArray())
        input.write(0)
        val start = input.size()
        val seen = hashSetOf<String>()
        for ((key, head) in remote) {
            if (heads[key] == head || !seen.add(head)) continue
            val hash = head.substringBefore(' ')
            val size = head.substringAfter(' ').toInt()
            check(hash.matches(Regex("[0-9a-f]{64}")) && size in 1..MAX_PACKED)
            val packed = ByteArray(size)
            for (offset in packed.indices step PAGE) {
                if (!current()) return null
                val bytes = checkNotNull(client.get("$key/$hash/${offset / PAGE}"))
                check(bytes.size == minOf(PAGE, size - offset))
                bytes.copyInto(packed, offset)
            }
            check(packed.digest() == hash)
            InflaterInputStream(packed.inputStream()).use { stream ->
                val buffer = ByteArray(32768)
                while (true) {
                    val n = stream.read(buffer)
                    if (n < 0) break
                    check(input.size() - start + n <= MAX_RAW)
                    input.write(buffer, 0, n)
                }
            }
        }
        if (!current()) return null
        val raw = checkNotNull(BlobDecoder.mergeNative(input.toByteArray()))
        check(raw.size <= MAX_RAW)
        val result = state.applyRows(raw.decodeToString())
        val compressed = ByteArrayOutputStream()
        DeflaterOutputStream(compressed).use { it.write(raw) }
        val packed = compressed.toByteArray()
        check(packed.size <= MAX_PACKED)
        val hash = packed.digest()
        val head = "$hash ${packed.size}"
        // The caller must persist the new score baseline before publishing it.
        return SyncResult(result) publish@{ valid ->
            if (head != remote[own]) {
                for (offset in packed.indices step PAGE) {
                    if (!valid()) return@publish
                    client.put("$own/$hash/${offset / PAGE}", packed.copyOfRange(offset, minOf(offset + PAGE, packed.size)))
                }
                if (!valid()) return@publish
                check(client.get(own)?.decodeToString() == remote[own])
                if (!valid()) return@publish
                client.put(own, head.encodeToByteArray())
                remote[own] = head
            }
            heads = remote
            applied = result
        }
    }
}
