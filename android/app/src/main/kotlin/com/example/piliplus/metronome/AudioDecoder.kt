package com.example.piliplus.metronome

import android.content.Context
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.min

/**
 * Decodes remote (HTTP/HTTPS) or local audio files into a 22050 Hz mono float stream
 * directly fed into [StreamingOnsetExtractor], keeping peak memory usage tiny (< 2 MB).
 *
 * Enforces strict duration & size guards so excessively long videos are rejected cleanly.
 */
object AudioDecoder {
    const val TARGET_SAMPLE_RATE = 22050
    const val MAX_DURATION_SEC = 1200.0 // 20 minutes hard limit
    const val WARN_DURATION_SEC = 600.0 // 10 minutes soft warning threshold
    const val MIN_DURATION_SEC = 3.0
    const val MAX_DOWNLOAD_BYTES = 64L * 1024L * 1024L // 64 MB hard cap

    class AnalysisException(val code: String, message: String) : Exception(message)

    data class DecodeSummary(
        val firstPtsSec: Double,
        val durationSec: Double,
        val sourceSampleRate: Int,
        val sourceChannels: Int,
    )

    fun decodeToOnsetExtractor(
        context: Context,
        source: String,
        headers: Map<String, String>,
        expectedDurationSec: Double,
        isFileSource: Boolean,
        cancelled: AtomicBoolean,
        extractor: StreamingOnsetExtractor,
    ): DecodeSummary {
        if (expectedDurationSec > MAX_DURATION_SEC) {
            val mins = expectedDurationSec / 60.0
            throw AnalysisException(
                "DURATION_TOO_LONG",
                "视频时长 %.1f 分钟，超过 20 分钟上限（完整音频解码会占用过多内存和耗时），已拒绝 BPM 分析".format(mins),
            )
        }
        if (expectedDurationSec > 0.0 && expectedDurationSec < MIN_DURATION_SEC) {
            throw AnalysisException(
                "DURATION_TOO_SHORT",
                "视频时长不足 3 秒，无法可靠识别 BPM",
            )
        }

        var tempFile: File? = null
        val localPath = if (isFileSource || (!source.startsWith("http://") && !source.startsWith("https://"))) {
            val f = File(source.removePrefix("file://"))
            if (!f.exists() || !f.canRead()) {
                throw AnalysisException("FILE_NOT_FOUND", "无法读取本地音频文件")
            }
            f.absolutePath
        } else {
            val dir = File(context.cacheDir, "metronome_tmp").apply { mkdirs() }
            tempFile = File(dir, "audio_${System.nanoTime()}.tmp")
            downloadAudio(source, headers, tempFile, cancelled)
            tempFile.absolutePath
        }

        try {
            return decodeFile(localPath, cancelled, extractor)
        } finally {
            tempFile?.delete()
        }
    }

