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
        if (bytes.size >= 12 && bytes.decodeToString(0,4) == "DPR2") return release(bytes, out)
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

    // The pinned edition ZIPs use the Kaikki one-span DPR2 subset.
    private fun release(data: ByteArray, out: MutableList<Section>?) {
        val b = java.nio.ByteBuffer.wrap(data).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        b.position(4)
        fun byte() = b.get().toInt() and 255
        fun zeros(n: Int) = repeat(n) { require(byte() == 0) }
        fun field(): String {
            val size = b.int
            require(size in 0..minOf(b.remaining(), 32*1024*1024))
            val start = b.position()
            b.position(start + size)
            return data.decodeToString(start, start + size, throwOnInvalidSequence = true)
        }
        zeros(4)
        var budget = 1_000_000
        repeat(b.int.also { require(it in 1..budget) }) {
            require(byte() == 3 && budget-- > 0)
            val title = field()
            require(title.isNotEmpty())
            val lines = out?.let { mutableListOf<Line>() }
            repeat(b.int.also { require(it in 0..budget) }) {
                budget--
                val kind = byte()
                byte(); byte()
                require((kind == 0 || kind == 2 || kind == 3) && b.int == 1)
                zeros(3)
                val text = field()
                zeros(21)
                field(); field(); zeros(1)
                lines?.add(Line(if (kind == 0) 1 else kind, text))
            }
            if (lines != null) out.add(Section(title, lines))
        }
        zeros(20)
        require(!b.hasRemaining())
    }
}
