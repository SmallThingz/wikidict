package app.smallthingz.dict

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class LegacyEmbeddedMediaTextTest {
    private val audio = Media("Tone.ogg", "audio", "Tone.ogg")
    private val owner = "wikidict-media wikidict-media-file-546f6e652e6f6767"
    private val placeholder = Span("link", "Tone.ogg", "File:Tone.ogg", classes = owner)

    @Test fun separatelyRenderedCatalogPlayerConsumesOnlyTheBareFilename() {
        val owners = MediaOwners(listOf(audio))
        val prefix = Span("text", "Listen: ")
        val caption = placeholder.copy(text = "speaker from Rome")
        val spans = listOf(prefix, placeholder.copy(trail = ", ", bold = true), caption)
        assertEquals(listOf(EmbeddedMediaControl(audio, null, null)), owners.embeddedControls(spans))
        val projected = owners.textAlongsideControls(spans)
        assertSame(prefix, projected.first())
        val projectedLink = projected[1]
        assertEquals(spans[1].withoutClassToken("wikidict-media"), projectedLink)
        assertEquals("link", projectedLink.kind)
        assertEquals("File:Tone.ogg", projectedLink.target)
        assertEquals(", ", projectedLink.trail)
        val punctuated = placeholder.copy(trail = "!")
        assertEquals(punctuated.withoutClassToken("wikidict-media"),
            owners.textAlongsideControls(listOf(punctuated)).single())
        assertEquals(caption.withoutClassToken("wikidict-media"), projected[2])
        assertTrue(owners.textAlongsideControls(listOf(placeholder)).isEmpty())
        assertEquals("File:Tone.ogg", spans[1].target)
    }

    @Test fun ordinaryAndUnresolvedFileLinksRetainTheirTextAndTargets() {
        val ordinary = placeholder.copy(classes = "")
        val unbound = placeholder.copy(classes = "wikidict-media wikidict-media-file-00")
        val fragment = placeholder.copy(targetFragment = "details")
        val namedLink = placeholder.copy(tooltip = "Source recording")
        val wrongType = MediaOwners(listOf(audio.copy(kind = "image")))
        val owners = MediaOwners(listOf(audio))
        assertSame(ordinary, owners.textAlongsideControls(listOf(ordinary)).single())
        for (link in listOf(unbound, fragment, namedLink)) {
            assertEquals(link.withoutClassToken("wikidict-media"), owners.textAlongsideControls(listOf(link)).single())
        }
        assertEquals(placeholder.withoutClassToken("wikidict-media"),
            wrongType.textAlongsideControls(listOf(placeholder)).single())
    }

    @Test fun explicitAudioControlRetainsItsExistingTextProjection() {
        val explicit = placeholder.copy(audioControl = AudioControl())
        val owners = MediaOwners(listOf(audio))
        assertEquals(listOf(EmbeddedMediaControl(audio, 0, explicit.audioControl)), owners.embeddedControls(listOf(explicit)))
        assertEquals(explicit.withoutClassToken("wikidict-media"), owners.textAlongsideControls(listOf(explicit)).single())
    }
}
