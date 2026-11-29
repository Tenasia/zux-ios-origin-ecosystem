package orbit.protocol

import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Deterministic simulation (port of the Swift JitterBufferTests): one tick is 10 ms of playout. Per tick the "network"
 * delivers what is due, then the "render thread" pops one frame. Frame `i` carries the sample value `i + 1`.
 */
class JitterBufferTest {
    private class Result { val played = ArrayList<Int>(); var maxDepth = 0; var silentTicks = 0 }

    private fun frameBytes(idx: Long): ByteArray {
        val v = (idx + 1).toInt()
        return ByteArray(AudioPacket.PAYLOAD_LENGTH) { if (it % 2 == 0) v.toByte() else (v shr 8).toByte() }
    }

    /** `arrivals[tick]` lists the frame indices delivered at that tick. */
    private fun run(jb: JitterBuffer, arrivals: Map<Int, List<Long>>, ticks: Int): Result {
        val r = Result()
        val out = ShortArray(JitterBuffer.SAMPLES_PER_FRAME)
        for (t in 0 until ticks) {
            for (idx in arrivals[t] ?: emptyList()) jb.push(idx, frameBytes(idx))
            r.maxDepth = maxOf(r.maxDepth, jb.depthFrames)
            if (jb.popFrame(out)) r.played += out[0].toInt() - 1 else r.silentTicks++
        }
        return r
    }

    /** `count` frames sent at one per tick starting at tick 0, each delayed by `delay(i)` ticks. */
    private fun schedule(count: Int, delay: (Int) -> Int = { 0 }): MutableMap<Int, MutableList<Long>> {
        val a = HashMap<Int, MutableList<Long>>()
        for (i in 0 until count) a.getOrPut(i + delay(i)) { ArrayList() }.add(i.toLong())
        return a
    }

    private fun range(a: Int, b: Int) = (a until b).toList()

    @Test fun inOrderPlaysEveryFrameOnceInOrder() {
        val jb = JitterBuffer(40)
        val r = run(jb, schedule(500), 503)
        assertEquals(range(0, 500), r.played)
        assertTrue(jb.counters.underruns == 0 && jb.counters.lost == 0 && jb.counters.late == 0)
        assertTrue(r.maxDepth <= 4) // depth settles at the 40 ms target
    }

    @Test fun reorderedWithinTargetStillPlaysInOrder() {
        val rng = Random(1)
        val jb = JitterBuffer(60)
        val r = run(jb, schedule(2000) { rng.nextInt(0, 4) }, 2010)
        assertEquals(range(0, 2000), r.played)
        assertTrue(jb.counters.lost == 0 && jb.counters.late == 0)
        assertTrue(jb.counters.underruns <= 1) // only the one after the stream ends
    }

    @Test fun fivePercentLossConcealsWithSilenceWithoutUnderruns() {
        val rng = Random(2)
        val jb = JitterBuffer(40)
        val arrivals = schedule(4000)
        for (t in arrivals.keys.toList()) if (rng.nextDouble() < 0.05) arrivals[t] = ArrayList()
        val sent = arrivals.values.sumOf { it.size }
        val r = run(jb, arrivals, 4020)
        assertEquals(sent, r.played.size)
        val lossRate = jb.counters.lost / 4000.0
        assertTrue(lossRate > 0.03 && lossRate < 0.07, "lost ${jb.counters.lost}")
        assertEquals(r.played.sorted(), r.played)
    }

    @Test fun lateBurstUnderrunsThenRecovers() {
        // 1 s blackout in the middle, then everything that was held back arrives at once.
        val arrivals = schedule(1000)
        val held = ArrayList<Long>()
        for (t in 300 until 400) { held += arrivals[t] ?: emptyList(); arrivals.remove(t) }
        arrivals.getOrPut(400) { ArrayList() }.addAll(held)
        val jb = JitterBuffer(40)
        val r = run(jb, arrivals, 1030)
        assertTrue(jb.counters.underruns >= 1)
        assertTrue(jb.counters.targetFrames > 4) // adapted upward
        assertEquals(range(700, 1000), r.played.takeLast(300)) // steady again, in order, nothing stuck
        assertTrue(r.played == r.played.sorted() && r.played.toSet().size == r.played.size)
        assertTrue(jb.depthFrames <= jb.counters.targetFrames + 1)
    }

