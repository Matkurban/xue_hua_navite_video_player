import CommonCrypto
import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(MobileCoreServices)
import MobileCoreServices
#elseif canImport(CoreServices)
import CoreServices
#endif

/// 解析后的 RFC 7233 `Content-Range` 响应头数据。
///
/// Parsed RFC 7233 HTTP `Content-Range` header values.
struct ParsedContentRange: Sendable {
    /// 起始字节偏移量（包含）。Inclusive start byte offset.
    let start: Int64
    /// 结束字节偏移量（包含）。Inclusive end byte offset.
    let endInclusive: Int64
    /// 完整资源总字节长度（未知时为 `-1`）。Total byte length (`-1` when `*`).
    let totalLength: Int64
}

/// Apple 端 HTTP Range 解析、请求构建、请求头合并、MIME/UTI/扩展名推断与退避重试工具集。
///
/// Utility helpers for `URLRequest` building, case-insensitive header merging,
/// `Content-Range` parsing, MIME/UTI/extension inference, SHA-1 hashing, and retry backoff.
enum HttpRangeUtils {
    /// 默认 Apple 浏览器 User-Agent。Default Apple browser User-Agent.
    static let defaultUserAgent: String =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    /// 跨平台统一的音视频容器扩展名白名单（含 `.3gp` 与 `.flac`）。
    /// Unified media container extension whitelist including `.3gp` and `.flac`.
    static let knownMediaExtensions: [String] = [
        ".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi", ".flv", ".ts", ".3gp",
        ".mp3", ".m4a", ".aac", ".wav", ".ogg", ".flac",
    ]

