package app.smallthingz.dict

/** Reader metadata and mapped indexes are published together, never mixed across revisions. */
internal data class LibraryIndexSnapshot<I : Any>(
    val dictionaries: List<DictionaryInfo>,
    val indexes: Map<String, I>
)

/** The caller owns the immutable ordered dictionary list from the database query. */
internal fun <I : Any> libraryIndexSnapshot(
    values: List<DictionaryInfo>, previous: Map<String, I>, open: (String) -> I?
): LibraryIndexSnapshot<I> = LibraryIndexSnapshot(values, buildMap {
    for (dictionary in values) {
        val id = dictionary.id
        (previous[id] ?: open(id))?.let { put(id, it) }
    }
})