    @Test fun staleOrDuplicateFramesAreDropped() {
        val jb = JitterBuffer(30)
        val a = schedule(50)
        a.getOrPut(40) { ArrayList() }.addAll(listOf(3L, 20L, 30L)) // old frames arriving long after their playout
        a.getOrPut(41) { ArrayList() }.add(41L)                     // duplicate of one already stored
        val r = run(jb, a, 60)
        assertEquals(3, jb.counters.late)
        assertEquals(range(0, 50), r.played)
    }

    @Test fun senderJumpingAheadResyncsInsteadOfStalling() {
        val a = schedule(100)
        for (i in 100 until 400) a.getOrPut(i + 300) { ArrayList() }.add(i.toLong()) // 3 s silence, then the stream resumes much later in ts
        val jb = JitterBuffer(40)
        val r = run(jb, a, 720)
        assertEquals(range(350, 400), r.played.takeLast(50))
        assertTrue(jb.counters.underruns >= 1)
    }

    @Test fun fastSenderDriftStaysBoundedOverTenMinutes() {
        // Sender clock +0.1%: it produces 1.001 frames per tick. Depth would grow without the drop rule.
        val ticks = 60_000
        val a = HashMap<Int, MutableList<Long>>()
        var sent = 0L
        for (t in 0 until ticks) {
            val due = ((t + 1) * 1.001).toLong()
            while (sent < due) { a.getOrPut(t) { ArrayList() }.add(sent); sent++ }
        }
        val jb = JitterBuffer(40)
        val r = run(jb, a, ticks)
        assertTrue(r.maxDepth <= 4 + 3 + 2, "max depth ${r.maxDepth} frames")
        assertEquals(0, jb.counters.underruns)
        assertTrue(jb.counters.dropped in 55..65, "dropped ${jb.counters.dropped} (expected ~60 = 0.6 s)")
        assertEquals(0, jb.counters.resyncs)
    }

    @Test fun slowSenderDriftStaysBoundedAndAdapts() {
        val ticks = 60_000
        val a = HashMap<Int, MutableList<Long>>()
        var sent = 0L
        for (t in 0 until ticks) {
            val due = ((t + 1) * 0.999).toLong()
            while (sent < due) { a.getOrPut(t) { ArrayList() }.add(sent); sent++ }
        }
        val jb = JitterBuffer(40)
        val r = run(jb, a, ticks)
        assertTrue(r.maxDepth <= JitterBuffer.MAX_TARGET_FRAMES + 3, "max depth ${r.maxDepth}")
        assertTrue(jb.counters.underruns <= 12, "underruns ${jb.counters.underruns}")
    }

    @Test fun presetIsClampedAndFollowed() {
        val jb = JitterBuffer(5)
        val out = ShortArray(JitterBuffer.SAMPLES_PER_FRAME)
        jb.popFrame(out)
        assertEquals(2, jb.counters.targetFrames)
        jb.setPreset(500)
        jb.popFrame(out)
        assertEquals(12, jb.counters.targetFrames)
    }

    @Test fun wrongSizedPayloadIsRejected() {
        val jb = JitterBuffer()
        assertFalse(jb.push(0, ByteArray(100)))
        assertFalse(jb.push(-1, ByteArray(1920)))
    }

    @Test fun readsTheOffsetAndWritesSilenceAtTheOffset() {
        val jb = JitterBuffer(20)
        val big = ByteArray(5 + 1920 * 2)
        frameBytes(0).copyInto(big, 5); frameBytes(1).copyInto(big, 5 + 1920)
        assertTrue(jb.push(0, big, 5, 1920)); assertTrue(jb.push(1, big, 5 + 1920, 1920))
        val out = ShortArray(3 + JitterBuffer.SAMPLES_PER_FRAME) { 9 }
        assertTrue(jb.popFrame(out, 3))
        assertEquals(9, out[0].toInt()); assertEquals(1, out[3].toInt()); assertEquals(1, out[out.size - 1].toInt())
        jb.popFrame(out, 3); assertFalse(jb.popFrame(out, 3)) // 2 frames consumed, underrun -> silence at the offset
        assertEquals(9, out[0].toInt()); assertEquals(0, out[3].toInt())
    }
}
