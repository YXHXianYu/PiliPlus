package com.example.piliplus.metronome

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Streaming SuperFlux onset strength extractor (22050 Hz, 1024-pt FFT, 256-sample hop).
 *
 * Also accumulates low-frequency (kick/bass) onset energy separately to help infer
 * Beat 1 (downbeat) accent alignment in 4/4 time.
 */
class StreamingOnsetExtractor(
    val sampleRate: Int = AudioDecoder.TARGET_SAMPLE_RATE,
    val fftSize: Int = 1024,
    val hopSize: Int = 256,
) {
    val frameRate: Double = sampleRate.toDouble() / hopSize.toDouble()

    private val numBins = fftSize / 2 + 1
    private val numBands = 36

    private val hannWindow = FloatArray(fftSize) { i ->
        (0.5 * (1.0 - cos(2.0 * PI * i / (fftSize - 1)))).toFloat()
    }

    // Triangular Mel-like filterbank (30 Hz .. 8000 Hz)
    private val bandStarts = IntArray(numBands)
    private val bandEnds = IntArray(numBands)
    private val bandWeights: Array<FloatArray>
    private val bandImportance = FloatArray(numBands)
    private val lowBandCount: Int

    // Precomputed radix-2 FFT tables
    private val bitRev = IntArray(fftSize)
    private val cosTable = FloatArray(fftSize / 2)
    private val sinTable = FloatArray(fftSize / 2)

    // Working buffers
    private val frameBuf = FloatArray(fftSize)
    private var frameFill = 0
    private val fftRe = FloatArray(fftSize)
    private val fftIm = FloatArray(fftSize)
    private val mag = FloatArray(numBins)

    // History of 2 previous log-band spectra for SuperFlux lag=2 (23ms attack rise)
    private var prev2Bands = FloatArray(numBands)
    private var prev1Bands = FloatArray(numBands)
    private var currBands = FloatArray(numBands)
    private var frameCounter = 0

    // Dynamic float arrays for frame-level envelopes
    private var fluxArr = FloatArray(16384)
    private var lowFluxArr = FloatArray(16384)
    private var rmsArr = FloatArray(16384)
    var frameCount: Int = 0
        private set

    init {
        val bits = Integer.numberOfTrailingZeros(fftSize)
        for (i in 0 until fftSize) {
            bitRev[i] = Integer.reverse(i) ushr (32 - bits)
        }
        for (i in 0 until fftSize / 2) {
            val angle = -2.0 * PI * i / fftSize
            cosTable[i] = cos(angle).toFloat()
            sinTable[i] = sin(angle).toFloat()
        }

        fun hzToMel(hz: Double) = 2595.0 * ln(1.0 + hz / 700.0) / ln(10.0)
        fun melToHz(mel: Double) = 700.0 * (10.0.pow(mel / 2595.0) - 1.0)

        val melMin = hzToMel(30.0)
        val melMax = hzToMel(min(8000.0, sampleRate * 0.45))
        val binFreq = sampleRate.toDouble() / fftSize.toDouble()
        val centers = DoubleArray(numBands + 2) { i ->
            melToHz(melMin + (melMax - melMin) * i / (numBands + 1))
        }

        var lowCount = 0
        bandWeights = Array(numBands) { b ->
            val leftHz = centers[b]
            val midHz = centers[b + 1]
            val rightHz = centers[b + 2]
            if (midHz <= 165.0) lowCount++

            // Emphasize kick/bass slightly, keep mids strong for melody/piano/guitar, tame hi-hat noise
            bandImportance[b] = when {
                midHz < 220.0 -> 1.35f
                midHz < 2500.0 -> 1.00f
                else -> 0.72f
            }

            val startBin = max(1, (leftHz / binFreq).toInt())
            val endBin = min(numBins - 1, (rightHz / binFreq).toInt() + 1)
            bandStarts[b] = startBin
            bandEnds[b] = max(startBin, endBin)

            val len = bandEnds[b] - bandStarts[b] + 1
            val w = FloatArray(len)
            var sum = 0f
            for (k in startBin..bandEnds[b]) {
                val f = k * binFreq
                val weight = when {
                    f <= leftHz || f >= rightHz -> 0f
                    f < midHz -> ((f - leftHz) / (midHz - leftHz)).toFloat()
                    else -> ((rightHz - f) / (rightHz - midHz)).toFloat()
                }
                w[k - startBin] = weight
                sum += weight
            }
            if (sum > 1e-6f) {
                for (j in w.indices) w[j] /= sum
            }
            w
        }
        lowBandCount = lowCount.coerceIn(1, numBands)
    }

    fun feed(samples: FloatArray, count: Int) {
        var i = 0
        while (i < count) {
            val need = fftSize - frameFill
            val copy = min(need, count - i)
            System.arraycopy(samples, i, frameBuf, frameFill, copy)
            frameFill += copy
            i += copy
            if (frameFill == fftSize) {
                processFrame()
                // Shift by hopSize
                System.arraycopy(frameBuf, hopSize, frameBuf, 0, fftSize - hopSize)
                frameFill = fftSize - hopSize
            }
        }
    }

    private fun processFrame() {
        var energy = 0.0
        for (i in 0 until fftSize) {
            val s = frameBuf[i]
            energy += s * s
            val rev = bitRev[i]
            fftRe[rev] = s * hannWindow[i]
            fftIm[rev] = 0f
        }
        val rms = sqrt(energy / fftSize).toFloat()

        // Iterative in-place Radix-2 FFT
        var size = 2
        while (size <= fftSize) {
            val half = size ushr 1
            val tableStep = fftSize / size
            var start = 0
            while (start < fftSize) {
                var k = 0
                for (j in 0 until half) {
                    val c = cosTable[k]
                    val s = sinTable[k]
                    val uIdx = start + j
                    val vIdx = uIdx + half
                    val vRe = fftRe[vIdx]
                    val vIm = fftIm[vIdx]
                    val tRe = vRe * c - vIm * s
                    val tIm = vRe * s + vIm * c
                    fftRe[vIdx] = fftRe[uIdx] - tRe
                    fftIm[vIdx] = fftIm[uIdx] - tIm
                    fftRe[uIdx] += tRe
                    fftIm[uIdx] += tIm
                    k += tableStep
                }
                start += size
            }
            size = size shl 1
        }

        for (k in 0 until numBins) {
            val re = fftRe[k]
            val im = fftIm[k]
            mag[k] = sqrt(re * re + im * im)
        }

        // Compute log-compressed Mel band energies
        for (b in 0 until numBands) {
            val start = bandStarts[b]
            val end = bandEnds[b]
            val w = bandWeights[b]
            var bandSum = 0f
            for (k in start..end) {
                bandSum += mag[k] * w[k - start]
            }
            currBands[b] = ln(1.0 + 100.0 * bandSum).toFloat()
        }

        // SuperFlux: 3-band max filter on reference frame (lag=2 frames ≈ 23ms)
        var totalFlux = 0f
        var lowFlux = 0f
        if (frameCounter >= 2) {
            for (b in 0 until numBands) {
                var ref = prev2Bands[b]
                if (b > 0 && prev2Bands[b - 1] > ref) ref = prev2Bands[b - 1]
                if (b + 1 < numBands && prev2Bands[b + 1] > ref) ref = prev2Bands[b + 1]
                val diff = currBands[b] - ref
                if (diff > 0f) {
                    val weighted = diff * bandImportance[b]
                    totalFlux += weighted
                    if (b < lowBandCount) {
                        lowFlux += diff
                    }
                }
            }
        }

        // Rotate band history without allocating
        val tmp = prev2Bands
        prev2Bands = prev1Bands
        prev1Bands = currBands
        currBands = tmp
        frameCounter++

        if (frameCount == fluxArr.size) {
            val newSize = fluxArr.size * 2
            fluxArr = fluxArr.copyOf(newSize)
            lowFluxArr = lowFluxArr.copyOf(newSize)
            rmsArr = rmsArr.copyOf(newSize)
        }
        fluxArr[frameCount] = totalFlux
        lowFluxArr[frameCount] = lowFlux
        rmsArr[frameCount] = rms
        frameCount++
    }

    fun getFluxCopy(): FloatArray = fluxArr.copyOf(frameCount)
    fun getLowFluxCopy(): FloatArray = lowFluxArr.copyOf(frameCount)
    fun getRmsCopy(): FloatArray = rmsArr.copyOf(frameCount)
}

