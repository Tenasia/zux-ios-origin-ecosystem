package orbit.protocol

import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicLongArray

/**
 * Single-producer single-consumer jitter buffer for one audio stream (PROTOCOL.md §4), a port of the Swift `JitterBuffer`.
 *
 * Producer (the network thread) calls [push]; consumer (the audio render thread) calls [popFrame] once per 10 ms of playout.
 * Storage is preallocated and shared values are atomics (volatile semantics), so the consumer takes no locks and allocates
 * nothing. Packets are slotted by `ts / 480` (their frame index), never by arrival order.
 *
 * The playout clock is the consumer's own call rate, so "time" needs no clock: 1 s is 100 pops. That makes the rules
 * deterministic to test and means there is no time source to inject. Rules: target depth is adaptive (20 to 120 ms, +10 ms after
 * an underrun, -10 ms after 60 s without one, never below the preset); an underrun plays silence and re-buffers; a missing frame
 * inside the buffered range plays silence; a late frame is dropped; depth above target + 30 ms for 1 s drops one frame; a
 * playout point 200 ms or more behind the newest frame skips to the target.
 */
// shortcut: drift is fixed by dropping a frame (a rare click) and by the underrun re-buffer when the sender is slower, not by
// resampling. The 32-bit `ts` wraps after 24.8 h, which ends the stream (5 s idle teardown), so wrap-around is not handled.
class JitterBuffer(targetMs: Int = 40) {
    companion object {
        const val SAMPLES_PER_FRAME = AudioPacket.FRAMES_PER_PACKET * 2 // interleaved stereo
        const val SLOT_COUNT = 64
        const val MAX_TARGET_FRAMES = 12
        const val MIN_TARGET_FRAMES = 2
        /** Playout this far behind the newest frame (20 frames) means the sender jumped ahead; skip to the target. */
        const val RESYNC_FRAMES = 20
    }

    private val samples = ShortArray(SLOT_COUNT * SAMPLES_PER_FRAME)
    private val stamps = AtomicLongArray(SLOT_COUNT) // frame index + 1 once the slot holds that frame, else stale
    // producer -> consumer
    private val first = AtomicLong(-1)
    private val highest = AtomicLong(-1)
    // consumer -> producer
    private val playIndex = AtomicLong(-1)
    private val presetFrames = AtomicInteger(4)

    class Counters {
        internal val lateC = AtomicInteger(); internal val overflowC = AtomicInteger(); internal val playedC = AtomicInteger()
        internal val lostC = AtomicInteger(); internal val underrunsC = AtomicInteger(); internal val droppedC = AtomicInteger()
        internal val resyncsC = AtomicInteger(); internal val targetC = AtomicInteger(4)
        val late get() = lateC.get()
        val overflow get() = overflowC.get()
        val played get() = playedC.get()
        val lost get() = lostC.get()
        val underruns get() = underrunsC.get()
        val dropped get() = droppedC.get()
        val resyncs get() = resyncsC.get()
        val targetFrames get() = targetC.get()
    }
    val counters = Counters()

    // consumer-confined
    private var playing = false
    private var p = -1L
    private var target = 4
    private var overFrames = 0
    private var cleanPops = 0

    init {
        setPreset(targetMs)
        target = presetFrames.get()
        counters.targetC.set(target)
    }

    /** Changes the preset (clamped to 20..120 ms). The consumer picks it up at its next pop. */
    fun setPreset(ms: Int) { presetFrames.set((ms / 10).coerceIn(MIN_TARGET_FRAMES, MAX_TARGET_FRAMES)) }

    /** Frames (10 ms each) between the playout point and the newest packet, 0 when empty or not started. */
    val depthFrames: Int
        get() { val h = highest.get(); val pl = playIndex.get(); return if (h < 0 || pl < 0) 0 else maxOf(0L, h + 1 - pl).toInt() }

