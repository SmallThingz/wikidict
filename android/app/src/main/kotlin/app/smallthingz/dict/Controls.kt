package app.smallthingz.dict

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import smallthingz.ui.components.NativeMaterialButtonView
import smallthingz.ui.components.NativeUiAppearance
import smallthingz.ui.components.NativeSlider
import smallthingz.ui.components.NativeSliderValueMode
import smallthingz.ui.components.NativeToggleRow
import smallthingz.ui.unit.Density
import smallthingz.ui.text.font.createFontFamilyResolver
import smallthingz.ui.components.NativeChoice
import smallthingz.ui.components.NativeSegmentedControl
import smallthingz.ui.components.NativeMaterialSwitchView

@Composable
fun DockButton(icon: ImageVector, label: String, selected: Boolean, selectedActionLabel: String? = null, onClick: () -> Unit) {
    val color by animateColorAsState(if (selected) MaterialTheme.colorScheme.onPrimaryContainer else MaterialTheme.colorScheme.onSurfaceVariant, label = "dock ink")
    val fill by animateColorAsState(if (selected) MaterialTheme.colorScheme.primaryContainer else Color.Transparent, label = "dock fill")
    Box(Modifier.size(56.dp, 48.dp).clip(RoundedCornerShape(18.dp)).background(fill)
        .then(if (selected && selectedActionLabel != null) {
            // A selected tab normally omits ACTION_CLICK; this item has a real action.
            Modifier.clickable(role = Role.Button, onClickLabel = selectedActionLabel, onClick = onClick)
        } else Modifier.selectable(selected = selected, role = Role.Tab, onClick = onClick))
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        Icon(icon, null, tint = color, modifier = Modifier.size(22.dp))
    }
}

@Composable
fun <T> Segments(values: List<T>, selected: T, label: (T) -> String, onSelect: (T) -> Unit, modifier: Modifier = Modifier) {
    val palette = LocalPalette.current.pageControls
    val options = values.mapIndexed { i, value -> NativeChoice(i.toString(), label(value)) }
    AndroidView(
        modifier = modifier.fillMaxWidth(),
        factory = { NativeSegmentedControl(it, palette) },
        onReset = null, onRelease = { it.close() },
        update = { control ->
            control.onSelectionRequest = { id -> onSelect(values[id.toInt()]); true }
            control.bind(options, values.indexOf(selected).toString(), palette)
        },
    )
}

@Composable
internal fun ReaderButton(label: String, filled: Boolean = false, enabled: Boolean = true, onClick: () -> Unit) {
    val palette = LocalPalette.current.buttonPalette
    val buttons = NativeUiAppearance.Default.buttons
    val recipe = if (filled) buttons.filled else buttons.text
    key(recipe) {
        AndroidView(
            factory = { NativeMaterialButtonView(it, recipe, Density(it), createFontFamilyResolver(it), onClick = onClick) },
            onReset = null, onRelease = { it.close() },
            update = { it.bind(label, enabled, palette, onClick = onClick) },
        )
    }
}

@Composable
internal fun TogglePreference(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    val palette = LocalPalette.current
    val action by rememberUpdatedState(onChange)
    val size = MaterialTheme.typography.bodyMedium.fontSize.value
    key(label, palette) {
        AndroidView(
            modifier = Modifier.fillMaxWidth(),
            factory = { context ->
                val title = android.widget.TextView(context).apply {
                    text = label
                    textSize = size
                    setTextColor(palette.onSurface)
                }
                NativeToggleRow(context, title, null,
                    NativeMaterialSwitchView(context, palette.switchPalette, initialChecked = checked)) { action(it) }
            },
            onReset = null, onRelease = { it.close() },
            update = { it.bindToggle(checked, true, palette) },
        )
    }
}

/** Keep dragging local; persist/trim only after release or an accessibility step. */
@Composable
fun ReaderSlider(label: String, value: Int, scale: SliderScale, format: (Int) -> String = { "$it" }, onCommit: (Int) -> Unit) {
    var position by remember(value, scale) { mutableFloatStateOf(scale.position(value)) }
    val shown = scale.value(position)
    Column {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
            Text(format(shown), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
        }
        val palette = LocalPalette.current.settingsControls
        AndroidView(
            modifier = Modifier.fillMaxWidth(),
            factory = { NativeSlider(it, palette, valueMode = NativeSliderValueMode.CONTINUOUS).apply { max = 1 } },
            update = { slider ->
                slider.applyPalette(palette)
                slider.contentDescription = label
                slider.stateDescription = format(shown)
                if (!slider.isUserInteractionActive) slider.bindContinuousValue(position)
                slider.onContinuousValueChanged = { position = it }
                slider.onContinuousValueCommitted = { onCommit(scale.value(it)) }
                slider.onContinuousInteractionFinished = { _, cancelled ->
                    if (cancelled) position = scale.position(value)
                }
            },
        )
    }
}
