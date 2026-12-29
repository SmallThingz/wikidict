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
            return archive.inputStream(start.toInt(), size.toInt())
        }
        val plan = SectionDownload.load(item, ::open)
        assertEquals(row, plan.source())
        assertArrayEquals(header, plan.header)
        val info = DictionaryInfo("old", "Hindi", "hi", "language", 1, 900)
        val full = InstalledSections(info, plan, setOf(3, 4, 5))
        val partial = full.copy(tags = setOf(3))
        val desired = setOf(3, 5)
        assertEquals(0L, plan.bytes(partial.tags, full))
        assertEquals((core.size + ipa.size).toLong(), plan.bytes(desired, partial))
        assertEquals(setOf(5, 15), partial.copy(tags = setOf(3, 15)).additions(desired + 15))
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
            plan.fetch(stage, partial.additions(desired), ::open) { _, _ -> }
            assertEquals(listOf(515L to core.size.toLong(), archive.size - ipa.size.toLong() to ipa.size.toLong()), reads)
            assertTrue(BlobDecoder.reselect(stage.absolutePath, reduced.absolutePath, partial.tags.sectionMask(), desired.sectionMask()))
            val index = requireNotNull(IndexedBlob.open(stage.resolve("out.wikblb")))
            index.validate {}
            assertArrayEquals("KAI1noun\u0000\u0002house\u0000\u0003example\u0000\u0005/ɡʱəɾ/\u0000\u0000".toByteArray(), index.read(0))
        } finally { root.deleteRecursively() }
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
