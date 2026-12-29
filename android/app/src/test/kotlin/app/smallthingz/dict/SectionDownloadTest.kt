package app.smallthingz.dict

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder.LITTLE_ENDIAN
import java.security.MessageDigest
import java.util.zip.DeflaterOutputStream
import kotlin.io.path.createTempDirectory
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class SectionDownloadTest {
    private fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    private fun frame(raw: String): ByteArray {
        val buffer = ByteArrayOutputStream()
        DeflaterOutputStream(buffer).use { it.write(raw.toByteArray()) }
        return ByteBuffer.allocate(8 + buffer.size()).order(LITTLE_ENDIAN)
            .putInt(buffer.size()).putInt(raw.toByteArray().size).put(buffer.toByteArray()).array()
    }
    private val core = frame("WIKBLB09\u0001hi\u0000Hindi\u0000\u0001\u0000\u0000\u0000घर\u0000noun\u0000\u0004\u0002house\u0000\u0003\u0005\u0000\u0000")
    private val examples = frame("example\u0000")
    private val origin = frame("old\u0000")
    private val ipa = frame("/ɡʱəɾ/\u0000")
    private val header = ByteBuffer.allocate(504).order(LITTLE_ENDIAN).apply {
        for (part in listOf(core, examples, origin, ipa)) putInt(part.size).put(hash(part))
    }.array()
    private val row = "WikiDict/3\nenwiktionary-20261030.wdb\t42\t900\t900\t" +
        "b".repeat(64) + "\tHindi (hi → en)\t11\t" + hash(header).joinToString("") { "%02x".format(it) }
    private val item = Catalog.parse(row).single()

    private val map = frame("\u0004\u0002\u0003\u0005\u0000")
    private val other = frame("\u0001\u0000\u0000\u0000\u0001\u0000\u0000\u0000note\u0000\u0000\u0000\u0000\u0000")
    private val links = frame("old link\u0000")
    private val updates = ByteArray(9) + map + other + links
    private val indexRow = "WikiDictUpdates/1\n${item.sha256}\t9\t" +
        listOf(map, other, links).joinToString("\t") { part ->
            "${part.size}\t" + hash(part).joinToString("") { "%02x".format(it) }
        }
    private val extras = UpdateIndex.read(indexRow.byteInputStream(), item.sha256)

    @Test fun selectedRangesRoundTripToIndexedDictionary() = runBlocking {
        val archive = ByteArray(11) + header + core + examples + origin + ipa
        val reads = mutableListOf<Pair<Long, Long>>()
        fun open(url: String, offset: Long, length: Long): java.io.InputStream {
            assertTrue(url.endsWith("enwiktionary-20261030.sections"))
            reads.add(offset to length)
            return archive.inputStream(offset.toInt(), length.toInt())
        }
        val plan = SectionDownload.load(item, ::open)
        assertEquals(900L, plan.bytes(setOf(3,4,5)))
        assertEquals(core.size.toLong(), plan.bytes(emptySet()))
        val folder = createTempDirectory().toFile()
        try {
            plan.fetch(folder, setOf(3,5), ::open) { _, _ -> }
            assertEquals(listOf(11L to 504L, 515L to (core.size + examples.size).toLong(),
                archive.size - ipa.size.toLong() to ipa.size.toLong()), reads)
            assertFalse(folder.resolve("4").exists())
            assertTrue(BlobDecoder.assembleNative(folder.absolutePath))
            val index = requireNotNull(IndexedBlob.open(folder.resolve("out.wikblb")))
            index.validate {}
            assertArrayEquals("KAI1noun\u0000\u0002house\u0000\u0003example\u0000\u0005/ɡʱəɾ/\u0000\u0000".toByteArray(), index.read(0))
        } finally { folder.deleteRecursively() }
    }

    @Test fun updateKeepsExistingStreamsAndRemovesOffline() = runBlocking {
        val archive = ByteArray(11) + header + core + examples + origin + ipa
        val reads = mutableListOf<Pair<Long, Long>>()
        fun open(url: String, start: Long, size: Long): java.io.InputStream {
            reads.add(start to size)
            return (if (url == UpdateIndex.URL) updates else archive).inputStream(start.toInt(), size.toInt())
        }
        val plan = SectionDownload.load(item, ::open).withUpdates(extras, emptySet())
        assertEquals(row, plan.source())
        assertArrayEquals(header, plan.header)
        val info = DictionaryInfo("old", "Hindi", "hi", "language", 1, 900)
        val full = InstalledSections(info, plan, setOf(3, 4, 5))
        val partial = full.copy(tags = setOf(3))
        val desired = setOf(3, 5)
        assertEquals(0L, plan.bytes(partial.tags, full))
        assertTrue(plan.whole(full.tags))
        assertFalse(plan.whole(full.tags + 16))
        assertEquals((map.size + ipa.size).toLong(), plan.bytes(desired, partial))
        assertEquals(setOf(5), partial.copy(tags = setOf(3, 15)).additions(desired + 15))
        val root = createTempDirectory().toFile()
        try {
            plan.fetch(root, full.tags, ::open) { _, _ -> }
            assertTrue(BlobDecoder.assembleNative(root.absolutePath))
            val source = root.resolve("out.wikblb")
            assertEquals(full.tags, sectionTags(BlobDecoder.sectionMask(source.absolutePath)))
            val original = source.readBytes()
            val local = root.resolve("offline").apply { mkdir() }
            assertTrue(BlobDecoder.reselect(local.absolutePath, source.absolutePath, full.tags.sectionMask(), partial.tags.sectionMask()))
            assertArrayEquals(original, source.readBytes())
            val reduced = local.resolve("out.wikblb")
            assertEquals(partial.tags, sectionTags(BlobDecoder.sectionMask(reduced.absolutePath)))
            val stage = root.resolve("add").apply { mkdir() }
            reads.clear()
            plan.fetch(stage, desired, ::open, partial) { _, _ -> }
            assertEquals(listOf(archive.size - ipa.size.toLong() to ipa.size.toLong(), 9L to map.size.toLong()), reads)
            assertFalse(stage.resolve("0").exists())
            assertTrue(BlobDecoder.reselect(stage.absolutePath, reduced.absolutePath, partial.tags.sectionMask(), desired.sectionMask()))
            val index = requireNotNull(IndexedBlob.open(stage.resolve("out.wikblb")))
            index.validate {}
            assertArrayEquals("KAI1noun\u0000\u0002house\u0000\u0003example\u0000\u0005/ɡʱəɾ/\u0000\u0000".toByteArray(), index.read(0))
            val more = root.resolve("other").apply { mkdir() }
            reads.clear()
            plan.fetch(more, desired + 16, ::open, partial.copy(tags = desired)) { _, _ -> }
            assertEquals(listOf(9L + map.size to other.size.toLong()), reads)
            assertTrue(BlobDecoder.reselect(more.absolutePath, stage.resolve("out.wikblb").absolutePath,
                desired.sectionMask(), (desired + 16).sectionMask()))
            val withNotes = more.resolve("out.wikblb")
            assertEquals(desired + 16, sectionTags(BlobDecoder.sectionMask(withNotes.absolutePath)))
            val fresh = root.resolve("fresh").apply { mkdir() }
            plan.fetch(fresh, desired + 16, ::open) { _, _ -> }
            assertTrue(BlobDecoder.assembleNative(fresh.absolutePath))
            assertArrayEquals(fresh.resolve("out.wikblb").readBytes(), withNotes.readBytes())
        } finally { root.deleteRecursively() }
    }

    @Test fun retainedLinksFetchOnlyMissingEtymologyLinks() = runBlocking {
        val plan = SectionDownload.load(item) { _, _, _ -> header.inputStream() }
        val old = InstalledSections(DictionaryInfo("old", "Hindi", "hi", "language", 1, 900), plan, setOf(15))
        val tags = setOf(4, 15)
        assertFalse(plan.available(tags, old))
        val folder = createTempDirectory().toFile()
        try {
            val reads = mutableListOf<Pair<Long, Long>>()
            fun open(url: String, start: Long, size: Long): java.io.InputStream {
                reads.add(start to size)
                return if (url == UpdateIndex.URL) updates.inputStream(start.toInt(), size.toInt()) else origin.inputStream()
            }
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { plan.fetch(folder, tags, ::open, old) { _, _ -> } }
            }
            assertTrue(reads.isEmpty())
            val cache = folder.resolve("cache").apply { mkdir() }
            fun active() = plan.withUpdates(extras, old.tags, cache)
            active().fetch(folder, tags, ::open, old) { _, _ -> }
            assertEquals(setOf("4", "map", "17", "cache"), folder.list().orEmpty().toSet())
            assertArrayEquals(links, folder.resolve("17").readBytes())
            val total = (map.size + origin.size + links.size).toLong()
            assertEquals(total, reads.sumOf { it.second })
            reads.clear()
            assertEquals(total - map.size, active().bytes(tags, old))
            active().fetch(folder, tags, ::open, old) { _, expected -> assertEquals(total - map.size, expected) }
            assertEquals(total - map.size, reads.sumOf { it.second })
            assertArrayEquals(map, folder.resolve("map").readBytes())
            cache.listFiles()!!.single().writeBytes(ByteArray(map.size))
            reads.clear()
            active().fetch(folder, tags, ::open, old) { _, expected -> assertEquals(total, expected) }
            assertEquals(total, reads.sumOf { it.second })
            assertArrayEquals(map, folder.resolve("map").readBytes())
        } finally { folder.deleteRecursively() }
    }

    @Test fun rejectChangedIndexAndPayload() {
        assertNull(Catalog.parse(row, allowSections = false).single().sectionHash)
        assertThrows(IllegalArgumentException::class.java) {
            SectionDownload.load(item) { _, _, _ -> ByteArray(504).inputStream() }
        }
        val plan = SectionDownload.load(item) { _, _, _ -> header.inputStream() }
        val folder = createTempDirectory().toFile()
        try {
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { plan.fetch(folder, emptySet(), { _, _, n -> ByteArray(n.toInt()).inputStream() }) { _, _ -> } }
            }
        } finally { folder.deleteRecursively() }
    }
}
