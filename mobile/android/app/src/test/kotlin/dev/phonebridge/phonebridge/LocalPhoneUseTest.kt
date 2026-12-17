package dev.phonebridge.phonebridge

import android.view.InputDevice
import android.view.accessibility.AccessibilityEvent.*
import org.junit.Assert.*
import org.junit.Test

class LocalPhoneUseTest {
    private var now = 100L
    private val use = LocalPhoneUse({ now })
    private val manager = ControlLeaseManager({ now }, localUseActive = { use.active })
    private val a = java.util.UUID(0, 1).toString()
    private val b = java.util.UUID(0, 2).toString()
    private fun request(id: String) = manager.request("pc", 1, "PC", id, true, true) { _, _ -> true }
    private fun advance(settled: Boolean) = manager.advance(settled) { _, _ -> true }

    @Test fun heldFingerAndSecondTouchDelayFifoAndBlockLegacyInput() {
        use.begin(LocalPhoneUse.Touch.ACTIVITY)
        assertEquals("queued", request(a).state)
        assertEquals(2, request(b).position)
        assertEquals("CONTROL_BUSY", assertThrows(BridgeFailure::class.java) {
            manager.authorize("pc", 1, "PC", null)
        }.code)
        now += 20_000
        assertFalse(advance(true))
        use.end(LocalPhoneUse.Touch.ACTIVITY)
        now += 9_999
        use.begin(LocalPhoneUse.Touch.ACTIVITY)
        use.end(LocalPhoneUse.Touch.ACTIVITY)
        now += 9_999
        assertFalse(advance(true))
        now++
        assertTrue(advance(true))
        assertEquals(a, manager.lease!!.controlId)
    }

    @Test fun interruptedOwnerKeepsItsTurnButCannotReuseItsPreviousEpochOrTargets() {
        request(a)
        val old = manager.lease!!
        request(b)
        use.begin(LocalPhoneUse.Touch.ACTIVITY)
        use.end(LocalPhoneUse.Touch.ACTIVITY)
        manager.suspendForLocalUse()
        assertFalse(manager.valid(old))
        assertEquals("queued", manager.status("pc", 1, a).state)
        assertEquals(1, manager.status("pc", 1, b).position)
        assertEquals("CONTROL_QUEUED", assertThrows(BridgeFailure::class.java) {
            manager.authorize("pc", 1, "PC", a)
        }.code)
        assertEquals("CONTROL_QUEUED", assertThrows(BridgeFailure::class.java) { manager.renew("pc", 1, a) }.code)
        now += 10_000
        assertFalse(advance(false))
        assertTrue(advance(true))
        val resumed = manager.lease!!
        assertEquals(a, resumed.controlId)
        assertTrue(resumed.needsObservation)
        assertFalse(manager.valid(old))
        assertEquals("OBSERVATION_REQUIRED", assertThrows(BridgeFailure::class.java) { LocalPhoneUse.requireFreshTarget("tap") }.code)
        LocalPhoneUse.requireFreshTarget("state")
        manager.release("pc", 1, a)
        assertTrue(advance(true))
        assertEquals(b, manager.lease!!.controlId)
    }

    @Test fun cancelledPausedOwnerDoesNotReturnLaterOrConsumeAQueueSlot() {
        request(a)
        repeat(64) { request(java.util.UUID(1, it.toLong()).toString()) }
        use.begin(LocalPhoneUse.Touch.ACTIVITY)
        use.end(LocalPhoneUse.Touch.ACTIVITY)
        manager.suspendForLocalUse()
        assertEquals(64, manager.waitingCount)
        assertEquals(65, manager.pendingTaskCount)
        assertEquals("cancelled", manager.release("pc", 1, a).state)
        now += 10_000
        advance(true)
        assertEquals(java.util.UUID(1, 0).toString(), manager.lease!!.controlId)
    }

    @Test fun carouselAndTextUpdatesCannotSuspendOrKeepAControllerWaiting() {
        assertEquals("active", request(a).state)
        val owner = manager.lease!!
        val updates = listOf(TYPE_VIEW_SCROLLED, TYPE_VIEW_TEXT_CHANGED, TYPE_VIEW_CLICKED,
            TYPE_VIEW_LONG_CLICKED, TYPE_VIEW_CONTEXT_CLICKED, TYPE_WINDOW_CONTENT_CHANGED, TYPE_VIEW_FOCUSED)
        repeat(18) {
            now += 2_000
            for (event in updates) assertFalse(use.accessibilityEvent(event, now))
            assertFalse(use.active)
            assertTrue(manager.valid(owner))
        }
        assertTrue(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_START, now))
        manager.suspendForLocalUse()
        now += 15_000
        assertFalse(advance(true))
        assertTrue(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_END, now))
        repeat(10) {
            now += 1_000
            assertFalse(use.accessibilityEvent(TYPE_VIEW_SCROLLED, now))
            assertFalse(use.accessibilityEvent(TYPE_VIEW_TEXT_CHANGED, now))
            assertEquals(it == 9, advance(true))
        }
        assertTrue(manager.lease!!.needsObservation)
    }

    @Test fun remoteTouchDoesNotPauseAndFollowingFingerIsNeverDebounced() {
        use.beginRemoteGesture(now)
        assertFalse(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_START, now))
        now += 200
        use.endRemoteGesture()
        assertFalse(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_END, now))
        assertFalse(use.active)
        now++
        assertTrue(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_START, now))
        now += 15_000
        assertTrue(use.active)
        assertTrue(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_END, now))
        now += 10_000
        assertFalse(use.active)
    }

    @Test fun onlyHardwareTouchscreenDownCountsAndDoesNotLatch() {
        val screen = InputDevice.SOURCE_TOUCHSCREEN
        assertFalse(LocalPhoneUse.hardwareTouch(InputDevice.SOURCE_MOUSE, 2, false))
        assertFalse(LocalPhoneUse.hardwareTouch(screen, -1, true))
        assertFalse(LocalPhoneUse.hardwareTouch(screen, 0, false))
        assertFalse(LocalPhoneUse.hardwareTouch(screen, 4, null))
        assertFalse(LocalPhoneUse.hardwareTouch(screen, 4, true))
        assertTrue(LocalPhoneUse.hardwareTouch(screen, 4, false))
        use.touchDown()
        now += 9_999
        assertTrue(use.active)
        now++
        assertFalse(use.active)
    }

    @Test fun delayedRemoteFeedbackAndCancellationAloneDontPause() {
        use.beginRemoteGesture(now)
        now += 80
        use.endRemoteGesture()
        now += 900
        assertFalse(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_START, now - 950))
        assertFalse(use.accessibilityEvent(TYPE_TOUCH_INTERACTION_END, now - 900))
        assertFalse(use.active)
        use.beginRemoteGesture(now)
        use.endRemoteGesture()
        assertFalse(use.active)
    }
}
