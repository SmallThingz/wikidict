package app.smallthingz.dict

import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.DeflaterOutputStream
import org.junit.Assert.*
import org.junit.Test

class IndexedBlobTest {
    @Test fun zeroOffsetReleaseMemberHasNoOuterCompression() {
        val row = "enwiktionary-20261030.wdb\t0\t123\t123\t" + "a".repeat(64) + "\tHindi (hi → en)"
        val item = Catalog.parse("WikiDict/2\n$row").single()
        assertEquals(0L, item.offset)
        assertEquals(123L, item.packed)
        assertThrows(IllegalArgumentException::class.java) {
            Catalog.parse("WikiDict/2\n" + row.replace("\t123\t123", "\t12\t123"))
        }
    }

    @Test fun binarySearchAndReadOneBlockWithoutTouchingAnother() {
        val b = ByteBuffer.allocate(2048).order(ByteOrder.LITTLE_ENDIAN)
        b.put("WIKBLB09\u0001en\u0000English\u0000".toByteArray())
        b.putInt(3).putInt(2)
        val a = "KAI1noun\u0000\u0002feline\u0000\u0000".toByteArray()
        val c = "KAI1noun\u0000\u0002plural\u0000\u0000".toByteArray()
        b.putInt(0).putInt(0).putInt(0)
        b.putInt(4).putInt(0).putInt(a.size)
        b.putInt(9).putInt(1).putInt(0)
        val names = "cat\u0000cats\u0000घर\u0000".toByteArray()
        val start = b.position() + 12 + names.size
        val out = ByteArrayOutputStream()
        DeflaterOutputStream(out).use { it.write(a); it.write(c) }
        b.putInt(start).putInt(start + out.size()).putInt(start + out.size() + 2)
        b.put(names).put(out.toByteArray()).putShort(0)
        val file = File.createTempFile("indexed", ".wikblb")
        try {
            file.writeBytes(b.array().copyOf(b.position()))
            val index = requireNotNull(IndexedBlob.open(file))
            index.validate {}
            val dictionary = DictionaryInfo("test", index.language, index.code, "language", index.count, file.length())
            assertEquals(listOf("cat","cats"), index.matches("cat".toByteArray(), dictionary).map { it.title }.toList())
            assertEquals("घर", index.matches("घ".toByteArray(), dictionary).single().title)
            assertEquals("cat", index.exact("cat".toByteArray(), dictionary)?.title)
            assertNull(index.exact("ca".toByteArray(), dictionary))
            assertNull(index.exact("zzz".toByteArray(), dictionary))
            assertEquals("घर", index.exact("घर".toByteArray(), dictionary)?.title)
            assertEquals(3, index.matches(ByteArray(0), dictionary).count())
            assertTrue(index.matches("dog".toByteArray(), dictionary).none())
            assertArrayEquals(c, index.read(1))
            assertArrayEquals(a, index.read(0))
            assertThrows(java.util.zip.DataFormatException::class.java) { index.read(2) }
        } finally { file.delete() }
    }
    /** Entirely synthetic one-block dictionaries; no installed dictionary data. */
    private fun withBlock(offsets: IntArray, encoded: ByteArray, action: (IndexedBlob) -> Unit) {
        val header = "WIKBLB09\u0001en\u0000Synthetic\u0000".toByteArray()
        val titles = offsets.indices.map { "word%05d".format(java.util.Locale.ROOT, it).toByteArray() }
        val poolSize = titles.sumOf { it.size + 1 }
        val start = header.size + 8 + offsets.size * 12 + 8 + poolSize
        val b = ByteBuffer.allocate(start + encoded.size).order(ByteOrder.LITTLE_ENDIAN)
        b.put(header).putInt(offsets.size).putInt(1)
        var titleOffset = 0
        offsets.forEachIndexed { i, record ->
            b.putInt(titleOffset).putInt(0).putInt(record)
            titleOffset += titles[i].size + 1
        }
        b.putInt(start).putInt(start + encoded.size)
        titles.forEach { b.put(it).put(0.toByte()) }
        b.put(encoded)
        val file = File.createTempFile("indexed-stream", ".wikblb")
        try {
            file.writeBytes(b.array())
            val index = requireNotNull(IndexedBlob.open(file))
            index.validate {}
            action(index)
        } finally { file.delete() }
    }

