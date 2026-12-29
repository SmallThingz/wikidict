package app.smallthingz.dict

/** Only direct, unnumbered quotation children of a compiled root definition own a bullet. */
internal class DefinitionQuotationMarkers(entry: Entry) {
    private val occurrences: Map<String, Block>

    init {
        val keys = mutableSetOf<String>()
        for (lexeme in entry.organization?.lexemes.orEmpty()) {
            val blocks = entry.sections[lexeme.section].blocks
            for (sense in lexeme.definitions) {
                if (sense.quotations.isEmpty() || sense.parent != null || sense.blockPath.isNotEmpty()) continue
                val owner = blocks[sense.block]
                if (owner.kind != "definition" || owner.listPath != "#" || owner.depth != 1) continue
                val direct = sense.quotations.filterIndexed { at, _ -> sense.quotationPaths.getOrNull(at).isNullOrEmpty() }.toSet()
                for (index in sense.block + 1 until blocks.size) {
                    val child = blocks[index]
                    if (child.depth != 2) break
                    if (child.kind == "example" && child.listPath == "#:") continue
                    if (child.kind != "quotation" || child.listPath != "#*") break
                    if (child.number.isEmpty() && index in direct) keys += "block-${lexeme.section}-$index"
                }
            }
        }
        // Reading rows may compact spans. Bind the actual projected block at that address.
        occurrences = if (keys.isEmpty()) emptyMap() else buildMap {
            for (row in entry.readingRows) {
                val block = row.block ?: continue
                if (row.key in keys) put(row.key, block)
            }
        }
    }

    fun prefix(block: Block, path: String?): String =
        if (path != null && occurrences[path] === block) "• " else blockPrefix(block)
}
