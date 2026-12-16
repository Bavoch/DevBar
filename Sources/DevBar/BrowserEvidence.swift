import Foundation
import CryptoKit

private final class BrowserEvidenceResult {
    let lock = NSLock()
    var result: Result<[String: Any], Error>?
    func store(_ value: Result<[String: Any], Error>) { lock.lock(); result = value; lock.unlock() }
}

enum BrowserEvidence {
    private static func request(socket: String, method: String, params: [String: Any]) throws -> [String: Any] {
        guard let url = URL(string: socket), url.scheme == "ws", ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host), url.user == nil else { throw failure("只允许独立本机浏览器调试会话") }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        let box = BrowserEvidenceResult()
        let request: [String: Any] = ["id": 1, "method": method, "params": params]
        let message = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let work = Task {
            let result: Result<[String: Any], Error>
            do {
                try await task.send(.string(message))
                var found: [String: Any]?
                for _ in 0..<100 {
                    let incoming = try await task.receive()
                    let data: Data
                    switch incoming { case .data(let value): data = value; case .string(let value): data = Data(value.utf8); @unknown default: continue }
                    guard data.count <= 1_048_576, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw failure("浏览器证据格式无效") }
                    if json["id"] as? Int == 1 {
                        guard let response = json["result"] as? [String: Any] else { throw failure("浏览器未返回调试响应") }
                        found = response; break
                    }
                }
                guard let found else { throw failure("浏览器运行证据未返回") }
                result = .success(found)
            } catch { result = .failure(error) }
            box.store(result)
        }
        defer { work.cancel() }
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            box.lock.lock(); let result = box.result; box.lock.unlock()
            if let result { return try result.get() }
            CommandExecution.pump(0.02)
        }
        throw failure("浏览器运行证据核对超时")
    }
    private static func evaluate(socket: String, expression: String) throws -> [String: Any] {
        let response = try request(socket: socket, method: "Runtime.evaluate",
            params: ["expression": expression, "returnByValue": true, "awaitPromise": true])
        guard response["exceptionDetails"] == nil, let remote = response["result"] as? [String: Any],
              let value = remote["value"] as? [String: Any] else { throw failure("浏览器未返回可核对的运行证据") }
        return value
    }

    static func extensionIdentity(_ directory: URL) -> String {
        let manifest = ProjectProfiles.json(directory.appendingPathComponent("manifest.json")) ?? [:]
        let data: Data
        if let key = manifest["key"] as? String, let decoded = Data(base64Encoded: key) { data = decoded }
        else { data = Data(directory.path.utf8) }
        return SHA256.hash(data: data).prefix(16).flatMap { [Character(UnicodeScalar(97 + Int($0 >> 4))!), Character(UnicodeScalar(97 + Int($0 & 15))!)] }.map(String.init).joined()
    }

    static func verifyExtension(_ directory: URL, profile: URL, previewURL: String? = nil) throws -> String {
        let active = profile.appendingPathComponent("DevToolsActivePort")
        guard let text = try? String(contentsOf: active, encoding: .utf8), let first = text.components(separatedBy: .newlines).first,
              let port = Int(first), port > 0, port <= 65535 else { throw failure("独立浏览器调试端口尚未就绪") }
        let data = try LocalHTTP.read("http://127.0.0.1:\(port)/json/list")
        guard let targets = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw failure("无法读取插件实际加载状态") }
        let id = extensionIdentity(directory)
        let manifest = ProjectProfiles.json(directory.appendingPathComponent("manifest.json")) ?? [:]
        if let previewURL {
            let pages = targets.filter { $0["type"] as? String == "page" }
            let existing = pages.first { $0["url"] as? String == previewURL }
            guard let page = existing ?? pages.first(where: { $0["url"] as? String == "about:blank" }),
                  let socket = page["webSocketDebuggerUrl"] as? String else { throw failure("插件的开发页面尚未就绪") }
            // The first command-line tab can navigate before Chromium has registered the extension.
            if existing == nil {
                _ = try request(socket: socket, method: "Page.navigate", params: ["url": previewURL])
                throw failure("正在打开插件开发页面")
            }
            let actual = try evaluate(socket: socket, expression: "({id:chrome.runtime.id,version:chrome.runtime.getManifest().version})")
            guard actual["id"] as? String == id, actual["version"] as? String == manifest["version"] as? String else {
                throw failure("当前页面与插件身份不一致")
            }
            return directory.path
        }
        if let background = manifest["background"] as? [String: Any], let worker = background["service_worker"] as? String {
            guard let loaded = targets.first(where: { $0["type"] as? String == "service_worker" && $0["url"] as? String == "chrome-extension://" + id + "/" + worker }),
                  let socket = loaded["webSocketDebuggerUrl"] as? String else { throw failure("插件后台尚未在独立浏览器中运行") }
            let value = try BrowserEvidence.evaluate(socket: socket, expression: "({id:chrome.runtime.id,version:chrome.runtime.getManifest().version})")
            guard value["id"] as? String == id, value["version"] as? String == manifest["version"] as? String else { throw failure("插件后台身份或版本与构建产物不一致") }
            return directory.path
        }
        // An extension without a persistent worker still needs a real loaded extension document.
        let url = "chrome-extension://" + id + "/manifest.json"
        let page: [String: Any]
        if let existing = targets.first(where: { $0["url"] as? String == url }) { page = existing }
        else {
            let opened = try LocalHTTP.read("http://127.0.0.1:\(port)/json/new?" + url, method: "PUT")
            page = try JSONSerialization.jsonObject(with: opened) as? [String: Any] ?? [:]
        }
        guard page["url"] as? String == url,
              let socket = page["webSocketDebuggerUrl"] as? String else { throw failure("插件页面未实际加载") }
        let value = try BrowserEvidence.evaluate(socket: socket, expression: "({url:location.href,manifest:document.body.innerText})")
        guard value["url"] as? String == url, let body = value["manifest"] as? String,
              let loaded = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              loaded["name"] as? String == (ProjectProfiles.json(directory.appendingPathComponent("manifest.json"))?["name"] as? String),
              loaded["manifest_version"] as? Int == 3 else { throw failure("插件清单未在独立浏览器中实际加载") }
        return directory.path
    }

}