data class BpmAnalysisResult(
    val bpm: Double,
    val phaseOffsetSec: Double,
    val isSteady: Boolean,
    val confidence: Double,
    val downbeatIndex: Int,
    val beatsSec: DoubleArray,
    val durationSec: Double,
)

/**
 * Hybrid DSP BPM & Beat Tracker:
 * 1. Adaptive-thresholded SuperFlux onset envelope
 * 2. Multi-harmonic autocorrelation + Ellis log-normal tempo prior (55..210 BPM)
 * 3. Ellis (2007) dynamic programming beat tracking (librosa-compatible core)
 * 4. Robust linear grid fitting (RANSAC / Huber) to detect steady-tempo tracks:
 *    - Studio/DAW tracks lock onto a zero-jitter exact grid + fine 1ms onset phase alignment
 *    - Live/variable tracks retain smoothed DP beats with intro/outro extrapolation
 * 5. Downbeat (Beat 1) residue estimation in 4/4 via low-frequency & total onset emphasis
 */
object BpmAnalyzer {
    private const val MIN_BPM = 55.0
    private const val MAX_BPM = 210.0
    private const val PRIOR_CENTER_BPM = 118.0
    private const val PRIOR_OCTAVE_STD = 0.85
    private const val DP_TIGHTNESS = 100.0

