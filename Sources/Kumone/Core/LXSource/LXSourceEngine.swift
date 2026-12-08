import Foundation
import JavaScriptCore
import CryptoKit
import CommonCrypto
import os.log

// MARK: - LX 自定义音源引擎
//
// 在 JavaScriptCore 里复刻 LX Music 的 user-api 宿主协议，让 pdone/lx-music-source
// 这类音源脚本（依赖全局 request / on / send / EVENT_NAMES / setTimeout）直接运行。
//
// v0.3.0 重写要点（对照 Lx_Music_Decrypted.ipa 的 user-api-preload.js 逐条对齐）：
//   1. JSContext 缓存：同一音源同一脚本只 evaluate 一次。脚本内部的 Map 缓存、
//      异步 inited、登录态 token 全部保留。此前每首歌重建 context，600KB 的
//      fish 脚本光 evaluate 就吃掉大半预算，脚本缓存也全部作废。
//   2. inited 异步等待：grass/野草这类脚本要远程拉配置后才 send(inited)，
//      旧实现只等 300ms 且播放路径完全不等，导致 capabilities 为空、直接失败。
//   3. request 支持 form / formData / binary，与官方 preload 一致。
//      旧实现忽略 form，jiexiang/xinglan 的 POST 请求没有 body，必然失败。
//   4. 记录 qualitys，请求前按脚本能力降级，避免"不支持 flac 却请求 flac"被 reject。
//   5. handler 以 globalThis.lx 为 this 调用（官方是 events.request.call(globalThis.lx, ...)）。
//   6. 平台按官方白名单顺序遍历，不再 sorted() 让 kg 排第一白白耗时。

/// 一个已导入的音源脚本的元信息（来自文件头注释 @name/@version 等）。
struct LXSourceMeta: Codable, Hashable, Identifiable, Sendable {
    var id: String { key }
    let key: String
    let name: String
    let author: String
    let version: String
    let description: String
    let rawScript: String
    /// 脚本来源地址（GitHub raw / 用户输入的 URL），用于「检查更新」。手动粘贴的为空。
    var remoteURL: String? = nil
}

/// 音源解析结果。
struct LXResolvedURL: Sendable {
    let url: URL
    /// 命中的平台（kw/mg/wy 等），用于诊断与缓存标识。
    let sourceName: String
    /// 音源显示名（如「溯音音源」），由管理器填入；引擎直调时为 nil。
    var sourceLabel: String? = nil
    /// 音源 key，用于失败后排除已试过的音源。
    var sourceKey: String? = nil
    /// 该次解析实际使用的音质档位（可能因脚本能力降级）。
    var quality: String? = nil
}

enum LXSourceError: LocalizedError {
    case notInitialized
    case sourceNotFound(String)
    case scriptFailed(String)
    case invalidURL(String)
    case noURL

    var errorDescription: String? {
        switch self {
        case .notInitialized: return "LX 音源引擎未初始化"
        case .sourceNotFound(let s): return "未找到音源：\(s)"
        case .scriptFailed(let m): return "音源脚本错误：\(m)"
        case .invalidURL(let u): return "无效播放地址：\(u)"
        case .noURL: return "音源未返回播放地址"
        }
    }
}

final class LXSourceEngine {

    static let shared = LXSourceEngine()

    private let log = Logger(subsystem: "sb.moe.kumone", category: "lx-source")
    private let queue = DispatchQueue(label: "sb.moe.kumone.lxsource", qos: .userInitiated)
    private var context: JSContext?
    /// globalThis.lx，作为 handler 的 this 传入（对齐官方 call(globalThis.lx, ...)）。
    private var lxValue: JSValue?
    private let session: URLSession

    /// 当前已加载脚本的 key 与内容哈希；相同则跳过 evaluate。
    private var loadedKey: String?
    private var loadedHash: String?

    /// 当前脚本注册的唯一 request handler；key = 平台代号（kw/kg/tx/wy/mg）。
    /// ".__pending__" 是脚本未上报平台时的兜底。
    private var requestHandlers: [String: JSValue] = [:]
    /// 当前脚本上报的平台 -> actions。
    private var capabilities: [String: [String]] = [:]
    /// 当前脚本上报的平台 -> qualitys（脚本声明支持的音质）。
    private var platformQualitys: [String: [String]] = [:]
    /// 平台上报顺序（保留脚本 send(inited) 的书写顺序）。
    private var platformOrder: [String] = []
    /// shim 代次：旧脚本延迟到达的 send/on 回调不能写进新脚本的状态。
    private var shimGeneration = 0

