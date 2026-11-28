package dev.phonebridge.phonebridge

import org.junit.Assert.assertEquals
import org.junit.Test

class ControlIndicatorPolicyTest {
    @Test fun cyberIsTheDefaultAndUnknownValuesFallBack() {
        assertEquals("cyber", ControlIndicatorPolicy.normalize(null))
        assertEquals("cyber", ControlIndicatorPolicy.normalize("rainbow"))
        assertEquals("blue", ControlIndicatorPolicy.normalize("blue"))
        assertEquals("off", ControlIndicatorPolicy.normalize("off"))
    }

    @Test fun sweepCompletesOneTurnEveryFourSeconds() {
        assertEquals(0f, ControlIndicatorPolicy.sweepDegrees(0), 0.001f)
        assertEquals(90f, ControlIndicatorPolicy.sweepDegrees(1000), 0.001f)
        assertEquals(0f, ControlIndicatorPolicy.sweepDegrees(4000), 0.001f)
    }
}