    fun analyze(
        extractor: StreamingOnsetExtractor,
        firstPtsSec: Double,
        durationSec: Double,
    ): BpmAnalysisResult {
        val n = extractor.frameCount
        val frameRate = extractor.frameRate
        if (n < (frameRate * 2.5).toInt()) {
            throw AudioDecoder.AnalysisException("DURATION_TOO_SHORT", "有效音频过短，无法识别 BPM")
        }

        val rawFlux = extractor.getFluxCopy()
        val rawLowFlux = extractor.getLowFluxCopy()
        val rms = extractor.getRmsCopy()

        // 1. Silence check
        var rmsSum = 0.0
        var maxRms = 0f
        for (i in 0 until n) {
            rmsSum += rms[i]
            if (rms[i] > maxRms) maxRms = rms[i]
        }
        if (maxRms < 1e-4f || rmsSum / n < 1e-5) {
            throw AudioDecoder.AnalysisException("SILENT_AUDIO", "音频几乎为静音，无法识别 BPM")
        }

        // 2. Adaptive mean subtraction & normalization for onset strength envelope
        val odf = adaptiveNormalize(rawFlux, windowHalf = (frameRate * 0.45).roundToInt())
        val lowOdf = adaptiveNormalize(rawLowFlux, windowHalf = (frameRate * 0.45).roundToInt())

        // Verify onset envelope actually has rhythmic variance
        var odfEnergy = 0.0
        for (v in odf) odfEnergy += v * v
        if (odfEnergy / n < 1e-4) {
            throw AudioDecoder.AnalysisException("NO_RHYTHM", "音频缺乏明显节奏变化，无法可靠识别 BPM")
        }

        // 3. Multi-harmonic autocorrelation tempogram + Ellis perceptual prior
        val minLag = max(4, (60.0 * frameRate / MAX_BPM).toInt())
        val maxLag = min(n / 4, (60.0 * frameRate / MIN_BPM).toInt() + 1)
        if (maxLag <= minLag + 2) {
            throw AudioDecoder.AnalysisException("DURATION_TOO_SHORT", "音频过短，无法完成节拍周期估计")
        }

        val acMax = min(n / 2, maxLag * 4 + 4)
        val ac = DoubleArray(acMax + 1)
        var ac0 = 0.0
        for (i in 0 until n) ac0 += odf[i].toDouble() * odf[i].toDouble()
        ac[0] = 1.0
        val invAc0 = if (ac0 > 1e-9) 1.0 / ac0 else 0.0

        for (lag in 1..acMax) {
            var sum = 0.0
            val limit = n - lag
            var i = 0
            while (i < limit) {
                sum += odf[i] * odf[i + lag]
                i++
            }
            // Mild overlap bias correction while keeping long-lag variance bounded
            ac[lag] = (sum * invAc0) * (n.toDouble() / limit.toDouble()).pow(0.25)
        }

        // 3-point triangular smoothing of autocorrelation
        val acSmooth = DoubleArray(ac.size)
        for (lag in 1 until ac.size - 1) {
            acSmooth[lag] = 0.25 * ac[lag - 1] + 0.5 * ac[lag] + 0.25 * ac[lag + 1]
        }

        // Evaluate comb-filter tempo salience with Ellis log-normal prior
        val tempoScore = DoubleArray(maxLag + 2)
        var bestLag = minLag
        var bestScore = -1.0
        var totalScore = 0.0

        for (lag in minLag..maxLag) {
            val bpm = 60.0 * frameRate / lag
            val logOct = ln(bpm / PRIOR_CENTER_BPM) / ln(2.0)
            val prior = exp(-0.5 * (logOct / PRIOR_OCTAVE_STD).pow(2))

            var comb = acSmooth[lag]
            if (lag * 2 < acSmooth.size) comb += 0.50 * acSmooth[lag * 2]
            if (lag * 3 < acSmooth.size) comb += 0.30 * acSmooth[lag * 3]
            if (lag * 4 < acSmooth.size) comb += 0.25 * acSmooth[lag * 4]
            if (lag / 2 >= 2) comb += 0.12 * acSmooth[lag / 2]

            val score = max(0.0, comb) * prior
            tempoScore[lag] = score
            totalScore += score
            if (score > bestScore) {
                bestScore = score
                bestLag = lag
            }
        }

        // Parabolic peak interpolation for fractional period estimate
        var refinedLag = bestLag.toDouble()
        if (bestLag in (minLag + 1) until maxLag) {
            val y0 = tempoScore[bestLag - 1]
            val y1 = tempoScore[bestLag]
            val y2 = tempoScore[bestLag + 1]
            val denom = y0 - 2.0 * y1 + y2
            if (abs(denom) > 1e-12) {
                val delta = (0.5 * (y0 - y2) / denom).coerceIn(-0.5, 0.5)
                refinedLag = bestLag + delta
            }
        }
        val estimatedBpm = (60.0 * frameRate / refinedLag).coerceIn(MIN_BPM, MAX_BPM)

        // 4. Ellis (2007) Dynamic Programming beat tracking
        val dpBeatFrames = runEllisDp(odf, refinedLag)
        if (dpBeatFrames.size < 4) {
            throw AudioDecoder.AnalysisException("NO_RHYTHM", "未能检测到足够多的有效拍点")
        }

        // Convert frame centers to timestamps (adding FFT center offset + firstPtsSec)
        val frameCenterOffsetSec = (extractor.fftSize * 0.5) / extractor.sampleRate.toDouble()
        val rawBeatTimes = DoubleArray(dpBeatFrames.size) { idx ->
            val f = dpBeatFrames[idx]
            // Snap each DP beat to strongest onset peak within ±2 frames (~±23ms)
            val snapped = snapToLocalPeak(odf, f, radius = 2)
            firstPtsSec + snapped / frameRate + frameCenterOffsetSec
        }
        val beatStrengths = DoubleArray(dpBeatFrames.size) { idx ->
            val f = dpBeatFrames[idx].coerceIn(0, n - 1)
            odf[f].toDouble()
        }

        // 5. Steady-tempo detection via robust linear grid regression (RANSAC-like)
        val steadyFit = fitSteadyGrid(
            beatTimes = rawBeatTimes,
            beatStrengths = beatStrengths,
            expectedPeriod = 60.0 / estimatedBpm,
        )

        val avgScore = totalScore / max(1, (maxLag - minLag + 1))
        val acConfidence = ((bestScore / max(1e-6, avgScore * 3.0)).coerceIn(0.0, 1.0))

        val finalBpm: Double
        val finalPhaseOffsetSec: Double
        val isSteady: Boolean
        val finalBeatsSec: DoubleArray
        val confidence: Double

        if (steadyFit != null && steadyFit.inlierRatio >= 0.75 && steadyFit.inlierCount >= 10) {
            isSteady = true
            val period = steadyFit.period
            finalBpm = ((60.0 / period) * 10.0).roundToInt() / 10.0
            val finePeriod = 60.0 / finalBpm

            // Fine 1ms phase cross-correlation against raw high-res onset envelope
            val refinedOffset = refineGridPhase(
                odf = odf,
                frameRate = frameRate,
                frameCenterOffsetSec = frameCenterOffsetSec,
                firstPtsSec = firstPtsSec,
                period = finePeriod,
                initialOffset = steadyFit.offset,
                durationSec = durationSec,
            )
            finalPhaseOffsetSec = ((refinedOffset % finePeriod) + finePeriod) % finePeriod
            finalBeatsSec = generateSteadyBeats(finalPhaseOffsetSec, finePeriod, firstPtsSec + durationSec)
            confidence = (0.4 * acConfidence + 0.6 * steadyFit.inlierRatio).coerceIn(0.0, 1.0)
        } else {
            isSteady = false
            finalBpm = (estimatedBpm * 10.0).roundToInt() / 10.0
            finalBeatsSec = extrapolateBeats(rawBeatTimes, 60.0 / finalBpm, firstPtsSec, firstPtsSec + durationSec)
            finalPhaseOffsetSec = if (finalBeatsSec.isNotEmpty()) finalBeatsSec[0] else firstPtsSec
            confidence = (0.5 * acConfidence + 0.5 * (steadyFit?.inlierRatio ?: 0.3)).coerceIn(0.0, 1.0)
        }

        // 6. Estimate Beat 1 (downbeat residue mod 4) using low-frequency & total onset emphasis
        val downbeatIndex = estimateDownbeatResidue(
            beatsSec = finalBeatsSec,
            odf = odf,
            lowOdf = lowOdf,
            frameRate = frameRate,
            firstPtsSec = firstPtsSec,
            frameCenterOffsetSec = frameCenterOffsetSec,
        )

        return BpmAnalysisResult(
            bpm = finalBpm,
            phaseOffsetSec = finalPhaseOffsetSec,
            isSteady = isSteady,
            confidence = confidence,
            downbeatIndex = downbeatIndex,
            beatsSec = finalBeatsSec,
            durationSec = durationSec,
        )
    }

