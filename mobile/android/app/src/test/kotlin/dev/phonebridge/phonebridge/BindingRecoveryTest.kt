package dev.phonebridge.phonebridge

import org.junit.Assert.*
import org.junit.Test

class BindingRecoveryTest {
    @Test fun upgradeGapHasDeadlineAndRebindResetsIt() {
        val b = BindingRecovery()
        assertEquals("reconnecting", b.state(true, false, 100))
        assertEquals("reconnecting", b.state(true, false, 8099))
        assertEquals("stalled", b.state(true, false, 8100))
        assertEquals("stalled", b.state(true, false, 600000))
        assertEquals("ready", b.state(true, true, 600001))
        assertEquals("reconnecting", b.state(true, false, 600002))
        assertEquals("disabled", b.state(false, false, 600003))
        assertEquals("disabled", b.state(false, true, 600004))
    }

    @Test fun missedProbeAfterSleepAndBinderRecovery() {
        val b = BindingRecovery()
        assertFalse(b.stale(false, 5))
        assertFalse(b.stale(true, 6000))
        assertFalse(b.stale(false, 6001))
        assertFalse(b.stale(false, 14000))
        assertTrue(b.stale(false, 14001))
        assertFalse(b.stale(true, 20000))
        assertFalse(b.stale(false, 21000))
        assertTrue(b.stale(false, 900000))
    }

    @Test fun noStandbyAfterOwnerStopRevocationOrBackgrounding() {
        for (bits in 0..15) {
            assertEquals(bits == 15, BindingRecovery.standby(bits and 1 != 0, bits and 2 != 0,
                bits and 4 != 0, bits and 8 != 0))
        }
    }

    @Test fun independentRelayRetryNeverWaitsForLanBackoff() {
        assertEquals(listOf(2000L, 4000L, 8000L, 8000L, 8000L), (0..4).map { BindingRecovery.delay(true, it) })
        assertEquals(30000L, BindingRecovery.delay(false, 10))
    }
}
