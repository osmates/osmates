import Foundation
import Synchronization

// One request and its answer through a URLSession, the body read up to `limit` for a 2xx answer and `errorLimit` for any
// other. `redirect` gives the request a redirect becomes, or nil to take the 3xx as the answer, and throws to end it.
final class BoundedExchange: NSObject, URLSessionDataDelegate, Sendable {
    typealias Redirect = @Sendable (URLRequest) throws -> URLRequest?
    typealias Overflow = @Sendable (_ status: Int, _ bound: Int) -> any Error

    private struct State {
        var body = Data()
        var response: HTTPURLResponse?
        var failure: (any Error)?
        var task: URLSessionDataTask?
        var isCancelled = false
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?
    }

    private let limit: Int
    private let errorLimit: Int
    private let redirect: Redirect
    private let overflow: Overflow
    private let state = Mutex(State())

    init(limit: Int, errorLimit: Int, redirect: @escaping Redirect, overflow: @escaping Overflow) {
        self.limit = limit
        self.errorLimit = errorLimit
        self.redirect = redirect
        self.overflow = overflow
    }

    func run(_ request: URLRequest, in session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = self
                let starts = state.withLock { state in
                    guard !state.isCancelled else { return false }
                    state.continuation = continuation
                    state.task = task
                    return true
                }
                if starts {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let task = state.withLock { state in
                state.isCancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        do {
            completionHandler(try redirect(request))
        } catch {
            state.withLock { $0.failure = error }
            task.cancel()
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            state.withLock { $0.failure = URLError(.badServerResponse) }
            completionHandler(.cancel)
            return
        }
        let bound = (200..<300).contains(http.statusCode) ? limit : errorLimit
        let tooLarge = dataTask.originalRequest?.httpMethod != "HEAD" && http.expectedContentLength > Int64(bound)
        state.withLock { state in
            state.response = http
            if tooLarge {
                state.failure = overflow(http.statusCode, bound)
            }
        }
        completionHandler(tooLarge ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflows = state.withLock { state -> Bool in
            guard state.failure == nil else { return false }
            let status = state.response?.statusCode ?? 0
            let bound = (200..<300).contains(status) ? limit : errorLimit
            guard state.body.count + data.count <= bound else {
                state.failure = overflow(status, bound)
                return true
            }
            state.body.append(data)
            return false
        }
        if overflows {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, outcome) = state.withLock { state in
            let continuation = state.continuation
            state.continuation = nil
            return (continuation, Self.outcome(of: state, error: error))
        }
        continuation?.resume(with: outcome)
    }

    private static func outcome(of state: State, error: (any Error)?) -> Result<(Data, HTTPURLResponse), any Error> {
        if state.isCancelled { return .failure(CancellationError()) }
        if let failure = state.failure { return .failure(failure) }
        if let error { return .failure(error) }
        guard let response = state.response else { return .failure(URLError(.badServerResponse)) }
        return .success((state.body, response))
    }
}
