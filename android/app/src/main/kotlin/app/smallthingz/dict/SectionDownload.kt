package app.smallthingz.dict

import java.io.DataInputStream
import java.io.File
import java.io.InputStream
import java.io.IOException
import java.security.DigestInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal data class DownloadPart(val tag: Int, val offset: Long, val size: Long, val hash: ByteArray,
                                 val update: Boolean = false) {
    val filename get() = if (update && tag == 0) "map" else tag.toString()
}

internal object UpdateIndex {
    const val FILE = "updates-v1.list"
    const val URL = Catalog.ROOT + "updates-v1.bin"
    private val digest = Regex("[0-9a-f]{64}")
    private val tags = intArrayOf(0, 16, 17)

    // Keep the catalog on disk. Decode the three digests only for the chosen language.
    fun read(input: InputStream, hash: String? = null): List<DownloadPart>? = input.bufferedReader().use { reader ->
        require(reader.readLine() == "WikiDictUpdates/1")
        var count = 0
        var result: List<DownloadPart>? = null
        reader.forEachLine { line ->
            if (line.isEmpty()) return@forEachLine
            require(++count <= 50000 && line.length <= 512)
            if (hash != null && !line.startsWith(hash)) return@forEachLine
            val fields = line.split('\t')
            require(fields.size == 8 && digest.matches(fields[0]))
            var offset = fields[1].toLong()
            val parts = if (hash != null) mutableListOf<DownloadPart>() else null
            for ((i, tag) in tags.withIndex()) {
                val size = fields[2 + 2*i].toLong()
                val sum = fields[3 + 2*i]
                require(size in 0..Int.MAX_VALUE.toLong() && offset in 0..(32L*1024*1024*1024 - size))
                require(digest.matches(sum))
                if (size > 0) parts?.add(DownloadPart(tag, offset, size,
                    ByteArray(32) { sum.substring(2*it, 2*it+2).toInt(16).toByte() }, true))
                offset += size
            }
            require(result == null)
            result = parts
        }
        require(count > 0)
        result
    }
}

internal fun Set<Int>.sectionMask() = fold(0) { mask, tag -> mask or (1 shl tag) }
internal fun sectionTags(mask: Int): Set<Int> {
    require(mask >= 0) { "Cannot read installed sections" }
    return (3..16).filterTo(mutableSetOf()) { mask and (1 shl it) != 0 }
}

internal data class InstalledSections(val dictionary: DictionaryInfo, val plan: SectionDownload, val tags: Set<Int>) {
    fun additions(requested: Set<Int>) = requested - tags
}

