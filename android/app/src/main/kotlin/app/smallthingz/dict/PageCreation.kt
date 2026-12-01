package app.smallthingz.dict

import java.net.URLEncoder

/** A source InputBox whose submit action opens the edition's editor. */
data class InputBoxCreate(
    val actionUrl: String,
    val buttonLabel: String,
    val sizeChars: Int,
    val titleLabel: String? = null,
    val placeholder: String? = null,
    val background: String? = null,
    val required: Boolean,
    val direction: String? = null,
) {
    init {
        require(actionUrl.length <= 2048 && sourceScript.matches(actionUrl)) { "Invalid page creation action" }
        require(validLabel(buttonLabel) && sizeChars in 1..256) { "Invalid page creation button or title size" }
        require(titleLabel == null || validLabel(titleLabel)) { "Invalid page creation title label" }
        require(placeholder == null || validLabel(placeholder, allowEmpty = true)) { "Invalid page creation placeholder" }
        require(background == null || rgb.matches(background)) { "Invalid page creation background" }
        require(direction == null || direction in directions) { "Invalid page creation direction" }
    }

    internal fun matchesEdition(edition: String): Boolean {
        val wiki = if (editionName.matches(edition)) {
            val language = edition.removeSuffix("wiktionary").replace('_', '-')
            "https://$language.wiktionary.org/"
        } else {
            sourceWiki(edition) ?: return false
        }
        return actionUrl == "${wiki}w/index.php"
    }

    fun editorUrl(edition: String, title: String): String? {
        if (!matchesEdition(edition) || (required && title.isEmpty())) return null
        return "$actionUrl?action=edit&title=${encode(title)}&create=${encode(buttonLabel)}"
    }

    private companion object {
        val sourceScript = Regex("""https://[a-z0-9]+(?:-[a-z0-9]+)*\.wiktionary\.org/w/index\.php""")
        val editionName = Regex("""[a-z0-9]+(?:[-_][a-z0-9]+)*wiktionary""")
        val rgb = Regex("#[a-fA-F0-9]{6}")
        val directions = setOf("ltr", "rtl", "auto")

        fun validLabel(value: String, allowEmpty: Boolean = false): Boolean =
            (allowEmpty || value.isNotEmpty()) && value.length <= 512 && value.toByteArray(Charsets.UTF_8).size <= 512 &&
                value.none { it.code < 32 || it.code == 127 || it == '<' || it == '>' }

        fun encode(value: String): String = URLEncoder.encode(value, "UTF-8")
    }
}