    private fun adaptiveNormalize(input: FloatArray, windowHalf: Int): FloatArray {
        val n = input.size
        val prefix = DoubleArray(n + 1)
        for (i in 0 until n) prefix[i + 1] = prefix[i] + input[i]

        val out = FloatArray(n)
        var sum = 0.0
        var sumSq = 0.0
        for (i in 0 until n) {
            val l = max(0, i - windowHalf)
            val r = min(n, i + windowHalf + 1)
            val localMean = (prefix[r] - prefix[l]) / (r - l)
            val v = max(0.0, input[i] - localMean)
            out[i] = v.toFloat()
            sum += v
            sumSq += v * v
        }
        val mean = sum / max(1, n)
        val std = sqrt(max(0.0, sumSq / max(1, n) - mean * mean))
        val scale = max(1e-5, mean + 2.0 * std).toFloat()
        for (i in 0 until n) {
            out[i] = (out[i] / scale).coerceAtMost(4.0f)
        }
        return out
    }

    private fun runEllisDp(odf: FloatArray, periodFrames: Double): IntArray {
        val n = odf.size
        // Smooth onset envelope with narrow Gaussian (sigma = period / 32)
        val sigma = max(0.8, periodFrames / 32.0)
        val halfWin = max(1, (sigma * 3.0).roundToInt())
        val kernel = FloatArray(halfWin * 2 + 1) { k ->
            val d = (k - halfWin) / sigma
            exp(-0.5 * d * d).toFloat()
        }
        val localScore = FloatArray(n)
        for (i in 0 until n) {
            var acc = 0f
            for (k in -halfWin..halfWin) {
                val idx = i + k
                if (idx in 0 until n) {
                    acc += odf[idx] * kernel[k + halfWin]
                }
            }
            localScore[i] = acc
        }

        val minStep = max(2, (periodFrames * 0.5).roundToInt())
        val maxStep = max(minStep + 1, (periodFrames * 2.0).roundToInt())
        val penaltyTable = DoubleArray(maxStep + 1)
        for (d in minStep..maxStep) {
            val ratio = ln(d.toDouble() / periodFrames)
            penaltyTable[d] = -DP_TIGHTNESS * ratio * ratio
        }

        val cumScore = DoubleArray(n)
        val backlink = IntArray(n) { -1 }

        for (t in 0 until n) {
            var bestPrevScore = 0.0
            var bestPrev = -1
            val startP = max(0, t - maxStep)
            val endP = t - minStep
            if (endP >= startP) {
                bestPrevScore = Double.NEGATIVE_INFINITY
                for (p in startP..endP) {
                    val s = cumScore[p] + penaltyTable[t - p]
                    if (s > bestPrevScore) {
                        bestPrevScore = s
                        bestPrev = p
                    }
                }
            }
            if (bestPrev < 0) {
                cumScore[t] = localScore[t].toDouble()
            } else {
                cumScore[t] = localScore[t].toDouble() + bestPrevScore
                backlink[t] = bestPrev
            }
        }

        // Start backtracking from highest score in the last ~2 periods
        val tailStart = max(0, n - (periodFrames * 2.5).roundToInt())
        var bestEnd = n - 1
        var bestEndScore = Double.NEGATIVE_INFINITY
        for (t in tailStart until n) {
            if (cumScore[t] > bestEndScore) {
                bestEndScore = cumScore[t]
                bestEnd = t
            }
        }

        val rev = ArrayList<Int>(max(16, (n / periodFrames).toInt() + 4))
        var cur = bestEnd
        while (cur >= 0) {
            rev.add(cur)
            cur = backlink[cur]
        }
        rev.reverse()
        return rev.toIntArray()
    }

