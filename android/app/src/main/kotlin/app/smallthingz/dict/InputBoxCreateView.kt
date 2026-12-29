package app.smallthingz.dict

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.dp

/** The compiled owner supplies a GET editor action; the reader never creates a page itself. */
@Composable
internal fun InputBoxCreateView(control: InputBoxCreate, modifier: Modifier = Modifier) {
    val edition = LocalEntryEdition.current
    val uri = LocalUriHandler.current
    var title by rememberSaveable(edition, control) { mutableStateOf("") }
    val bound = control.matchesEdition(edition)
    val editor = if (bound) control.editorUrl(edition, title) else null
    val submit = { if (bound) control.editorUrl(edition, title)?.let(uri::openUri); Unit }
    val typography = MaterialTheme.typography.bodyLarge
    val density = LocalDensity.current
    val measure = rememberTextMeasurer()
    val advance = measure.measure(AnnotatedString("0"), style = typography).size.width
    // Retain the source character preference; actual parent constraints cap it on narrow screens.
    val preferred = with(density) { (advance * control.sizeChars).toDp() } + 32.dp
    val backgroundSource = control.background?.lowercase()
    val background = canonicalColorArgb(backgroundSource)?.let(::Color)
    val foreground = authoredSpanForegroundArgb(null, backgroundSource)?.let(::Color)
        ?: MaterialTheme.colorScheme.onSurface
    val fieldStyle = typography.copy(textDirection = when (control.direction) {
        "ltr" -> TextDirection.Ltr
        "rtl" -> TextDirection.Rtl
        else -> TextDirection.Content
    })
    Column(modifier.widthIn(max = preferred)
        .then(if (background == null) Modifier else Modifier.background(background).padding(8.dp))
        .testTag("compiled-page-creation-form"), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedTextField(value = title, onValueChange = { title = it }, singleLine = true,
            enabled = bound, textStyle = fieldStyle,
            modifier = Modifier.width(preferred).testTag("compiled-page-creation-title")
                .semantics { contentDescription = control.titleLabel ?: control.buttonLabel },
            placeholder = control.placeholder?.let { value -> { Text(value) } },
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Go),
            keyboardActions = KeyboardActions(onGo = { submit() }),
            colors = OutlinedTextFieldDefaults.colors(
                focusedTextColor = foreground, unfocusedTextColor = foreground,
                focusedContainerColor = background ?: MaterialTheme.colorScheme.surface,
                unfocusedContainerColor = background ?: MaterialTheme.colorScheme.surface))
        Button(onClick = submit, enabled = editor != null,
            modifier = Modifier.testTag("compiled-page-creation-submit")) {
            Text(control.buttonLabel)
        }
    }
}
