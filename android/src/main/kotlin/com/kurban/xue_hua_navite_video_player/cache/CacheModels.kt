package com.kurban.xue_hua_navite_video_player.cache

import java.io.File
import kotlin.math.min

/**
 * 统一跨平台磁盘分片缓存元数据模型（Schema v2，与 Dart 及 Apple Swift 协议完全一致）。
 *
 * Unified cross-platform on-disk segmented cache metadata model (Schema v2,
 * byte-for-byte compatible with Dart and Apple Swift implementations).
 *
 * @property schemaVersion 磁盘协议版本号（固定为 `2`）。On-disk schema version (fixed at `2`).
 * @property url 原始远程媒体 URL。Original remote media URL.
 * @property totalLength 媒体总字节数（未知时为 `-1`）。Total byte length (`-1` when unknown).
 * @property chunkSize 固定分片大小（字节）。Fixed chunk size in bytes.
 * @property chunkCount 总分片数量。Total number of chunks.
 * @property contentType 媒体 MIME Content-Type。Media MIME Content-Type.
 * @property ext 容器扩展名（带 `.` 前缀，如 `.mp4`）。Container extension with leading dot.
 * @property etag 可选上游 `ETag` 响应头。Optional upstream `ETag` header.
 * @property lastModified 可选上游 `Last-Modified` 响应头。Optional upstream `Last-Modified` header.
 * @property supportsRange 上游是否支持 `Range` 字节范围请求。Whether upstream supports byte ranges.
 * @property createdAtMs 首次创建时间戳（Unix 毫秒）。Creation timestamp in epoch ms.
 * @property updatedAtMs 最近更新时间戳（Unix 毫秒）。Last update timestamp in epoch ms.
 */
