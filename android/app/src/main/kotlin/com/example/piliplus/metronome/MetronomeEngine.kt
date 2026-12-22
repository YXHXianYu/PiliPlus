package com.example.piliplus.metronome

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Process
import java.util.Arrays
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Low-latency sample-accurate Android AudioTrack metronome synthesizer
 * phase-locked to mpv's playback position, playback speed, and play/pause state.
 *
 * Output goes through USAGE_MEDIA / AudioFlinger — identical to libmpv — so
 * wired or Bluetooth A2DP latency affects original audio and metronome equally.
 */
class MetronomeEngine {
    private val nativeSampleRate: Int =
        AudioTrack.getNativeOutputSampleRate(AudioManager.STREAM_MUSIC).coerceIn(44100, 48000)

    private val chunkFrames = 256

    private val lock = Any()

    // Playback clock anchor (synchronized by [lock])
    private var enabled: Boolean = false
    private var isPlaying: Boolean = false
    private var hasAnchor: Boolean = false
    private var anchorMediaSec: Double = 0.0
    private var anchorMonoNs: Long = 0L
    private var speed: Double = 1.0
    private var resetCursorFlag: Boolean = true

    // Beat schedule configuration (synchronized by [lock])
    private var hasTrack: Boolean = false
    private var isSteady: Boolean = true
    private var bpm: Double = 120.0
    private var phaseOffsetSec: Double = 0.0
    private var rawBeatsSec: DoubleArray = DoubleArray(0)
    private var effectiveBeatsSec: DoubleArray = DoubleArray(0)
    private var tempoMultiplier: Double = 1.0
    private var timeSignature: Int = 4 // 0 = no accent, 2 = 2/4, 3 = 3/4, 4 = 4/4
    private var downbeatShift: Int = 0
    private var volume: Float = 0.85f
    private var manualOffsetSec: Double = 0.0
    private var sourceSampleRate: Int = nativeSampleRate

    @Volatile
    private var released = false

    private var workerThread: Thread? = null

    fun configureTrack(
        isSteady: Boolean,
        bpm: Double,
        phaseOffsetSec: Double,
        beatsSec: DoubleArray,
        tempoMultiplier: Double,
        timeSignature: Int,
        downbeatShift: Int,
        volume: Float,
        manualOffsetMs: Double,
        sourceSampleRate: Int = 0,
    ) {
        synchronized(lock) {
            this.hasTrack = bpm > 0.0 || beatsSec.isNotEmpty()
            this.isSteady = isSteady
            this.bpm = bpm.coerceIn(20.0, 400.0)
            this.phaseOffsetSec = phaseOffsetSec
            this.rawBeatsSec = beatsSec
            this.tempoMultiplier = tempoMultiplier.coerceIn(0.25, 4.0)
            this.effectiveBeatsSec = if (!isSteady) {
                buildScaledBeats(beatsSec, this.tempoMultiplier)
            } else {
                DoubleArray(0)
            }
            this.timeSignature = timeSignature.coerceIn(0, 8)
            this.downbeatShift = downbeatShift
            this.volume = volume.coerceIn(0f, 1.5f)
            this.manualOffsetSec = (manualOffsetMs / 1000.0).coerceIn(-0.35, 0.35)
            this.sourceSampleRate = if (sourceSampleRate in 22050..96000) {
                sourceSampleRate
            } else {
                nativeSampleRate
            }
            this.resetCursorFlag = true
        }
        ensureWorkerStartedIfNeeded()
    }

    fun updateParams(
        bpm: Double? = null,
        phaseOffsetSec: Double? = null,
        tempoMultiplier: Double? = null,
        timeSignature: Int? = null,
        downbeatShift: Int? = null,
        volume: Float? = null,
        manualOffsetMs: Double? = null,
    ) {
        synchronized(lock) {
            var scheduleChanged = false
            if (bpm != null) {
                this.bpm = bpm.coerceIn(20.0, 400.0)
                scheduleChanged = true
            }
            if (phaseOffsetSec != null) {
                this.phaseOffsetSec = phaseOffsetSec
                scheduleChanged = true
            }
            if (tempoMultiplier != null) {
                val m = tempoMultiplier.coerceIn(0.25, 4.0)
                if (abs(m - this.tempoMultiplier) > 1e-4) {
                    this.tempoMultiplier = m
                    if (!this.isSteady) {
                        this.effectiveBeatsSec = buildScaledBeats(this.rawBeatsSec, m)
                    }
                    scheduleChanged = true
                }
            }
            if (timeSignature != null) {
                this.timeSignature = timeSignature.coerceIn(0, 8)
            }
            if (downbeatShift != null) {
                this.downbeatShift = downbeatShift
            }
            if (volume != null) {
                this.volume = volume.coerceIn(0f, 1.5f)
            }
            if (manualOffsetMs != null) {
                this.manualOffsetSec = (manualOffsetMs / 1000.0).coerceIn(-0.35, 0.35)
                scheduleChanged = true
            }
            if (scheduleChanged) {
                this.resetCursorFlag = true
            }
        }
    }

