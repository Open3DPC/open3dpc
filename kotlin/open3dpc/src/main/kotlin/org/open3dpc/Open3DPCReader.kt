// Copyright 2026 Roman Simonov. Licensed under the Apache License, Version 2.0.

package org.open3dpc

/**
 * A code found in one frame. Valid by its checksum; confirm it with [Open3DPCStabilizer] before acting.
 *
 * @property bits the payload as `0` and `1`. Its length is part of the meaning.
 * @property rows rows the code was printed with, after its rotation was undone.
 * @property columns columns it was printed with.
 * @property corners the area it was read from, slightly outside its frame, in frame pixels.
 * @property trackId the same number for one code followed over consecutive frames.
 * @property twoSided whether the code has the two-sided frame of v3.
 * @property mirrored whether that code was seen from behind; the payload is the right one.
 */
data class Open3DPCReading(
    val bits: String, val rows: Int, val columns: Int, val corners: List<FramePoint>, val trackId: Long,
    val twoSided: Boolean = false, val mirrored: Boolean = false,
) {
    /** The payload as an unsigned integer, most significant bit first; null over 63 bits or when empty. */
    val value: Long? get() = if (bits.length in 1..63) bits.toLong(2) else null
}

/** Rows × columns of a code. */
data class Open3DPCGeometry(val rows: Int, val columns: Int) {
    val isValid get() = Open3DPC.valid(rows, columns)
    val payloadCapacity get() = Open3DPC.capacity(rows, columns)
}

/**
 * Something in one frame that looked like a code, read or refused: for a debug screen.
 *
 * @property stage how far it got; [Open3DPCStage.Validated] when its checksum passed.
 * @property rejection the gate that refused it; [Open3DPCRejection.None] when it passed, or when the stage itself is the reason.
 * @property detail the same in words, with measured values. For people: the wording may change.
 * @property corners where it is, as [Open3DPCReading.corners].
 * @property trackId the same number for one candidate followed over consecutive frames.
 * @property code the code, once its checksum passed, also one that this session does not accept.
 * @property isAccepted whether the reader's options accept the code: its length, its shape and its frame.
 */
class Open3DPCObservation internal constructor(
    val stage: Open3DPCStage, val rejection: Open3DPCRejection, val detail: String, val corners: List<FramePoint>,
    val trackId: Long, val code: Open3DPCReading?, val isAccepted: Boolean,
) {
    /** What [Open3DPCReader.read] returns for it: the code when it is accepted. */
    val reading: Open3DPCReading? get() = if (isAccepted) code else null
}

/**
 * Finds Open3DPC codes in camera frames and images.
 *
 * Use one reader per camera session, always from one thread: it follows codes between frames and keeps
 * its buffers. One call can take longer than a frame interval; drop the frames that arrive meanwhile.
 *
 * @param payloadLengths payload lengths your application understands, null for any. Set it: fewer
 *   accepted lengths means fewer false reads.
 * @param geometries shapes your application prints, null for any valid one.
 * @param requireTwoSided accept only codes with the two-sided frame of v3, whose mirror image is never misread.
 */
class Open3DPCReader(
    private val payloadLengths: Set<Int>? = null,
    private val geometries: Set<Open3DPCGeometry>? = null,
    private val requireTwoSided: Boolean = false,
) {
    private var lengthsByGeometry: Map<Open3DPCGeometry, Set<Int>>? = null

    /** A session that accepts these shapes, each with its own payload lengths. */
    constructor(payloadLengthsByGeometry: Map<Open3DPCGeometry, Set<Int>>, requireTwoSided: Boolean = false) :
        this(null, payloadLengthsByGeometry.keys, requireTwoSided) { lengthsByGeometry = payloadLengthsByGeometry }

    private val decoder = Open3DPCFrameDecoder()
    /** The accepted shapes reach the sampler too: each is tried at the module its own frame gives. */
    private val gates = geometries?.let { accepted ->
        Open3DPCGates(shapes = accepted.flatMap { listOf(it.rows to it.columns, it.columns to it.rows) }.distinct())
    } ?: Open3DPCGates.Strict

    /**
     * Reads a frame: the accepted codes of [analyze], which does the same work. Call one of the two for a frame,
     * not both. Pass the viewfinder as [roi]: it bounds the work and keeps neighbouring codes out.
     */
    fun read(frame: Open3DPCFrame, roi: FrameRect = frame.bounds): List<Open3DPCReading> = analyze(frame, roi).mapNotNull { it.reading }

    /**
     * Everything in a frame that looked like a code, with the stage it reached and why it was refused. The codes
     * are `mapNotNull { it.reading }`; feed them to [Open3DPCStabilizer] as those of [read].
     */
    fun analyze(frame: Open3DPCFrame, roi: FrameRect = frame.bounds): List<Open3DPCObservation> =
        decoder.analyze(frame, roi, gates).map { found ->
            val code = found.payload?.let { bits ->
                Open3DPCReading(bits, found.height!!, found.width!!, found.corners, found.trackId, found.twoSided, found.mirrored)
            }
            Open3DPCObservation(found.stage, found.rejection, found.detail, found.corners, found.trackId, code, code != null && accepts(code))
        }

    private fun accepts(code: Open3DPCReading): Boolean {
        val geometry = Open3DPCGeometry(code.rows, code.columns)
        val lengths = lengthsByGeometry?.get(geometry) ?: payloadLengths
        return lengths?.contains(code.bits.length) != false && geometries?.contains(geometry) != false && (code.twoSided || !requireTwoSided)
    }
}

