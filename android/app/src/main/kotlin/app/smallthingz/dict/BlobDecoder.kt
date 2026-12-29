package app.smallthingz.dict

import androidx.annotation.Keep
import com.google.gson.JsonParser

data class Link(val start: Int, val end: Int, val target: String)
data class Line(val tag: Int, val text: String, val links: List<Link> = emptyList())
data class Section(val title: String, val lines: List<Line>)
internal fun learningKey(title: String, language: String?): String {
    val encoder = java.util.Base64.getEncoder()
    return encoder.encodeToString(title.toByteArray()) + "." + encoder.encodeToString(language.orEmpty().toByteArray())
}

data class Entry(val origin: WordHit, val sections: List<Section>) {
    val key = learningKey(origin.title, origin.language)
    val clue get() = sections.firstNotNullOfOrNull { section -> section.lines.firstOrNull { it.tag == 2 }?.text }.orEmpty()
}

@Keep
object BlobDecoder {
    init { System.loadLibrary("wdarticle") }
    @JvmStatic private external fun renderNative(bytes: ByteArray): ByteArray?
    @JvmStatic external fun mergeNative(bytes: ByteArray): ByteArray?
    @JvmStatic external fun assembleNative(folder: String): Boolean
    @JvmStatic external fun reselect(folder: String, existing: String, oldMask: Int, newMask: Int): Boolean
    @JvmStatic external fun sectionMask(existing: String): Int

    fun validate(bytes: ByteArray) {
        require(renderNative(bytes) != null) { "Invalid WikiBlob entry" }
    }

    fun decode(bytes: ByteArray, hit: WordHit): Entry {
        val rendered = requireNotNull(renderNative(bytes)) { "Invalid WikiBlob entry" }
        val sections = mutableListOf<Section>()
        var lines = mutableListOf<Line>()
        for (node in JsonParser.parseString(rendered.decodeToString()).asJsonArray) {
            val section = node.asJsonObject
            if (section["level"].asInt == 3) {
                lines = mutableListOf()
                sections.add(Section(section["title"].asString, lines))
            } else require(section["level"].asInt == 4 && sections.isNotEmpty())
            for (element in section.getAsJsonArray("blocks")) {
                val block = element.asJsonObject
                val text = StringBuilder()
                val links = mutableListOf<Link>()
                for (part in block.getAsJsonArray("spans")) {
                    val span = part.asJsonObject
                    val start = text.length
                    text.append(span["text"].asString)
                    span["target"]?.asString?.let { links.add(Link(start, text.length, it)) }
                }
                lines.add(Line(block["tag"].asInt, text.toString(), links))
            }
        }
        require(sections.isNotEmpty())
        return Entry(hit, sections)
    }
}
