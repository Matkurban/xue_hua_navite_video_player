package com.kurban.xue_hua_navite_video_player.cache

import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import java.util.Locale
import kotlin.math.max
import kotlin.random.Random

/**
 * 解析后的 RFC 7233 `Content-Range` 响应头数据。
 *
 * Parsed RFC 7233 `Content-Range` response header values.
 *
 * @property start 起始字节偏移（包含）。Inclusive start byte offset.
 * @property endInclusive 结束字节偏移（包含）。Inclusive end byte offset.
 * @property totalLength 资源总字节长度（未知时为 `-1`）。Total length in bytes (`-1` if `*`).
 */
internal data class ParsedContentRange(
    val start: Long,
    val endInclusive: Long,
    val totalLength: Long,
)

/**
 * Android HTTP Range 协议解析、请求头合并、媒体扩展名推断与退避重试工具集。
 *
 * Utility helpers for `HttpURLConnection` creation, case-insensitive header merging,
 * `Content-Range` parsing, extension inference, and exponential retry backoff on Android.
 */
internal object HttpRangeUtils {
    /** 默认移动端浏览器 User-Agent。Default Android browser User-Agent. */
    const val DEFAULT_USER_AGENT: String =
        "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"

    /** 统一跨平台识别的常见音视频容器扩展名列表（含 `.3gp` 与 `.flac`）。Recognized media container extensions. */
    val KNOWN_MEDIA_EXTENSIONS: List<String> = listOf(
        ".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi", ".flv", ".ts", ".3gp",
        ".mp3", ".m4a", ".aac", ".wav", ".ogg", ".flac",
    )

    /**
     * 判断 [url] 是否为自适应流媒体清单（HLS `.m3u8` 或 DASH `.mpd`）。
     *
     * Returns `true` if [url] points to an HLS (`.m3u8`) or DASH (`.mpd`) manifest.
     *
     * @param url 待检查的媒体 URL。Target media URL.
     * @return 为流媒体清单返回 `true`，否则返回 `false`。`true` if streaming manifest.
     */
    fun isStreamingManifestUrl(url: String): Boolean {
        val path = try {
            URI(url).path ?: url
        } catch (_: Throwable) {
            url
        }.lowercase(Locale.US)
        return path.endsWith(".m3u8") || path.endsWith(".mpd")
    }

    /**
     * 计算字符串的 40 位十六进制 SHA-1 缓存键。
     *
     * Computes a 40-character lowercase hexadecimal SHA-1 hash for [rawIdentity].
     *
     * @param rawIdentity 原始去重标识字符串。Raw cache identity string.
     * @return 40 位十六进制 SHA-1 缓存键。40-char SHA-1 key.
     */
    fun sha1Hex(rawIdentity: String): String {
        val digest = MessageDigest.getInstance("SHA-1").digest(rawIdentity.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            sb.append(String.format(Locale.US, "%02x", b))
        }
        return sb.toString()
    }

    /**
     * 合并全局默认请求头与单源请求头（按大小写不敏感优先使用单源值，并补全默认 User-Agent）。
     *
     * Merges [defaultHeaders] with [sourceHeaders], letting [sourceHeaders] override
     * defaults case-insensitively and supplying [DEFAULT_USER_AGENT] if absent.
     *
     * @param defaultHeaders 全局默认 HTTP 请求头。Global default HTTP headers.
     * @param sourceHeaders 单源自定义 HTTP 请求头。Per-source custom HTTP headers.
     * @return 合并后的不可变请求头映射。Merged HTTP header map.
     */
    fun mergeHeaders(
        defaultHeaders: Map<String, String>?,
        sourceHeaders: Map<String, String>?,
    ): Map<String, String> {
        val merged = LinkedHashMap<String, String>()
        val lowerToActual = HashMap<String, String>()

        fun putAll(map: Map<String, String>?) {
            if (map == null) return
            for ((k, v) in map) {
                val trimmed = k.trim()
                if (trimmed.isEmpty()) continue
                val lower = trimmed.lowercase(Locale.US)
                val existing = lowerToActual[lower]
                if (existing != null && existing != trimmed) {
                    merged.remove(existing)
                }
                lowerToActual[lower] = trimmed
                merged[trimmed] = v
            }
        }

        putAll(defaultHeaders)
        putAll(sourceHeaders)

        if (!lowerToActual.containsKey("user-agent")) {
            merged["User-Agent"] = DEFAULT_USER_AGENT
        }
        return merged
    }

