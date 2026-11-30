package app.smallthingz.dict

/** Reader mode chooses only the authored screen channel. Print remains source metadata.
 * Presence is independent of RGB: a present zero is opaque black, never absence. */
internal fun nativeCellBackground(cell: Cell, darkTheme: Boolean): String? {
    val dark = cell.style?.backgroundAlternates?.dark
    return if (darkTheme && dark != null) "#" + dark.toString(16).padStart(6, '0')
        else cell.background
}

/** A decorative feature substitution cannot replace authored mode-specific cell paint. */
internal fun nativeHasCellBackgroundAlternates(table: Table): Boolean {
    var found = false
    PresentationSpanVisitor { _, _ -> }.apply {
        onTable = { value, _, _ ->
            if (value.rows.any { row -> row.any { it.style?.backgroundAlternates != null } }) found = true
        }
    }.table(table)
    return found
}
