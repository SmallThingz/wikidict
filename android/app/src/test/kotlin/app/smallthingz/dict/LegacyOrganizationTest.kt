package app.smallthingz.dict

import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class LegacyOrganizationTest {
    // Original 20261001 Manx Writer payloads, karr p2499/r13092 and bitw p2141/r5864.
    private fun payload(title: String, code: String): ByteArray =
        checkNotNull(javaClass.getResourceAsStream("/manx-organization/$title-$code.dpr5")).use { it.readBytes() }

    @Test fun karrKeepsBothSourceOwnersAndTheirOwnSenses() {
        fun checkNoun(code: String, language: String, terms: List<String>, related: List<Int>, other: List<Int>) {
            val entry = BlobDecoder.decode(payload("karr", code), "karr", "language", language, code)
            val organization = checkNotNull(entry.organization)
            val noun = organization.lexemes.single()
            assertEquals(language, noun.language)
            assertEquals("Noun", noun.kind)
            assertEquals(1, noun.section)
            assertEquals("Ennymockle", entry.sections[noun.section].title)
            assertNull(noun.etymology)
            assertEquals(listOf(0), noun.introduction)
            assertEquals(related, noun.relatedSections)
            assertEquals(other, organization.otherSections)
            assertEquals(listOf(1, 2), noun.definitions.map { it.block })
            assertEquals(terms, noun.definitions.map { sense ->
                assertNull(sense.parent)
                assertEquals(emptyList<Int>(), sense.blockPath)
                entry.sections[noun.section].blocks[sense.block].spans.single().target
            })
        }
        checkNoun("br", "Breton", listOf("cairt", "gleashtan"), listOf(2), listOf(0))
        checkNoun("kw", "Cornish", listOf("gleashtan", "ciart"), emptyList(), listOf(0, 2, 3))
    }

    @Test fun bitwKeepsUnassignedSectionsWithoutInferringALexeme() {
        val entry = BlobDecoder.decode(payload("bitw", "cy"), "bitw", "language", "Welsh", "cy")
        assertEquals(PresentationOrganization(emptyList(), listOf(0, 1, 2, 3)), entry.organization)
        assertEquals(listOf("Bretnish", "Marennym", "Co-Cheayllagh", "Noi-Cheeayl"), entry.sections.map { it.title })
        val link = entry.sections[1].blocks[1].spans.single { it.text == "veg" }
        assertEquals("beg", link.target)
    }

    @Test fun legacyEmptyOrganizationRetainsItsAbsentDefault() {
        val empty = "DPR2".toByteArray(Charsets.US_ASCII) + ByteArray(7 * 4)
        assertNull(BlobDecoder.decode(empty, "empty", "language", "Welsh", "cy").organization)
    }

    @Test fun legacyRequiredSectionIndicesStillRejectSentinelAndOutOfRangeValues() {
        val payload = payload("bitw", "cy")
        // Last otherSections index immediately precedes the reference and media counts.
        val word = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN)
        val offset = payload.size - 12
        assertEquals(3, word.getInt(offset))
        for (invalid in listOf(-1, 4)) {
            word.putInt(offset, invalid)
            assertThrows(IllegalArgumentException::class.java) {
                BlobDecoder.decode(payload, "bitw", "language", "Welsh", "cy")
            }
        }
    }
}
