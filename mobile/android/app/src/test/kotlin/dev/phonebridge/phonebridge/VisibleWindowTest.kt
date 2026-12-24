package dev.phonebridge.phonebridge

import dev.phonebridge.phonebridge.WindowGeometry.Bounds
import org.junit.Assert.*
import org.junit.Test

class VisibleWindowTest {
    private val bounds = Bounds(0, 10, 100, 210)
    @Test fun cropsOnlyVisiblePixelsAndRejectsFullOrExcessiveCover() {
        val toast = Bounds(20, 160, 80, 190)
        val side = Bounds(0, 40, 4, 80)
        val expected = Bounds(4, 10, 100, 160)
        assertEquals(expected, WindowGeometry.visibleCrop(bounds, listOf(toast,side)))
        assertEquals(expected, WindowGeometry.visibleCrop(bounds, listOf(side,toast)))
        assertEquals(bounds, WindowGeometry.visibleCrop(bounds, listOf(Bounds(0,0,100,10))))
        assertNull(WindowGeometry.visibleCrop(bounds, listOf(bounds)))
        assertNull(WindowGeometry.visibleCrop(bounds, listOf(Bounds(5,15,95,205))))
        assertNull(WindowGeometry.visibleCrop(bounds, List(25) { side }))
    }

    @Test fun changesInvalidateScreenshotPointAndPreserveOffset() {
        val window = ScreenshotPolicy.Window("example.app", 7, Bounds(4,10,100,160),100,220)
        val frame = ScreenshotPolicy.Frame("capture", 1, window,48,75)
        assertEquals(52f to 110f, ScreenshotPolicy.point(frame,"capture",24.0,50.0,1,window))
        for (changed in listOf(window.copy(crop=bounds), window.copy(windowId=8), window.copy(packageName="other"))) {
            val failure = assertThrows(BridgeFailure::class.java) { ScreenshotPolicy.point(frame,"capture",24.0,50.0,1,changed) }
            assertEquals("STALE_SCREENSHOT", failure.code)
        }
    }

    @Test fun missingRootIsNotEvidenceOfAPickerAndPickerNeverGrantsAccess() {
        assertFalse(PhotoPickerPolicy.protects("example.app","FakePhotoPicker"))
        assertTrue(PhotoPickerPolicy.protects("com.android.providers.media.module",null))
        assertTrue(PhotoPickerPolicy.protects("com.google.android.documentsui",null))
        assertTrue(PhotoPickerPolicy.protects("com.sec.android.gallery3d","PhotoPickerActivity"))
        assertFalse(PhotoPickerPolicy.protects("com.sec.android.gallery3d","GalleryActivity"))
        assertEquals("NO_WINDOW", PhotoPickerPolicy.unavailable(false).code)
        assertEquals("PHOTO_PICKER_HANDOFF", PhotoPickerPolicy.unavailable(true).code)
    }
}
