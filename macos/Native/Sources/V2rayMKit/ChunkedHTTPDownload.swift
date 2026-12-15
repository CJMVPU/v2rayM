import Darwin
import Foundation

/// Bounded chunked HTTP downloader backed by `URLSessionDataDelegate`.
/// Avoids byte-by-byte `AsyncBytes` iteration while enforcing exact size caps and cooperative cancellation.
final class ChunkedHTTPDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Destination: Sendable {
        case memory
        case file(URL)
    }

    struct Policy: Sendable {
        let maximumBytes: Int64
        let allowRedirects: Bool
        let httpError: @Sendable () -> Error
        let tooLargeError: @Sendable () -> Error
        let ioError: @Sendable () -> Error
        let networkError: (@Sendable (Error) -> Error)?

        init(maximumBytes: Int64, allowRedirects: Bool = true,
             httpError: @escaping @Sendable () -> Error,
             tooLargeError: @escaping @Sendable () -> Error,
             ioError: @escaping @Sendable () -> Error,
             networkError: (@Sendable (Error) -> Error)? = nil) {
            self.maximumBytes = maximumBytes
            self.allowRedirects = allowRedirects
            self.httpError = httpError
            self.tooLargeError = tooLargeError
            self.ioError = ioError
            self.networkError = networkError
        }
    }

    private let destination: Destination
    private let policy: Policy
    // Serial delegate queue owns all mutable state, including cancellation.
    private var completion: CheckedContinuation<Data, Error>?
    private var cancelled = false
    private var failure: Error?
    private var output: FileHandle?
    private var buffer = Data()
    private var received: Int64 = 0

    init(destination: Destination, policy: Policy) {
        self.destination = destination
        self.policy = policy
    }

    func run(request: URLRequest, configuration: URLSessionConfiguration) async throws -> Data {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        defer { session.invalidateAndCancel() }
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
            failure = policy.httpError()
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= policy.maximumBytes else {
            failure = policy.tooLargeError()
            completionHandler(.cancel)
            return
        }
        switch destination {
        case .memory:
            if response.expectedContentLength > 0 {
                buffer.reserveCapacity(Int(min(response.expectedContentLength, policy.maximumBytes)))
            }
        case .file(let url):
            let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                failure = policy.ioError()
                completionHandler(.cancel)
                return
            }
            output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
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
        switch destination {
        case .memory:
            buffer.append(data)
        case .file:
            guard let output else { return }
            do { try output.write(contentsOf: data) } catch {
                failure = policy.ioError()
                dataTask.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let pending = completion else { return }
        completion = nil
        if let output {
            do { try output.close() } catch {
                if failure == nil { failure = policy.ioError() }
            }
            self.output = nil
        }
        let succeeded = !cancelled && failure == nil && error == nil
        if !succeeded, case .file(let url) = destination {
            try? FileManager.default.removeItem(at: url)
        }
        if cancelled { pending.resume(throwing: CancellationError()) }
        else if let failure { pending.resume(throwing: failure) }
        else if let error { pending.resume(throwing: policy.networkError?(error) ?? error) }
        else { pending.resume(returning: buffer) }
    }
}
