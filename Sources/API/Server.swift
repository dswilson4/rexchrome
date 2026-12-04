import Foundation
import Network

final class Server {
  var listener: NWListener?
  var onRequest: ((String, [String: Any], @escaping (Int, Any) -> Void) -> Void)?

  static func refuse(method: String, path: String, headers: [String: String]) -> (Int, String)? {
    if headers["origin"] != nil || headers["sec-fetch-site"] != nil || headers["sec-fetch-mode"] != nil {
      return (403, "rexchrome doesn't accept requests from web pages")
    }
    let host = headers["host"] ?? ""
    guard host == "127.0.0.1:\(config.port)" || host == "localhost:\(config.port)" else {
      return (403, "rexchrome only accepts requests to 127.0.0.1:\(config.port)")
    }
    guard method == "POST" else { return (405, "use POST") }
    let route = path.split(separator: "?").first.map(String.init) ?? path
    if route == "/health" { return nil }
    guard Auth.matches(headers["x-rexchrome-token"]) else {
      return (401, "missing or wrong token; send ~/.rexchrome/token in x-rexchrome-token")
    }
    return nil
  }

  func start() {
    do {
      let params = NWParameters.tcp
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(config.port))!)
      params.allowLocalEndpointReuse = true
      listener = try NWListener(using: params)
    } catch {
      log("listen failed: \(error)")
      cef_bridge_request_quit()
      return
    }
    listener?.newConnectionHandler = { [weak self] conn in
      conn.start(queue: .main)
      self?.read(conn, Data())
    }
    listener?.stateUpdateHandler = { st in
      if case .failed(let e) = st {
        log("listener failed: \(e)")
        cef_bridge_request_quit()
      }
    }
    listener?.start(queue: .main)
  }

  func stop() {
    listener?.cancel()
    listener = nil
  }

  private func read(_ conn: NWConnection, _ sofar: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 22) { [weak self] data, _, done, _ in
      guard let self else { conn.cancel(); return }
      var buf = sofar
      if let data { buf.append(data) }
      guard let split = buf.range(of: Data("\r\n\r\n".utf8)) else {
        return done ? conn.cancel() : self.read(conn, buf)
      }
      let head = String(decoding: buf[..<split.lowerBound], as: UTF8.self)
      let lines = head.split(separator: "\r\n")
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let c = line.firstIndex(of: ":") else { continue }
        headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
      }
      let length = Int(headers["content-length"] ?? "") ?? 0
      let body = buf[split.upperBound...]
      if body.count < length && !done { return self.read(conn, buf) }
      let request = lines.first?.split(separator: " ") ?? []
      let method = request.first.map(String.init) ?? ""
      let path = request.dropFirst().first.map(String.init) ?? "/"
      let respond = { (status: Int, out: Any) in
        let bytes = (try? JSONSerialization.data(withJSONObject: out, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
        let top = "HTTP/1.1 \(status) X\r\ncontent-type: application/json\r\ncontent-length: \(bytes.count)\r\nconnection: close\r\n\r\n"
        conn.send(content: Data(top.utf8) + bytes, completion: .contentProcessed { _ in conn.cancel() })
      }
      if let refusal = Server.refuse(method: method, path: path, headers: headers) {
        return respond(refusal.0, ["error": refusal.1])
      }
      let input = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
      if let handler = self.onRequest {
        handler(path, input, respond)
      } else {
        respond(503, ["error": "server handler not initialized"])
      }
    }
  }
}