    /// native setTimeout 计时器，防止被 GC。
    private var timers: [Int32: DispatchWorkItem] = [:]
    private var timerCounter: Int32 = 0
    /// 最近一次脚本执行/解析的详细错误，供可用性测试与诊断展示。
    private(set) var lastDiagnostic: String = ""
    /// 最近一次脚本 evaluate 是否抛异常。
    private(set) var lastScriptError: String?

    /// 官方 preload 的平台白名单与顺序。
    static let officialPlatforms = ["kw", "kg", "tx", "wy", "mg"]

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 20
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15"
        ]
        // 音源 API 大量使用自签证书 / 不完整证书链 / 老 TLS。
        // 默认 URLSession 会直接报「SSL错误，无法建立安全连接」，日志里
        // ikun、jiexiang、xinghai 全是这个死法。这里接受 serverTrust，
        // 只用于取公开音频地址，不涉及账号凭据。
        self.session = URLSession(configuration: cfg,
                                  delegate: LXTrustDelegate(),
                                  delegateQueue: nil)
    }

    // MARK: - 宿主 shim

    /// 每次加载脚本都重建 JSContext：脚本顶层有 `const`，重复 evaluateScript
    /// 会因为标识符重复声明而 SyntaxError。
    private func installShim(meta: LXSourceMeta) {
        let ctx = JSContext()!
        self.context = ctx
        self.shimGeneration += 1
        let shimGen = self.shimGeneration
        ctx.exceptionHandler = { [weak self] _, value in
            let msg = value?.toString() ?? "unknown JS exception"
            self?.log.error("JS exception: \(msg, privacy: .public)")
            self?.lastScriptError = msg
        }

        // console：只取第一个参数转字符串，足够脚本调试用
        let logFn: @convention(block) (String) -> Void = { msg in
            NSLog("[LX] %@", msg)
        }
        let console = JSValue(newObjectIn: ctx)!
        for level in ["log", "warn", "error", "info", "debug"] {
            console.setObject(JSValue(object: logFn, in: ctx), forKeyedSubscript: level as NSString)
        }
        ctx.setObject(console, forKeyedSubscript: "console" as NSString)

        // EVENT_NAMES：补齐官方全部事件名，缺少 showConfigView 会让部分脚本解构后拿到 undefined
        let events = JSValue(newObjectIn: ctx)!
        events.setObject("request", forKeyedSubscript: "request" as NSString)
        events.setObject("inited", forKeyedSubscript: "inited" as NSString)
        events.setObject("updateAlert", forKeyedSubscript: "updateAlert" as NSString)
        events.setObject("showConfigView", forKeyedSubscript: "showConfigView" as NSString)
        ctx.setObject(events, forKeyedSubscript: "EVENT_NAMES" as NSString)

        // request(url, options, callback) -> URLSession
        // 对齐官方：支持 method / headers / body / form / formData / binary / timeout
        let requestFn: @convention(block) (String, JSValue?, JSValue?) -> JSValue = { [weak self] urlString, optionsValue, callback in
            guard let self, let ctx = self.context, self.shimGeneration == shimGen else {
                return JSValue(undefinedIn: nil)
            }
            let abort = JSValue(newObjectIn: ctx)!
            var aborted = false
            abort.setObject(JSValue(object: { () in aborted = true }, in: ctx), forKeyedSubscript: "abort" as NSString)

            guard let url = URL(string: urlString) else {
                self.safeCall(callback, ["网络地址错误", NSNull(), NSNull()])
                return abort
            }
            let opts = optionsValue?.toDictionary() ?? [:]
            let method = (opts["method"] as? String)?.uppercased() ?? "GET"
            var req = URLRequest(url: url)
            req.httpMethod = method
            // 官方把脚本 timeout 按毫秒传（Math.min(timeout, 60_000)）；
            // 少数脚本写秒，这里 <1000 视为秒，避免 15ms 立刻超时。
            let rawTimeout = (opts["timeout"] as? NSNumber).map { Double(truncating: $0) }
            req.timeoutInterval = rawTimeout.map { raw in
                raw >= 1000 ? min(raw / 1000.0, 60) : min(max(raw, 1), 60)
            } ?? 20
            if let headers = opts["headers"] as? [String: Any] {
                for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
            }
            let wantsBinary: Bool = {
                if let n = opts["binary"] as? NSNumber { return n.boolValue }
                if let b = opts["binary"] as? Bool { return b }
                return false
            }()

            // 1) form：application/x-www-form-urlencoded（jiexiang / xinglan 依赖）
            if let form = opts["form"] as? [String: Any], !form.isEmpty {
                var allowed = CharacterSet.alphanumerics
                allowed.insert(charactersIn: "-._~")
                let body = form.map { k, v in
                    let key = "\(k)".addingPercentEncoding(withAllowedCharacters: allowed) ?? "\(k)"
                    let val = "\(v)".addingPercentEncoding(withAllowedCharacters: allowed) ?? "\(v)"
                    return "\(key)=\(val)"
                }.joined(separator: "&")
                req.httpBody = body.data(using: .utf8)
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                }
            // 2) formData：multipart/form-data
            } else if let formData = opts["formData"] as? [String: Any], !formData.isEmpty {
                let boundary = "----KumoneLX\(UUID().uuidString)"
                var body = Data()
                for (k, v) in formData {
                    body.append("--\(boundary)\r\n".data(using: .utf8)!)
                    body.append("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n".data(using: .utf8)!)
                    body.append("\(v)\r\n".data(using: .utf8)!)
                }
                body.append("--\(boundary)--\r\n".data(using: .utf8)!)
                req.httpBody = body
                req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            // 3) body：字符串 / Data / JSON
            } else if let body = opts["body"] {
                if let str = body as? String {
                    req.httpBody = str.data(using: .utf8)
                } else if let data = body as? Data {
                    req.httpBody = data
                } else if JSONSerialization.isValidJSONObject(body),
                          let data = try? JSONSerialization.data(withJSONObject: body) {
                    req.httpBody = data
                    if req.value(forHTTPHeaderField: "Content-Type") == nil {
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    }
                }
            }

            let task = self.session.dataTask(with: req) { data, response, error in
                self.queue.async {
                    guard !aborted else { return }
                    if let error {
                        self.safeCall(callback, [error.localizedDescription, NSNull(), NSNull()])
                        return
                    }
                    let http = response as? HTTPURLResponse
                    let bodyValue: Any
                    if wantsBinary, let data {
                        // 官方 binary 模式返回 Buffer；这里给 Uint8Array（NSNumber 数组）
                        bodyValue = data.map { NSNumber(value: $0) }
                    } else if let data {
                        bodyValue = String(data: data, encoding: .utf8)
                            ?? String(data: data, encoding: .isoLatin1) ?? ""
                    } else {
                        bodyValue = ""
                    }
                    let resp: [String: Any] = [
                        "statusCode": http?.statusCode ?? 200,
                        "statusMessage": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 200),
                        "headers": http?.allHeaderFields ?? [:],
                        "body": bodyValue,
                        "url": response?.url?.absoluteString ?? urlString,
                    ]
                    self.safeCall(callback, [NSNull(), resp, bodyValue])
                }
            }
            task.resume()
            abort.setObject(JSValue(object: { () in aborted = true; task.cancel() }, in: ctx), forKeyedSubscript: "abort" as NSString)
            return abort
        }
        ctx.setObject(JSValue(object: requestFn, in: ctx), forKeyedSubscript: "request" as NSString)

        // on(event, handler)
        let onFn: @convention(block) (String, JSValue?) -> JSValue = { [weak self] event, handler in
            guard let self, let ctx = self.context, self.shimGeneration == shimGen else {
                return JSValue(undefinedIn: nil)
            }
            if event == "request", let handler {
                self.requestHandlers[".__pending__"] = handler
            }
            return JSValue(object: true, in: ctx)!
        }
        ctx.setObject(JSValue(object: onFn, in: ctx), forKeyedSubscript: "on" as NSString)

        // send(event, data)
        let sendFn: @convention(block) (String, JSValue?) -> JSValue = { [weak self] event, data in
            guard let self, let ctx = self.context, self.shimGeneration == shimGen else {
                return JSValue(undefinedIn: nil)
            }
            if event == "inited" {
                let info = data?.toDictionary() ?? [:]
                if let sources = info["sources"] as? [String: Any] {
                    var order: [String] = []
                    for (key, value) in sources {
                        guard let s = value as? [String: Any] else { continue }
                        // 对齐官方 handleInit：必须 type == 'music'
                        let type = (s["type"] as? String) ?? "music"
                        guard type == "music" else { continue }
                        let actions = (s["actions"] as? [String]) ?? []
                        let qualities = (s["qualitys"] as? [String]) ?? []
                        self.capabilities[key] = actions
                        self.platformQualitys[key] = qualities
                        if let handler = self.requestHandlers[".__pending__"] {
                            self.requestHandlers[key] = handler
                        }
                        order.append(key)
                    }
                    // 官方白名单优先，其余脚本自定义平台排后面
                    self.platformOrder = LXSourceEngine.officialPlatforms.filter { order.contains($0) }
                        + order.filter { !LXSourceEngine.officialPlatforms.contains($0) }.sorted()
                }
            }
            return JSValue(object: true, in: ctx)!
        }
        ctx.setObject(JSValue(object: sendFn, in: ctx), forKeyedSubscript: "send" as NSString)

        // setTimeout / clearTimeout
        let setTimerFn: @convention(block) (JSValue?, NSNumber?) -> NSNumber = { [weak self] fn, delay in
            guard let self, self.shimGeneration == shimGen else { return 0 }
            self.timerCounter += 1
            let id = self.timerCounter
            let work = DispatchWorkItem {
                self.queue.async {
                    fn?.call(withArguments: nil)
                    self.timers.removeValue(forKey: id)
                }
            }
            self.timers[id] = work
            let ms = delay.map { Double(truncating: $0) / 1000.0 } ?? 0
            self.queue.asyncAfter(deadline: .now() + ms, execute: work)
            return NSNumber(value: id)
        }
        ctx.setObject(JSValue(object: setTimerFn, in: ctx), forKeyedSubscript: "setTimeout" as NSString)

        let clearTimerFn: @convention(block) (NSNumber?) -> Void = { [weak self] num in
            guard let self, let num else { return }
            self.timers.removeValue(forKey: num.int32Value)?.cancel()
        }
        ctx.setObject(JSValue(object: clearTimerFn, in: ctx), forKeyedSubscript: "clearTimeout" as NSString)

        // atob / btoa
        let btoaFn: @convention(block) (String) -> String = { Data($0.utf8).base64EncodedString() }
        let atobFn: @convention(block) (String) -> String = {
            guard let d = Data(base64Encoded: $0) else { return "" }
            return String(data: d, encoding: .utf8) ?? ""
        }
        ctx.setObject(JSValue(object: btoaFn, in: ctx), forKeyedSubscript: "btoa" as NSString)
        ctx.setObject(JSValue(object: atobFn, in: ctx), forKeyedSubscript: "atob" as NSString)

        // ---- 完整的 globalThis.lx 对象 ----
        // 许多 lx 音源（如"野花"）用 `let {EVENT_NAMES,request,on,send,env,version,
        // currentScriptInfo,utils}=globalThis.lx` 解构，缺少任一字段都会
        // "Right side of assignment cannot be destructured"。这里把官方
        // user-api-preload.js 暴露的字段全部补齐。

        // utils.crypto.md5(str)：官方实现是 md5(encodeURIComponent(str))
        let md5Fn: @convention(block) (String) -> String = { str in
            let encoded = str.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed
                .subtracting(.init(charactersIn: "!$&'()*+,;=:@/~"))) ?? str
            let digest = Insecure.MD5.hash(data: Data(encoded.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        // utils.buffer.from(str, encoding) -> Uint8Array（以 [UInt8] 数组表示）
        let bufferFromFn: @convention(block) (JSValue?, String?) -> [UInt8] = { value, encoding in
            guard let value else { return [] }
            if let arr = value.toArray() {
                return arr.compactMap { ($0 as? NSNumber)?.uint8Value }
            }
            let str = value.toString() ?? ""
            switch encoding?.lowercased() {
            case "base64":
                guard let d = Data(base64Encoded: str) else { return [] }
                return [UInt8](d)
            case "hex":
                var bytes: [UInt8] = []
                var i = str.startIndex
                while i < str.endIndex {
                    let j = str.index(i, offsetBy: 2, limitedBy: str.endIndex) ?? str.endIndex
                    bytes.append(UInt8(str[i..<j], radix: 16) ?? 0)
                    i = j
                }
                return bytes
            default:
                return [UInt8](str.utf8)
            }
        }
        // utils.buffer.bufToString(buf, format) -> String
        let bufToStringFn: @convention(block) (JSValue?, String?) -> String = { value, format in
            guard let value, let arr = value.toArray() else { return "" }
            let bytes = arr.compactMap { ($0 as? NSNumber)?.uint8Value }
            let data = Data(bytes)
            switch format?.lowercased() {
            case "base64": return data.base64EncodedString()
            case "hex": return bytes.map { String(format: "%02x", $0) }.joined()
            case "binary": return String(bytes: bytes, encoding: .isoLatin1) ?? ""
            default: return String(data: data, encoding: .utf8) ?? ""
            }
        }
        // utils.crypto.aesEncrypt(buffer, mode, key, iv) -> Uint8Array
        // 多数脚本只用 md5 签名；aes 这里做真实的 AES-CBC/ECB 加密，避免依赖它的脚本拿到空结果。
        let aesFn: @convention(block) (JSValue?, String, String, String) -> [UInt8] = { buffer, mode, key, iv in
            guard let buffer else { return [] }
            let input: [UInt8]
            if let arr = buffer.toArray() {
                input = arr.compactMap { ($0 as? NSNumber)?.uint8Value }
            } else {
                input = [UInt8]((buffer.toString() ?? "").utf8)
            }
            let keyBytes = [UInt8](Data(base64Encoded: key) ?? Data(key.utf8))
            let ivBytes = [UInt8](Data(base64Encoded: iv) ?? Data(iv.utf8))
            return LXCrypto.aes(input, mode: mode, key: keyBytes, iv: ivBytes) ?? input
        }
        let rsaFn: @convention(block) (JSValue?, String) -> [UInt8] = { buffer, _ in
            guard let buffer, let arr = buffer.toArray() else { return [] }
            return arr.compactMap { ($0 as? NSNumber)?.uint8Value }
        }

        let crypto = JSValue(newObjectIn: ctx)!
        crypto.setObject(JSValue(object: md5Fn, in: ctx), forKeyedSubscript: "md5" as NSString)
        crypto.setObject(JSValue(object: aesFn, in: ctx), forKeyedSubscript: "aesEncrypt" as NSString)
        crypto.setObject(JSValue(object: rsaFn, in: ctx), forKeyedSubscript: "rsaEncrypt" as NSString)
        let randomFn: @convention(block) (NSNumber) -> [UInt8] = { size in
            (0..<size.intValue).map { _ in UInt8.random(in: 0...255) }
        }
        crypto.setObject(JSValue(object: randomFn, in: ctx), forKeyedSubscript: "randomBytes" as NSString)

        let buffer = JSValue(newObjectIn: ctx)!
        buffer.setObject(JSValue(object: bufferFromFn, in: ctx), forKeyedSubscript: "from" as NSString)
        buffer.setObject(JSValue(object: bufToStringFn, in: ctx), forKeyedSubscript: "bufToString" as NSString)

        let utils = JSValue(newObjectIn: ctx)!
        utils.setObject(crypto, forKeyedSubscript: "crypto" as NSString)
        utils.setObject(buffer, forKeyedSubscript: "buffer" as NSString)

        let scriptInfo = JSValue(newObjectIn: ctx)!
        scriptInfo.setObject(meta.name, forKeyedSubscript: "name" as NSString)
        scriptInfo.setObject(meta.description, forKeyedSubscript: "description" as NSString)
        scriptInfo.setObject(meta.version, forKeyedSubscript: "version" as NSString)
        scriptInfo.setObject(meta.author, forKeyedSubscript: "author" as NSString)
        scriptInfo.setObject(meta.remoteURL ?? "", forKeyedSubscript: "homepage" as NSString)
        scriptInfo.setObject(meta.rawScript, forKeyedSubscript: "rawScript" as NSString)

        let lx = JSValue(newObjectIn: ctx)!
        lx.setObject(events, forKeyedSubscript: "EVENT_NAMES" as NSString)
        lx.setObject(JSValue(object: requestFn, in: ctx), forKeyedSubscript: "request" as NSString)
        lx.setObject(JSValue(object: onFn, in: ctx), forKeyedSubscript: "on" as NSString)
        lx.setObject(JSValue(object: sendFn, in: ctx), forKeyedSubscript: "send" as NSString)
        lx.setObject("mobile", forKeyedSubscript: "env" as NSString)
        lx.setObject("2.0.0", forKeyedSubscript: "version" as NSString)
        lx.setObject(scriptInfo, forKeyedSubscript: "currentScriptInfo" as NSString)
        lx.setObject(utils, forKeyedSubscript: "utils" as NSString)
        ctx.setObject(lx, forKeyedSubscript: "lx" as NSString)
        self.lxValue = lx
    }

    /// 回调安全调用：统一切到 JS 队列执行。
    private func safeCall(_ callback: JSValue?, _ args: [Any]) {
        guard let callback else { return }
        queue.async { callback.call(withArguments: args) }
    }

    // MARK: - 脚本管理

    /// 加载单个音源脚本。同一 key 且内容未变时复用已加载的 JSContext，
    /// 保留脚本内部缓存与已完成的 inited（这是性能与成功率的关键）。
    func loadScript(_ raw: String, key: String) async {
        let hash = Insecure.SHA1.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        let meta = Self.parseMeta(raw, key: key)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.loadedKey == key, self.loadedHash == hash, self.context != nil {
                    cont.resume()
                    return
                }
                self.requestHandlers.removeAll()
                self.capabilities.removeAll()
                self.platformQualitys.removeAll()
                self.platformOrder.removeAll()
                self.lastScriptError = nil
                self.installShim(meta: meta)
                self.context?.evaluateScript(raw)
                self.loadedKey = key
                self.loadedHash = hash
                let plats = self.platformOrder
                self.lastDiagnostic = self.lastScriptError.map { "脚本异常: \($0)" }
                    ?? (plats.isEmpty ? "脚本未上报任何可用平台（缺少 send(inited)）"
                                      : "已加载，平台: \(plats.joined(separator: ","))")
                cont.resume()
            }
        }
    }

    /// 等待脚本异步 send(inited)。grass/野草这类脚本要先拉远程配置才上报，
    /// 旧实现固定等 300ms，超时后 capabilities 为空直接判死。
    /// 返回最终上报的平台列表。
    @discardableResult
    func waitForInit(timeout: TimeInterval = 2.0) async -> [String] {
        let deadline = Date().addingTimeInterval(max(0.2, timeout))
        while Date() < deadline {
            let plats = queue.sync { self.platformOrder }
            if !plats.isEmpty { return plats }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return queue.sync { self.platformOrder }
    }

    static func parseMeta(_ raw: String, key: String) -> LXSourceMeta {
        func field(_ name: String) -> String {
            guard let regex = try? NSRegularExpression(pattern: "@\(name)\\s+(.+)", options: []),
                  let m = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                  let r = Range(m.range(at: 1), in: raw) else { return "" }
            return String(raw[r]).trimmingCharacters(in: .whitespaces)
        }
        return LXSourceMeta(
            key: key,
            name: field("name"),
            author: field("author"),
            version: field("version"),
            description: field("description"),
            rawScript: raw
        )
    }

    /// 解析播放地址：按平台优先级遍历当前脚本上报的全部平台，
    /// 返回第一个可用的 http(s) 地址。
    func resolve(musicInfo: [String: Any], quality: String = "128k", timeout: TimeInterval = 20) async throws -> LXResolvedURL {
        let platforms = queue.sync { self.platformOrder }
        let hasFallback = queue.sync { requestHandlers[".__pending__"] != nil }
        guard !platforms.isEmpty || hasFallback else { throw LXSourceError.notInitialized }

        let deadline = Date().addingTimeInterval(timeout)
        let candidates = platforms.isEmpty ? ["kw"] : platforms
        for platform in candidates {
            if Date() > deadline { break }
            let perPlatform = deadline.timeIntervalSince(Date())
            let effectiveQuality = effectiveQuality(for: platform, wanted: quality)
            if let result = await resolveOne(platform: platform, musicInfo: musicInfo,
                                             quality: effectiveQuality, timeout: perPlatform) {
                var hit = result
                hit.quality = effectiveQuality
                return hit
            }
        }
        throw LXSourceError.noURL
    }

    /// 单平台解析。失败返回 nil，由调用方决定继续尝试下一个平台。
    private func resolveOne(platform: String, musicInfo: [String: Any], quality: String, timeout: TimeInterval) async -> LXResolvedURL? {
        await withCheckedContinuation { (cont: CheckedContinuation<LXResolvedURL?, Never>) in
            queue.async {
                guard let ctx = self.context,
                      let handler = self.requestHandlers[platform] ?? self.requestHandlers[".__pending__"] else {
                    self.lastDiagnostic = "[\(platform)] 脚本未注册该平台的 request handler"
                    cont.resume(returning: nil)
                    return
                }
                let payload: [String: Any] = [
                    "source": platform,
                    "action": "musicUrl",
                    "info": ["type": quality, "musicInfo": musicInfo],
                ]
                // 官方是 events.request.call(globalThis.lx, {...})，部分脚本依赖 this.request。
                // JavaScriptCore 的 JSValue 没有 call(withArguments:instance:)，
                // 用 Function.prototype.call 显式绑定 this。
                let thisArg = self.lxValue ?? JSValue(undefinedIn: ctx)!
                guard let promise = handler.invokeMethod("call", withArguments: [thisArg,
                                                 JSValue(object: payload, in: ctx)!]) else {
                    self.lastDiagnostic = "[\(platform)] handler 调用失败（不是函数？）"
                    cont.resume(returning: nil)
                    return
                }
                var finished = false
                let finish: (LXResolvedURL?) -> Void = { result in
                    guard !finished else { return }
                    finished = true
                    cont.resume(returning: result)
                }

                let then = promise.objectForKeyedSubscript("then" as NSString)
                // Promise 的 then 是 JS 函数，作为 JSValue 时 isObject 为 true。
                if then != nil, then?.isNull != true, then?.isUndefined != true {
                    let onFulfilled: @convention(block) (JSValue?) -> Void = { [weak self] value in
                        guard let self else { return }
                        let text = value?.toString() ?? ""
                        self.queue.async {
                            guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else {
                                finish(nil)
                                return
                            }
                            finish(LXResolvedURL(url: url, sourceName: platform))
                        }
                    }
                    let onRejected: @convention(block) (JSValue?) -> Void = { [weak self] value in
                        let msg = value?.toString() ?? "未知错误"
                        self?.queue.async { self?.lastDiagnostic = "[\(platform)] \(msg)" }
                        finish(nil)
                    }
                    promise.invokeMethod("then", withArguments: [
                        JSValue(object: onFulfilled, in: ctx)!,
                        JSValue(object: onRejected, in: ctx)!,
                    ])
                    self.queue.asyncAfter(deadline: .now() + max(0.5, timeout)) { finish(nil) }
                } else {
                    let text = promise.toString() ?? ""
                    if let url = URL(string: text), url.scheme?.hasPrefix("http") == true {
                        finish(LXResolvedURL(url: url, sourceName: platform))
                    } else {
                        self.queue.async {
                            self.lastDiagnostic = "[\(platform)] 返回值不是 http 地址: \(text.prefix(80))"
                        }
                        finish(nil)
                    }
                }
            }
        }
    }

    /// 用指定平台的完整 musicInfo 解析播放地址（测试专用，先 search 再 musicUrl）。
    func resolveForPlatform(_ platform: String, musicInfo: [String: Any],
                            quality: String, timeout: TimeInterval) async -> LXResolvedURL? {
        let effective = effectiveQuality(for: platform, wanted: quality)
        guard var result = await resolveOne(platform: platform, musicInfo: musicInfo,
                                            quality: effective, timeout: timeout) else { return nil }
        result.quality = effective
        return result
    }

    /// 用音源脚本的 search 动作搜索歌曲，拿到该平台完整的 musicInfo
    /// （含 songmid/hash/rid 等 musicUrl 必需的字段）。
    func search(platform: String, keyword: String, timeout: TimeInterval = 8) async -> [[String: Any]] {
        await withCheckedContinuation { (cont: CheckedContinuation<[[String: Any]], Never>) in
            queue.async {
                guard let ctx = self.context,
                      let handler = self.requestHandlers[platform] ?? self.requestHandlers[".__pending__"] else {
                    cont.resume(returning: [])
                    return
                }
                let payload: [String: Any] = [
                    "source": platform,
                    "action": "search",
                    "info": ["keyword": keyword, "page": 1, "limit": 10],
                ]
                let thisArg = self.lxValue ?? JSValue(undefinedIn: ctx)!
                guard let promise = handler.invokeMethod("call", withArguments: [thisArg,
                                                 JSValue(object: payload, in: ctx)!]) else {
                    cont.resume(returning: [])
                    return
                }
                var finished = false
                let finish: ([[String: Any]]) -> Void = { result in
                    guard !finished else { return }
                    finished = true
                    cont.resume(returning: result)
                }
                let then = promise.objectForKeyedSubscript("then" as NSString)
                if then != nil, then?.isNull != true, then?.isUndefined != true {
                    let onFulfilled: @convention(block) (JSValue?) -> Void = { [weak self] value in
                        guard let self else { return }
                        let raw = value?.toArray() ?? []
                        let list = raw.compactMap { $0 as? [String: Any] }
                        self.queue.async { finish(list) }
                    }
                    let onRejected: @convention(block) (JSValue?) -> Void = { [weak self] value in
                        let msg = value?.toString() ?? "失败"
                        self?.queue.async { self?.lastDiagnostic = "[search:\(platform)] \(msg)" }
                        finish([])
                    }
                    promise.invokeMethod("then", withArguments: [
                        JSValue(object: onFulfilled, in: ctx)!,
                        JSValue(object: onRejected, in: ctx)!,
                    ])
                    self.queue.asyncAfter(deadline: .now() + max(1, timeout)) { finish([]) }
                } else {
                    finish(promise.toArray() as? [[String: Any]] ?? [])
                }
            }
        }
    }

    func availableSources() -> [String] {
        queue.sync { platformOrder }
    }

    /// 该平台是否声明支持 search 动作。
    func supportsSearch(platform: String) -> Bool {
        queue.sync { (capabilities[platform] ?? []).contains("search") }
    }

    /// 脚本为该平台声明支持的音质列表（可能为空 = 未声明）。
    func qualitys(for platform: String) -> [String] {
        queue.sync { platformQualitys[platform] ?? [] }
    }

    /// 按脚本能力降级音质：声明支持就直接用，否则退到最接近的一档。
    func effectiveQuality(for platform: String, wanted: String) -> String {
        let supported = qualitys(for: platform)
        guard !supported.isEmpty, !supported.contains(wanted) else { return wanted }
        let order: [String] = {
            switch wanted {
            case "flac24bit": return ["flac24bit", "flac", "320k", "128k"]
            case "flac": return ["flac", "320k", "128k", "flac24bit"]
            case "320k": return ["320k", "128k", "flac", "flac24bit"]
            default: return ["128k", "320k", "flac", "flac24bit"]
            }
        }()
        for q in order where supported.contains(q) { return q }
        return supported.first ?? wanted
    }

    func diagnostic() -> String {
        queue.sync { lastDiagnostic }
    }
}