/**
 * Turns per-frame readings into one confirmed code: the same payload on the same track in two frames
 * close together. With several codes in view it confirms none.
 *
 * The checksum is short, so one frame is not enough to act on.
 */
class Open3DPCStabilizer {
    private var pending: Open3DPCReading? = null
    private var seen = 0
    private var lastSeen = 0L
    private var confirmed: Open3DPCReading? = null

    /** Feed every frame's readings, empty ones too, with a monotonic clock. Returns the confirmed code while it is in view. */
    fun observe(readings: List<Open3DPCReading>, nowMs: Long): Open3DPCReading? {
        if (readings.size > 1) { reset(); return null }
        readings.firstOrNull()?.let { reading ->
            val before = pending
            if (before != null && before.bits == reading.bits && before.trackId == reading.trackId &&
                nowMs > lastSeen && nowMs - lastSeen <= CONSISTENCY_MS) seen++ else { seen = 1; confirmed = null }
            pending = reading
            lastSeen = nowMs
            if (seen >= 2) confirmed = reading
        }
        if (pending == null || nowMs - lastSeen > RETENTION_MS) { reset(); return null }
        return confirmed
    }

    fun reset() { pending = null; seen = 0; confirmed = null }

    companion object {
        /** Two sightings further apart than this are not the same look at a code. */
        const val CONSISTENCY_MS = 450L
        /** How long a confirmed code survives frames in which it was not seen. */
        const val RETENTION_MS = 420L
    }
}

/**
 * Says once per session that the scene is too dark to read. It owns no camera and no clock; feed it
 * brightness samples and light the torch when it answers true. It never says when to turn it off: the
 * torch is what made the scene bright.
 */
class LowLightTorchPolicy(private val threshold: Double = DEFAULT_THRESHOLD) {
    private var darkSince: Long? = null
    private var samples = 0
    private var done = false

    fun shouldLight(brightness: Double, nowMs: Long, codeSeenAtMs: Long? = null, torchIsOn: Boolean): Boolean {
        if (!brightness.isFinite() || brightness > threshold) { darkSince = null; samples = 0; return false }
        val since = darkSince ?: nowMs.also { darkSince = it }
        samples++
        if (done || torchIsOn || samples < 8 || nowMs - since < 1000) return false
        if (codeSeenAtMs != null && nowMs - codeSeenAtMs < 2000) return false
        done = true
        return true
    }

    companion object {
        /** `Bv ≤ 0` is roughly `Ev100 ≤ 5`, an unlit room at night. A value from the scale, not calibrated. */
        const val DEFAULT_THRESHOLD = 0.0

        /** APEX brightness from `LENS_APERTURE`, `SENSOR_EXPOSURE_TIME` in seconds and `SENSOR_SENSITIVITY`. */
        fun brightness(aperture: Double, exposureSeconds: Double, iso: Double): Double? =
            if (listOf(aperture, exposureSeconds, iso).all { it.isFinite() && it > 0 })
                kotlin.math.log2(aperture * aperture / exposureSeconds) - kotlin.math.log2(iso / 100) - 5 else null
    }
}
