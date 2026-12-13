import Foundation
import WebKit

/// Serves the bundled offline `www/` web application under `poli12-app://localhost/`.
///
/// Key guarantees for iOS & iPadOS WebKit:
/// - Strict sandboxing to `Bundle.main.resourceURL/www` (blocks `..` & symlink traversal).
/// - Full HTTP `Range: bytes=start-end` (`206 Partial Content`, `Content-Range`, `Accept-Ranges`)
///   and `416 Range Not Satisfiable` compliance required by CoreMedia / AVPlayer `<audio>` MP3 playback.
/// - Bounded-memory chunked `FileHandle` streaming (reads only the requested byte slice).
/// - Main-thread synchronized `WKURLSchemeTask` lifecycle tracking so rapid stops/cancels
///   never raise `NSInternalInconsistencyException` ("This task has already been stopped").
final class OfflineAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "poli12-app"
    static let host = "localhost"
    static let baseURL = URL(string: "poli12-app://localhost/index.html")!

    private static let streamChunkSize = 65_536

    private let wwwRoot: URL?
    private let wwwRootPrefix: String
    private let ioQueue = DispatchQueue(
        label: "com.poli12.arabicacademy.offline-asset-io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let taskLock = NSLock()
    private var activeTasks = Set<ObjectIdentifier>()

    enum ByteRangeParseResult: Equatable {
        case satisfiable(start: UInt64, end: UInt64)
        case unsatisfiable
    }

    override init() {
        if let root = Bundle.main.resourceURL?
            .appendingPathComponent("www", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        {
            self.wwwRoot = root
            self.wwwRootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        } else {
            self.wwwRoot = nil
            self.wwwRootPrefix = ""
        }
        super.init()
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        markTaskActive(taskID)

        let request = urlSchemeTask.request
        guard let url = request.url else {
            sendTextResponse(
                task: urlSchemeTask,
                taskID: taskID,
                url: Self.baseURL,
                statusCode: 400,
                message: "Bad Request"
            )
            return
        }

        // Enforce strict offline custom origin: poli12-app://localhost/...
        guard
            url.scheme?.lowercased() == Self.scheme,
            url.host?.lowercased() == Self.host
        else {
            sendTextResponse(
                task: urlSchemeTask,
                taskID: taskID,
                url: url,
                statusCode: 403,
                message: "Forbidden"
            )
            return
        }

        let method = (request.httpMethod ?? "GET").uppercased()
        if method == "OPTIONS" {
            sendOptionsResponse(task: urlSchemeTask, taskID: taskID, url: url)
            return
        }

        guard method == "GET" || method == "HEAD" else {
            sendTextResponse(
                task: urlSchemeTask,
                taskID: taskID,
                url: url,
                statusCode: 405,
                message: "Method Not Allowed"
            )
            return
        }

        guard let fileURL = resolveBundledFileURL(for: url) else {
            sendTextResponse(
                task: urlSchemeTask,
                taskID: taskID,
                url: url,
                statusCode: 403,
                message: "Forbidden"
            )
            return
        }

        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        let isHeadRequest = (method == "HEAD")

        ioQueue.async { [weak self] in
            self?.serveFile(
                at: fileURL,
                requestURL: url,
                rangeHeader: rangeHeader,
                isHeadRequest: isHeadRequest,
                task: urlSchemeTask,
                taskID: taskID
            )
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        markTaskStopped(taskID)
    }

    // MARK: - Task Lifecycle Synchronization

    private func markTaskActive(_ taskID: ObjectIdentifier) {
        taskLock.lock()
        activeTasks.insert(taskID)
        taskLock.unlock()
    }

    private func markTaskStopped(_ taskID: ObjectIdentifier) {
        taskLock.lock()
        activeTasks.remove(taskID)
        taskLock.unlock()
    }

    private func isTaskActive(_ taskID: ObjectIdentifier) -> Bool {
        taskLock.lock()
        let active = activeTasks.contains(taskID)
        taskLock.unlock()
        return active
    }

    private func consumeActiveTask(_ taskID: ObjectIdentifier) -> Bool {
        taskLock.lock()
        let existed = activeTasks.remove(taskID) != nil
        taskLock.unlock()
        return existed
    }

    /// Executes `block` on the main thread (the exact thread where WebKit invokes `stop:`)
    /// only if the task is still active, eliminating any stop/deliver race condition.
    @discardableResult
    private func deliverOnMain(taskID: ObjectIdentifier, _ block: () -> Void) -> Bool {
        var delivered = false
        if Thread.isMainThread {
            if isTaskActive(taskID) {
                block()
                delivered = true
            }
        } else {
            DispatchQueue.main.sync {
                if self.isTaskActive(taskID) {
                    block()
                    delivered = true
                }
            }
        }
        return delivered
    }

    private func finishOnMain(taskID: ObjectIdentifier, task: WKURLSchemeTask) {
        let work = {
            guard self.consumeActiveTask(taskID) else { return }
            task.didFinish()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    private func failOnMain(taskID: ObjectIdentifier, task: WKURLSchemeTask, error: Error) {
        let work = {
            guard self.consumeActiveTask(taskID) else { return }
            task.didFailWithError(error)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }

    // MARK: - Path Resolution & MIME Types

    private func resolveBundledFileURL(for url: URL) -> URL? {
        guard let wwwRoot = wwwRoot else { return nil }

        var relativePath = url.path
        if relativePath.contains("\0") {
            return nil
        }
        while relativePath.hasPrefix("/") {
            relativePath.removeFirst()
        }
        if relativePath.isEmpty {
            relativePath = "index.html"
        }

        let candidate = wwwRoot
            .appendingPathComponent(relativePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard candidate.path.hasPrefix(wwwRootPrefix) else {
            return nil
        }
        return candidate
    }

    static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm":
            return "text/html; charset=utf-8"
        case "js", "mjs":
            return "application/javascript; charset=utf-8"
        case "css":
            return "text/css; charset=utf-8"
        case "json":
            return "application/json; charset=utf-8"
        case "woff2":
            return "font/woff2"
        case "woff":
            return "font/woff"
        case "ttf":
            return "font/ttf"
        case "otf":
            return "font/otf"
        case "mp3":
            return "audio/mpeg"
        case "m4a":
            return "audio/mp4"
        case "wav":
            return "audio/wav"
        case "ogg":
            return "audio/ogg"
        case "png":
            return "image/png"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "webp":
            return "image/webp"
        case "svg":
            return "image/svg+xml"
        case "ico":
            return "image/x-icon"
        case "txt":
            return "text/plain; charset=utf-8"
        default:
            return "application/octet-stream"
        }
    }

    // MARK: - HTTP Range Parsing (RFC 9110 §14.1.2)

    /// Parses single byte-range headers:
    /// - `bytes=0-` (open-ended)
    /// - `bytes=0-1`, `bytes=100-200` (closed, end clamped to `fileSize - 1`)
    /// - `bytes=-500` (suffix range)
    /// Returns `.unsatisfiable` for invalid syntax, `fileSize == 0`, `start >= fileSize`, or `end < start`.
    static func parseByteRange(_ header: String, fileSize: UInt64) -> ByteRangeParseResult {
        guard fileSize > 0 else {
            return .unsatisfiable
        }

        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else {
            return .unsatisfiable
        }

        let rawSpec = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard !rawSpec.isEmpty else {
            return .unsatisfiable
        }

        let firstSpec = rawSpec
            .split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""

        let parts = firstSpec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .unsatisfiable
        }

        let startPart = parts[0].trimmingCharacters(in: .whitespaces)
        let endPart = parts[1].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix byte range: bytes=-N
            guard !endPart.isEmpty, let suffixLength = UInt64(endPart), suffixLength > 0 else {
                return .unsatisfiable
            }
            if suffixLength >= fileSize {
                return .satisfiable(start: 0, end: fileSize - 1)
            }
            return .satisfiable(start: fileSize - suffixLength, end: fileSize - 1)
        }

        guard let start = UInt64(startPart), start < fileSize else {
            return .unsatisfiable
        }

        if endPart.isEmpty {
            // Open-ended byte range: bytes=start-
            return .satisfiable(start: start, end: fileSize - 1)
        }

        guard let requestedEnd = UInt64(endPart), requestedEnd >= start else {
            return .unsatisfiable
        }

        let clampedEnd = min(requestedEnd, fileSize - 1)
        return .satisfiable(start: start, end: clampedEnd)
    }

    // MARK: - File Streaming

    private func serveFile(
        at fileURL: URL,
        requestURL: URL,
        rangeHeader: String?,
        isHeadRequest: Bool,
        task: WKURLSchemeTask,
        taskID: ObjectIdentifier
    ) {
        guard isTaskActive(taskID) else { return }

        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        else {
            sendTextResponse(
                task: task,
                taskID: taskID,
                url: requestURL,
                statusCode: 404,
                message: "Not Found"
            )
            return
        }

        let fileSize: UInt64
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard let sizeNumber = attributes[.size] as? NSNumber else {
                sendTextResponse(
                    task: task,
                    taskID: taskID,
                    url: requestURL,
                    statusCode: 500,
                    message: "Internal Error"
                )
                return
            }
            fileSize = sizeNumber.uint64Value
        } catch {
            failOnMain(taskID: taskID, task: task, error: error)
            return
        }

        let contentType = Self.mimeType(forPathExtension: fileURL.pathExtension)
        let statusCode: Int
        let startOffset: UInt64
        let contentLength: UInt64
        var headers = baseCORSHeaders()
        headers["Content-Type"] = contentType
        headers["Accept-Ranges"] = "bytes"
        headers["Cache-Control"] = fileURL.pathExtension.lowercased() == "html"
            ? "no-cache"
            : "public, max-age=3600"

        if let rangeHeader = rangeHeader, !rangeHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch Self.parseByteRange(rangeHeader, fileSize: fileSize) {
            case .satisfiable(let start, let end):
                statusCode = 206
                startOffset = start
                contentLength = (end - start) + 1
                headers["Content-Range"] = "bytes \(start)-\(end)/\(fileSize)"
                headers["Content-Length"] = String(contentLength)

            case .unsatisfiable:
                var unsatisfiableHeaders = baseCORSHeaders()
                unsatisfiableHeaders["Accept-Ranges"] = "bytes"
                unsatisfiableHeaders["Content-Range"] = "bytes */\(fileSize)"
                unsatisfiableHeaders["Content-Length"] = "0"
                sendEmptyResponse(
                    task: task,
                    taskID: taskID,
                    url: requestURL,
                    statusCode: 416,
                    headers: unsatisfiableHeaders
                )
                return
            }
        } else {
            statusCode = 200
            startOffset = 0
            contentLength = fileSize
            headers["Content-Length"] = String(contentLength)
        }

        guard let response = HTTPURLResponse(
            url: requestURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            failOnMain(
                taskID: taskID,
                task: task,
                error: URLError(.cannotDecodeRawData)
            )
            return
        }

        if isHeadRequest || contentLength == 0 {
            if deliverOnMain(taskID: taskID, { task.didReceive(response) }) {
                finishOnMain(taskID: taskID, task: task)
            }
            return
        }

        var responseSent = false
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            if startOffset > 0 {
                try handle.seek(toOffset: startOffset)
            }

            guard deliverOnMain(taskID: taskID, { task.didReceive(response) }) else {
                return
            }
            responseSent = true

            var remaining = contentLength
            while remaining > 0 {
                guard isTaskActive(taskID) else { return }

                let bytesToRead = Int(min(UInt64(Self.streamChunkSize), remaining))
                guard let chunk = try handle.read(upToCount: bytesToRead), !chunk.isEmpty else {
                    break
                }

                let chunkCount = UInt64(chunk.count)
                remaining = remaining >= chunkCount ? (remaining - chunkCount) : 0

                guard deliverOnMain(taskID: taskID, { task.didReceive(chunk) }) else {
                    return
                }
            }

            finishOnMain(taskID: taskID, task: task)
        } catch {
            if responseSent {
                failOnMain(taskID: taskID, task: task, error: error)
            } else {
                sendTextResponse(
                    task: task,
                    taskID: taskID,
                    url: requestURL,
                    statusCode: 500,
                    message: "Internal Error"
                )
            }
        }
    }

    // MARK: - Response Helpers

    private func baseCORSHeaders() -> [String: String] {
        [
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
            "Access-Control-Allow-Headers": "Range, Content-Type",
            "Access-Control-Expose-Headers": "Content-Length, Content-Range, Accept-Ranges"
        ]
    }

    private func sendOptionsResponse(task: WKURLSchemeTask, taskID: ObjectIdentifier, url: URL) {
        var headers = baseCORSHeaders()
        headers["Content-Length"] = "0"
        sendEmptyResponse(task: task, taskID: taskID, url: url, statusCode: 204, headers: headers)
    }

    private func sendEmptyResponse(
        task: WKURLSchemeTask,
        taskID: ObjectIdentifier,
        url: URL,
        statusCode: Int,
        headers: [String: String]
    ) {
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            failOnMain(taskID: taskID, task: task, error: URLError(.unknown))
            return
        }
        if deliverOnMain(taskID: taskID, { task.didReceive(response) }) {
            finishOnMain(taskID: taskID, task: task)
        }
    }

    private func sendTextResponse(
        task: WKURLSchemeTask,
        taskID: ObjectIdentifier,
        url: URL,
        statusCode: Int,
        message: String
    ) {
        let body = Data(message.utf8)
        var headers = baseCORSHeaders()
        headers["Content-Type"] = "text/plain; charset=utf-8"
        headers["Content-Length"] = String(body.count)

        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            failOnMain(taskID: taskID, task: task, error: URLError(.unknown))
            return
        }

        guard deliverOnMain(taskID: taskID, { task.didReceive(response) }) else {
            return
        }
        if !body.isEmpty {
            guard deliverOnMain(taskID: taskID, { task.didReceive(body) }) else {
                return
            }
        }
        finishOnMain(taskID: taskID, task: task)
    }
}
