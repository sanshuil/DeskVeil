import Foundation
import Network

public final class LocalStatusServer: @unchecked Sendable {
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
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port)!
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

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(connection: connection, buffer: Data())
    }

    private func receiveHTTPRequest(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let response = self.tryProcessHTTP(accumulated) {
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }

            self.receiveHTTPRequest(connection: connection, buffer: accumulated)
        }
    }

    private func tryProcessHTTP(_ data: Data) -> Data? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter) else {
            return nil
        }

        let headerData = data[..<headerRange.lowerBound]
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
                if key == "content-length", let len = Int(value) {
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