internal data class CacheEntryMeta(
    val schemaVersion: Int = CURRENT_SCHEMA_VERSION,
    val url: String,
    val totalLength: Long,
    val chunkSize: Long,
    val chunkCount: Int,
    val contentType: String,
    val ext: String,
    val etag: String?,
    val lastModified: String?,
    val supportsRange: Boolean,
    val createdAtMs: Long,
    val updatedAtMs: Long,
) {
    /**
     * 计算分片 [chunkIndex] 的全局起始字节偏移量（包含）。
     *
     * Computes the inclusive global starting byte offset for [chunkIndex].
     *
     * @param chunkIndex 从 0 开始的分片索引。Zero-based chunk index.
     * @return 全局起始字节偏移量。Global inclusive start byte offset.
     */
    fun chunkStartOffset(chunkIndex: Int): Long = chunkIndex.toLong() * chunkSize

    /**
     * 计算分片 [chunkIndex] 的全局结束字节偏移量（不包含）。
     *
     * Computes the exclusive global ending byte offset for [chunkIndex].
     *
     * @param chunkIndex 从 0 开始的分片索引。Zero-based chunk index.
     * @return 全局结束字节偏移量。Global exclusive end byte offset.
     */
    fun chunkEndExclusive(chunkIndex: Int): Long {
        if (totalLength <= 0L) return (chunkIndex.toLong() + 1L) * chunkSize
        return min(totalLength, (chunkIndex.toLong() + 1L) * chunkSize)
    }

    /**
     * 计算分片 [chunkIndex] 的期望精确字节长度。
     *
     * Computes the exact expected byte length for [chunkIndex].
     *
     * @param chunkIndex 从 0 开始的分片索引。Zero-based chunk index.
     * @return 期望字节长度（越界时返回 `0`）。Expected byte length (`0` if out of bounds).
     */
    fun expectedChunkLength(chunkIndex: Int): Long {
        if (chunkIndex < 0 || totalLength <= 0L) return 0L
        val start = chunkStartOffset(chunkIndex)
        if (start >= totalLength) return 0L
        return chunkEndExclusive(chunkIndex) - start
    }

    /**
     * 检查新观测到的上游校验头或总长度是否与当前元数据冲突。
     *
     * Checks whether newly observed upstream validators or length conflict with this metadata.
     *
     * @param newEtag 上游新返回的 `ETag` 头。Newly observed `ETag` header.
     * @param newLastModified 上游新返回的 `Last-Modified` 头。Newly observed `Last-Modified` header.
     * @param newTotalLength 上游新返回的总长度。Newly observed total length.
     * @return 存在版本或长度冲突时返回 `true`，否则返回 `false`。`true` if mismatch detected.
     */
    fun conflictsWith(
        newEtag: String? = null,
        newLastModified: String? = null,
        newTotalLength: Long? = null,
    ): Boolean {
        if (newTotalLength != null && newTotalLength > 0L && totalLength > 0L && newTotalLength != totalLength) {
            return true
        }
        if (!newEtag.isNullOrEmpty() && !etag.isNullOrEmpty() && newEtag != etag) {
            return true
        }
        if (!newLastModified.isNullOrEmpty() && !lastModified.isNullOrEmpty() && newLastModified != lastModified) {
            return true
        }
        return false
    }

    /**
     * 将当前元数据编码为 JSON 字符串。
     *
     * Serializes this metadata into a Schema v2 JSON string.
     *
     * @return JSON 编码字符串。JSON-encoded string.
     */
    fun toJsonString(): String = buildString {
        append('{')
        append("\"schemaVersion\":").append(schemaVersion)
        append(",\"url\":").append(jsonQuote(url))
        append(",\"totalLength\":").append(totalLength)
        append(",\"chunkSize\":").append(chunkSize)
        append(",\"chunkCount\":").append(chunkCount)
        append(",\"contentType\":").append(jsonQuote(contentType))
        append(",\"ext\":").append(jsonQuote(ext))
        if (etag != null) append(",\"etag\":").append(jsonQuote(etag))
        if (lastModified != null) append(",\"lastModified\":").append(jsonQuote(lastModified))
        append(",\"supportsRange\":").append(supportsRange)
        append(",\"createdAtMs\":").append(createdAtMs)
        append(",\"updatedAtMs\":").append(updatedAtMs)
        append('}')
    }

    /**
     * 伴生对象：提供 Schema v2 版本常量、分片数计算及原子读写工具。
     *
     * Companion object providing schema constants, chunk-count math, and atomic JSON I/O.
     */
    companion object {
        /** 当前 Schema 协议版本号（`2`）。Current schema version (`2`). */
        const val CURRENT_SCHEMA_VERSION: Int = 2

        /**
         * 根据总长度与分片大小计算总分片数。
         *
         * Computes total chunk count from [totalLength] and [chunkSize].
         *
         * @param totalLength 媒体总字节数。Total byte length.
         * @param chunkSize 单个分片字节数。Chunk size in bytes.
         * @return 总分片数量（未知长度时返回 `0`）。Total chunk count (`0` if unknown).
         */
        fun computeChunkCount(totalLength: Long, chunkSize: Long): Int {
            if (totalLength <= 0L || chunkSize <= 0L) return 0
            return ((totalLength + chunkSize - 1L) / chunkSize).toInt()
        }

        /**
         * 从分片目录 [partDir] 读取 `meta.json`；若缺失、损坏或非 v2 版本则返回 `null`。
         *
         * Reads `meta.json` from [partDir], returning `null` if missing, corrupt, or non-v2.
         *
         * @param partDir 分片目录（`<cacheKey>.part`）。Segment directory.
         * @return 解析成功的 [CacheEntryMeta]，否则返回 `null`。Parsed [CacheEntryMeta] or `null`.
         */
        fun readFrom(partDir: File): CacheEntryMeta? {
            val file = File(partDir, "meta.json")
            if (!file.isFile) return null
            return try {
                val map = parseFlatJsonObject(file.readText(Charsets.UTF_8)) ?: return null
                val version = (map["schemaVersion"] as? Number)?.toInt() ?: -1
                if (version != CURRENT_SCHEMA_VERSION) return null
                val totalLength = (map["totalLength"] as? Number)?.toLong() ?: -1L
                val chunkSize = (map["chunkSize"] as? Number)?.toLong() ?: 0L
                if (chunkSize <= 0L) return null
                val chunkCount = (map["chunkCount"] as? Number)?.toInt()
                    ?: computeChunkCount(totalLength, chunkSize)
                val now = System.currentTimeMillis()
                CacheEntryMeta(
                    schemaVersion = version,
                    url = (map["url"] as? String) ?: "",
                    totalLength = totalLength,
                    chunkSize = chunkSize,
                    chunkCount = chunkCount,
                    contentType = (map["contentType"] as? String) ?: "video/mp4",
                    ext = (map["ext"] as? String) ?: ".mp4",
                    etag = map["etag"] as? String,
                    lastModified = map["lastModified"] as? String,
                    supportsRange = (map["supportsRange"] as? Boolean) ?: false,
                    createdAtMs = (map["createdAtMs"] as? Number)?.toLong() ?: now,
                    updatedAtMs = (map["updatedAtMs"] as? Number)?.toLong() ?: now,
                )
            } catch (_: Throwable) {
                null
            }
        }

        private fun jsonQuote(value: String): String = buildString(value.length + 2) {
            append('"')
            for (ch in value) {
                when (ch) {
                    '"' -> append("\\\"")
                    '\\' -> append("\\\\")
                    '\b' -> append("\\b")
                    '\u000C' -> append("\\f")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    else -> if (ch.code < 0x20) {
                        append(String.format("\\u%04x", ch.code))
                    } else {
                        append(ch)
                    }
                }
            }
            append('"')
        }

        private fun parseFlatJsonObject(raw: String): Map<String, Any?>? {
            val len = raw.length
            var i = 0
            fun skipWs() {
                while (i < len && raw[i].isWhitespace()) i++
            }

            fun readString(): String? {
                if (i >= len || raw[i] != '"') return null
                i++
                val sb = StringBuilder()
                while (i < len) {
                    val c = raw[i++]
                    if (c == '"') return sb.toString()
                    if (c == '\\') {
                        if (i >= len) return null
                        when (val esc = raw[i++]) {
                            '"', '\\', '/' -> sb.append(esc)
                            'b' -> sb.append('\b')
                            'f' -> sb.append('\u000C')
                            'n' -> sb.append('\n')
                            'r' -> sb.append('\r')
                            't' -> sb.append('\t')
                            'u' -> {
                                if (i + 4 > len) return null
                                val hex = raw.substring(i, i + 4)
                                sb.append(hex.toInt(16).toChar())
                                i += 4
                            }

                            else -> return null
                        }
                    } else {
                        sb.append(c)
                    }
                }
                return null
            }
            skipWs()
            if (i >= len || raw[i] != '{') return null
            i++
            val result = HashMap<String, Any?>()
            skipWs()
            if (i < len && raw[i] == '}') return result
            while (i < len) {
                skipWs()
                val key = readString() ?: return null
                skipWs()
                if (i >= len || raw[i] != ':') return null
                i++
                skipWs()
                if (i >= len) return null
                val value: Any? = when (raw[i]) {
                    '"' -> readString() ?: return null
                    't' -> if (raw.startsWith("true", i)) {
                        i += 4; true
                    } else return null

                    'f' -> if (raw.startsWith("false", i)) {
                        i += 5; false
                    } else return null

                    'n' -> if (raw.startsWith("null", i)) {
                        i += 4; null
                    } else return null

                    else -> {
                        val start = i
                        if (raw[i] == '-') i++
                        while (i < len && (raw[i].isDigit() || raw[i] == '.' || raw[i] == 'e' || raw[i] == 'E' || raw[i] == '+' || raw[i] == '-')) i++
                        val token = raw.substring(start, i)
                        token.toLongOrNull() ?: token.toDoubleOrNull() ?: return null
                    }
                }
                result[key] = value
                skipWs()
                if (i >= len) return null
                when (raw[i]) {
                    ',' -> i++
                    '}' -> return result
                    else -> return null
                }
            }
            return null
        }

        /**
         * 通过临时文件写入并原子重命名的方式将 [meta] 持久化到 [partDir]/meta.json。
         *
         * Atomically persists [meta] to [partDir]/meta.json via temp-file rename.
         *
         * @param partDir 目标分片目录。Target segment directory.
         * @param meta 待写入的元数据对象。Metadata object to persist.
         */
        fun writeTo(partDir: File, meta: CacheEntryMeta) {
            if (!partDir.exists()) {
                partDir.mkdirs()
            }
            val target = File(partDir, "meta.json")
            val tmp = File(partDir, "meta.json.tmp.${System.nanoTime()}")
            try {
                tmp.writeText(meta.toJsonString(), Charsets.UTF_8)
                if (!tmp.renameTo(target)) {
                    target.writeText(meta.toJsonString(), Charsets.UTF_8)
                    tmp.delete()
                }
            } catch (_: Throwable) {
                tmp.delete()
            }
        }
    }
}