    fun setEnabled(enabled: Boolean) {
        synchronized(lock) {
            if (this.enabled != enabled) {
                this.enabled = enabled
                this.resetCursorFlag = true
            }
        }
        ensureWorkerStartedIfNeeded()
    }

    fun syncPlayback(
        positionMs: Long,
        speed: Double,
        isPlaying: Boolean,
        forceSnap: Boolean,
    ) {
        val nowNs = System.nanoTime()
        val posSec = max(0.0, positionMs / 1000.0)
        val clampedSpeed = speed.coerceIn(0.25, 4.0)

        synchronized(lock) {
            val prevEstSec = if (this.hasAnchor) {
                if (this.isPlaying) {
                    this.anchorMediaSec + (nowNs - this.anchorMonoNs) * 1e-9 * this.speed
                } else {
                    this.anchorMediaSec
                }
            } else {
                posSec
            }

            val errSec = posSec - prevEstSec
            val speedChanged = abs(clampedSpeed - this.speed) > 1e-3
            val stateChanged = isPlaying != this.isPlaying

            if (forceSnap || !this.hasAnchor || stateChanged || speedChanged || !isPlaying || abs(errSec) > 0.055) {
                this.anchorMediaSec = posSec
                this.anchorMonoNs = nowNs
                if (forceSnap || !this.hasAnchor || abs(errSec) > 0.055 || !isPlaying) {
                    this.resetCursorFlag = true
                }
            } else if (abs(errSec) > 0.008) {
                // Smooth PLL correction to absorb IPC/mpv timing jitter without audible stutter
                this.anchorMediaSec = prevEstSec + errSec * 0.25
                this.anchorMonoNs = nowNs
            }

            this.speed = clampedSpeed
            this.isPlaying = isPlaying
            this.hasAnchor = true
        }
        ensureWorkerStartedIfNeeded()
    }

    fun clearTrack() {
        synchronized(lock) {
            hasTrack = false
            enabled = false
            rawBeatsSec = DoubleArray(0)
            effectiveBeatsSec = DoubleArray(0)
            resetCursorFlag = true
        }
    }

    fun release() {
        released = true
        synchronized(lock) {
            enabled = false
            isPlaying = false
            hasTrack = false
        }
        try {
            workerThread?.join(500)
        } catch (_: InterruptedException) {
        }
        workerThread = null
    }

    private fun ensureWorkerStartedIfNeeded() {
        if (released) return
        synchronized(lock) {
            if (workerThread != null && workerThread!!.isAlive) return
            if (!enabled) return
            val t = Thread(::audioLoop, "PiliMetronomeAudio")
            t.isDaemon = true
            workerThread = t
            t.start()
        }
    }