    private fun snapToLocalPeak(odf: FloatArray, center: Int, radius: Int): Double {
        val lo = max(0, center - radius)
        val hi = min(odf.size - 1, center + radius)
        var best = center
        var bestVal = odf[center]
        for (i in lo..hi) {
            if (odf[i] > bestVal) {
                bestVal = odf[i]
                best = i
            }
        }
        // Parabolic sub-frame refinement around best peak
        if (best in 1 until (odf.size - 1)) {
            val y0 = odf[best - 1].toDouble()
            val y1 = odf[best].toDouble()
            val y2 = odf[best + 1].toDouble()
            val denom = y0 - 2.0 * y1 + y2
            if (abs(denom) > 1e-9) {
                val delta = (0.5 * (y0 - y2) / denom).coerceIn(-0.5, 0.5)
                return best + delta
            }
        }
        return best.toDouble()
    }

    private data class GridFit(
        val period: Double,
        val offset: Double,
        val inlierRatio: Double,
        val inlierCount: Int,
    )

    private fun fitSteadyGrid(
        beatTimes: DoubleArray,
        beatStrengths: DoubleArray,
        expectedPeriod: Double,
    ): GridFit? {
        if (beatTimes.size < 8) return null

        // Focus on active beats (top 75% by onset strength, ignoring quiet intro/outro)
        val sortedStr = beatStrengths.sortedArray()
        val threshold = sortedStr[(sortedStr.size * 0.25).toInt()] * 0.6
        val activeIndices = ArrayList<Int>(beatTimes.size)
        for (i in beatTimes.indices) {
            if (beatStrengths[i] >= threshold) activeIndices.add(i)
        }
        if (activeIndices.size < 8) return null

        // Estimate initial period from median consecutive beat interval
        val diffs = ArrayList<Double>(activeIndices.size)
        for (i in 1 until beatTimes.size) {
            val dt = beatTimes[i] - beatTimes[i - 1]
            if (dt in (expectedPeriod * 0.85)..(expectedPeriod * 1.15)) {
                diffs.add(dt)
            }
        }
        if (diffs.size < 6) return null
        diffs.sort()
        val initPeriod = diffs[diffs.size / 2]

        // Pick a strong anchor beat near the middle of active beats
        var bestPhaseCount = -1
        var bestAnchor = beatTimes[activeIndices[activeIndices.size / 2]]
        val sampleStep = max(1, activeIndices.size / 24)
        for (idxPos in activeIndices.indices step sampleStep) {
            val anchor = beatTimes[activeIndices[idxPos]]
            var count = 0
            for (bi in activeIndices) {
                val k = ((beatTimes[bi] - anchor) / initPeriod).roundToInt()
                val err = abs(beatTimes[bi] - (anchor + k * initPeriod))
                if (err <= 0.032) count++
            }
            if (count > bestPhaseCount) {
                bestPhaseCount = count
                bestAnchor = anchor
            }
        }

        // Weighted least-squares refinement over inliers: t_i ≈ offset + k_i * period
        var period = initPeriod
        var offset = bestAnchor
        var inlierCount = 0
        for (iter in 0 until 2) {
            val tol = if (iter == 0) 0.038 else 0.028
            var sw = 0.0
            var sk = 0.0
            var st = 0.0
            var skk = 0.0
            var skt = 0.0
            inlierCount = 0
            for (bi in activeIndices) {
                val t = beatTimes[bi]
                val k = ((t - offset) / period).roundToInt().toDouble()
                val err = abs(t - (offset + k * period))
                if (err <= tol) {
                    val w = 0.5 + beatStrengths[bi]
                    sw += w
                    sk += w * k
                    st += w * t
                    skk += w * k * k
                    skt += w * k * t
                    inlierCount++
                }
            }
            val det = sw * skk - sk * sk
            if (inlierCount < 8 || abs(det) < 1e-9) return null
            val newPeriod = (sw * skt - sk * st) / det
            val newOffset = (st - newPeriod * sk) / sw
            if (newPeriod !in (expectedPeriod * 0.85)..(expectedPeriod * 1.15)) return null
            period = newPeriod
            offset = newOffset
        }

        // Recompute inlier ratio across active beats (tolerance ±28ms)
        var finalInliers = 0
        for (bi in activeIndices) {
            val k = ((beatTimes[bi] - offset) / period).roundToInt()
            if (abs(beatTimes[bi] - (offset + k * period)) <= 0.028) {
                finalInliers++
            }
        }

        return GridFit(
            period = period,
            offset = offset,
            inlierRatio = finalInliers.toDouble() / activeIndices.size.toDouble(),
            inlierCount = finalInliers,
        )
    }