// MARK: - AES（对齐官方 utils.crypto.aesEncrypt）

enum LXCrypto {
    /// 只做 AES-128-CBC-PKCS7 与 AES-128-ECB-NoPadding 两种官方模式。
    /// 用 CommonCrypto（iOS/macOS 均可用）。
    static func aes(_ input: [UInt8], mode: String, key: [UInt8], iv: [UInt8]) -> [UInt8]? {
        let m = mode.lowercased()
        let isCBC = m.contains("cbc")
        guard key.count == 16 else { return nil }
        var out = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var outLen = 0
        let inputData = Data(input)
        let keyData = Data(key)
        let ivData = isCBC ? Data(iv.prefix(16)) : Data()
        let status: CCCryptorStatus = inputData.withUnsafeBytes { (inPtr: UnsafeRawBufferPointer) -> CCCryptorStatus in
            keyData.withUnsafeBytes { (keyPtr: UnsafeRawBufferPointer) -> CCCryptorStatus in
                ivData.withUnsafeBytes { (ivPtr: UnsafeRawBufferPointer) -> CCCryptorStatus in
                    out.withUnsafeMutableBytes { (outPtr: UnsafeMutableRawBufferPointer) -> CCCryptorStatus in
                        CCCrypt(CCOperation(kCCEncrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                isCBC ? CCOptions(kCCOptionPKCS7Padding) : CCOptions(kCCOptionECBMode),
                                keyPtr.baseAddress, keyData.count,
                                isCBC ? ivPtr.baseAddress : nil,
                                inPtr.baseAddress, inputData.count,
                                outPtr.baseAddress, outPtr.count, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Array(out.prefix(outLen))
    }
}

// MARK: - 便捷：Track -> 音源脚本 musicInfo

extension Track {
    /// 把 kumone 的统一 Track 转音源脚本期望的 musicInfo 字典。
    ///
    /// 旧实现只给 id/name/singer，导致：
    ///   - grass 对 wy 也读 `songmid` → undefined → 请求 URL 里出现 "undefined"；
    ///   - qingliang 对 kw 读 `rid`、对 kg 读 `hash` → 全部缺失；
    ///   - suyin 的「歌名+专辑」严格匹配拿不到 albumName，只能退到仅歌名，
    ///     于是搜到翻唱/DJ 版（播放不相关音频）。
    /// 这里把各平台可能读取的字段全部补齐，值统一用网易云 id 占位，
    /// 平台对齐由 LXSourceManager 的 search 流程负责。
    var lxMusicInfo: [String: Any] {
        let idText = String(id)
        let albumName = album.name
        let singerAll = artists.map(\.name).joined(separator: "/")
        let seconds = durationMS / 1000
        let interval = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        var info: [String: Any] = [
            "id": idText,
            "songId": idText,
            "songid": idText,
            "songmid": idText,
            "mid": idText,
            "hash": idText,
            "rid": idText,
            "copyrightId": idText,
            "name": name,
            "songname": name,
            "title": name,
            "singer": singerAll,
            "artist": singerAll,
            "albumName": albumName,
            "album": albumName,
            "duration": durationMS,
            "interval": interval,
            "source": "wy",
        ]
        if let pic = album.picUrl { info["picUrl"] = pic }
        // 部分脚本读 meta 下的字段（如 qingliang 的 first(info, [...]) 会看 info.meta）
        info["meta"] = [
            "songmid": idText,
            "mid": idText,
            "hash": idText,
            "rid": idText,
            "copyrightId": idText,
            "albumName": albumName,
            "album": albumName,
            "duration": seconds,
        ]
        return info
    }
}


// MARK: - 宽松 TLS（音源 API 专用）

/// 音源接口大量使用自签证书、不完整证书链或老 TLS 版本。
/// 默认 URLSession 会直接失败（诊断里表现为「SSL错误，无法建立安全连接」），
/// 这里接受 serverTrust。只用于解析公开音频地址，不承载账号凭据。
final class LXTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