    private fun encode(vararg records: ByteArray): ByteArray = ByteArrayOutputStream().also { out ->
        DeflaterOutputStream(out).use { stream -> records.forEach { stream.write(it) } }
    }.toByteArray()

    @Test fun streamedKnownAndLastRecordsCrossInputAndOutputChunks() {
        val random = java.util.Random(27)
        fun bytes(n: Int) = ByteArray(n).also { random.nextBytes(it) }
        val records = arrayOf(bytes(65535), bytes(7), bytes(180123), bytes(130579))
        val offsets = records.indices.map { i -> records.take(i).sumOf { it.size } }.toIntArray()
        val encoded = encode(*records)
        assertTrue(encoded.size > 4 * 65536)
        withBlock(offsets, encoded) { index ->
            for (i in listOf(1, 3, 0, 2, 1)) assertArrayEquals(records[i], index.read(i))
        }
    }

    @Test fun streamedReadRejectsDamagedSuffixTruncationAndTrailingInput() {
        val first = byteArrayOf(1, 2, 3)
        val tail = ByteArray(200000).also { java.util.Random(8).nextBytes(it) }
        val valid = encode(first, tail)
        val offsets = intArrayOf(0, first.size)
        val badChecksum = valid.copyOf().apply { this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte() }
        withBlock(offsets, badChecksum) { index ->
            assertThrows(java.util.zip.DataFormatException::class.java) { index.read(0) }
        }
        withBlock(offsets, valid.copyOf(valid.size - 1)) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
        for (extra in listOf(1, 131073)) withBlock(offsets, valid + ByteArray(extra)) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
        withBlock(intArrayOf(0, first.size + tail.size + 1), valid) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
            assertThrows(IllegalArgumentException::class.java) { index.read(1) }
        }
    }

    @Test fun largeKnownRecordGrowsOnlyWithDecodedBytes() {
        val record = ByteArray(1048589) { 7 }
        val tail = byteArrayOf(9)
        val encoded = encode(record, tail)
        assertTrue(encoded.size < 65536)
        withBlock(intArrayOf(0, record.size), encoded) { index ->
            assertArrayEquals(record, index.read(0))
            assertArrayEquals(tail, index.read(1))
        }
        // Structurally valid metadata, but actually a tiny decoded block.
        withBlock(intArrayOf(0, 64 * 1024 * 1024 - 1), encode(byteArrayOf(7))) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
    }

    @Test fun streamedReadRejectsEmptyAndPresetDictionaryBlocks() {
        withBlock(intArrayOf(0), encode(byteArrayOf())) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
        val dict = "synthetic reversible prefix".toByteArray()
        val deflater = java.util.zip.Deflater().apply { setDictionary(dict) }
        val out = ByteArrayOutputStream()
        try { DeflaterOutputStream(out, deflater).use { it.write(dict) } }
        finally { deflater.end() }
        withBlock(intArrayOf(0), out.toByteArray()) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
    }

    @Test fun streamedReadValidatesDecodedBlockLimitEvenAfterSelectedRecord() {
        val max = 64 * 1024 * 1024
        fun compressed(size: Int): ByteArray = ByteArrayOutputStream().also { out ->
            DeflaterOutputStream(out).use { stream ->
                val chunk = ByteArray(65536) { 7 }
                repeat(size / chunk.size) { stream.write(chunk) }
                stream.write(chunk, 0, size % chunk.size)
            }
        }.toByteArray()
        withBlock(intArrayOf(0, 1), compressed(max)) { index ->
            assertArrayEquals(byteArrayOf(7), index.read(0))
        }
        withBlock(intArrayOf(0, 1), compressed(max + 1)) { index ->
            assertThrows(IllegalArgumentException::class.java) { index.read(0) }
        }
    }

}