    /**
     * 打开支持跨协议重定向（最多 5 跳）的 [HttpURLConnection] 并应用请求头与可选 `Range` 头。
     *
     * Opens an [HttpURLConnection] following up to 5 cross-protocol redirects and
     * applies merged headers plus an optional `Range` header.
     *
     * @param url 目标 URL 字符串。Target URL string.
     * @param headers 已合并的请求头映射。Merged HTTP headers.
     * @param rangeHeader 可选 `Range` 请求头值（如 `bytes=0-1023`）。Optional `Range` header.
     * @param connectTimeoutMs 连接超时（毫秒）。Connect timeout in ms.
     * @param readTimeoutMs 读取超时（毫秒）。Read timeout in ms.
     * @return 已建立连接的 [HttpURLConnection]。Connected [HttpURLConnection].
     */
    fun openConnectionFollowingRedirects(
        url: String,
        headers: Map<String, String>,
        rangeHeader: String?,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
    ): HttpURLConnection {
        var currentUrl = url
        var redirects = 0
        while (true) {
            val conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                requestMethod = "GET"
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                useCaches = false
                for ((k, v) in headers) {
                    setRequestProperty(k, v)
                }
                if (rangeHeader != null) {
                    setRequestProperty("Range", rangeHeader)
                }
            }
            val code = conn.responseCode
            if (code == HttpURLConnection.HTTP_MOVED_PERM ||
                code == HttpURLConnection.HTTP_MOVED_TEMP ||
                code == HttpURLConnection.HTTP_SEE_OTHER ||
                code == 307 || code == 308
            ) {
                val location = conn.getHeaderField("Location")
                conn.disconnect()
                if (location.isNullOrBlank() || redirects >= 5) {
                    throw IOException("Invalid or too many redirects ($code)")
                }
                currentUrl = URL(URL(currentUrl), location).toString()
                redirects++
                continue
            }
            return conn
        }
    }

    /**
     * 解析 `Content-Range` 响应头（如 `bytes 0-1023/987654`）。
     *
     * Parses an HTTP `Content-Range` response header.
     *
     * @param header 原始 `Content-Range` 头部值。Raw `Content-Range` header value.
     * @return 解析成功的 [ParsedContentRange]，无效时返回 `null`。Parsed [ParsedContentRange] or `null`.
     */
    fun parseContentRange(header: String?): ParsedContentRange? {
        if (header == null) return null
        val trimmed = header.trim()
        if (!trimmed.lowercase(Locale.US).startsWith("bytes ")) return null
        val body = trimmed.substring(6).trim()
        val slash = body.indexOf('/')
        if (slash <= 0 || slash >= body.length - 1) return null
        val rangePart = body.substring(0, slash).trim()
        val totalPart = body.substring(slash + 1).trim()
        val dash = rangePart.indexOf('-')
        if (dash <= 0 || dash >= rangePart.length - 1) return null
        val start = rangePart.substring(0, dash).trim().toLongOrNull() ?: return null
        val endInc = rangePart.substring(dash + 1).trim().toLongOrNull() ?: return null
        if (start < 0L || endInc < start) return null
        val total = if (totalPart == "*") -1L else (totalPart.toLongOrNull() ?: -1L)
        return ParsedContentRange(start, endInc, total)
    }

    /**
     * 结合 HTTP `Content-Type` 与 URL 路径推断标准容器扩展名（带 `.` 前缀，默认 `.mp4`）。
     *
     * Infers a canonical media container extension from [contentType] and [url] path.
     *
     * @param url 原始媒体 URL。Original media URL.
     * @param contentType 可选 HTTP `Content-Type` 头。Optional HTTP `Content-Type`.
     * @return 标准容器扩展名（如 `.mp4`、`.mov`、`.flac`）。Canonical extension with leading dot.
     */
    fun inferExtension(url: String, contentType: String? = null): String {
        if (!contentType.isNullOrBlank()) {
            val clean = contentType.substringBefore(';').trim().lowercase(Locale.US)
            val byMime = when (clean) {
                "video/mp4", "application/mp4" -> ".mp4"
                "video/quicktime" -> ".mov"
                "video/x-m4v" -> ".m4v"
                "video/webm" -> ".webm"
                "video/x-matroska" -> ".mkv"
                "video/x-msvideo" -> ".avi"
                "video/x-flv" -> ".flv"
                "video/mp2t" -> ".ts"
                "video/3gpp" -> ".3gp"
                "audio/mpeg", "audio/mp3" -> ".mp3"
                "audio/mp4", "audio/x-m4a" -> ".m4a"
                "audio/aac" -> ".aac"
                "audio/wav", "audio/x-wav" -> ".wav"
                "audio/ogg", "video/ogg" -> ".ogg"
                "audio/flac" -> ".flac"
                else -> null
            }
            if (byMime != null) return byMime
        }

        val path = try {
            URI(url).path ?: url
        } catch (_: Throwable) {
            url
        }
        val fileName = path.substringAfterLast('/')
        val dot = fileName.lastIndexOf('.')
        if (dot > 0 && dot < fileName.length - 1) {
            val ext = fileName.substring(dot).lowercase(Locale.US)
            if (KNOWN_MEDIA_EXTENSIONS.contains(ext)) {
                return ext
            }
        }
        return ".mp4"
    }

    /**
     * 判断 HTTP 状态码是否可退避重试（`408`、`429`、`5xx`）。
     *
     * Returns `true` if [statusCode] is a transient retryable HTTP error.
     *
     * @param statusCode HTTP 状态码。HTTP status code.
     * @return 可重试返回 `true`，否则返回 `false`。`true` if retryable.
     */
    fun isRetryableStatusCode(statusCode: Int): Boolean {
        return statusCode == 408 || statusCode == 429 || statusCode in 500..599
    }

    /**
     * 判断异常是否属于可重试的瞬时网络错误。
     *
     * Returns `true` if [error] represents a transient retryable I/O or timeout failure.
     *
     * @param error 捕获的异常对象。Caught throwable.
     * @return 可重试返回 `true`，否则返回 `false`。`true` if retryable.
     */
    fun isRetryableError(error: Throwable): Boolean {
        return error is SocketTimeoutException || error is IOException
    }

    /**
     * 计算第 [attempt] 次重试的指数退避延迟（毫秒，含随机抖动）。
     *
     * Computes exponential retry backoff delay in milliseconds with random jitter.
     *
     * @param baseDelayMs 基础延迟（毫秒）。Base delay in milliseconds.
     * @param attempt 从 1 开始的重试次数。One-based retry attempt number.
     * @return 本次重试等待毫秒数。Backoff duration in milliseconds.
     */
    fun computeBackoffDelayMs(baseDelayMs: Long, attempt: Int): Long {
        if (baseDelayMs <= 0L) return 0L
        val shift = (attempt - 1).coerceIn(0, 6)
        val exp = baseDelayMs shl shift
        val jitter = if (exp > 0L) Random.nextLong(0L, max(1L, exp / 4L)) else 0L
        return exp + jitter
    }

    /**
     * 判断在 [config] 配置下是否满足启用多线程分片下载的条件。
     *
     * Returns `true` if multi-threaded segmented mode should be activated under [config].
     *
     * @param config 当前生效缓存配置。Active [CacheConfig].
     * @param totalLength 媒体总字节数。Total media byte length.
     * @param supportsRange 上游是否支持 `Range` 字节范围请求。Whether upstream supports ranges.
     * @param effectiveSpanBytes 可选实际下载跨度字节数。Optional effective download span.
     * @return 启用多线程分片返回 `true`，否则回退单连接。`true` for segmented mode.
     */
    fun shouldUseSegmentedDownload(
        config: CacheConfig,
        totalLength: Long,
        supportsRange: Boolean,
        effectiveSpanBytes: Long? = null,
    ): Boolean {
        if (!config.enableSegmentedDownload) return false
        if (config.concurrentDownloadThreads <= 1) return false
        if (!supportsRange) return false
        if (totalLength <= 0L || totalLength > config.maxSingleFileBytes) return false
        val span = effectiveSpanBytes ?: totalLength
        if (span < config.minSegmentedFileSizeBytes) return false
        return span > config.segmentSizeBytes
    }
}
