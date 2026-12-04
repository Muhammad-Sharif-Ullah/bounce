package com.bounce.app.security

import com.bounce.app.Discovery
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DiscoveryTest {
    @Test fun parseDiscoveryReply() {
        assertEquals("0001020304050607", Discovery.parseReply("BOUNCE:8765:0001020304050607"))
        assertEquals("0001020304050607", Discovery.parseReply("BOUNCE:8765:0001020304050607\n"))
        assertNull(Discovery.parseReply("BOUNCE:8765"))
        assertNull(Discovery.parseReply("HELLO"))
        assertNull(Discovery.parseReply("BOUNCE:8765:00010203"))
        assertNull(Discovery.parseReply("BOUNCE:8765:zz01020304050607"))
    }
}
