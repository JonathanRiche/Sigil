package dev.omarchy.gliff

import android.view.KeyEvent
import org.junit.Assert.*
import org.junit.Test

class HardwareInputTest {
    private fun bytes(vararg values: Int) = values.map { it.toByte() }.toByteArray()

    @Test fun padStatePacketIsSixteenLittleEndianBytes() {
        val packet = InputPackets.padState(2,PadButtons.A or PadButtons.DPAD_RIGHT,-32768,32767,0x1234,-2,7,255)
        assertArrayEquals(bytes(0x01,2, 0x01,0x40,0x00,0x00, 0x00,0x80, 0xff,0x7f, 0x34,0x12, 0xfe,0xff, 7,255),packet)
    }
    @Test fun padStateClampsRangesAndMasksUnknownButtonBits() {
        val packet = InputPackets.padState(0,-1,-99999,99999,0,0,-5,999)
        assertEquals(16,packet.size)
        // Bits above DpadRight (bit 14) are never sent; the host rejects them.
        assertArrayEquals(bytes(0xff,0x7f,0,0),packet.copyOfRange(2,6))
        assertArrayEquals(bytes(0x00,0x80,0xff,0x7f),packet.copyOfRange(6,10))
        assertEquals(0,packet[14].toInt()); assertEquals(255,packet[15].toInt() and 0xff)
    }
    @Test fun padIndexOutsideZeroToThreeIsRejected() {
        assertThrows(IllegalArgumentException::class.java) { InputPackets.padState(4,0,0,0,0,0,0,0) }
        assertThrows(IllegalArgumentException::class.java) { InputPackets.padDisconnect(-1) }
    }
    @Test fun disconnectAndRelativeMousePackets() {
        assertArrayEquals(bytes(0x02,3),InputPackets.padDisconnect(3))
        assertArrayEquals(bytes(0x03, 0xfb,0xff, 0x00,0x01),InputPackets.relativeMouse(-5,256))
    }
    @Test fun buttonBitsAreInWireOrder() {
        val order = listOf(PadButtons.A,PadButtons.B,PadButtons.X,PadButtons.Y,PadButtons.LB,PadButtons.RB,PadButtons.BACK,PadButtons.START,
            PadButtons.GUIDE,PadButtons.LEFT_STICK,PadButtons.RIGHT_STICK,PadButtons.DPAD_UP,PadButtons.DPAD_DOWN,PadButtons.DPAD_LEFT,PadButtons.DPAD_RIGHT)
        order.forEachIndexed { index,bit -> assertEquals(1 shl index,bit) }
        assertEquals(0x7fff,PadButtons.ALL)
    }
    @Test fun androidControllerKeysMapToHostBits() {
        val map = ControllerInput.BUTTONS
        assertEquals(PadButtons.A,map[KeyEvent.KEYCODE_BUTTON_A]); assertEquals(PadButtons.B,map[KeyEvent.KEYCODE_BUTTON_B])
        assertEquals(PadButtons.X,map[KeyEvent.KEYCODE_BUTTON_X]); assertEquals(PadButtons.Y,map[KeyEvent.KEYCODE_BUTTON_Y])
        assertEquals(PadButtons.LB,map[KeyEvent.KEYCODE_BUTTON_L1]); assertEquals(PadButtons.RB,map[KeyEvent.KEYCODE_BUTTON_R1])
        assertEquals(PadButtons.BACK,map[KeyEvent.KEYCODE_BUTTON_SELECT]); assertEquals(PadButtons.START,map[KeyEvent.KEYCODE_BUTTON_START])
        assertEquals(PadButtons.GUIDE,map[KeyEvent.KEYCODE_BUTTON_MODE])
        assertEquals(PadButtons.LEFT_STICK,map[KeyEvent.KEYCODE_BUTTON_THUMBL]); assertEquals(PadButtons.RIGHT_STICK,map[KeyEvent.KEYCODE_BUTTON_THUMBR])
        assertEquals(PadButtons.DPAD_UP,map[KeyEvent.KEYCODE_DPAD_UP]); assertEquals(PadButtons.DPAD_LEFT,map[KeyEvent.KEYCODE_DPAD_LEFT])
        // Analog triggers are axes, not bits.
        assertNull(map[KeyEvent.KEYCODE_BUTTON_L2]); assertNull(map[KeyEvent.KEYCODE_BUTTON_R2])
    }
    @Test fun stickScalingUsesFullRangeWithPlusYDown() {
        assertEquals(32767 to 0,PadMath.stick(1f,0f,0.1f))
        assertEquals(0 to -32767,PadMath.stick(0f,-1f,0.1f))
        assertEquals(0 to 32767,PadMath.stick(0f,1f,0.1f))
        // Square-gate corners saturate rather than overflow.
        val corner = PadMath.stick(1f,1f,0.1f)
        assertEquals(32767,corner.first); assertEquals(32767,corner.second)
        assertEquals(0 to 0,PadMath.stick(Float.NaN,0.5f,0.1f))
    }
    @Test fun radialDeadZoneCentresNoiseAndRescalesTheRest() {
        assertEquals(0 to 0,PadMath.stick(0.06f,0.06f,0.1f))
        val justOutside = PadMath.stick(0.11f,0f,0.1f)
        assertTrue(justOutside.first in 1..500)
        assertEquals(0,justOutside.second)
        val half = PadMath.stick(0.55f,0f,0.1f).first
        assertEquals(16384.0,half.toDouble(),40.0)
        assertEquals(PadMath.MIN_DEAD_ZONE,PadMath.deadZone(0.001f),0f)
        assertEquals(PadMath.MAX_DEAD_ZONE,PadMath.deadZone(0.9f),0f)
        assertEquals(0.12f,PadMath.deadZone(0.12f),0f)
    }
    @Test fun triggersNormaliseBothRangeStyles() {
        assertEquals(0,PadMath.trigger(0f)); assertEquals(255,PadMath.trigger(1f)); assertEquals(0,PadMath.trigger(0.02f))
        assertEquals(128.0,PadMath.trigger(0.5f+PadMath.TRIGGER_DEAD_ZONE/2).toDouble(),2.0)
        // Generic pads put triggers on Z/RZ, -1 at rest.
        assertEquals(0,PadMath.trigger(-1f,-1f,1f)); assertEquals(255,PadMath.trigger(1f,-1f,1f))
        assertEquals(0,PadMath.trigger(Float.NaN)); assertEquals(0,PadMath.trigger(0.5f,1f,1f))
    }
    @Test fun hatAxesBecomeDpadBits() {
        assertEquals(0,PadMath.hat(0f,0f))
        assertEquals(PadButtons.DPAD_LEFT,PadMath.hat(-1f,0f)); assertEquals(PadButtons.DPAD_RIGHT,PadMath.hat(1f,0f))
        assertEquals(PadButtons.DPAD_UP,PadMath.hat(0f,-1f)); assertEquals(PadButtons.DPAD_DOWN,PadMath.hat(0f,1f))
        assertEquals(PadButtons.DPAD_UP or PadButtons.DPAD_RIGHT,PadMath.hat(1f,-1f))
        assertEquals(0,PadMath.hat(0.3f,-0.3f))
    }
    @Test fun padStateKeepsKeyHatAndTriggerSourcesSeparate() {
        val pad = PadState()
        pad.setKey(PadButtons.DPAD_UP,true); pad.hatY = -1f
        assertEquals(PadButtons.DPAD_UP,pad.buttons())
        pad.hatY = 0f
        assertEquals("key still held after the hat centres",PadButtons.DPAD_UP,pad.buttons())
        pad.setKey(PadButtons.DPAD_UP,false); pad.setKey(PadButtons.B,true)
        assertEquals(PadButtons.B,pad.buttons())
        pad.leftTrigger = 40; assertEquals(40,pad.lt())
        pad.leftTriggerKey = true; assertEquals(255,pad.lt())
        pad.rx = 100; pad.ry = -100
        val packet = pad.packet(1)
        assertEquals(1,packet[1].toInt()); assertEquals(255,packet[14].toInt() and 0xff)
        pad.clear(); assertArrayEquals(InputPackets.padState(1,0,0,0,0,0,0,0),pad.packet(1))
    }
    @Test fun slotsAssignLowestFreeIndexAndCapAtFour() {
        val slots = PadSlots()
        assertEquals(0,slots.claim(17)); assertEquals(1,slots.claim(9)); assertEquals(0,slots.claim(17))
        assertEquals(2,slots.claim(30)); assertEquals(3,slots.claim(31)); assertNull(slots.claim(32))
        assertEquals(1,slots.release(9)); assertNull(slots.release(9))
        assertEquals(1,slots.claim(32)); assertEquals(listOf(0,1,2,3),slots.active())
        slots.clear(); assertTrue(slots.active().isEmpty())
    }
    @Test fun relativeMotionCarriesFractionsAndSplitsLargeDeltas() {
        val motion = RelativeAccumulator()
        assertTrue(motion.add(0.4,-0.4).isEmpty())
        assertArrayEquals(InputPackets.relativeMouse(1,-1),motion.add(0.7,-0.7).single())
        val big = motion.add(40000.0,0.0)
        assertEquals(2,big.size)
        assertArrayEquals(InputPackets.relativeMouse(32767,0),big[0]); assertArrayEquals(InputPackets.relativeMouse(7233,0),big[1])
        assertTrue(motion.add(Double.NaN,1.0).isEmpty())
        motion.reset(); assertTrue(motion.add(0.9,0.9).isEmpty())
    }
    @Test fun clampedPointerMappingPinsDragsToTheDesktopEdge() {
        val geometry = SessionState.Geometry(1,1920,1080,1000)
        assertEquals(0.0 to 0.0,PointerMapping.remoteClamped(-50.0,-50.0,1920,1080,geometry))
        assertEquals(1919.0 to 1079.0,PointerMapping.remoteClamped(5000.0,5000.0,1920,1080,geometry))
        assertEquals(PointerMapping.remote(960.0,540.0,1920,1080,geometry),PointerMapping.remoteClamped(960.0,540.0,1920,1080,geometry))
    }
}
