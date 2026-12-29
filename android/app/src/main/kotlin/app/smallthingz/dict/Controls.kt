package app.smallthingz.dict

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import smallthingz.ui.components.NativeMaterialSwitchPalette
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
    Row(modifier.clip(RoundedCornerShape(18.dp)).background(MaterialTheme.colorScheme.surfaceContainerLow).padding(4.dp).selectableGroup()) {
        values.forEach { value ->
            val fill by animateColorAsState(if (value == selected) MaterialTheme.colorScheme.surfaceContainerHigh else Color.Transparent, label = "segment")
            Box(Modifier.weight(1f).heightIn(min = 44.dp).clip(RoundedCornerShape(14.dp)).background(fill)
                .selectable(value == selected, role = Role.RadioButton, onClick = { onSelect(value) }).padding(horizontal = 3.dp, vertical = 10.dp), contentAlignment = Alignment.Center) {
                Text(label(value), style = MaterialTheme.typography.labelLarge, color = if (value == selected) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
fun ReaderSwitch(checked: Boolean, label: String, onChange: (Boolean) -> Unit) {
    val palette = with(MaterialTheme.colorScheme) {
        NativeMaterialSwitchPalette(
            surface = surface.toArgb(),
            onSurface = onSurface.toArgb(),
            primary = primary.toArgb(),
            onPrimary = onPrimary.toArgb(),
            outline = outline.toArgb(),
            surfaceContainerHighest = surfaceContainerHighest.toArgb(),
        )
    }
    // The retained view paints the switch. Compose owns its single accessible action.
    Box(
        Modifier.size(52.dp, 48.dp)
            .toggleable(checked, role = Role.Switch, onValueChange = onChange)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        AndroidView(
            factory = { NativeMaterialSwitchView(it, palette, initialChecked = checked) },
            modifier = Modifier.size(52.dp, 32.dp),
            update = {
                it.setPalette(palette)
                it.setState(checked, enabled = true)
            },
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
        Slider(value = position, onValueChange = { position = it }, onValueChangeFinished = { onCommit(scale.value(position)) },
            steps = if (scale.logarithmic) 0 else scale.max - scale.min - 1,
            modifier = Modifier.fillMaxWidth().semantics { contentDescription = label; stateDescription = format(shown) })
    }
}
