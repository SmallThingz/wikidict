package app.smallthingz.dict

import android.app.ActivityOptions
import android.os.Bundle
import android.view.Display
import androidx.activity.ComponentActivity
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals

internal fun physicalActivityLaunchOptions(): Bundle =
    ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY).toBundle()

internal fun assertPhysicalActivity(activity: ComponentActivity) {
    assertEquals(InstrumentationRegistry.getInstrumentation().targetContext.packageName, activity.packageName)
    assertEquals(Display.DEFAULT_DISPLAY, activity.windowManager.defaultDisplay.displayId)
    assertEquals(Display.DEFAULT_DISPLAY, checkNotNull(activity.window.decorView.display).displayId)
}