    private fun downloadAudio(
        urlStr: String,
        headers: Map<String, String>,
        outFile: File,
        cancelled: AtomicBoolean,
    ) {
        var currentUrl = urlStr
        var redirects = 0
        var conn: HttpURLConnection? = null
        try {
            while (true) {
                if (cancelled.get()) {
                    throw AnalysisException("CANCELLED", "分析已取消")
                }
                conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                    instanceFollowRedirects = false
                    connectTimeout = 15_000
                    readTimeout = 20_000
                    requestMethod = "GET"
                    for ((k, v) in headers) {
                        if (v.isNotEmpty()) setRequestProperty(k, v)
                    }
                }
                val code = conn.responseCode
                if (code in 300..399) {
                    val loc = conn.getHeaderField("Location")
                        ?: throw AnalysisException("HTTP_ERROR", "音频下载重定向失败 ($code)")
                    conn.disconnect()
                    if (++redirects > 6) {
                        throw AnalysisException("HTTP_ERROR", "音频下载重定向次数过多")
                    }
                    currentUrl = URL(URL(currentUrl), loc).toString()
                    continue
                }
                if (code !in 200..299) {
                    throw AnalysisException("HTTP_ERROR", "音频流下载失败 (HTTP $code)")
                }
                val contentLength = conn.contentLengthLong
                if (contentLength > MAX_DOWNLOAD_BYTES) {
                    val mb = contentLength / (1024.0 * 1024.0)
                    throw AnalysisException(
                        "FILE_TOO_LARGE",
                        "音频流体积 %.1f MB，超过 64 MB 安全上限，已拒绝分析".format(mb),
                    )
                }

                conn.inputStream.use { input ->
                    FileOutputStream(outFile).use { output ->
                        val buf = ByteArray(32 * 1024)
                        var total = 0L
                        while (true) {
                            if (cancelled.get()) {
                                throw AnalysisException("CANCELLED", "分析已取消")
                            }
                            val n = input.read(buf)
                            if (n < 0) break
                            total += n
                            if (total > MAX_DOWNLOAD_BYTES) {
                                throw AnalysisException(
                                    "FILE_TOO_LARGE",
                                    "音频流超过 64 MB 安全上限，已中止下载与分析",
                                )
                            }
                            output.write(buf, 0, n)
                        }
                        if (total == 0L) {
                            throw AnalysisException("EMPTY_AUDIO", "音频流为空")
                        }
                    }
                }
                return
            }
        } catch (e: AnalysisException) {
            throw e
        } catch (e: IOException) {
            throw AnalysisException("NETWORK_ERROR", "下载音频流失败：${e.message ?: "网络异常"}")
        } finally {
            conn?.disconnect()
        }
    }

    private fun decodeFile(
        path: String,
        cancelled: AtomicBoolean,
        extractorSink: StreamingOnsetExtractor,
    ): DecodeSummary {
        val mediaExtractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            mediaExtractor.setDataSource(path)
            var audioTrackIndex = -1
            var trackFormat: MediaFormat? = null
            for (i in 0 until mediaExtractor.trackCount) {
                val fmt = mediaExtractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    audioTrackIndex = i
                    trackFormat = fmt
                    break
                }
            }
            if (audioTrackIndex < 0 || trackFormat == null) {
                throw AnalysisException("NO_AUDIO_TRACK", "该视频不包含可解码的音频轨")
            }

            if (trackFormat.containsKey(MediaFormat.KEY_DURATION)) {
                val trackDurSec = trackFormat.getLong(MediaFormat.KEY_DURATION) / 1_000_000.0
                if (trackDurSec > MAX_DURATION_SEC) {
                    val mins = trackDurSec / 60.0
                    throw AnalysisException(
                        "DURATION_TOO_LONG",
                        "音轨时长 %.1f 分钟，超过 20 分钟上限（完整解码占用过高内存与耗时），已拒绝分析".format(mins),
                    )
                }
            }

            mediaExtractor.selectTrack(audioTrackIndex)
            val mime = trackFormat.getString(MediaFormat.KEY_MIME)
                ?: throw AnalysisException("NO_AUDIO_TRACK", "无法识别音频编码格式")

            var sampleRate = if (trackFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                trackFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                44100
            }
            var channelCount = if (trackFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                trackFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else {
                2
            }
            var pcmEncoding = if (trackFormat.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                trackFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else {
                AudioFormat.ENCODING_PCM_16BIT
            }

            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(trackFormat, null, null, 0)
            codec.start()

            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            var firstPtsSec = Double.NaN

            // Linear resampler state from source sampleRate -> TARGET_SAMPLE_RATE
            var step = sampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
            var phase = 0.0
            var prevSample = 0f
            var hasPrev = false
            var monoBuf = FloatArray(8192)
            val outChunk = FloatArray(4096)
            var outCount = 0
            var totalTargetSamples = 0L
            val maxTargetSamples = ((MAX_DURATION_SEC + 5.0) * TARGET_SAMPLE_RATE).toLong()

            while (!outputDone) {
                if (cancelled.get()) {
                    throw AnalysisException("CANCELLED", "分析已取消")
                }

                if (!inputDone) {
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val inBuf = codec.getInputBuffer(inIdx)!!
                        val sampleSize = mediaExtractor.readSampleData(inBuf, 0)
                        if (sampleSize < 0) {
                            codec.queueInputBuffer(
                                inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                            )
                            inputDone = true
                        } else {
                            val ptsUs = mediaExtractor.sampleTime
                            codec.queueInputBuffer(inIdx, 0, sampleSize, ptsUs, 0)
                            mediaExtractor.advance()
                        }
                    }
                }

                val outIdx = codec.dequeueOutputBuffer(info, 10_000)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val fmt = codec.outputFormat
                        if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            sampleRate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            step = sampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
                        }
                        if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            channelCount = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (fmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                            pcmEncoding = fmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                    }

                    outIdx >= 0 -> {
                        val isCodecConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        if (info.size > 0 && !isCodecConfig) {
                            if (firstPtsSec.isNaN() && info.presentationTimeUs >= 0) {
                                firstPtsSec = info.presentationTimeUs / 1_000_000.0
                            }
                            val outBuf = codec.getOutputBuffer(outIdx)!!
                            outBuf.position(info.offset)
                            outBuf.limit(info.offset + info.size)
                            val dup = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN)

                            val ch = channelCount.coerceAtLeast(1)
                            val frameCount: Int
                            when (pcmEncoding) {
                                AudioFormat.ENCODING_PCM_FLOAT -> {
                                    val floatCount = info.size / 4
                                    frameCount = floatCount / ch
                                    if (monoBuf.size < frameCount) monoBuf = FloatArray(frameCount)
                                    val invCh = 1f / ch
                                    for (f in 0 until frameCount) {
                                        var sum = 0f
                                        for (c in 0 until ch) sum += dup.float
                                        monoBuf[f] = sum * invCh
                                    }
                                }

                                AudioFormat.ENCODING_PCM_8BIT -> {
                                    frameCount = info.size / ch
                                    if (monoBuf.size < frameCount) monoBuf = FloatArray(frameCount)
                                    val invCh = 1f / (ch * 128f)
                                    for (f in 0 until frameCount) {
                                        var sum = 0f
                                        for (c in 0 until ch) sum += ((dup.get().toInt() and 0xFF) - 128)
                                        monoBuf[f] = sum * invCh
                                    }
                                }

                                else -> { // ENCODING_PCM_16BIT (default)
                                    val shortCount = info.size / 2
                                    frameCount = shortCount / ch
                                    if (monoBuf.size < frameCount) monoBuf = FloatArray(frameCount)
                                    val invCh = 1f / (ch * 32768f)
                                    for (f in 0 until frameCount) {
                                        var sum = 0f
                                        for (c in 0 until ch) sum += dup.short.toFloat()
                                        monoBuf[f] = sum * invCh
                                    }
                                }
                            }

                            // Resample monoBuf[0..frameCount-1] into outChunk at TARGET_SAMPLE_RATE
                            if (frameCount > 0) {
                                if (!hasPrev) {
                                    prevSample = monoBuf[0]
                                    hasPrev = true
                                }
                                if (sampleRate == TARGET_SAMPLE_RATE) {
                                    var offset = 0
                                    while (offset < frameCount) {
                                        val take = min(outChunk.size - outCount, frameCount - offset)
                                        System.arraycopy(monoBuf, offset, outChunk, outCount, take)
                                        outCount += take
                                        offset += take
                                        totalTargetSamples += take
                                        if (outCount == outChunk.size) {
                                            extractorSink.feed(outChunk, outCount)
                                            outCount = 0
                                        }
                                    }
                                } else {
                                    // Linear interpolation across buffer boundary:
                                    // index -1 corresponds to prevSample, 0..frameCount-1 to monoBuf
                                    while (phase < frameCount) {
                                        val idx = phase.toInt()
                                        val frac = (phase - idx).toFloat()
                                        val s0 = if (idx <= 0) prevSample else monoBuf[idx - 1]
                                        val s1 = monoBuf[idx]
                                        outChunk[outCount++] = s0 + (s1 - s0) * frac
                                        totalTargetSamples++
                                        if (outCount == outChunk.size) {
                                            extractorSink.feed(outChunk, outCount)
                                            outCount = 0
                                        }
                                        phase += step
                                    }
                                    phase -= frameCount
                                    prevSample = monoBuf[frameCount - 1]
                                }

                                if (totalTargetSamples > maxTargetSamples) {
                                    throw AnalysisException(
                                        "DURATION_TOO_LONG",
                                        "解码音频已超过 20 分钟上限，为保护内存已中止分析",
                                    )
                                }
                            }
                        }

                        codec.releaseOutputBuffer(outIdx, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputDone = true
                        }
                    }
                }
            }

            if (outCount > 0) {
                extractorSink.feed(outChunk, outCount)
            }

            val decodedDurationSec = totalTargetSamples.toDouble() / TARGET_SAMPLE_RATE.toDouble()
            if (decodedDurationSec < MIN_DURATION_SEC) {
                throw AnalysisException("DURATION_TOO_SHORT", "有效音频不足 3 秒，无法识别 BPM")
            }

            return DecodeSummary(
                firstPtsSec = if (firstPtsSec.isNaN()) 0.0 else firstPtsSec,
                durationSec = decodedDurationSec,
                sourceSampleRate = sampleRate,
                sourceChannels = channelCount,
            )
        } catch (e: AnalysisException) {
            throw e
        } catch (e: Exception) {
            throw AnalysisException("DECODE_ERROR", "音频解码失败：${e.message ?: e.javaClass.simpleName}")
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            try {
                codec?.release()
            } catch (_: Exception) {
            }
            try {
                mediaExtractor.release()
            } catch (_: Exception) {
            }
        }
    }
}
