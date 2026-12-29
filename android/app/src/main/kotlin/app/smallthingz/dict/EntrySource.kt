package app.smallthingz.dict

internal fun sourceLabel(edition: String): String {
    val host = sourceWiki(edition)?.let { java.net.URI(it).host } ?: return "Unknown source"
    val date = edition.substringAfterLast('-')
    return "$host · ${date.take(4)}-${date.substring(4,6)}-${date.takeLast(2)}"
}

internal fun sourceWiki(edition: String): String? {
    if (dictionaryEdition("$edition-aliases.wikblb") != edition || edition.isEmpty()) return null
    val language = edition.substringBeforeLast('-').removeSuffix("wiktionary").replace('_','-')
    return "https://$language.wiktionary.org/"
}
