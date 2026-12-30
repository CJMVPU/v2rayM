import Darwin
import Foundation

/// Bounded chunked HTTP downloader backed by `URLSessionDataDelegate`.
/// Avoids byte-by-byte `AsyncBytes` iteration while enforcing exact size caps and cooperative cancellation.
final class ChunkedHTTPDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Destination: Sendable {
        case memory
        case file(URL)
        case atomicFile(URL)
    }

    struct Policy: Sendable {
        let maximumBytes: Int64
        let allowRedirects: Bool
        let requireNonEmpty: Bool
        let httpError: @Sendable (Int?) -> Error
        let tooLargeError: @Sendable () -> Error
        let ioError: @Sendable () -> Error
        let emptyError: (@Sendable () -> Error)?
        let networkError: (@Sendable (Error) -> Error)?

        init(maximumBytes: Int64, allowRedirects: Bool = true, requireNonEmpty: Bool = false,
             httpError: @escaping @Sendable () -> Error,
             tooLargeError: @escaping @Sendable () -> Error,
             ioError: @escaping @Sendable () -> Error,
             networkError: (@Sendable (Error) -> Error)? = nil) {
            self.maximumBytes = maximumBytes
            self.allowRedirects = allowRedirects
            self.requireNonEmpty = requireNonEmpty
            self.httpError = { _ in httpError() }
            self.tooLargeError = tooLargeError
            self.ioError = ioError
            self.emptyError = nil
            self.networkError = networkError
        }

        init(maximumBytes: Int64, allowRedirects: Bool = true, requireNonEmpty: Bool = false,
             httpStatusError: @escaping @Sendable (Int?) -> Error,
             tooLargeError: @escaping @Sendable () -> Error,
             ioError: @escaping @Sendable () -> Error,
             emptyError: (@Sendable () -> Error)? = nil,
             networkError: (@Sendable (Error) -> Error)? = nil) {
            self.maximumBytes = maximumBytes
            self.allowRedirects = allowRedirects
            self.requireNonEmpty = requireNonEmpty
            self.httpError = httpStatusError
            self.tooLargeError = tooLargeError
            self.ioError = ioError
            self.emptyError = emptyError
            self.networkError = networkError
        }
    }

    private let destination: Destination
    private let policy: Policy
    private let progressHandler: (@Sendable (Int64, Int64?) async -> Void)?
    // Serial delegate queue owns all mutable state, including cancellation.
    private var completion: CheckedContinuation<Data, Error>?
    private var cancelled = false
    private var failure: Error?
    private var output: FileHandle?
    private var buffer = Data()
    private var received: Int64 = 0
    private var expected: Int64?
    private var lastProgress: TimeInterval = -.infinity
    private var progressStream: AsyncStream<(Int64, Int64?)>.Continuation?

    init(destination: Destination, policy: Policy,
         progress: (@Sendable (Int64, Int64?) async -> Void)? = nil) {
        self.destination = destination
        self.policy = policy
        self.progressHandler = progress
    }

    private var writeTargetURL: URL? {
        switch destination {
        case .memory: return nil
        case .file(let url): return url
        case .atomicFile(let url): return url.appendingPathExtension("partial")
        }
    }

    func run(request: URLRequest, configuration: URLSessionConfiguration) async throws -> Data {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        var progressConsumer: Task<Void, Never>?
        if let progressHandler {
            let (stream, continuation) = AsyncStream<(Int64, Int64?)>.makeStream(bufferingPolicy: .bufferingNewest(1))
            progressStream = continuation
            progressConsumer = Task {
                for await (bytes, total) in stream {
                    await progressHandler(bytes, total)
                }
            }
        }
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        defer {
            session.invalidateAndCancel()
            progressStream?.finish()
            progressConsumer?.cancel()
        }
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Data, Error>) in
                queue.addOperation {
                    guard !self.cancelled else { pending.resume(throwing: CancellationError()); return }
                    self.completion = pending
                    task.resume()
                }
            }
        } onCancel: {
            queue.addOperation {
                self.cancelled = true
                session.invalidateAndCancel()
            }
        }
        progressStream?.finish()
        await progressConsumer?.value
        try Task.checkCancellation()
        return data
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(policy.allowRedirects ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            failure = policy.httpError((response as? HTTPURLResponse)?.statusCode)
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= policy.maximumBytes else {
            failure = policy.tooLargeError()
            completionHandler(.cancel)
            return
        }
        expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let target = writeTargetURL {
            let fd = open(target.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                failure = policy.ioError()
                completionHandler(.cancel)
                return
            }
            output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else if response.expectedContentLength > 0 {
            buffer.reserveCapacity(Int(min(response.expectedContentLength, policy.maximumBytes)))
        }
        lastProgress = ProcessInfo.processInfo.systemUptime
        progressStream?.yield((0, expected))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cancelled, failure == nil else { return }
        received += Int64(data.count)
        guard received <= policy.maximumBytes else {
            failure = policy.tooLargeError()
            dataTask.cancel()
            return
        }
        if let output {
            do { try output.write(contentsOf: data) } catch {
                failure = policy.ioError()
                dataTask.cancel()
                return
            }
        } else {
            buffer.append(data)
        }
        if let progressStream {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastProgress >= 0.08 {
                lastProgress = now
                progressStream.yield((received, expected))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let pending = completion else { return }
        completion = nil
        progressStream?.finish()
        if let output {
            do { try output.close() } catch {
                if failure == nil { failure = policy.ioError() }
            }
            self.output = nil
        }
        if !cancelled && failure == nil && error == nil {
            if policy.requireNonEmpty && received == 0 {
                failure = policy.emptyError?() ?? policy.ioError()
            } else if case .atomicFile(let finalURL) = destination, let partialURL = writeTargetURL {
                do {
                    try FileManager.default.moveItem(at: partialURL, to: finalURL)
                } catch {
                    failure = policy.ioError()
                }
            }
        }
        if let partialURL = writeTargetURL {
            let succeeded = !cancelled && failure == nil && error == nil
            if !succeeded || (destinationMatchesAtomic) {
                try? FileManager.default.removeItem(at: partialURL)
            }
        }
        if cancelled { pending.resume(throwing: CancellationError()) }
        else if let failure { pending.resume(throwing: failure) }
        else if let error { pending.resume(throwing: policy.networkError?(error) ?? error) }
        else { pending.resume(returning: buffer) }
    }

    private var destinationMatchesAtomic: Bool {
        if case .atomicFile = destination { return true }
        return false
    }
}