    private fun createAudioTrack(trackSampleRate: Int, useLowLatency: Boolean): Pair<AudioTrack, Int> {
        val minBufBytes = AudioTrack.getMinBufferSize(
            trackSampleRate,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(chunkFrames * 4)
        val bufBytes = max(minBufBytes, chunkFrames * 2 * 4)

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val format = AudioFormat.Builder()
            .setSampleRate(trackSampleRate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .build()

        val builder = AudioTrack.Builder()
            .setAudioAttributes(attrs)
            .setAudioFormat(format)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(bufBytes)

        // Match libmpv's AudioFlinger mixer path automatically:
        // - Source rate == device native rate (e.g. 48kHz): mpv hits FastMixer -> use LOW_LATENCY
        // - Source rate != device native rate (e.g. 44.1kHz): mpv hits NormalMixer -> use standard path
        if (useLowLatency && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }

        val track = builder.build()
        val bufferFrames = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            track.bufferSizeInFrames
        } else {
            bufBytes / 2
        }
        return Pair(track, bufferFrames)
    }

    private class ActiveVoice {
        var waveform: FloatArray? = null
        var pos: Int = 0
        var delaySamples: Int = 0
    }

    private fun audioLoop() {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        } catch (_: Throwable) {
        }

        var track: AudioTrack? = null
        var bufferFrames = chunkFrames * 4
        var activeSampleRate = -1
        var activeLowLatency = false
        var strongClick = FloatArray(0)
        var weakClick = FloatArray(0)
        try {
            val mixBuf = FloatArray(chunkFrames)
            val pcmBuf = ShortArray(chunkFrames)
            val voices = Array(6) { ActiveVoice() }

            var framesWritten = 0L
            var smoothedLatencySec = 0.030
            var lastTriggeredKey = Long.MIN_VALUE
            var prevChunkEndMediaSec = Double.NaN
            var trackActive = false

            while (!released) {
                // Take lock-free-style snapshot of playback & schedule state
                val snapEnabled: Boolean
                val snapPlaying: Boolean
                val snapHasTrack: Boolean
                val snapHasAnchor: Boolean
                val snapAnchorMediaSec: Double
                val snapAnchorMonoNs: Long
                val snapSpeed: Double
                val snapReset: Boolean
                val snapIsSteady: Boolean
                val snapBpm: Double
                val snapPhaseOffsetSec: Double
                val snapBeats: DoubleArray
                val snapMult: Double
                val snapTimeSig: Int
                val snapDownbeatShift: Int
                val snapVolume: Float
                val snapManualOffsetSec: Double
                val snapSourceRate: Int

                synchronized(lock) {
                    snapEnabled = enabled
                    snapPlaying = isPlaying
                    snapHasTrack = hasTrack
                    snapHasAnchor = hasAnchor
                    snapAnchorMediaSec = anchorMediaSec
                    snapAnchorMonoNs = anchorMonoNs
                    snapSpeed = speed
                    snapReset = resetCursorFlag
                    resetCursorFlag = false
                    snapIsSteady = isSteady
                    snapBpm = bpm
                    snapPhaseOffsetSec = phaseOffsetSec
                    snapBeats = effectiveBeatsSec
                    snapMult = tempoMultiplier
                    snapTimeSig = timeSignature
                    snapDownbeatShift = downbeatShift
                    snapVolume = volume
                    snapManualOffsetSec = manualOffsetSec
                    snapSourceRate = sourceSampleRate
                }

                val shouldRun = snapEnabled && snapPlaying && snapHasTrack && snapHasAnchor
                if (!shouldRun) {
                    if (trackActive) {
                        try {
                            track?.stop()
                            track?.flush()
                        } catch (_: IllegalStateException) {
                        }
                        for (v in voices) v.waveform = null
                        framesWritten = 0L
                        lastTriggeredKey = Long.MIN_VALUE
                        prevChunkEndMediaSec = Double.NaN
                        trackActive = false
                    }
                    try {
                        Thread.sleep(15)
                    } catch (_: InterruptedException) {
                        break
                    }
                    continue
                }

                // Recreate AudioTrack whenever source sample rate / mixer path changes
                val wantLowLatency = (snapSourceRate == nativeSampleRate)
                val wantSampleRate = snapSourceRate.coerceIn(22050, 96000)
                if (track == null || activeSampleRate != wantSampleRate || activeLowLatency != wantLowLatency) {
                    try {
                        track?.stop()
                    } catch (_: Throwable) {
                    }
                    try {
                        track?.release()
                    } catch (_: Throwable) {
                    }
                    val pair = createAudioTrack(wantSampleRate, wantLowLatency)
                    track = pair.first
                    bufferFrames = pair.second
                    activeSampleRate = wantSampleRate
                    activeLowLatency = wantLowLatency
                    strongClick = synthesizeClick(
                        sampleRate = activeSampleRate,
                        baseHz = 1560.0,
                        harmonicHz = 3120.0,
                        durationMs = 30.0,
                        decaySec = 0.0065,
                        gain = 0.88f,
                    )
                    weakClick = synthesizeClick(
                        sampleRate = activeSampleRate,
                        baseHz = 960.0,
                        harmonicHz = 1920.0,
                        durationMs = 24.0,
                        decaySec = 0.0055,
                        gain = 0.64f,
                    )
                    for (v in voices) v.waveform = null
                    smoothedLatencySec = min(0.035, bufferFrames.toDouble() / activeSampleRate.toDouble())
                    framesWritten = 0L
                    lastTriggeredKey = Long.MIN_VALUE
                    prevChunkEndMediaSec = Double.NaN
                    trackActive = false
                }

                val activeTrack = track!!
                if (!trackActive) {
                    try {
                        activeTrack.play()
                        trackActive = true
                        framesWritten = 0L
                        lastTriggeredKey = Long.MIN_VALUE
                        prevChunkEndMediaSec = Double.NaN
                    } catch (_: IllegalStateException) {
                        Thread.sleep(30)
                        continue
                    }
                }

                if (snapReset) {
                    lastTriggeredKey = Long.MIN_VALUE
                    prevChunkEndMediaSec = Double.NaN
                }

                val nowNs = System.nanoTime()

                // Measure ONLY local AudioTrack ring-buffer latency before AudioFlinger
                // (via playbackHeadPosition, excluding downstream Bluetooth A2DP sink delay
                // which affects libmpv and AudioTrack equally after AudioFlinger mixing).
                val headPos = activeTrack.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                val queuedFrames = if (framesWritten > headPos) {
                    (framesWritten - headPos).coerceIn(0L, bufferFrames.toLong())
                } else {
                    min(framesWritten, bufferFrames.toLong())
                }
                val rawLatencySec = (queuedFrames.toDouble() / activeSampleRate.toDouble())
                    .coerceIn(0.004, 0.080)
                smoothedLatencySec += (rawLatencySec - smoothedLatencySec) * 0.15

                // Current media playback time + lookahead for AudioTrack's own output buffer + user offset
                val estMediaSec = snapAnchorMediaSec + (nowNs - snapAnchorMonoNs) * 1e-9 * snapSpeed
                val chunkStartMediaSec = estMediaSec + (smoothedLatencySec + snapManualOffsetSec) * snapSpeed
                val chunkDurMediaSec = (chunkFrames.toDouble() / activeSampleRate.toDouble()) * snapSpeed
                val chunkEndMediaSec = chunkStartMediaSec + chunkDurMediaSec

                // Scan from previous chunk end if slightly behind to guarantee zero missed beats
                val scanStartSec = if (!prevChunkEndMediaSec.isNaN() &&
                    prevChunkEndMediaSec < chunkStartMediaSec &&
                    (chunkStartMediaSec - prevChunkEndMediaSec) < 0.080
                ) {
                    prevChunkEndMediaSec
                } else {
                    chunkStartMediaSec
                }
                prevChunkEndMediaSec = chunkEndMediaSec

                // Trigger clicks for any beats falling inside [scanStartSec, chunkEndMediaSec)
                if (snapIsSteady) {
                    val period = 60.0 / (snapBpm * snapMult)
                    if (period > 0.05) {
                        var k = ceil((scanStartSec - snapPhaseOffsetSec) / period).toLong()
                        var guard = 0
                        while (guard++ < 8) {
                            val beatSec = snapPhaseOffsetSec + k * period
                            if (beatSec >= chunkEndMediaSec) break
                            if (beatSec >= scanStartSec && k > lastTriggeredKey) {
                                val offsetSamples = (((beatSec - chunkStartMediaSec) / snapSpeed) * activeSampleRate)
                                    .roundToInt()
                                    .coerceIn(0, chunkFrames - 1)
                                val isStrong = snapTimeSig > 0 &&
                                    floorMod(k - snapDownbeatShift.toLong(), snapTimeSig) == 0
                                triggerVoice(voices, if (isStrong) strongClick else weakClick, offsetSamples)
                                lastTriggeredKey = k
                            }
                            k++
                        }
                    }
                } else if (snapBeats.isNotEmpty()) {
                    var idx = lowerBound(snapBeats, scanStartSec)
                    var guard = 0
                    while (idx < snapBeats.size && guard++ < 8) {
                        val beatSec = snapBeats[idx]
                        if (beatSec >= chunkEndMediaSec) break
                        val key = idx.toLong()
                        if (key > lastTriggeredKey) {
                            val offsetSamples = (((beatSec - chunkStartMediaSec) / snapSpeed) * activeSampleRate)
                                .roundToInt()
                                .coerceIn(0, chunkFrames - 1)
                            val isStrong = snapTimeSig > 0 &&
                                floorMod(key - snapDownbeatShift.toLong(), snapTimeSig) == 0
                            triggerVoice(voices, if (isStrong) strongClick else weakClick, offsetSamples)
                            lastTriggeredKey = key
                        }
                        idx++
                    }
                }

                // Mix active click voices into chunk buffer
                Arrays.fill(mixBuf, 0f)
                for (v in voices) {
                    val wf = v.waveform ?: continue
                    var sampleIdx = v.delaySamples
                    v.delaySamples = 0
                    var wfPos = v.pos
                    while (sampleIdx < chunkFrames && wfPos < wf.size) {
                        mixBuf[sampleIdx] += wf[wfPos] * snapVolume
                        sampleIdx++
                        wfPos++
                    }
                    if (wfPos >= wf.size) {
                        v.waveform = null
                    } else {
                        v.pos = wfPos
                    }
                }

                for (i in 0 until chunkFrames) {
                    val s = mixBuf[i].coerceIn(-0.98f, 0.98f)
                    pcmBuf[i] = (s * 32767f).toInt().toShort()
                }

                val written = activeTrack.write(pcmBuf, 0, chunkFrames)
                if (written > 0) {
                    framesWritten += written
                } else {
                    Thread.sleep(10)
                }
            }
        } catch (_: Throwable) {
            // Audio device error or thread interrupted
        } finally {
            try {
                track?.stop()
            } catch (_: Throwable) {
            }
            try {
                track?.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun triggerVoice(voices: Array<ActiveVoice>, waveform: FloatArray, delaySamples: Int) {
        var slot = voices.firstOrNull { it.waveform == null }
        if (slot == null) {
            // Steal oldest voice (furthest along in its decay tail)
            slot = voices.maxBy { it.pos }
        }
        slot.waveform = waveform
        slot.pos = 0
        slot.delaySamples = delaySamples
    }

    private fun floorMod(x: Long, m: Int): Int {
        val r = (x % m).toInt()
        return if (r < 0) r + m else r
    }

    private fun lowerBound(arr: DoubleArray, target: Double): Int {
        var lo = 0
        var hi = arr.size
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (arr[mid] < target) lo = mid + 1 else hi = mid
        }
        return lo
    }

    private fun buildScaledBeats(raw: DoubleArray, mult: Double): DoubleArray {
        if (raw.isEmpty() || abs(mult - 1.0) < 1e-3) return raw
        if (mult > 1.5) {
            // 2x: insert midpoint between every adjacent pair of beats
            val out = DoubleArray(raw.size * 2 - 1)
            for (i in raw.indices) {
                out[i * 2] = raw[i]
                if (i + 1 < raw.size) {
                    out[i * 2 + 1] = 0.5 * (raw[i] + raw[i + 1])
                }
            }
            return out
        }
        if (mult < 0.75) {
            // 0.5x: keep every 2nd beat
            val count = (raw.size + 1) / 2
            return DoubleArray(count) { i -> raw[i * 2] }
        }
        return raw
    }

    companion object {
        private fun synthesizeClick(
            sampleRate: Int,
            baseHz: Double,
            harmonicHz: Double,
            durationMs: Double,
            decaySec: Double,
            gain: Float,
        ): FloatArray {
            val len = max(32, (sampleRate * durationMs / 1000.0).roundToInt())
            val attackSamples = max(1, (sampleRate * 0.0008).roundToInt()) // 0.8ms smooth attack
            val out = FloatArray(len)
            for (i in 0 until len) {
                val t = i.toDouble() / sampleRate.toDouble()
                val attack = if (i < attackSamples) i.toDouble() / attackSamples else 1.0
                val env = attack * exp(-t / decaySec)
                // Crisp woodblock tone: fundamental + fast-decaying 2nd harmonic + brief initial body
                val body = sin(2.0 * PI * baseHz * t) +
                    0.35 * exp(-t / (decaySec * 0.45)) * sin(2.0 * PI * harmonicHz * t)
                out[i] = (body * env * gain).toFloat()
            }
            return out
        }
    }
}
