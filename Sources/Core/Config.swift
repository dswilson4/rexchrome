import Foundation
import Security

struct Config {
  var top: Double?, left: Double?, right: Double?, bottom: Double?
  var gap: Double?, header: Double?, radius: Double?
  var port = 18803
  var cdpPort = 0  // Opt-in only; bound strictly to 127.0.0.1 when > 0
  var defaultEngine = "chromium"  // "chromium" or "webkit"
  var defaultPolicy = "keep-alive"  // "keep-alive", "throttle", or "suspend"
  var suspendAfterSeconds: Double = 60.0
  var searchURL = "https://www.google.com/search?q=%s"
  var rexBin = ""
  var configError: String?

  static let dir: URL = {
    if let custom = ProcessInfo.processInfo.environment["REXCHROME_DIR"], !custom.isEmpty {
      return URL(fileURLWithPath: custom)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rexchrome")
  }()
  static let profileDir = dir.appendingPathComponent("profile")

  static func findRex() -> String {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    var candidates: [String] = []
    for root in ["/Applications", "\(home)/Applications"] {
      for app in ["Rex", "Rex Beta"] {
        candidates.append("\(root)/\(app).app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
      }
    }
    candidates += ["\(home)/.local/bin/rex", "/opt/homebrew/bin/rex", "/usr/local/bin/rex"]
    return candidates.first { fm.isExecutableFile(atPath: $0) } ?? "rex"
  }

  static func load() -> Config {
    var c = Config()
    let env = ProcessInfo.processInfo.environment
    let url = dir.appendingPathComponent("config.json")
    if let data = try? Data(contentsOf: url) {
      if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        func n(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
        c.top = n("top"); c.left = n("left"); c.right = n("right"); c.bottom = n("bottom")
        c.gap = n("gap"); c.header = n("header"); c.radius = n("radius")
        if let p = o["port"] as? NSNumber { c.port = p.intValue }
        if let p = o["cdp_port"] as? NSNumber, p.intValue >= 1024, p.intValue <= 65535 { c.cdpPort = p.intValue }
        if let e = o["default_engine"] as? String, ["chromium", "webkit"].contains(e.lowercased()) {
          c.defaultEngine = e.lowercased()
        }
        if let pol = o["default_policy"] as? String, ["keep-alive", "throttle", "suspend"].contains(pol.lowercased()) {
          c.defaultPolicy = pol.lowercased()
        }
        if let sa = o["suspend_after"] as? NSNumber, sa.doubleValue >= 5 {
          c.suspendAfterSeconds = sa.doubleValue
        }
        if let b = o["rex_bin"] as? String { c.rexBin = b }
        if let u = o["search_url"] as? String {
          if u.contains("%s") { c.searchURL = u } else { c.configError = "search_url needs %s where the query goes" }
        }
      } else {
        c.configError = "~/.rexchrome/config.json isn't a valid JSON object"
      }
    }
    if let bin = env["REX_BIN"], !bin.isEmpty { c.rexBin = bin }
    if c.rexBin.isEmpty { c.rexBin = findRex() }
    if let pStr = env["REXCHROME_PORT"], let p = Int(pStr), p > 0 { c.port = p }
    if let cdpStr = env["REXCHROME_CDP_PORT"], let p = Int(cdpStr), p >= 1024, p <= 65535 {
      c.cdpPort = p
    }
    if let eng = env["REXCHROME_ENGINE"]?.lowercased(), ["chromium", "webkit"].contains(eng) {
      c.defaultEngine = eng
    }
    if let pol = env["REXCHROME_POLICY"]?.lowercased(), ["keep-alive", "throttle", "suspend"].contains(pol) {
      c.defaultPolicy = pol
    }
    return c
  }
}

var config = Config.load()

enum Auth {
  static let file = Config.dir.appendingPathComponent("token")

  static let token: String = {
    let fm = FileManager.default
    try? fm.createDirectory(at: Config.dir, withIntermediateDirectories: true)
    if let t = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 {
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      return t
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let t = bytes.map { String(format: "%02x", $0) }.joined()
    fm.createFile(atPath: file.path, contents: Data(t.utf8), attributes: [.posixPermissions: 0o600])
    return t
  }()

  static func matches(_ given: String?) -> Bool {
    guard let given else { return false }
    let a = Array(given.utf8), b = Array(token.utf8)
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

func orNull(_ v: Any?) -> Any { v ?? NSNull() }

private let logFileURL = Config.dir.appendingPathComponent("rexchrome.log")

func log(_ s: String) {
  let line = "[rexchrome] \(s)\n"
  let data = Data(line.utf8)
  FileHandle.standardError.write(data)
  try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
  if !FileManager.default.fileExists(atPath: logFileURL.path) {
    FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
  }
  if let fh = try? FileHandle(forWritingTo: logFileURL) {
    fh.seekToEndOfFile()
    fh.write(data)
    try? fh.close()
  }
}