    /// 计算输入字符串的 40 位十六进制 SHA-1 哈希值。
    ///
    /// Computes a 40-character lowercase hexadecimal SHA-1 digest of `input`.
    ///
    /// - Parameter input: 原始业务标识字符串。Raw cache identity string.
    /// - Returns: 40 位十六进制 SHA-1 字符串。40-character SHA-1 hex string.
    static func sha1Hex(_ input: String) -> String {
        let data = Data(input.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 判断 `url` 是否为自适应流媒体索引清单（HLS `.m3u8` 或 DASH `.mpd`）。
    ///
    /// Returns `true` if `url` points to an HLS (`.m3u8`) or DASH (`.mpd`) manifest.
    ///
    /// - Parameter url: 待判断的媒体 URL 字符串。Target media URL string.
    /// - Returns: 为流媒体清单返回 `true`，否则返回 `false`。`true` if streaming manifest.
    static func isStreamingManifest(url: String) -> Bool {
        let path = (URL(string: url)?.path ?? url).lowercased()
        return path.hasSuffix(".m3u8") || path.hasSuffix(".mpd")
    }

    /// 按大小写不敏感合并全局默认请求头与单源请求头（单源覆盖全局并补全默认 User-Agent）。
    ///
    /// Merges `defaultHeaders` and `sourceHeaders` case-insensitively, letting `sourceHeaders`
    /// override defaults and adding `defaultUserAgent` if absent.
    ///
    /// - Parameters:
    ///   - defaultHeaders: 全局默认 HTTP 请求头。Global default headers.
    ///   - sourceHeaders: 单源自定义 HTTP 请求头。Per-source custom headers.
    /// - Returns: 合并后的 HTTP 请求头字典。Merged HTTP headers dictionary.
    static func mergeHeaders(
        defaultHeaders: [String: String]?,
        sourceHeaders: [String: String]?
    ) -> [String: String] {
        var merged: [String: String] = [:]
        var lowerToActual: [String: String] = [:]

        func putAll(_ dict: [String: String]?) {
            guard let dict else { return }
            for (rawKey, value) in dict {
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                let lower = key.lowercased()
                if let existing = lowerToActual[lower], existing != key {
                    merged.removeValue(forKey: existing)
                }
                lowerToActual[lower] = key
                merged[key] = value
            }
        }

        putAll(defaultHeaders)
        putAll(sourceHeaders)

        if lowerToActual["user-agent"] == nil {
            merged["User-Agent"] = defaultUserAgent
        }
        return merged
    }

    /// 构建携带合并请求头与可选 `Range` 头的 `URLRequest`。
    ///
    /// Builds a `URLRequest` with merged headers, timeouts, and optional `Range` header.
    ///
    /// - Parameters:
    ///   - url: 目标 URL。Target URL.
    ///   - defaultHeaders: 全局默认请求头。Global default headers.
    ///   - sourceHeaders: 单源自定义请求头。Per-source headers.
    ///   - rangeHeader: 可选 `Range` 请求头值。Optional `Range` header value.
    ///   - timeoutSeconds: 请求超时秒数。Request timeout in seconds.
    /// - Returns: 配置完成的 `URLRequest`。Configured `URLRequest`.
    static func buildRequest(
        url: URL,
        defaultHeaders: [String: String]?,
        sourceHeaders: [String: String]?,
        rangeHeader: String?,
        timeoutSeconds: TimeInterval
    ) -> URLRequest {
        var req = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeoutSeconds
        )
        req.httpMethod = "GET"
        let headers = mergeHeaders(defaultHeaders: defaultHeaders, sourceHeaders: sourceHeaders)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        return req
    }

    /// 从 `HTTPURLResponse` 中大小写不敏感地读取指定响应头值。
    ///
    /// Reads a header field case-insensitively from an `HTTPURLResponse`.
    ///
    /// - Parameters:
    ///   - response: HTTP 响应对象。HTTP URL response.
    ///   - name: 请求头名称。Header field name.
    /// - Returns: 响应头值，不存在返回 `nil`。Header value or `nil`.
    static func headerValue(in response: HTTPURLResponse, for name: String) -> String? {
        if #available(iOS 13.0, macOS 10.15, *) {
            return response.value(forHTTPHeaderField: name)
        }
        let lower = name.lowercased()
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, ks.lowercased() == lower {
                return v as? String
            }
        }
        return nil
    }

    /// 解析 `Content-Range` 响应头（如 `bytes 0-1023/987654`）。
    ///
    /// Parses an RFC 7233 `Content-Range` header string.
    ///
    /// - Parameter header: 原始 `Content-Range` 字符串。Raw `Content-Range` string.
    /// - Returns: 解析成功的 `ParsedContentRange`，无效返回 `nil`。Parsed range or `nil`.
    static func parseContentRange(_ header: String?) -> ParsedContentRange? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard raw.lowercased().hasPrefix("bytes ") else { return nil }
        let body = String(raw.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard let slash = body.firstIndex(of: "/") else { return nil }
        let rangePart = String(body[..<slash]).trimmingCharacters(in: .whitespaces)
        let totalPart = String(body[body.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
        guard let dash = rangePart.firstIndex(of: "-") else { return nil }
        let startStr = String(rangePart[..<dash]).trimmingCharacters(in: .whitespaces)
        let endStr = String(rangePart[rangePart.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        guard let start = Int64(startStr), let endInc = Int64(endStr), start >= 0, endInc >= start else {
            return nil
        }
        let total: Int64 = (totalPart == "*") ? -1 : (Int64(totalPart) ?? -1)
        return ParsedContentRange(start: start, endInclusive: endInc, totalLength: total)
    }

    /// 结合 HTTP `Content-Type` 与 URL 路径推断标准容器扩展名（带 `.` 前缀，默认 `.mp4`）。
    ///
    /// Infers a canonical media container extension from `contentType` and `url`.
    ///
    /// - Parameters:
    ///   - url: 原始媒体 URL 字符串。Original media URL string.
    ///   - contentType: 可选 HTTP `Content-Type`。Optional HTTP `Content-Type`.
    /// - Returns: 标准容器扩展名（如 `.mp4`、`.mov`、`.flac`）。Canonical extension with leading dot.
    static func inferExtension(url: String, contentType: String? = nil) -> String {
        if let rawCt = contentType, !rawCt.isEmpty {
            let clean = rawCt.split(separator: ";").first.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } ?? ""
            let byMime: String? = {
                switch clean {
                case "video/mp4", "application/mp4": return ".mp4"
                case "video/quicktime": return ".mov"
                case "video/x-m4v": return ".m4v"
                case "video/webm": return ".webm"
                case "video/x-matroska": return ".mkv"
                case "video/x-msvideo": return ".avi"
                case "video/x-flv": return ".flv"
                case "video/mp2t": return ".ts"
                case "video/3gpp": return ".3gp"
                case "audio/mpeg", "audio/mp3": return ".mp3"
                case "audio/mp4", "audio/x-m4a": return ".m4a"
                case "audio/aac": return ".aac"
                case "audio/wav", "audio/x-wav": return ".wav"
                case "audio/ogg", "video/ogg": return ".ogg"
                case "audio/flac": return ".flac"
                default: return nil
                }
            }()
            if let byMime { return byMime }
        }

        let path = URL(string: url)?.path ?? url
        let fileName = (path as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            let dotted = ".\(ext)"
            if knownMediaExtensions.contains(dotted) {
                return dotted
            }
        }
        return ".mp4"
    }

    /// 根据文件扩展名（带或不带 `.` 前缀）推断准确的 MIME 类型（修复 v2.9.1 硬编码 `video/mp4` 问题）。
    ///
    /// Infers the accurate MIME type for a container file extension (Bug #4 fix).
    ///
    /// - Parameter ext: 容器扩展名（如 `.mov`、`m4a`、`.mp3`）。Container file extension.
    /// - Returns: 对应的标准 MIME 类型字符串。Corresponding MIME type string.
    static func mimeType(forExtension ext: String) -> String {
        let normalized = ext.hasPrefix(".") ? ext.lowercased() : ".\(ext.lowercased())"
        switch normalized {
        case ".mov": return "video/quicktime"
        case ".m4v": return "video/x-m4v"
        case ".webm": return "video/webm"
        case ".mkv": return "video/x-matroska"
        case ".avi": return "video/x-msvideo"
        case ".flv": return "video/x-flv"
        case ".ts": return "video/mp2t"
        case ".3gp": return "video/3gpp"
        case ".mp3": return "audio/mpeg"
        case ".m4a": return "audio/mp4"
        case ".aac": return "audio/aac"
        case ".wav": return "audio/wav"
        case ".ogg": return "audio/ogg"
        case ".flac": return "audio/flac"
        default: return "video/mp4"
        }
    }

    /// 将 MIME 类型或容器扩展名解析为 `AVAssetResourceLoadingContentInformationRequest.contentType` 所需的 UTI。
    ///
    /// Resolves a MIME type and fallback extension into an Apple Uniform Type Identifier (UTI).
    ///
    /// - Parameters:
    ///   - mimeType: 实际 MIME 类型字符串。Actual MIME type string.
    ///   - fallbackExt: 兜底扩展名（如 `.mov`、`.m4a`）。Fallback extension.
    /// - Returns: 对应的 Apple UTI 字符串（默认 `public.mpeg-4`）。Resolved UTI string.
    static func uti(forMimeType mimeType: String?, fallbackExt: String) -> String {
        let cleanExt = fallbackExt.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let effectiveMime: String
        if let m = mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !m.isEmpty
        {
            effectiveMime = m.lowercased()
        } else {
            effectiveMime = Self.mimeType(forExtension: cleanExt)
        }

        #if canImport(UniformTypeIdentifiers)
        if #available(iOS 14.0, macOS 11.0, *) {
            if let ut = UTType(mimeType: effectiveMime) {
                return ut.identifier
            }
            if !cleanExt.isEmpty, let ut = UTType(filenameExtension: cleanExt) {
                return ut.identifier
            }
        }
        #endif

        switch cleanExt {
        case "mov": return "com.apple.quicktime-movie"
        case "m4v": return "com.apple.m4v-video"
        case "mp3": return "public.mp3"
        case "m4a": return "public.mpeg-4-audio"
        case "aac": return "public.aac-audio"
        case "wav": return "com.microsoft.waveform-audio"
        case "flac": return "org.xiph.flac"
        case "3gp": return "public.3gpp"
        default: return "public.mpeg-4"
        }
    }

    /// 判断 HTTP 状态码是否属于可退避重试的瞬时错误（`408`、`429`、`5xx`）。
    ///
    /// Returns `true` if `statusCode` is a transient retryable HTTP error.
    ///
    /// - Parameter statusCode: HTTP 状态码。HTTP status code.
    /// - Returns: 可重试返回 `true`，否则返回 `false`。`true` if retryable.
    static func isRetryableStatusCode(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }

    /// 判断错误对象是否属于可重试的瞬时网络错误。
    ///
    /// Returns `true` if `error` is a transient retryable `URLError` (excluding cancellation).
    ///
    /// - Parameter error: 捕获的错误对象。Caught error.
    /// - Returns: 可重试返回 `true`，否则返回 `false`。`true` if retryable.
    static func isRetryableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == NSURLErrorCancelled { return false }
            return true
        }
        return false
    }

    /// 计算第 `attempt` 次重试的指数退避延迟（秒，含随机抖动）。
    ///
    /// Computes exponential retry backoff delay in seconds with jitter.
    ///
    /// - Parameters:
    ///   - baseDelayMs: 基础退避延迟（毫秒）。Base backoff delay in ms.
    ///   - attempt: 从 1 开始的重试次数。One-based retry attempt number.
    /// - Returns: 应等待的秒数。Delay interval in seconds.
    static func computeBackoffSeconds(baseDelayMs: Int64, attempt: Int) -> TimeInterval {
        guard baseDelayMs > 0 else { return 0 }
        let shift = min(max(attempt - 1, 0), 6)
        let expMs = baseDelayMs << shift
        let jitterMax = max(Int64(1), expMs / 4)
        let jitterMs = Int64.random(in: 0..<jitterMax)
        return TimeInterval(expMs + jitterMs) / 1000.0
    }

    /// 判断在 `config` 下是否满足启用多线程分片下载的条件。
    ///
    /// Returns `true` if multi-threaded segmented mode should be used under `config`.
    ///
    /// - Parameters:
    ///   - config: 当前生效缓存配置。Active `CacheConfig`.
    ///   - totalLength: 媒体总字节数。Total media byte length.
    ///   - supportsRange: 上游是否支持 `Range` 字节范围请求。Whether upstream supports ranges.
    ///   - effectiveSpanBytes: 可选实际下载跨度字节数。Optional effective download span.
    /// - Returns: 启用多线程分片返回 `true`，否则回退单连接。`true` for segmented mode.
    static func shouldUseSegmentedDownload(
        config: CacheConfig,
        totalLength: Int64,
        supportsRange: Bool,
        effectiveSpanBytes: Int64? = nil
    ) -> Bool {
        guard config.enableSegmentedDownload else { return false }
        guard config.concurrentDownloadThreads > 1 else { return false }
        guard supportsRange else { return false }
        guard totalLength > 0, totalLength <= config.maxSingleFileBytes else { return false }
        let span = effectiveSpanBytes ?? totalLength
        guard span >= config.minSegmentedFileSizeBytes else { return false }
        return span > config.segmentSizeBytes
    }
}
