package app.smallthingz.dict

import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.junit.Assert.*
import org.junit.Test

class PageCreationDecoderTest {
    private fun fixture(name: String): ByteArray =
        checkNotNull(javaClass.getResourceAsStream("/inputbox-create/$name.dpr")).use { it.readBytes() }

    private fun decode(bytes: ByteArray, edition: String) =
        BlobDecoder.decode(bytes, "Forms", "language", null, "", edition)

    private fun paragraph(bytes: ByteArray, edition: String): Span =
        decode(bytes, edition).sections.single().blocks.single().spans.single()

    @Test fun sourceParagraphAndCellOwnersDecodeInTheirEditions() {
        val tiBytes = fixture("ti-home")
        val ti = checkNotNull(paragraph(tiBytes, "tiwiktionary").inputBoxCreate)
        assertEquals("ገጽ ፍጠር", ti.buttonLabel)
        assertEquals(50, ti.sizeChars)
        assertEquals("ltr", ti.direction)
        assertTrue(ti.required)
        assertEquals("", ti.placeholder)
        assertNull(ti.titleLabel)
        assertNull(ti.background)
        val future = checkNotNull(paragraph(fixture("dv-future"), "dvwiktionary").inputBoxCreate)
        val cell = decode(fixture("dv-cell"), "dvwiktionary").sections.single().blocks.single()
            .table!!.rows.single().single().spans.single()
        assertEquals(future, cell.inputBoxCreate)
        assertEquals("#F0F0FF", future.background)
        assertEquals("rtl", future.direction)
        assertThrows(IllegalArgumentException::class.java) { decode(tiBytes, "dvwiktionary") }
        val standalone = decode(tiBytes, "")
        assertThrows(IllegalArgumentException::class.java) { standalone.copy(edition = "dvwiktionary") }
    }

    @Test fun submittingRequiresTheBoundEditionAndEncodesEachValue() {
        val control = InputBoxCreate("https://roa-rup.wiktionary.org/w/index.php", "A+B", 1, required = true)
        assertEquals("https://roa-rup.wiktionary.org/w/index.php?action=edit&title=A%26B+%2B%E1%8C%88&create=A%2BB",
            control.editorUrl("roa_rupwiktionary", "A&B +ገ"))
        assertNull(control.editorUrl("roa_rupwiktionary", ""))
        assertNull(control.editorUrl("tiwiktionary", "A"))
        assertNull(control.editorUrl("", "A"))
        assertTrue(control.copy(required = false).editorUrl("roa_rupwiktionary", "")!!.contains("&title=&create="))
    }

    @Test fun installedMemberKeepsItsDatedEditionForEditorActions() {
        val name = "tiwiktionary-20261001-1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6.wikblb.xz"
        val edition = dictionaryEdition(name)
        assertEquals("tiwiktionary-20261001", edition)
        val bytes = fixture("ti-home")
        val entry = decode(bytes, edition)
        val control = checkNotNull(entry.sections.single().blocks.single().spans.single().inputBoxCreate)
        assertEquals("https://ti.wiktionary.org/w/index.php?action=edit&title=A%26B&create=%E1%8C%88%E1%8C%BD+%E1%8D%8D%E1%8C%A0%E1%88%AD",
            control.editorUrl(entry.edition, "A&B"))
        for (other in listOf("dvwiktionary-20261001", "tiwiktionary-20260230", "tiwiktionary-20261001-extra")) {
            assertNull(control.editorUrl(other, "A&B"))
            assertThrows(IllegalArgumentException::class.java) { decode(bytes, other) }
        }
    }

    @Test fun typedControlRejectsNonneutralOwnersAndOutOfScopeFields() {
        val span = paragraph(fixture("ti-home"), "tiwiktionary")
        val control = checkNotNull(span.inputBoxCreate)
        assertThrows(IllegalArgumentException::class.java) { span.copy(text = "overlap") }
        assertThrows(IllegalArgumentException::class.java) { span.copy(bold = true) }
        assertThrows(IllegalArgumentException::class.java) { span.copy(kind = "link", target = "Example") }
        assertThrows(IllegalArgumentException::class.java) { control.copy(titleLabel = "") }
        assertThrows(IllegalArgumentException::class.java) { control.copy(buttonLabel = "ገ".repeat(171)) }
        assertThrows(IllegalArgumentException::class.java) { control.copy(placeholder = "\n") }
        assertThrows(IllegalArgumentException::class.java) { control.copy(actionUrl = "https://ti.wiktionary.org/w/index.php?title=A") }
        assertThrows(IllegalArgumentException::class.java) { control.copy(background = "#FFF") }
        assertThrows(IllegalArgumentException::class.java) { control.copy(direction = "unknown") }
    }

    @Test fun malformedEnvelopesLengthsFlagsAndEmptyCensusAreRefused() {
        val original = fixture("ti-home")
        val action = "https://ti.wiktionary.org/w/index.php".toByteArray()
        val start = (0..original.size - action.size).single { offset ->
            action.indices.all { original[offset + it] == action[it] }
        }
        val presence = start - 5
        val fields = start + action.size + 4 + "ገጽ ፍጠር".toByteArray().size + 4
        assertEquals(1, original[presence].toInt())
        assertEquals(26, original[fields].toInt())
        fun rejects(bytes: ByteArray) {
            assertThrows(Exception::class.java) { decode(bytes, "tiwiktionary") }
        }
        fun word(at: Int, value: Int) = original.clone().also {
            ByteBuffer.wrap(it).order(ByteOrder.LITTLE_ENDIAN).putInt(at, value)
        }
        rejects(original.clone().also { it[4] = 2 })
        rejects(original.clone().also { it[presence] = 2 })
        rejects(original.clone().also { it[fields] = 64 })
        rejects(word(start - 4, 2049))
        rejects(word(start + action.size, 513))
        rejects(word(fields - 4, 257))
        rejects(original.copyOfRange(0, fields))
        rejects(original.copyOfRange(0, presence) + byteArrayOf(0) +
            original.copyOfRange(fields + 5, original.size))
        rejects("DPRe".toByteArray() + byteArrayOf(1) + original)
    }
}
