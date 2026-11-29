package app.smallthingz.dict

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Surface
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import java.security.MessageDigest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

class MkAllerCaptionDeviceTest {
    @get:Rule val compose = createPhysicalContentRule()

    @Test fun writerCaptionControlsEveryRowAndKeepsLastPersonReachable() {
        val assets = InstrumentationRegistry.getInstrumentation().context.assets
        val bytes = assets.open("mk-caption/aller.dpr").use { it.readBytes() }
        assertEquals(38_814, bytes.size)
        val sha = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        assertEquals("5a9c68c51bf556afa18a69e677a0def0c2875d70eae0ebbfa780e9b464b820b0", sha)
        val entry = BlobDecoder.decode(bytes, "aller", "language", "Француски", "fr")
        val block = entry.sections.flatMap { it.blocks }.single { it.table?.captionDisclosure != null }
        val table = checkNotNull(block.table)
        assertEquals(TableCaptionDisclosure(true, "прикажи", "собери"), table.captionDisclosure)
        assertEquals(27, table.rows.size)
        assertEquals(125, table.rows.sumOf { it.size })
        val self = table.caption.last()
        assertEquals("aller", self.text)
        assertEquals("text", self.kind)
        assertTrue(self.bold && self.target.isEmpty())
        assertTrue(table.rows.first().first().header)
        val person = table.rows[8].last().spans.single()
        assertEquals("vont", person.text)
        assertEquals("vont", person.target)

        val opened = mutableListOf<EntryLink>()
        compose.activityRule.scenario.onActivity { activity -> activity.setContent {
            DictTheme("light") { Surface {
                Column(Modifier.width(280.dp).verticalScroll(rememberScrollState())) {
                    CompiledTableView(table, block.feature) { opened += it }
                }
            } }
        } }
        val caption = compose.onNodeWithText("Коњугација на глаголот aller", useUnmergedTree = true)
        val items = SemanticsMatcher.keyIsDefined(SemanticsProperties.CollectionItemInfo)
        fun button(expanded: Boolean): SemanticsNodeInteraction {
            val label = if (expanded) "собери" else "прикажи"
            return compose.onNodeWithContentDescription(label).performScrollTo().assertIsDisplayed()
                .assertHasClickAction()
                .assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))
                .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,
                    if (expanded) "Expanded" else "Collapsed"))
        }

        caption.assertIsDisplayed()
        compose.onAllNodes(items, useUnmergedTree = true).assertCountEquals(0)
        button(false).performTouchInput { click() }
        caption.assertIsDisplayed()
        button(true)
        val cells = compose.onAllNodes(items, useUnmergedTree = true).fetchSemanticsNodes()
        assertEquals(125, cells.size)
        assertEquals((0 until 27).toSet(), cells.map { it.config[SemanticsProperties.CollectionItemInfo].rowIndex }.toSet())

        val axis = SemanticsProperties.HorizontalScrollAxisRange
        val port = compose.onNode(SemanticsMatcher.keyIsDefined(axis))
        fun position() = port.fetchSemanticsNode().config[axis].value()
        val start = position()
        val extent = port.fetchSemanticsNode().config[axis].maxValue()
        assertTrue("The original wide grid has a horizontal pan range", extent > 0f)
        port.performTouchInput { swipeLeft() }
        compose.waitUntil(5_000) { position() > start }

        val lastPerson = compose.onNode(hasText("vont") and hasAnyAncestor(hasTestTag("compiled-table-cell-root-36")),
            useUnmergedTree = true).performScrollTo().assertIsDisplayed()
        val layouts = mutableListOf<TextLayoutResult>()
        lastPerson.performSemanticsAction(SemanticsActions.GetTextLayoutResult) { assertTrue(it(layouts)) }
        lastPerson.performTouchInput { click(layouts.single().getBoundingBox(0).center) }
        compose.runOnIdle { assertEquals(listOf("vont"), opened.map { it.target }) }
        button(true).performClick()
        caption.assertIsDisplayed()
        button(false)
        compose.onAllNodes(items, useUnmergedTree = true).assertCountEquals(0)
    }
}