    /** Index of the frame most recently consumed (valid right after [popFrame] returned true). */
    val lastPlayedFrame: Long get() = playIndex.get() - 1

    // ---- Producer

    /** [payload] holds one 1920 B frame of s16le stereo for frame index [frame]. Returns false when it was not stored. */
    fun push(frame: Long, payload: ByteArray, offset: Int = 0, length: Int = payload.size - offset): Boolean {
        if (length != AudioPacket.PAYLOAD_LENGTH || frame < 0 || offset < 0 || offset + length > payload.size) return false
        val play = playIndex.get()
        if (play >= 0 && frame < play) { counters.lateC.incrementAndGet(); return false }
        if (highest.get() < 0) first.set(frame)
        if (frame > highest.get()) highest.set(frame)
        // Too far ahead to store without overwriting a slot the consumer may be reading: only note that it exists (resync follows).
        if (play >= 0 && frame >= play + SLOT_COUNT) { counters.overflowC.incrementAndGet(); return false }
        val slot = (frame % SLOT_COUNT).toInt()
        if (stamps.get(slot) == frame + 1) return false // duplicate
        val base = slot * SAMPLES_PER_FRAME
        for (i in 0 until SAMPLES_PER_FRAME) {
            samples[base + i] = ((payload[offset + 2 * i].toInt() and 0xFF) or (payload[offset + 2 * i + 1].toInt() shl 8)).toShort()
        }
        stamps.set(slot, frame + 1)
        return true
    }

    // ---- Consumer (render thread)

    /** Writes 480 stereo frames (960 samples) to [out] at [offset]. Returns true if it is real audio, false if it is silence. */
    fun popFrame(out: ShortArray, offset: Int = 0): Boolean {
        val h = highest.get()
        val preset = presetFrames.get()
        if (target < preset) { target = preset; counters.targetC.set(target) }

        if (!playing) {
            if (h < 0) return silence(out, offset)
            if (p < 0) p = first.get()
            if (h + 1 - p > RESYNC_FRAMES) { p = h + 1 - target; counters.resyncsC.incrementAndGet() }
            if (h + 1 - p < target) return silence(out, offset)
            playing = true; overFrames = 0; cleanPops = 0
        } else {
            if (h + 1 - p > RESYNC_FRAMES) {
                p = h + 1 - target; counters.resyncsC.incrementAndGet()
            } else if (h + 1 - p > target + 3) { // more than 30 ms over target
                overFrames += 1
                if (overFrames >= 100) { p += 1; overFrames = 0; counters.droppedC.incrementAndGet() }
            } else overFrames = 0
        }

        playIndex.set(p)
        val slot = (p % SLOT_COUNT).toInt()
        if (stamps.get(slot) == p + 1) {
            samples.copyInto(out, offset, slot * SAMPLES_PER_FRAME, (slot + 1) * SAMPLES_PER_FRAME)
            advance()
            counters.playedC.incrementAndGet()
            return true
        }
        if (h >= p) { // the frame never came (or is late) but newer ones did: conceal with silence and keep the timeline
            counters.lostC.incrementAndGet()
            advance()
            return silence(out, offset)
        }
        // Nothing buffered at all: underrun. Re-buffer up to the (raised) target before playing again.
        counters.underrunsC.incrementAndGet()
        target = minOf(MAX_TARGET_FRAMES, target + 1)
        counters.targetC.set(target)
        playing = false; cleanPops = 0
        return silence(out, offset)
    }

    private fun advance() {
        p += 1
        playIndex.set(p)
        cleanPops += 1
        if (cleanPops >= 6000) { // 60 s without an underrun: relax toward the preset
            cleanPops = 0
            if (target > presetFrames.get()) { target -= 1; counters.targetC.set(target) }
        }
    }

    private fun silence(out: ShortArray, offset: Int): Boolean {
        out.fill(0, offset, offset + SAMPLES_PER_FRAME)
        return false
    }
}
