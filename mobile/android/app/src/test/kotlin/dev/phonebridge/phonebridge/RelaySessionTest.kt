package dev.phonebridge.phonebridge

import org.junit.Assert.*
import org.junit.Test

class RelaySessionTest {
    private fun session() = RelaySession("pbr1_" + "A".repeat(43), ByteArray(16) { 1 })
    private val proof = "d1.AgICAgICAgICAgICAgICAg.JbQnYkaJJoXOZs3ZjLUa_8F5V_hWv0F1v9rlnVRIKmA"

    @Test fun interopsWithDesktopAndRejectsTamperingAndReplay() {
        val s = session()
        assertEquals("YYEWD6k7WYMoTIyW5my-pCiGkfpk3pshD8V_4Em2bXc", s.room)
        assertEquals("p1.AQEBAQEBAQEBAQEBAQEBAQ.yV33dDw0ilbhdSyPjG5FPKuU9pRSLsoUUO6QWJrlTV8", s.hello)
        assertThrows(Exception::class.java) { s.seal("Mhello") }
        assertThrows(Exception::class.java) { session().accept(proof.dropLast(1) + "Q") }
        s.accept(proof)
        assertEquals("e1.Jgr4rXmgaUgf-eHdFOayLYLqqrN-UVXjau3lA84", s.seal("Mhello 你好"))
        val inbound = "e1.91LqJX0IdGeCoeM9zlgLG2niwZkGEA"
        assertEquals("Mworld", s.open(inbound))
        assertThrows(Exception::class.java) { s.open(inbound) }
        assertEquals("C4004", s.open("e1.6Qj5Lkhn_87M-EIhXDH6AfOAXcBk"))
        assertThrows(Exception::class.java) { s.accept(proof) }
    }

    @Test fun noRelayKeyCanBeUsedForOrdinaryHttp() {
        val key = "pbr1_" + "A".repeat(43)
        val url = "wss://relay.example/phonebridge/device"
        EndpointPolicy.requireCredential(url, key)
        assertThrows(Exception::class.java) { EndpointPolicy.requireCredential("wss://relay.example/device", key) }
        assertThrows(Exception::class.java) { EndpointPolicy.requireCredential(url, "a".repeat(43)) }
        assertThrows(Exception::class.java) { DesktopServiceRecovery.startEndpoint(url, false) }
    }
}
