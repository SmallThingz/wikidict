package app.smallthingz.dict

import java.time.LocalDate
import java.time.format.DateTimeFormatter

/** An acquisition scope is explicit in the published filename, never guessed from a language. */
internal fun dictionaryEdition(filename: String): String {
    val match = Regex("^([a-z0-9_-]+wiktionary)-([0-9]{8})-([0-9a-f]{64}|aliases|supplemental|thesaurus|citations|reconstruction|rhymes|sign-gloss)\\.wikblb(?:\\.xz)?$").matchEntire(filename) ?: return ""
    if (runCatching { LocalDate.parse(match.groupValues[2], DateTimeFormatter.BASIC_ISO_DATE) }.isFailure) return ""
    return match.groupValues[1] + "-" + match.groupValues[2]
}

internal fun validateDictionaryFilename(filename: String, kind: String, heading: String) {
    val edition = dictionaryEdition(filename)
    if (edition.isEmpty()) return
    val actual = filename.removePrefix("$edition-").removeSuffix(".xz").removeSuffix(".wikblb")
    val expected = when (kind) {
        "language" -> java.security.MessageDigest.getInstance("SHA-256").digest(heading.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
        "alias" -> "aliases"
        "sign_gloss" -> "sign-gloss"
        else -> kind
    }
    require(actual == expected) { "Dictionary filename does not match its compiled header" }
}
