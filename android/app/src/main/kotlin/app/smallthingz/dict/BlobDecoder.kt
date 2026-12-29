package app.smallthingz.dict

data class Line(val tag: Int, val text: String)
data class Section(val title: String, val lines: List<Line>)
data class Entry(val origin: WordHit, val sections: List<Section>) {
    val key get() = origin.key
    val clue get() = sections.firstNotNullOfOrNull { section -> section.lines.firstOrNull { it.tag == 2 }?.text }.orEmpty()
}

/** Validate imports without retaining the presentation or allocating a tree per title. */
object BlobDecoder {
    fun validate(bytes: ByteArray) = parse(bytes, null)
    fun decode(bytes: ByteArray, hit: WordHit): Entry {
        val sections = mutableListOf<Section>()
        parse(bytes, sections)
        return Entry(hit, sections)
    }

    private fun parse(bytes: ByteArray, out: MutableList<Section>?) {
        require(bytes.size > 4 && bytes.decodeToString(0, 4) == "KAI1") { "Expected a Kaikki WikiBlob" }
        var p = 4
        var budget = 1_000_000
        fun field(): String {
            val start = p
            while (p < bytes.size && bytes[p].toInt() != 0) p++
            require(p < bytes.size && p - start <= 32 * 1024 * 1024)
            return bytes.decodeToString(start, p++, throwOnInvalidSequence = true)
        }
        while (p < bytes.size) {
            val heading = field()
            require(heading.isNotEmpty() && budget-- > 0)
            val lines = out?.let { mutableListOf<Line>() }
            while (true) {
                require(p < bytes.size)
                val tag = bytes[p++].toInt()
                if (tag == 0) break
                require(tag in 1..8 && budget-- > 0)
                val text = field()
                lines?.add(Line(tag, text))
            }
            if (lines != null) out.add(Section(heading, lines))
        }
    }
}