internal class SectionDownload private constructor(val item: CatalogItem, val parts: List<DownloadPart>,
                                                 val header: ByteArray?, val updates: List<DownloadPart>? = null,
                                                 private val mapCache: File? = null) {
    private val hasMap = mapCache?.isFile == true &&
        mapCache.length() == updates?.find { it.tag == 0 }?.size
    companion object {
        private const val HEADER = 14 * (4 + 32)
        private fun url(item: CatalogItem) = item.url.removeSuffix(".wdb") + ".sections"

        fun local(item: CatalogItem, tags: Set<Int>) =
            SectionDownload(item, (listOf(0) + tags.sorted()).map { DownloadPart(it, 0, 0, byteArrayOf()) }, null)

        fun load(item: CatalogItem, open: (String, Long, Long) -> InputStream = Network::open): SectionDownload {
            val offset = requireNotNull(item.sectionOffset)
            val bytes = ByteArray(HEADER)
            DataInputStream(open(url(item), offset, HEADER.toLong())).use {
                it.readFully(bytes)
                require(it.read() == -1) { "Invalid section header" }
            }
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            require(digest.joinToString("") { "%02x".format(it) } == item.sectionHash) { "Section header checksum mismatch" }
            val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            var start = offset + HEADER
            val parts = buildList {
                repeat(14) { i ->
                    val size = buffer.int.toLong()
                    val hash = ByteArray(32)
                    buffer.get(hash)
                    require(size >= 0 && (i != 0 || size > 0) && start + size <= 32L * 1024 * 1024 * 1024) { "Invalid section size" }
                    if (size != 0L) add(DownloadPart(if (i == 0) 0 else i + 2, start, size, hash))
                    start += size
                }
            }
            return SectionDownload(item, parts, bytes)
        }
    }

    fun source(): String? = if (item.sectionHash == null) null else "WikiDict/3\n" +
        listOf(item.url.substringAfterLast('/'), item.offset, item.packed, item.bytes, item.sha256,
            item.label, item.sectionOffset, item.sectionHash).joinToString("\t")

    fun withUpdates(index: List<DownloadPart>?, installed: Set<Int>, cacheDir: File? = null): SectionDownload {
        val other = index?.find { it.tag == 16 }
            ?: if (16 in installed) DownloadPart(16, 0, 0, byteArrayOf(), true) else null
        val base = parts.filter { it.tag != 16 }
        val cached = if (cacheDir == null) null else index?.find { it.tag == 0 }?.let { map ->
            File(cacheDir, "wd-map-" + map.hash.joinToString("") { "%02x".format(it) })
        }
        return SectionDownload(item, if (other == null) base else base + other, header, index, cached)
    }

    fun whole(tags: Set<Int>) = 16 !in tags && parts.all { it.tag == 0 || it.tag == 16 || it.tag in tags }

    fun available(tags: Set<Int>, installed: InstalledSections?): Boolean {
        val added = installed?.additions(tags) ?: tags
        if (installed != null && added.isEmpty()) return true
        if (16 in added && updates?.none { it.tag == 16 } != false) return false
        if (installed != null && added.all { it == 16 }) return true
        return header != null && (installed == null || updates?.any { it.tag == 0 } == true)
    }

    private fun selected(tags: Set<Int>, installed: InstalledSections?): List<DownloadPart> {
        val added = installed?.additions(tags) ?: tags
        if (installed != null && added.isEmpty()) return emptyList()
        require(available(tags, installed)) { "Section updates unavailable. Retry." }
        require(added.all { tag -> parts.any { it.tag == tag } }) { "Unknown section" }
        val base = parts.filter { it.tag < 16 && (if (it.tag == 0) installed == null else it.tag in added) }
        val map = installed != null && base.isNotEmpty()
        val links = installed != null && 4 in added && 15 in installed.tags && 15 in tags
        return base + updates.orEmpty().filter {
            (it.tag == 0 && map) || (it.tag == 16 && 16 in added) || (it.tag == 17 && links)
        }
    }

    fun bytes(tags: Set<Int>, installed: InstalledSections? = null): Long =
        if (installed == null && whole(tags)) item.packed else selected(tags, installed).sumOf {
            if (hasMap && it.filename == "map") 0L else it.size
        }

    private fun restoreMap(target: File, part: DownloadPart): Boolean {
        val cache = mapCache ?: return false
        if (!cache.isFile) return false
        val hash = MessageDigest.getInstance("SHA-256")
        val valid = try {
            DigestInputStream(cache.inputStream(), hash).use { source ->
                target.outputStream().use { source.copyTo(it) == part.size }
            } && hash.digest().contentEquals(part.hash)
        } catch (_: IOException) { false }
        if (!valid) cache.delete()
        return valid
    }

    private fun cacheMap(source: File) {
        val cache = mapCache ?: return
        val stage = File(cache.path + ".part")
        try {
            source.copyTo(stage, overwrite = true)
            stage.renameTo(cache)
        } catch (_: IOException) { /* Cache eviction must not fail an install. */ }
        finally { stage.delete() }
    }

    // Coalesce adjacent selected streams, never including an unselected byte.
    suspend fun fetch(folder: File, tags: Set<Int>, open: (String, Long, Long) -> InputStream = Network::open,
                      installed: InstalledSections? = null, progress: (Long, Long) -> Unit) {
        val map = File(folder, "map")
        val selected = selected(tags, installed).filterNot { it.filename == "map" && restoreMap(map, it) }
        val total = selected.sumOf { it.size }
        val buffer = ByteArray(256 * 1024)
        val digest = MessageDigest.getInstance("SHA-256")
        var received = 0L
        var first = 0
        while (first < selected.size) {
            currentCoroutineContext().ensureActive()
            val start = selected[first].offset
            var end = start
            var next = first
            val update = selected[first].update
            while (next < selected.size && selected[next].update == update && selected[next].offset == end)
                end += selected[next++].size
            open(if (update) UpdateIndex.URL else url(item), start, end - start).use { input ->
                for (i in first until next) {
                    val part = selected[i]
                    File(folder, part.filename).outputStream().use { out ->
                        var remaining = part.size
                        while (remaining > 0) {
                            currentCoroutineContext().ensureActive()
                            val n = input.read(buffer, 0, minOf(remaining, buffer.size.toLong()).toInt())
                            require(n > 0) { "Incomplete section" }
                            digest.update(buffer, 0, n)
                            out.write(buffer, 0, n)
                            remaining -= n
                            received += n
                            progress(received, total)
                        }
                    }
                    require(digest.digest().contentEquals(part.hash)) { "Section checksum mismatch" }
                }
                require(input.read() == -1) { "Unexpected section data" }
            }
            first = next
        }
        if (selected.any { it.filename == "map" }) cacheMap(map)
        // A missing etymology stream can still have links attached to the section.
        if (15 in tags && parts.none { it.tag == 4 }) check(File(folder, "4").createNewFile())
    }
}
