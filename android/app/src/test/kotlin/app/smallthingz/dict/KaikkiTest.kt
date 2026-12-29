package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

class KaikkiTest {
    private val data = "KAI1noun\u0000\u0004origin\u0000\u0002house\u0000\u0003घर\u0000\u0000".toByteArray()
    private val word = WordHit("hi", "घर", "Hindi", "language", 0, data.size)

    @Test fun definitionComesBeforeNotesInStudyClues() {
        BlobDecoder.validate(data)
        val entry = BlobDecoder.decode(data, word)
        assertEquals("house", entry.clue)
        assertEquals("घर", entry.sections.single().lines.single { it.tag == 3 }.text)
        assertNotEquals(entry.key, word.copy(dictionary = "en").key)
    }

    @Test fun rejectTruncatedAndMalformedLinkRecords() {
        for (size in data.indices) {
            assertThrows(IllegalArgumentException::class.java) { BlobDecoder.validate(data.copyOf(size)) }
        }
        assertThrows(IllegalArgumentException::class.java) { BlobDecoder.validate(data.clone().apply { this[9] = 15 }) }
    }

    @Test fun preserveUnfamiliarTextRecords() {
        for (tag in listOf(16, 255)) {
            val bytes = data.clone().apply { this[9] = tag.toByte() }
            BlobDecoder.validate(bytes)
            val entry = BlobDecoder.decode(bytes, word)
            val unknown = entry.sections.flatMap { it.lines }.filter { it.tag == 16 }
            assertEquals(listOf(Line(16, "origin")), unknown)
            assertEquals("house", entry.clue)
        }
    }

    @Test fun releaseRangesStayDistinctWithinOneArchive() {
        val row = "enwiktionary-20261030.zip\t131\t60\t200\t" + "a".repeat(64) + "\tHindi (hi → en)"
        val items = Catalog.parse("WikiDict/1\n$row\n" + row.replace("131", "191"))
        assertEquals(2, items.size)
        assertEquals(131L, items.first().offset)
        assertEquals(60L, items.first().packed)
        assertEquals(Catalog.ROOT + "enwiktionary-20261030.zip", items.first().url)
        for (invalid in listOf(row.replace("131","-1"), row.replace("enwiktionary","../enwiktionary"))) {
            assertThrows(IllegalArgumentException::class.java) { Catalog.parse("WikiDict/1\n$invalid") }
        }
    }

    @Test fun readPublishedOneSpanDefinition() {
        val b = java.nio.ByteBuffer.allocate(128).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        fun field(text: String) { b.putInt(text.length).put(text.toByteArray()) }
        b.put("DPR2".toByteArray()).putInt(0).putInt(1).put(3)
        field("noun")
        b.putInt(1).put(2).put(1).put(0).putInt(1).put(ByteArray(3))
        field("house")
        b.put(ByteArray(21))
        field("#")
        field("1")
        b.put(0)
        b.put(ByteArray(20))
        val bytes = b.array().copyOf(b.position())
        assertEquals("house", BlobDecoder.decode(bytes, word).clue)
        assertThrows(IllegalArgumentException::class.java) { BlobDecoder.validate(bytes + 0) }
    }
}