    private fun refineGridPhase(
        odf: FloatArray,
        frameRate: Double,
        frameCenterOffsetSec: Double,
        firstPtsSec: Double,
        period: Double,
        initialOffset: Double,
        durationSec: Double,
    ): Double {
        val baseOffset = ((initialOffset % period) + period) % period
        val endSec = firstPtsSec + durationSec
        var bestDelta = 0.0
        var bestScore = Double.NEGATIVE_INFINITY

        // Sweep ±22ms in 1ms steps to align grid precisely to acoustic onset transients
        for (ms in -22..22) {
            val delta = ms * 0.001
            val start = baseOffset + delta
            var score = 0.0
            var t = start
            while (t < endSec) {
                val f = (t - firstPtsSec - frameCenterOffsetSec) * frameRate
                val i0 = f.toInt()
                if (i0 in 0 until (odf.size - 1)) {
                    val frac = f - i0
                    score += odf[i0] * (1.0 - frac) + odf[i0 + 1] * frac
                }
                t += period
            }
            if (score > bestScore) {
                bestScore = score
                bestDelta = delta
            }
        }
        return baseOffset + bestDelta
    }

    private fun generateSteadyBeats(phaseOffsetSec: Double, period: Double, endSec: Double): DoubleArray {
        val list = ArrayList<Double>(((endSec / period).toInt() + 4).coerceAtLeast(16))
        var t = phaseOffsetSec
        while (t < 0.0) t += period
        while (t <= endSec) {
            list.add(t)
            t += period
        }
        return list.toDoubleArray()
    }

