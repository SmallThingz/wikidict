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
        assertEquals("घर", entry.sections.single().lines.last().text)
        assertNotEquals(entry.key, word.copy(dictionary = "en").key)
    }

    @Test fun rejectTruncatedAndUnknownRecords() {
        for (size in data.indices) {
            assertThrows(IllegalArgumentException::class.java) { BlobDecoder.validate(data.copyOf(size)) }
        }
        assertThrows(IllegalArgumentException::class.java) { BlobDecoder.validate(data.clone().apply { this[9] = 9 }) }
    }
}
