import Foundation
import Network

public struct OAuthCallbackResult: Equatable, Sendable {
    public let code: String
    public let state: String?
}

public enum OAuthLoopbackError: Error, LocalizedError, Equatable, Sendable {
    case listenerFailed(String)
    case timeout
    case missingCode(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .listenerFailed(msg): return "本地回调监听启动失败：\(msg)"
        case .timeout: return "等待浏览器 OAuth2 授权超时"
        case let .missingCode(msg): return "授权回调缺少 code：\(msg)"
        case .cancelled: return "已取消 OAuth2 授权"
        }
    }
}

private final class OncePortResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<UInt16, Error>

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<UInt16, Error>) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// Ephemeral localhost HTTP loopback listener (`127.0.0.1:<port>/callback`) for OAuth 2.0 PKCE.
public final class OAuthLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aethermail.oauth.loopback")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OAuthCallbackResult, Error>?
    private var finished = false

    public private(set) var port: UInt16 = 0

    public var redirectURI: String {
        "http://127.0.0.1:\(port)/callback"
    }

    public init(port: UInt16 = 0) async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        self.listener = listener
        let q = self.queue

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleIncomingConnection(conn)
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resolver = OncePortResolver(cont)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue {
                        resolver.resume(with: .success(assigned))
                    } else {
                        resolver.resume(with: .failure(OAuthLoopbackError.listenerFailed("no assigned port")))
                    }
                case let .failed(err):
                    resolver.resume(with: .failure(OAuthLoopbackError.listenerFailed(err.localizedDescription)))
                case .cancelled:
                    resolver.resume(with: .failure(OAuthLoopbackError.cancelled))
                default:
                    break
                }
            }
            listener.start(queue: q)
        }
        self.port = boundPort
    }

    private func handleIncomingConnection(_ conn: NWConnection) {
        conn.start(queue: self.queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else {
                conn.cancel()
                return
            }
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let outcome = Self.parseHTTPRequest(raw)
            if case .ignored = outcome {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }

            let htmlBody: String
            switch outcome {
            case .success:
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>AetherMail 授权成功</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;">
                <h2>✓ 授权成功</h2><p>您可以关闭此页面并返回 AetherMail。</p>
                </body></html>
                """
            case let .failure(err):
                let escapedMsg = Self.escapeHTML(err.localizedDescription)
                htmlBody = """
                <!doctype html><html><head><meta charset="utf-8"><title>AetherMail 授权失败</title></head>
                <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px;">
                <h2>授权未完成</h2><p>\(escapedMsg)</p>
                </body></html>
                """
            case .ignored:
                htmlBody = ""
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(htmlBody.utf8.count)\r\nConnection: close\r\n\r\n\(htmlBody)"
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })

            switch outcome {
            case let .success(res):
                self.resolve(with: .success(res))
            case let .failure(err):
                self.resolve(with: .failure(err))
            case .ignored:
                break
            }
        }
    }

    public func waitForCallback(timeoutSeconds: TimeInterval = 180) async throws -> OAuthCallbackResult {
        let timeoutNs = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if finished {
                    lock.unlock()
                    cont.resume(throwing: OAuthLoopbackError.cancelled)
                    return
                }
                self.continuation = cont
                lock.unlock()

                Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    self?.resolve(with: .failure(OAuthLoopbackError.timeout))
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    public func cancel() {
        resolve(with: .failure(OAuthLoopbackError.cancelled))
    }

    private func resolve(with result: Result<OAuthCallbackResult, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()

        listener.cancel()
        cont?.resume(with: result)
    }

    private enum ParsedHTTPOutcome {
        case success(OAuthCallbackResult)
        case failure(OAuthLoopbackError)
        case ignored
    }

    private static func parseHTTPRequest(_ raw: String) -> ParsedHTTPOutcome {
        let firstLine = raw.split(separator: "\r\n", maxSplits: 1).first
            ?? raw.split(separator: "\n", maxSplits: 1).first
            ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .failure(.missingCode("invalid HTTP request line"))
        }
        let target = String(parts[1])
        guard let components = URLComponents(string: "http://127.0.0.1\(target)") else {
            return .failure(.missingCode("invalid callback URL"))
        }
        // Ignore browser preflight/favicon requests that do not target /callback.
        if components.path != "/callback" {
            return .ignored
        }
        let items = components.queryItems ?? []
        if let err = items.first(where: { $0.name == "error" })?.value {
            let desc = items.first(where: { $0.name == "error_description" })?.value ?? err
            return .failure(.missingCode(desc))
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            return .failure(.missingCode("missing code parameter"))
        }
        let state = items.first(where: { $0.name == "state" })?.value
        return .success(OAuthCallbackResult(code: code, state: state))
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
