package dev.omarchy.gliff

import org.junit.Assert.*
import org.junit.Test

/** Send-status handling for the host input-helper channel, without a device or native library. */
class InputDeliveryTest {
    private val held = InputPackets.padState(0,PadButtons.A,1000,0,0,0,200,0)
    private val other = InputPackets.padState(0,PadButtons.B,0,0,0,0,0,0)
    private val neutral = InputPackets.neutralPad(0)

    /** Records every packet and answers with queued results, then QUEUED. */
    private class FakeCore(vararg results: Int) {
        val answers = ArrayDeque(results.toList())
        val packets = ArrayList<ByteArray>()
        var opens = 0
        fun send(packet: ByteArray): Int { packets += packet; return answers.removeFirstOrNull() ?: InputStatus.QUEUED }
    }
    private fun passthrough(core: FakeCore, notices: MutableList<String> = ArrayList()) =
        InputPassthrough({ 42L },{ notices += it },{ core.opens++; true },{ _,packet -> core.send(packet) })

    @Test fun statusCodesMatchTheCore() {
        // core/src/input.rs SendStatus.
        assertEquals(listOf(0,1,2,3),listOf(InputStatus.QUEUED,InputStatus.QUEUE_FULL,InputStatus.NOT_OPEN,InputStatus.REJECTED))
        assertArrayEquals(byteArrayOf(4),InputPackets.releaseAll())
        assertArrayEquals(InputPackets.padState(2,0,0,0,0,0,0,0),InputPackets.neutralPad(2))
    }

    @Test fun queueFullKeepsTheChannelOpenAndRetriesTheLatestState() {
        val core = FakeCore(InputStatus.QUEUE_FULL)
        val channel = passthrough(core)
        val outbox = PadOutbox { channel.send(it) }
        assertEquals(InputStatus.QUEUE_FULL,outbox.publish(0,held))
        assertTrue("queue full is not closed",channel.usable)
        assertTrue(outbox.retryNeeded); assertTrue(outbox.waiting(0))
        // The state changed before the retry: the retry carries the latest state, not the stale one.
        assertEquals(InputStatus.QUEUED,outbox.publish(0,other))
        assertFalse(outbox.retryNeeded)
        assertArrayEquals(other,core.packets.last())
        // Accepted states are not resent until they change (or a heartbeat forces them).
        assertEquals(InputStatus.QUEUED,outbox.publish(0,other))
        assertEquals(2,core.packets.size)
        assertEquals(InputStatus.QUEUED,outbox.publish(0,other,force = true))
        assertEquals(3,core.packets.size)
        assertEquals(1,core.opens)
    }

    @Test fun notOpenClosesUntilAnExplicitReopen() {
        val notices = ArrayList<String>()
        val core = FakeCore(InputStatus.NOT_OPEN)
        val channel = passthrough(core,notices)
        val outbox = PadOutbox { channel.send(it) }
        assertEquals(InputStatus.NOT_OPEN,outbox.publish(0,held))
        assertFalse(channel.usable)
        assertFalse("nothing to retry once closed",outbox.retryNeeded)
        // Further sends, including releases, stay local: no native call, no reopen.
        assertEquals(InputStatus.NOT_OPEN,channel.send(neutral))
        assertEquals(1,core.packets.size); assertEquals(1,core.opens)
        assertTrue(notices.isEmpty())
        assertFalse(channel.open())
        assertTrue(channel.open(reopen = true))
        assertEquals(2,core.opens)
        assertEquals(InputStatus.QUEUED,channel.send(neutral))
    }

    @Test fun rejectedAndUnknownResults() {
        val core = FakeCore(InputStatus.REJECTED,77)
        val channel = passthrough(core)
        assertEquals(InputStatus.REJECTED,channel.send(byteArrayOf(9)))
        assertTrue("a malformed packet does not close the channel",channel.usable)
        assertEquals(InputStatus.NOT_OPEN,channel.send(held))
        assertFalse("an unknown code is treated as closed",channel.usable)
    }

    @Test fun neutralIsNeverDroppedOrDeduplicatedAway() {
        val core = FakeCore()
        val outbox = PadOutbox { core.send(it) }
        assertEquals(InputStatus.QUEUED,outbox.publish(0,held))
        // The core never refuses a release for space; even if it did, it would wait and be retried.
        core.answers += InputStatus.QUEUE_FULL
        assertEquals(InputStatus.QUEUE_FULL,outbox.publish(0,neutral))
        assertTrue(outbox.waiting(0))
        assertEquals(InputStatus.QUEUED,outbox.publish(0,neutral))
        assertArrayEquals(neutral,core.packets.last())
        assertFalse(outbox.retryNeeded)
        // A press refused for space, then released: the host never saw the press, so it is
        // already neutral and nothing needs resending.
        core.answers += InputStatus.QUEUE_FULL
        assertEquals(InputStatus.QUEUE_FULL,outbox.publish(0,held))
        val count = core.packets.size
        assertEquals(InputStatus.QUEUED,outbox.publish(0,neutral))
        assertEquals(count,core.packets.size)
        assertFalse(outbox.retryNeeded)
    }

    @Test fun releaseAllMarksKnownPadsNeutral() {
        val core = FakeCore()
        val outbox = PadOutbox { core.send(it) }
        outbox.publish(0,held); outbox.publish(1,InputPackets.padState(1,PadButtons.X,0,0,0,0,0,0))
        outbox.releasedAll()
        val count = core.packets.size
        // Neutral is what the host has now; pressing again is sent.
        assertEquals(InputStatus.QUEUED,outbox.publish(0,neutral))
        assertEquals(count,core.packets.size)
        assertEquals(InputStatus.QUEUED,outbox.publish(1,InputPackets.padState(1,PadButtons.X,0,0,0,0,0,0)))
        assertEquals(count+1,core.packets.size)
        // A pad never sent stays unknown, so its first state is sent.
        assertEquals(InputStatus.QUEUED,outbox.publish(2,InputPackets.neutralPad(2)))
        assertEquals(count+2,core.packets.size)
        // After a reopen everything is sent again.
        outbox.clear()
        assertEquals(InputStatus.QUEUED,outbox.publish(1,InputPackets.padState(1,PadButtons.X,0,0,0,0,0,0)))
        assertEquals(count+3,core.packets.size)
    }

    @Test fun heartbeatsFitInsideTheHostWatchdog() {
        // core/src/input_helper.py WATCHDOG=1.5: three heartbeats per watchdog period.
        assertTrue(ControllerInput.HEARTBEAT_MS*3 <= 1500)
    }
}
