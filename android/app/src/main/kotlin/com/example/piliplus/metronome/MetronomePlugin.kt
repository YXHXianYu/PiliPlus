package com.example.piliplus.metronome

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Flutter MethodChannel bridge for Android BPM analysis + low-latency metronome engine.
 * Channel name: `com.example.piliplus/metronome`
 */
class MetronomePlugin(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val analyzerExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PiliBpmAnalyzer").apply { isDaemon = true }
    }
    private val currentCancel = AtomicReference<AtomicBoolean?>(null)
    private val engine = MetronomeEngine()

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getNativeSampleRate" -> result.success(engine.nativeSampleRate)
            "analyze" -> handleAnalyze(call, result)
            "cancelAnalyze" -> {
                currentCancel.getAndSet(null)?.set(true)
                result.success(null)
            }
            "configureTrack" -> handleConfigureTrack(call, result)
            "updateParams" -> handleUpdateParams(call, result)
            "setEnabled" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                engine.setEnabled(enabled)
                result.success(null)
            }
            "syncPlayback" -> {
                val posMs = (call.argument<Number>("positionMs") ?: 0L).toLong()
                val speed = (call.argument<Number>("speed") ?: 1.0).toDouble()
                val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                val forceSnap = call.argument<Boolean>("forceSnap") ?: false
                engine.syncPlayback(posMs, speed, isPlaying, forceSnap)
                result.success(null)
            }
            "clearTrack" -> {
                engine.clearTrack()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleAnalyze(call: MethodCall, result: MethodChannel.Result) {
        val source = call.argument<String>("source")
        if (source.isNullOrEmpty()) {
            result.error("INVALID_SOURCE", "音频地址为空", null)
            return
        }
        val rawHeaders = call.argument<Map<*, *>>("headers")
        val headers = HashMap<String, String>()
        if (rawHeaders != null) {
            for ((k, v) in rawHeaders) {
                if (k is String && v is String) headers[k] = v
            }
        }
        val expectedDurationSec = (call.argument<Number>("durationSec") ?: 0.0).toDouble()
        val isFileSource = call.argument<Boolean>("isFileSource") ?: false

        // Cancel any previously running analysis job
        val cancelFlag = AtomicBoolean(false)
        currentCancel.getAndSet(cancelFlag)?.set(true)

        analyzerExecutor.execute {
            val startMs = System.currentTimeMillis()
            try {
                val extractor = StreamingOnsetExtractor()
                val summary = AudioDecoder.decodeToOnsetExtractor(
                    context = context.applicationContext,
                    source = source,
                    headers = headers,
                    expectedDurationSec = expectedDurationSec,
                    isFileSource = isFileSource,
                    cancelled = cancelFlag,
                    extractor = extractor,
                )
                if (cancelFlag.get()) {
                    throw AudioDecoder.AnalysisException("CANCELLED", "分析已取消")
                }
                val analysis = BpmAnalyzer.analyze(
                    extractor = extractor,
                    firstPtsSec = summary.firstPtsSec,
                    durationSec = summary.durationSec,
                )
                val elapsedMs = System.currentTimeMillis() - startMs
                val payload = hashMapOf<String, Any>(
                    "bpm" to analysis.bpm,
                    "phaseOffsetSec" to analysis.phaseOffsetSec,
                    "isSteady" to analysis.isSteady,
                    "confidence" to analysis.confidence,
                    "downbeatIndex" to analysis.downbeatIndex,
                    "firstActiveBeatIndex" to analysis.firstActiveBeatIndex,
                    "beatsSec" to analysis.beatsSec,
                    "durationSec" to analysis.durationSec,
                    "analysisTimeMs" to elapsedMs,
                    "sourceSampleRate" to summary.sourceSampleRate,
                )
                mainHandler.post { result.success(payload) }
            } catch (e: AudioDecoder.AnalysisException) {
                mainHandler.post { result.error(e.code, e.message, null) }
            } catch (e: Throwable) {
                mainHandler.post {
                    result.error("ANALYSIS_ERROR", "BPM 分析异常：${e.message ?: e.javaClass.simpleName}", null)
                }
            }
        }
    }

    private fun handleConfigureTrack(call: MethodCall, result: MethodChannel.Result) {
        val isSteady = call.argument<Boolean>("isSteady") ?: true
        val bpm = (call.argument<Number>("bpm") ?: 120.0).toDouble()
        val phaseOffsetSec = (call.argument<Number>("phaseOffsetSec") ?: 0.0).toDouble()
        val beatsRaw = call.argument<Any>("beatsSec")
        val beatsSec: DoubleArray = when (beatsRaw) {
            is DoubleArray -> beatsRaw
            is List<*> -> DoubleArray(beatsRaw.size) { i -> (beatsRaw[i] as Number).toDouble() }
            else -> DoubleArray(0)
        }
        val tempoMultiplier = (call.argument<Number>("tempoMultiplier") ?: 1.0).toDouble()
        val timeSignature = (call.argument<Number>("timeSignature") ?: 4).toInt()
        val downbeatShift = (call.argument<Number>("downbeatShift") ?: 0).toInt()
        val volume = (call.argument<Number>("volume") ?: 0.85).toFloat()
        val manualOffsetMs = (call.argument<Number>("manualOffsetMs") ?: 0.0).toDouble()

        engine.configureTrack(
            isSteady = isSteady,
            bpm = bpm,
            phaseOffsetSec = phaseOffsetSec,
            beatsSec = beatsSec,
            tempoMultiplier = tempoMultiplier,
            timeSignature = timeSignature,
            downbeatShift = downbeatShift,
            volume = volume,
            manualOffsetMs = manualOffsetMs,
        )
        result.success(null)
    }

    private fun handleUpdateParams(call: MethodCall, result: MethodChannel.Result) {
        engine.updateParams(
            bpm = call.argument<Number>("bpm")?.toDouble(),
            phaseOffsetSec = call.argument<Number>("phaseOffsetSec")?.toDouble(),
            tempoMultiplier = call.argument<Number>("tempoMultiplier")?.toDouble(),
            timeSignature = call.argument<Number>("timeSignature")?.toInt(),
            downbeatShift = call.argument<Number>("downbeatShift")?.toInt(),
            volume = call.argument<Number>("volume")?.toFloat(),
            manualOffsetMs = call.argument<Number>("manualOffsetMs")?.toDouble(),
        )
        result.success(null)
    }

    fun dispose() {
        currentCancel.getAndSet(null)?.set(true)
        channel.setMethodCallHandler(null)
        engine.release()
        analyzerExecutor.shutdownNow()
    }

    companion object {
        const val CHANNEL_NAME = "com.example.piliplus/metronome"
    }
}
