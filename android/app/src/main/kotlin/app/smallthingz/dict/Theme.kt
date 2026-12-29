package app.smallthingz.dict

import android.app.Activity
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowCompat

import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import smallthingz.ui.components.NativeColorScheme
import smallthingz.ui.components.NativeForeground
import smallthingz.ui.components.NativeUiAppearance
import smallthingz.ui.text.NativeTypographyRole

internal val LocalPalette = staticCompositionLocalOf<NativeColorScheme> { error("Missing DictTheme") }

@Composable
internal fun Modifier.panel(): Modifier {
    val palette = LocalPalette.current
    val paint = remember(palette) { NativeForeground.foregroundBackground(palette.pageControls) }
    return drawBehind {
        paint.setBounds(0, 0, size.width.toInt(), size.height.toInt())
        drawIntoCanvas { paint.draw(it.nativeCanvas) }
    }
}

private fun NativeTypographyRole.compose() = with(style) {
    TextStyle(fontFamily = FontFamily.Default, fontSize = fontSizeSp.sp, lineHeight = lineHeightSp.sp,
        letterSpacing = letterSpacingSp.sp, fontWeight = FontWeight(fontWeight))
}

private val Type = Typography(
    displayLarge = NativeTypographyRole.DISPLAY_LARGE.compose(),
    displayMedium = NativeTypographyRole.DISPLAY_MEDIUM.compose(),
    displaySmall = NativeTypographyRole.DISPLAY_SMALL.compose(),
    headlineLarge = NativeTypographyRole.HEADLINE_LARGE.compose(),
    headlineMedium = NativeTypographyRole.HEADLINE_MEDIUM.compose(),
    headlineSmall = NativeTypographyRole.HEADLINE_SMALL.compose(),
    titleLarge = NativeTypographyRole.TITLE_LARGE.compose(),
    titleMedium = NativeTypographyRole.TITLE_MEDIUM.compose(),
    titleSmall = NativeTypographyRole.TITLE_SMALL.compose(),
    bodyLarge = NativeTypographyRole.BODY_LARGE.compose(),
    bodyMedium = NativeTypographyRole.BODY_MEDIUM.compose(),
    bodySmall = NativeTypographyRole.BODY_SMALL.compose(),
    labelLarge = NativeTypographyRole.LABEL_LARGE.compose(),
    labelMedium = NativeTypographyRole.LABEL_MEDIUM.compose(),
    labelSmall = NativeTypographyRole.LABEL_SMALL.compose(),
)

private fun NativeColorScheme.compose() = lightColorScheme(
    primary = Color(primary),
    onPrimary = Color(onPrimary),
    primaryContainer = Color(primaryContainer),
    onPrimaryContainer = Color(onPrimaryContainer),
    inversePrimary = Color(inversePrimary),
    secondary = Color(secondary),
    onSecondary = Color(onSecondary),
    secondaryContainer = Color(secondaryContainer),
    onSecondaryContainer = Color(onSecondaryContainer),
    tertiary = Color(tertiary),
    onTertiary = Color(onTertiary),
    tertiaryContainer = Color(tertiaryContainer),
    onTertiaryContainer = Color(onTertiaryContainer),
    background = Color(background),
    onBackground = Color(onBackground),
    surface = Color(surface),
    onSurface = Color(onSurface),
    surfaceVariant = Color(surfaceVariant),
    onSurfaceVariant = Color(onSurfaceVariant),
    surfaceTint = Color(surfaceTint),
    inverseSurface = Color(inverseSurface),
    inverseOnSurface = Color(inverseOnSurface),
    error = Color(error),
    onError = Color(onError),
    errorContainer = Color(errorContainer),
    onErrorContainer = Color(onErrorContainer),
    outline = Color(outline),
    outlineVariant = Color(outlineVariant),
    scrim = Color(scrim),
    surfaceBright = Color(surfaceBright),
    surfaceDim = Color(surfaceDim),
    surfaceContainer = Color(surfaceContainer),
    surfaceContainerHigh = Color(surfaceContainerHigh),
    surfaceContainerHighest = Color(surfaceContainerHighest),
    surfaceContainerLow = Color(surfaceContainerLow),
    surfaceContainerLowest = Color(surfaceContainerLowest),
)

internal val LocalReaderDarkTheme = staticCompositionLocalOf { false }

@Composable
fun DictTheme(mode: String, content: @Composable () -> Unit) {
    val dark = when (mode) { "dark" -> true; "light" -> false; else -> isSystemInDarkTheme() }
    val view = LocalView.current
    val context = LocalContext.current
    val palette = remember(context, LocalConfiguration.current, dark) {
        NativeUiAppearance.Default.resolveColorScheme(context, dark)
    }
    val scheme = remember(palette) { palette.compose() }
    DisposableEffect(view, palette) {
        val previous = view.background
        view.background = NativeUiAppearance.Default.backdrops.pageBackground(palette)
        onDispose { view.background = previous }
    }
    LaunchedEffect(view, dark) {
        (view.context as? Activity)?.window?.let { window ->
            WindowCompat.getInsetsController(window, view).apply {
                isAppearanceLightStatusBars = !dark
                isAppearanceLightNavigationBars = !dark
            }
        }
    }
    CompositionLocalProvider(LocalPalette provides palette, LocalReaderDarkTheme provides dark) {
        MaterialTheme(colorScheme = scheme, typography = Type, content = content)
    }
}
