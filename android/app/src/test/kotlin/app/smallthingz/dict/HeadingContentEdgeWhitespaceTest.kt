package app.smallthingz.dict

import org.junit.Assert.*
import org.junit.Test

/** Synthetic constructor controls; the Sombra labels are source oracles, not a decoded fixture. */
class HeadingContentEdgeWhitespaceTest {
    private fun carrier(title: String, spans: List<Span>, id: String = "toccolours",
        anchor: String = "heading") = Section(
        level = 2, title = title,
        blocks = listOf(Block(kind = "heading", depth = 0,
            spans = spans + Span("line_break", "\n"), level = 2,
            anchor = anchor, anchorFallback = anchor + "_fallback")),
        anchor = anchor, anchorFallback = anchor + "_fallback",
        headingContentDestination = id)

    @Test fun linkedHeadingKeepsLiteralEqualsAfterTheContentBoundary() {
        val flag = Span("link", "", target = "File:Flag.svg", image = InlineImage("Flag.svg", widthPx = 50))
        val runs = listOf(flag, Span("text", "Language"), Span("line_break", "\n"), Span("text", " ="))
        fun section(spans: List<Span>, title: String = "Language\n =") = Section(1, title,
            listOf(Block(kind = "heading", depth = 0, spans = spans, level = 1)), headingContentDestination = "toc")
        val ordinary = section(runs.dropLast(1), "Language")
        assertEquals(runs.take(2), ordinary.headingDisplaySpans(ordinary.blocks.single()))
        assertThrows(IllegalArgumentException::class.java) {
            section(listOf(flag.copy(target = "File:Other.svg")) + runs.drop(1))
        }
        val value = section(runs)
        assertEquals(runs, value.headingDisplaySpans(value.blocks.single()))
        for (bad in listOf(Span("text", " =", bold = true), Span("link", " =", target = "Elsewhere"),
            Span("text", " =="), Span("text", " =", tooltip = "extra"))) {
            assertThrows(IllegalArgumentException::class.java) { section(runs.dropLast(1) + bad, "Language\n" + bad.text) }
        }
        assertThrows(IllegalArgumentException::class.java) { section(runs, "Language") }
        assertThrows(IllegalArgumentException::class.java) { section(runs.drop(1)) }
    }

    @Test fun acceptsOnlySpecifiedEdgeWhitespaceWithoutChangingTheCarrier() {
        val labels = listOf(
            "Portuguese (Please translate \"Portuguese\" here)",
            "Spanish (Please translate \"Spanish\" here)")
        val edges = listOf("", " ", "\t", "\r", "\n", "\u00a0", " \t\r\n\u00a0")
        for (title in labels) for (left in edges) for (right in edges) {
            val original = Span("text", left + title + right)
            val section = carrier(title, listOf(original))
            assertEquals(title, section.title)
            assertSame(original, section.blocks.single().spans.first())
            assertEquals(left + title + right, section.blocks.single().spans.first().text)
            assertEquals("\n", section.blocks.single().spans.last().text)
        }

        // Edge trimming covers the complete text-plus-trail sequence, not each span.
        val original = listOf(
            Span("text", "\t"),
            Span("link", "Alpha", target = "Alpha", trail = "s"),
            Span("external_link", " beta", target = "https://example.invalid/beta", trail = "\u00a0\r"))
        val section = carrier("Alphas beta", original)
        original.forEachIndexed { index, span ->
            assertSame(span, section.blocks.single().spans[index])
        }
        assertEquals("Alphas beta", section.title)
        assertEquals("\tAlphas beta\u00a0\r",
            section.blocks.single().spans.dropLast(1).joinToString("") { it.text + it.trail })

        // Existing exact equality is retained even when the title itself has edge spaces.
        assertEquals(" Alpha ", carrier(" Alpha ", listOf(Span("text", " Alpha "))).title)

        // Exact, nonempty whitespace-only titles remain valid. The trim branch must not replace this.
        for (exact in listOf(" ", "\t\r\n\u00a0", "\u000b", "\u000c")) {
            assertEquals(exact, carrier(exact, listOf(Span("text", exact))).title)
        }
        assertThrows(IllegalArgumentException::class.java) {
            carrier(" ", listOf(Span("text", "\t")))
        }
        assertThrows(IllegalArgumentException::class.java) {
            carrier("", listOf(Span("text", " ")))
        }
        assertThrows(IllegalArgumentException::class.java) {
            carrier(" Alpha ", listOf(Span("text", "Alpha")))
        }
    }

    @Test fun rejectsInternalWhitespaceChangesNonPolicyEdgesAndChangedTrails() {
        for (raw in listOf("Alpha  beta", "Alpha\tbeta", "Alpha\nbeta", "Alpha\u00a0beta", "Alphabeta")) {
            assertThrows(IllegalArgumentException::class.java) {
                carrier("Alpha beta", listOf(Span("text", raw)))
            }
        }
        for (edge in listOf("\u000b", "\u000c", "\u0085", "\u2003", "\u202f", "\u200b", "\ufeff")) {
            for (raw in listOf(edge + "Alpha beta", "Alpha beta" + edge)) {
                assertThrows(IllegalArgumentException::class.java) {
                    carrier("Alpha beta", listOf(Span("text", raw)))
                }
            }
        }
        for (trail in listOf("", "x", "s  ", "s\t")) {
            assertThrows(IllegalArgumentException::class.java) {
                carrier("Alphas beta", listOf(
                    Span("link", "Alpha", target = "Alpha", trail = trail),
                    Span("text", " beta")))
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            carrier("Alpha beta", listOf(Span("text", " Alpha beta! ")))
        }
    }

    @Test fun edgeAcceptanceDoesNotRelaxCarrierBoundaryOrContentIdSyntax() {
        val owned = carrier("Alpha beta", listOf(Span("text", " Alpha beta ")))
        val heading = owned.blocks.single()
        fun reject(block: Block) = assertThrows(IllegalArgumentException::class.java) {
            owned.copy(blocks = listOf(block))
        }
        reject(heading.copy(kind = "paragraph"))
        reject(heading.copy(level = 3))
        reject(heading.copy(anchor = "different"))
        reject(heading.copy(spans = heading.spans.dropLast(1)))
        reject(heading.copy(spans = heading.spans.dropLast(1) + Span("line_break", "\n", bold = true)))
        reject(heading.copy(spans = listOf(Span("line_break", " Alpha beta "), Span("line_break", "\n"))))

        for (id in listOf("toc colours", "toc\tcolours", "toc\ncolours", "toc\u007f", "toc\ud800")) {
            assertThrows(IllegalArgumentException::class.java) { owned.copy(headingContentDestination = id) }
        }
        // Preserve the ID verbatim. Cross-owner namespace checks remain in the existing Entry tests.
        assertEquals("TOCcolours",
            owned.copy(headingContentDestination = "TOCcolours").headingContentDestination)
    }
}
