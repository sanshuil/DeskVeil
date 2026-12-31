import Foundation
import Network

public enum LocalStatusServerError: LocalizedError {
    case invalidPort(UInt16)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效的监听端口: \(port)"
        }
    }
}

public final class LocalStatusServer: @unchecked Sendable {
    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 256 * 1024
    private static let connectionIdleTimeout: TimeInterval = 5.0

    private let port: UInt16
    private let queue = DispatchQueue(label: "com.deskveil.statusserver")
    private var listener: NWListener?
    private let onUpsert: @Sendable (AITaskItem) -> Void
    private let onRemove: @Sendable (String) -> Void
    private let onFetchAll: @Sendable () -> [AITaskItem]

    public init(
        port: UInt16 = DeskVeilSettings.defaultPort,
        onUpsert: @escaping @Sendable (AITaskItem) -> Void,
        onRemove: @escaping @Sendable (String) -> Void,
        onFetchAll: @escaping @Sendable () -> [AITaskItem]
    ) {
        self.port = port
        self.onUpsert = onUpsert
        self.onRemove = onRemove
        self.onFetchAll = onFetchAll
    }

    public func start() throws {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LocalStatusServerError.invalidPort(port)
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: nwPort
        )
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private final class TimeoutHandle: @unchecked Sendable {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let timeout = TimeoutHandle(DispatchWorkItem { [weak connection] in
            connection?.cancel()
        })
        queue.asyncAfter(deadline: .now() + Self.connectionIdleTimeout, execute: timeout.item)
        receiveHTTPRequest(connection: connection, buffer: Data(), timeout: timeout)
    }

    private func receiveHTTPRequest(connection: NWConnection, buffer: Data, timeout: TimeoutHandle) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if accumulated.count > Self.maxHeaderBytes + Self.maxBodyBytes {
                timeout.cancel()
                let resp = self.httpResponse(status: "413 Payload Too Large", body: #"{"error":"payload too large"}"#)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            if let response = self.tryProcessHTTP(accumulated) {
                timeout.cancel()
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            if isComplete || error != nil {
                timeout.cancel()
                connection.cancel()
                return
            }

            self.receiveHTTPRequest(connection: connection, buffer: accumulated, timeout: timeout)
        }
    }

    public func tryProcessHTTP(_ data: Data) -> Data? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter) else {
            if data.count > Self.maxHeaderBytes {
                return httpResponse(status: "431 Request Header Fields Too Large", body: #"{"error":"headers too large"}"#)
            }
            return nil
        }

        let headerData = data[..<headerRange.lowerBound]
        if headerData.count > Self.maxHeaderBytes {
            return httpResponse(status: "431 Request Header Fields Too Large", body: #"{"error":"headers too large"}"#)
        }
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return httpResponse(status: "400 Bad Request", body: #"{"error":"invalid headers"}"#)
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return httpResponse(status: "400 Bad Request", body: #"{"error":"empty request"}"#)
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return httpResponse(status: "400 Bad Request", body: #"{"error":"malformed request line"}"#)
        }

        let method = String(parts[0])
        let path = String(parts[1])

        var contentLength = 0
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
                if key == "content-length" {
                    guard let len = Int(value), len >= 0 else {
                        return httpResponse(status: "400 Bad Request", body: #"{"error":"invalid content-length"}"#)
                    }
                    if len > Self.maxBodyBytes {
                        return httpResponse(status: "413 Payload Too Large", body: #"{"error":"payload too large"}"#)
                    }
                    contentLength = len
                }
            }
        }

        let bodyStart = headerRange.upperBound
        let bodyData = data[bodyStart...]
        if bodyData.count < contentLength {
            return nil // wait for remaining body bytes
        }

        return route(method: method, path: path, headers: headers, body: Data(bodyData.prefix(contentLength)))
    }

    /// The server only listens on loopback, but a web page can still reach it with a no-cors
    /// request (or via DNS rebinding). Reject those for anything that mutates state.
    private func isTrustedLocalRequest(_ headers: [String: String]) -> Bool {
        if let host = headers["host"] {
            let name = host.split(separator: ":").first.map(String.init) ?? host
            guard name == "127.0.0.1" || name == "localhost" || name == "::1" else { return false }
        }
        if let origin = headers["origin"] {
            guard let url = URL(string: origin), let host = url.host,
                  host == "127.0.0.1" || host == "localhost" || host == "::1" else { return false }
        }
        if let site = headers["sec-fetch-site"],
           site != "same-origin" && site != "none" {
            return false
        }
        return true
    }

    private func route(method: String, path: String, headers: [String: String], body: Data) -> Data {
        if method == "GET" && path == "/api/health" {
            return httpResponse(status: "200 OK", body: #"{"status":"ok","app":"DeskVeil"}"#)
        }

        if method == "GET" && path == "/api/status" {
            let items = onFetchAll()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let json = (try? encoder.encode(items)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            return httpResponse(status: "200 OK", body: json)
        }

        if method == "POST" && path == "/api/status" {
            guard isTrustedLocalRequest(headers) else {
                return httpResponse(status: "403 Forbidden", body: #"{"error":"local requests only"}"#)
            }
            guard let payload = try? JSONDecoder().decode(AIStatusPayload.self, from: body) else {
                return httpResponse(status: "400 Bad Request", body: #"{"error":"invalid json payload"}"#)
            }
            onUpsert(payload.toTaskItem())
            return httpResponse(status: "200 OK", body: #"{"ok":true}"#)
        }

        if method == "DELETE" && path.hasPrefix("/api/status/") {
            guard isTrustedLocalRequest(headers) else {
                return httpResponse(status: "403 Forbidden", body: #"{"error":"local requests only"}"#)
            }
            let sessionId = String(path.dropFirst("/api/status/".count))
                .removingPercentEncoding ?? String(path.dropFirst("/api/status/".count))
            onRemove(sessionId)
            return httpResponse(status: "200 OK", body: #"{"ok":true}"#)
        }

        return httpResponse(status: "404 Not Found", body: #"{"error":"not found"}"#)
    }

    private func httpResponse(status: String, body: String) -> Data {
        let bodyBytes = Data(body.utf8)
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(bodyBytes.count)\r
        Connection: close\r
        \r\n
        """
        var response = Data(header.utf8)
        response.append(bodyBytes)
        return response
    }
}
