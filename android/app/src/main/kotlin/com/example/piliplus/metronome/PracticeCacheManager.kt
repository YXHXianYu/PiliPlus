package com.example.piliplus.metronome

import android.content.Context
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Manages temporary local disk caching of short practice videos (video + audio DASH streams)
 * under `cacheDir/practice_cache/` so bar-looping runs 100% locally with zero CDN buffering.
 *
 * Enforces strict safety caps:
 * - Max 150 MB per video (protects against huge 4K streams)
 * - Max 3 cached tracks / 260 MB total via automatic LRU eviction
 * - Atomic `.part` -> rename writes so cancelled downloads never leave corrupt files
 */
object PracticeCacheManager {
    private const val CACHE_DIR_NAME = "practice_cache"
    private const val READY_FLAG = "ready.flag"
    const val MAX_SINGLE_VIDEO_BYTES = 150L * 1024L * 1024L
    private const val MAX_TOTAL_CACHE_BYTES = 260L * 1024L * 1024L
    private const val MAX_CACHED_TRACKS = 3

    data class CachedPaths(
        val videoPath: String,
        val audioPath: String?,
        val totalBytes: Long,
        val fromCache: Boolean,
    )

    private fun rootDir(context: Context): File =
        File(context.cacheDir, CACHE_DIR_NAME).apply { mkdirs() }

    private fun sanitizeKey(key: String): String =
        key.replace(Regex("[^a-zA-Z0-9._-]"), "_").take(80)

    private fun trackDir(context: Context, cacheKey: String): File =
        File(rootDir(context), sanitizeKey(cacheKey))

    fun getCachedIfReady(context: Context, cacheKey: String): CachedPaths? {
        val dir = trackDir(context, cacheKey)
        val flag = File(dir, READY_FLAG)
        val videoFile = File(dir, "video.m4s")
        if (!flag.exists() || !videoFile.exists() || videoFile.length() == 0L) {
            return null
        }
        val audioFile = File(dir, "audio.m4s")
        val hasAudio = audioFile.exists() && audioFile.length() > 0L
        // Touch directory mtime for LRU ordering
        val now = System.currentTimeMillis()
        flag.setLastModified(now)
        dir.setLastModified(now)
        val total = videoFile.length() + if (hasAudio) audioFile.length() else 0L
        return CachedPaths(
            videoPath = videoFile.absolutePath,
            audioPath = if (hasAudio) audioFile.absolutePath else null,
            totalBytes = total,
            fromCache = true,
        )
    }

    /**
     * Returns already-cached local audio path if available so BPM analysis can reuse it
     * without downloading the audio stream twice.
     */
    fun getCachedAudioPath(context: Context, cacheKey: String): String? {
        val dir = trackDir(context, cacheKey)
        val flag = File(dir, READY_FLAG)
        val audioFile = File(dir, "audio.m4s")
        if (flag.exists() && audioFile.exists() && audioFile.length() > 0L) {
            return audioFile.absolutePath
        }
        return null
    }

    fun cacheTrack(
        context: Context,
        cacheKey: String,
        videoUrl: String,
        audioUrl: String?,
        headers: Map<String, String>,
        expectedDurationSec: Double,
        cancelled: AtomicBoolean,
        onProgress: (downloadedBytes: Long, totalBytes: Long) -> Unit,
    ): CachedPaths {
        if (expectedDurationSec > AudioDecoder.MAX_DURATION_SEC) {
            val mins = expectedDurationSec / 60.0
            throw AudioDecoder.AnalysisException(
                "DURATION_TOO_LONG",
                "视频时长 %.1f 分钟，超过 20 分钟练习缓存上限".format(mins),
            )
        }

        // Fast path: already cached on disk
        getCachedIfReady(context, cacheKey)?.let { return it }

        val dir = trackDir(context, cacheKey)
        dir.mkdirs()
        val videoPart = File(dir, "video.m4s.part")
        val audioPart = File(dir, "audio.m4s.part")
        val videoFinal = File(dir, "video.m4s")
        val audioFinal = File(dir, "audio.m4s")
        val flagFile = File(dir, READY_FLAG)

        // Clean any stale partial files before starting
        flagFile.delete()
        videoPart.delete()
        audioPart.delete()

        try {
            val hasAudio = !audioUrl.isNullOrEmpty()
            var totalDownloaded = 0L
            var knownAudioTotal = 0L
            var knownVideoTotal = 0L

            // Probe/download audio first (usually tiny 2-6 MB) then video
            if (hasAudio) {
                val audioBytes = downloadStream(
                    urlStr = audioUrl!!,
                    headers = headers,
                    outFile = audioPart,
                    maxAllowedTotal = MAX_SINGLE_VIDEO_BYTES,
                    alreadyDownloaded = 0L,
                    cancelled = cancelled,
                ) { dl, contentLen ->
                    if (contentLen > 0) knownAudioTotal = contentLen
                    onProgress(dl, knownAudioTotal + knownVideoTotal)
                }
                totalDownloaded += audioBytes
                knownAudioTotal = audioBytes
            }

            val videoBytes = downloadStream(
                urlStr = videoUrl,
                headers = headers,
                outFile = videoPart,
                maxAllowedTotal = MAX_SINGLE_VIDEO_BYTES,
                alreadyDownloaded = totalDownloaded,
                cancelled = cancelled,
            ) { dl, contentLen ->
                if (contentLen > 0) knownVideoTotal = contentLen
                onProgress(totalDownloaded + dl, knownAudioTotal + knownVideoTotal)
            }
            totalDownloaded += videoBytes

            if (cancelled.get()) {
                throw AudioDecoder.AnalysisException("CANCELLED", "练习缓存已取消")
            }

            // Atomically commit cached files
            videoFinal.delete()
            if (!videoPart.renameTo(videoFinal)) {
                throw AudioDecoder.AnalysisException("IO_ERROR", "写入本地视频缓存失败")
            }
            if (hasAudio) {
                audioFinal.delete()
                if (!audioPart.renameTo(audioFinal)) {
                    throw AudioDecoder.AnalysisException("IO_ERROR", "写入本地音频缓存失败")
                }
            } else {
                audioFinal.delete()
            }
            flagFile.writeText("ok")
            val now = System.currentTimeMillis()
            flagFile.setLastModified(now)
            dir.setLastModified(now)

            evictOldEntries(context, keepKey = sanitizeKey(cacheKey))

            return CachedPaths(
                videoPath = videoFinal.absolutePath,
                audioPath = if (hasAudio) audioFinal.absolutePath else null,
                totalBytes = totalDownloaded,
                fromCache = false,
            )
        } catch (e: Throwable) {
            videoPart.delete()
            audioPart.delete()
            flagFile.delete()
            throw e
        }
    }