    private fun extrapolateBeats(
        beats: DoubleArray,
        fallbackPeriod: Double,
        startSec: Double,
        endSec: Double,
    ): DoubleArray {
        val result = ArrayList<Double>(beats.size + 32)
        // Backward extrapolate into quiet intro so user can count in
        val firstPeriod = if (beats.size >= 4) {
            ((beats[3] - beats[0]) / 3.0).coerceIn(fallbackPeriod * 0.8, fallbackPeriod * 1.2)
        } else {
            fallbackPeriod
        }
        val prefix = ArrayList<Double>()
        var t = beats[0] - firstPeriod
        while (t >= max(0.0, startSec)) {
            prefix.add(t)
            t -= firstPeriod
        }
        prefix.reverse()
        result.addAll(prefix)
        for (b in beats) result.add(b)

        // Forward extrapolate to end of audio
        val lastPeriod = if (beats.size >= 4) {
            ((beats[beats.size - 1] - beats[beats.size - 4]) / 3.0)
                .coerceIn(fallbackPeriod * 0.8, fallbackPeriod * 1.2)
        } else {
            fallbackPeriod
        }
        t = beats[beats.size - 1] + lastPeriod
        while (t <= endSec) {
            result.add(t)
            t += lastPeriod
        }
        return result.toDoubleArray()
    }

    private fun estimateDownbeatResidue(
        beatsSec: DoubleArray,
        odf: FloatArray,
        lowOdf: FloatArray,
        frameRate: Double,
        firstPtsSec: Double,
        frameCenterOffsetSec: Double,
    ): Int {
        if (beatsSec.size < 8) return 0
        val residueScores = DoubleArray(4)
        for (i in beatsSec.indices) {
            val f = ((beatsSec[i] - firstPtsSec - frameCenterOffsetSec) * frameRate).roundToInt()
            if (f in 1 until (odf.size - 1)) {
                val total = max(odf[f], max(odf[f - 1], odf[f + 1])).toDouble()
                val low = max(lowOdf[f], max(lowOdf[f - 1], lowOdf[f + 1])).toDouble()
                // Beat 1 in 4/4 tends to have strongest combined bass + overall attack
                residueScores[i % 4] += 0.65 * low + 0.35 * total
            }
        }
        var best = 0
        for (r in 1..3) {
            if (residueScores[r] > residueScores[best]) best = r
        }
        return best
    }
}
