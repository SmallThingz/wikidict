package app.smallthingz.dict

import java.io.DataInputStream
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal data class DownloadPart(val tag: Int, val offset: Long, val size: Long, val hash: ByteArray)

internal fun Set<Int>.sectionMask() = fold(0) { mask, tag -> mask or (1 shl tag) }
internal fun sectionTags(mask: Int): Set<Int> {
    require(mask >= 0) { "Cannot read installed sections" }
    return (3..15).filterTo(mutableSetOf()) { mask and (1 shl it) != 0 }
}

internal data class InstalledSections(val dictionary: DictionaryInfo, val plan: SectionDownload, val tags: Set<Int>) {
    fun additions(requested: Set<Int>): Set<Int> {
        val added = requested - tags
        // Link positions depend on the set of fields in each sense.
        return if (added.isNotEmpty() && 15 in requested) added + 15 else added
    }
}

internal class SectionDownload private constructor(val item: CatalogItem, val parts: List<DownloadPart>, val header: ByteArray?) {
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

    fun selected(tags: Set<Int>) = parts.filter { it.tag == 0 || it.tag in tags }
    fun bytes(tags: Set<Int>, installed: InstalledSections? = null): Long {
        if (installed != null) {
            val added = installed.additions(tags)
            return if (added.isEmpty()) 0 else selected(added).sumOf { it.size }
        }
        val chosen = selected(tags)
        return if (chosen.size == parts.size) item.packed else chosen.sumOf { it.size }
    }

    // Coalesce adjacent selected streams, never including an unselected byte.
    suspend fun fetch(folder: File, tags: Set<Int>, open: (String, Long, Long) -> InputStream = Network::open,
                      progress: (Long, Long) -> Unit) {
        require(header != null && tags.all { tag -> parts.any { it.tag == tag } }) { "Unknown section" }
        val selected = selected(tags)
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
            while (next < selected.size && selected[next].offset == end) end += selected[next++].size
            open(url(item), start, end - start).use { input ->
                for (i in first until next) {
                    val part = selected[i]
                    File(folder, part.tag.toString()).outputStream().use { out ->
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
        // A missing etymology stream can still have links attached to the section.
        if (15 in tags && parts.none { it.tag == 4 }) check(File(folder, "4").createNewFile())
    }
}