    fun clearAll(context: Context) {
        try {
            rootDir(context).listFiles()?.forEach { it.deleteRecursively() }
        } catch (_: Throwable) {
        }
    }

    private fun evictOldEntries(context: Context, keepKey: String) {
        try {
            val dirs = rootDir(context).listFiles()?.filter { it.isDirectory } ?: return
            val sorted = dirs.sortedByDescending { d ->
                val f = File(d, READY_FLAG)
                if (f.exists()) f.lastModified() else d.lastModified()
            }
            var totalBytes = 0L
            var keptCount = 0
            for (d in sorted) {
                val sz = dirSize(d)
                val isCurrent = d.name == keepKey
                if (isCurrent) {
                    totalBytes += sz
                    keptCount++
                    continue
                }
                if (keptCount >= MAX_CACHED_TRACKS || totalBytes + sz > MAX_TOTAL_CACHE_BYTES) {
                    d.deleteRecursively()
                } else {
                    totalBytes += sz
                    keptCount++
                }
            }
        } catch (_: Throwable) {
        }
    }

    private fun dirSize(dir: File): Long {
        var sum = 0L
        dir.listFiles()?.forEach { f -> sum += if (f.isFile) f.length() else 0L }
        return sum
    }

    private fun downloadStream(
        urlStr: String,
        headers: Map<String, String>,
        outFile: File,
        maxAllowedTotal: Long,
        alreadyDownloaded: Long,
        cancelled: AtomicBoolean,
        onProgress: (downloadedBytes: Long, contentLength: Long) -> Unit,
    ): Long {
        var currentUrl = urlStr
        var redirects = 0
        var conn: HttpURLConnection? = null
        try {
            while (true) {
                if (cancelled.get()) {
                    throw AudioDecoder.AnalysisException("CANCELLED", "练习缓存已取消")
                }
                conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                    instanceFollowRedirects = false
                    connectTimeout = 15_000
                    readTimeout = 25_000
                    requestMethod = "GET"
                    for ((k, v) in headers) {
                        if (v.isNotEmpty()) setRequestProperty(k, v)
                    }
                }
                val code = conn.responseCode
                if (code in 300..399) {
                    val loc = conn.getHeaderField("Location")
                        ?: throw AudioDecoder.AnalysisException("HTTP_ERROR", "缓存下载重定向失败 ($code)")
                    conn.disconnect()
                    if (++redirects > 6) {
                        throw AudioDecoder.AnalysisException("HTTP_ERROR", "缓存下载重定向次数过多")
                    }
                    currentUrl = URL(URL(currentUrl), loc).toString()
                    continue
                }
                if (code !in 200..299) {
                    throw AudioDecoder.AnalysisException("HTTP_ERROR", "缓存下载失败 (HTTP $code)")
                }

                val contentLength = conn.contentLengthLong
                if (contentLength > 0 && alreadyDownloaded + contentLength > maxAllowedTotal) {
                    val mb = (alreadyDownloaded + contentLength) / (1024.0 * 1024.0)
                    throw AudioDecoder.AnalysisException(
                        "FILE_TOO_LARGE",
                        "当前画质视频约 %.0f MB，超过 150 MB 临时练习缓存上限，请切换 1080P/720P 画质或使用离线缓存后重试".format(mb),
                    )
                }

                var streamDownloaded = 0L
                var lastReportMs = 0L
                conn.inputStream.use { input ->
                    FileOutputStream(outFile).use { output ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            if (cancelled.get()) {
                                throw AudioDecoder.AnalysisException("CANCELLED", "练习缓存已取消")
                            }
                            val n = input.read(buf)
                            if (n < 0) break
                            streamDownloaded += n
                            if (alreadyDownloaded + streamDownloaded > maxAllowedTotal) {
                                throw AudioDecoder.AnalysisException(
                                    "FILE_TOO_LARGE",
                                    "视频体积超过 150 MB 临时缓存上限，请降低画质后重试",
                                )
                            }
                            output.write(buf, 0, n)
                            val now = System.currentTimeMillis()
                            if (now - lastReportMs >= 150L) {
                                lastReportMs = now
                                onProgress(streamDownloaded, contentLength)
                            }
                        }
                    }
                }
                if (streamDownloaded == 0L) {
                    throw AudioDecoder.AnalysisException("EMPTY_AUDIO", "下载的视频流为空")
                }
                onProgress(streamDownloaded, if (contentLength > 0) contentLength else streamDownloaded)
                return streamDownloaded
            }
        } catch (e: AudioDecoder.AnalysisException) {
            throw e
        } catch (e: IOException) {
            throw AudioDecoder.AnalysisException("NETWORK_ERROR", "练习缓存下载失败：${e.message ?: "网络异常"}")
        } finally {
            conn?.disconnect()
        }
    }
}
