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
            assertEquals(listOf("cat","cats"), index.matches("cat", dictionary).map { it.title }.toList())
            assertEquals("घर", index.matches("घ", dictionary).single().title)
            assertEquals("cat", index.matches("cat", dictionary, exact = true).single().title)
            assertTrue(index.matches("dog", dictionary).none())
            assertArrayEquals(c, index.read(1))
            assertArrayEquals(a, index.read(0))
            assertThrows(java.util.zip.DataFormatException::class.java) { index.read(2) }
        } finally { file.delete() }
    }
}
