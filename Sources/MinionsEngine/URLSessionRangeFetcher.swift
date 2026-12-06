import Foundation

/// HTTP range downloads with URLSession, streamed in the chunks the network delivers (not byte by
/// byte). Used only by the model store, host-side: agents never reach the network this way.
/// When a Hugging Face token goes with a request (hf-onboarding): HTTPS to huggingface.co only,
/// and never across a redirect to another host (the Hub redirects downloads to its CDN).
public enum HubAuthorization {
    public static let host = "huggingface.co"

    /// The `Authorization` value for `url`, or `nil`.
    public static func header(for url: URL, token: String?) -> String? {
        guard url.scheme == "https", url.host?.lowercased() == host,
            let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else { return nil }
        return "Bearer \(token)"
    }

    /// The redirected request, without the token unless it stays on the Hub over HTTPS.
    public static func redirect(_ request: URLRequest) -> URLRequest {
        guard let url = request.url, url.scheme == "https", url.host?.lowercased() == host else {
            var stripped = request
            stripped.setValue(nil, forHTTPHeaderField: "Authorization")
            return stripped
        }
        return request
    }
}

public struct URLSessionRangeFetcher: RangeFetching {
    /// The Hugging Face token, read at each request (Keychain), or `nil` for public repos.
    let token: (@Sendable () async -> String?)?

    public init(token: (@Sendable () async -> String?)? = nil) {
        self.token = token
    }

    public func fetch(_ url: URL, from offset: Int64) async throws -> RangeResponse {
        var request = URLRequest(url: url)
        request.setValue("MLX-Minions", forHTTPHeaderField: "User-Agent")
        if let token, let header = HubAuthorization.header(for: url, token: await token()) {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let transfer = Transfer(offset: offset)
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<RangeResponse, Error>) in
                transfer.start(continuation, task: task)
                task.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// One transfer's delegate: hands back the response once headers arrive, then streams the body.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let offset: Int64
    private let lock = NSLock()
    private var pending: CheckedContinuation<RangeResponse, Error>?
    private var body: AsyncThrowingStream<Data, Error>.Continuation?

    init(offset: Int64) { self.offset = offset }

    func start(_ continuation: CheckedContinuation<RangeResponse, Error>, task: URLSessionDataTask) {
        lock.withLock { pending = continuation }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let startsAt: Int64
        switch status {
        case 206: startsAt = offset
        case 200: startsAt = 0
        default:
            completionHandler(.cancel)
            resolve(
                .failure(
                    URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status)"])
                )
            )
            return
        }
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.onTermination = { reason in
            if case .cancelled = reason { dataTask.cancel() }
        }
        lock.withLock { body = continuation }
        resolve(.success(RangeResponse(startsAt: startsAt, chunks: chunks)))
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(HubAuthorization.redirect(request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = lock.withLock { body }?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { resolve(.failure(error)) }
        let body = lock.withLock { () -> AsyncThrowingStream<Data, Error>.Continuation? in
            defer { self.body = nil }
            return self.body
        }
        body?.finish(throwing: error)
    }

    private func resolve(_ result: Result<RangeResponse, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<RangeResponse, Error>? in
            defer { pending = nil }
            return pending
        }
        continuation?.resume(with: result)
    }
}
