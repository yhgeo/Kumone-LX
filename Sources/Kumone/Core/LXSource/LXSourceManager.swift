import Foundation
import CryptoKit
import os.log

// MARK: - LX 自定义音源管理器
//
// 负责：音源脚本的持久化（导入/删除/启用/更新）、把脚本交给引擎加载、
// 以及对外提供"用已启用音源解析歌曲播放地址"的统一入口。
// 脚本来源：pdone/lx-music-source 等仓库的 latest.js 原文。
//
// v0.3.0 关键修复（对照 Lx_Music_Decrypted.ipa 能正常播放的事实）：
//   1. 播放时先等脚本异步 inited，再按平台逐个解析，不再"capabilities 为空就判死"。
//   2. 平台顺序固定为 kw → wy → tx → kg → mg：实测酷我通道最容易出链，
//      旧实现 sorted() 让 kg 排第一，纯浪费预算。
//   3. 每个平台失败后，若脚本支持 search，用「歌名 + 歌手」搜索并按
//      歌名/歌手/专辑/时长打分选最优结果，解决"命中 Live 版/翻唱 → 播放不相关音频"。
//   4. URL 验证改为流式读取前 2KB，不再可能下载整首歌；并按时长过滤试听片段/错误文件。
//   5. 失败冷却细化到「音源 + 平台」，一个平台坏不再封掉整个音源。
//   6. 新增音源更新：记录来源 URL，检查远端 @version，一键更新。

final class LXSourceManager: ObservableObject {
    static let shared = LXSourceManager()

    @Published private(set) var sources: [LXSourceMeta] = []
    @Published private(set) var enabledKeys: [String] = []
    /// 最近一次测试结果，按音源 key 索引，供设置页列表直接展示延迟/音质。
    @Published var testCache: [String: TestResult] = [:]
    @Published var lastError: String?
    /// 已检测到的新版本：key -> 远端版本号。
    @Published private(set) var availableUpdates: [String: String] = [:]
    /// 正在检查更新的音源 key（UI 显示进度）。
    @Published private(set) var updatingKeys: Set<String> = []

    /// 本会话内解析失败的「音源|平台」，短时间内跳过，避免每首都重复试错浪费时间。
    private var failedSlots: [String: Date] = [:]
    private let failureCooldown: TimeInterval = 60  // 1 分钟后允许重试
    /// 会话内成功次数：上次成功的音源优先试，第二次播放不用从第一个开始扫。
    private var successScore: [String: Int] = [:]
    /// 上次完整打印过的启用列表，避免每首歌都刷一长串音源名。
    private var lastLoggedKeys = ""

    /// 手动测试后清空失败黑名单，让用户能立即重试。
    func resetFailures() {
        failedSlots.removeAll()
    }

    private let log = Logger(subsystem: "sb.moe.kumone", category: "lx-source-mgr")
    private let sharedEngine = LXSourceEngine.shared
    private let fm = FileManager.default
    private let root: URL
    private let enabledKey = "lx.enabledSources"
    /// 音源来源记录：key -> { remoteURL, importedAt, version }
    private var manifest: [String: ManifestEntry] = [:]

    struct ManifestEntry: Codable {
        var remoteURL: String?
        var importedAt: Date?
        var version: String?
    }

    /// 音源更新项。
    struct SourceUpdate: Identifiable {
        var id: String { key }
        let key: String
        let name: String
        let currentVersion: String
        let remoteVersion: String
        let remoteURL: String
        let raw: String
    }

    init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        root = docs.appendingPathComponent("LXSources", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        loadManifest()
        loadPersisted()
        let saved = UserDefaults.standard.stringArray(forKey: enabledKey) ?? []
        enabledKeys = saved
    }

    private func fileURL(for key: String) -> URL {
        root.appendingPathComponent("\(key).js")
    }

    private var manifestURL: URL { root.appendingPathComponent("manifest.json") }

    private var validKey: CharacterSet { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-")) }

    /// 生成唯一 key：优先用音源目录名（调用方传 providedKey，如 "flower"），
    /// 否则用 @name，再否则用脚本内容哈希。同名时追加序号，绝不覆盖已有音源。
    private func uniqueKey(_ provided: String?, raw: String, meta: LXSourceMeta) -> String {
        var base = (provided ?? meta.name)
            .unicodeScalars.filter { validKey.contains($0) }
            .map { String($0) }.joined()
        if base.isEmpty {
            let digest = Insecure.SHA1.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
            base = "src" + String(digest.prefix(10))
        }
        var key = base
        var n = 2
        while sources.contains(where: { $0.key == key }) || fm.fileExists(atPath: fileURL(for: key).path) {
            key = "\(base)-\(n)"
            n += 1
        }
        return key
    }

    /// 从脚本原文导入一个音源。key 唯一，绝不覆盖已有音源。
    /// - Parameter remoteURL: 脚本来源地址，用于后续「检查更新」；粘贴导入传 nil。
    @discardableResult
    func importScript(_ raw: String, key providedKey: String? = nil, remoteURL: String? = nil) async -> LXSourceMeta? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            await MainActor.run { lastError = "脚本内容为空" }
            return nil
        }
        let meta0 = LXSourceEngine.parseMeta(trimmed, key: "tmp")
        let key = uniqueKey(providedKey, raw: trimmed, meta: meta0)
        await sharedEngine.loadScript(trimmed, key: key)
        await sharedEngine.waitForInit(timeout: 1.0)
        var meta = LXSourceEngine.parseMeta(trimmed, key: key)
        meta.remoteURL = remoteURL
        try? trimmed.write(to: fileURL(for: key), atomically: true, encoding: .utf8)
        manifest[key] = ManifestEntry(remoteURL: remoteURL, importedAt: Date(), version: meta.version)
        saveManifest()
        await MainActor.run {
            if let idx = sources.firstIndex(where: { $0.key == key }) {
                sources[idx] = meta
            } else {
                sources.append(meta)
            }
            sources.sort { $0.key < $1.key }
            if !enabledKeys.contains(key) { enabledKeys.append(key) }
            persistEnabled()
            lastError = nil
        }
        log.info("imported LX source \(key, privacy: .public) name=\(meta.name, privacy: .public)")
        return meta
    }

    /// 批量从 pdone/lx-music-source 导入全部音源。返回成功导入的数量。
    @discardableResult
    func importBatch(_ items: [(key: String, raw: String, url: String?)]) async -> Int {
        var count = 0
        for item in items where !item.raw.trimmingCharacters(in: .whitespaces).isEmpty {
            if await importScript(item.raw, key: item.key, remoteURL: item.url) != nil { count += 1 }
        }
        return count
    }

    /// 一键导入：从 GitHub API 列出 pdone/lx-music-source 的所有音源目录，
    /// 逐个下载 latest.js 并导入。返回 (成功数, 总数, 失败原因列表)。
    func importAllFromGitHub() async -> (ok: Int, total: Int, failures: [String]) {
        let api = "https://api.github.com/repos/pdone/lx-music-source/contents"
        var request = URLRequest(url: URL(string: api)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        let dirs: [[String: Any]]
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return (0, 0, ["仓库目录解析失败"])
            }
            dirs = arr.filter { ($0["type"] as? String) == "dir" }
        } catch {
            return (0, 0, ["获取音源列表失败：\(error.localizedDescription)"])
        }

        var items: [(key: String, raw: String, url: String?)] = []
        var failures: [String] = []
        for dir in dirs {
            guard let name = dir["name"] as? String else { continue }
            // 目录项的 download_url 为 null，需拼 latest.js 的 raw 地址
            let jsURL = "https://raw.githubusercontent.com/pdone/lx-music-source/main/\(name)/latest.js"
            guard let url = URL(string: jsURL) else { continue }
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                    failures.append("\(name): HTTP \(http.statusCode)")
                    continue
                }
                let raw = String(data: data, encoding: .utf8) ?? ""
                if raw.isEmpty { failures.append("\(name): 空内容"); continue }
                items.append((key: name, raw: raw, url: jsURL))
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
            }
        }
        let ok = await importBatch(items)
        return (ok, items.count, failures)
    }

    func removeSource(_ key: String) {
        try? fm.removeItem(at: fileURL(for: key))
        sources.removeAll { $0.key == key }
        enabledKeys.removeAll { $0 == key }
        manifest.removeValue(forKey: key)
        availableUpdates.removeValue(forKey: key)
        saveManifest()
        persistEnabled()
    }

    func setEnabled(_ key: String, enabled: Bool) {
        if enabled { if !enabledKeys.contains(key) { enabledKeys.append(key) } } else { enabledKeys.removeAll { $0 == key } }
        persistEnabled()
    }

    private func persistEnabled() {
        UserDefaults.standard.set(enabledKeys, forKey: enabledKey)
    }

    private func loadPersisted() {
        guard let files = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        var loaded: [LXSourceMeta] = []
        for file in files where file.hasSuffix(".js") {
            let key = String(file.dropLast(3))
            guard let raw = try? String(contentsOf: fileURL(for: key), encoding: .utf8) else { continue }
            // 元信息从注释解析，不执行脚本（脚本在首次解析时懒加载）
            var meta = metaFromComment(raw, key: key)
            meta.remoteURL = manifest[key]?.remoteURL
            loaded.append(meta)
        }
        sources = loaded.sorted { $0.key < $1.key }
    }

    private func metaFromComment(_ raw: String, key: String) -> LXSourceMeta {
        func field(_ name: String) -> String {
            guard let regex = try? NSRegularExpression(pattern: "@\(name)\\s+(.+)", options: []),
                  let m = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                  let r = Range(m.range(at: 1), in: raw) else { return "" }
            return String(raw[r]).trimmingCharacters(in: .whitespaces)
        }
        return LXSourceMeta(key: key, name: field("name"), author: field("author"),
                            version: field("version"), description: field("description"), rawScript: raw)
    }

    // MARK: - 音源更新

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([String: ManifestEntry].self, from: data) else { return }
        manifest = decoded
    }

    private func saveManifest() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    /// 音源来源地址。老版本导入的音源没有记录，按 pdone 仓库目录名推断，
    /// 这样升级后已有的音源也能检查更新（404 时静默跳过）。
    private func remoteURL(for key: String) -> String? {
        if let u = manifest[key]?.remoteURL, !u.isEmpty { return u }
        if let u = sources.first(where: { $0.key == key })?.remoteURL, !u.isEmpty { return u }
        guard key.count >= 2, key.count <= 40, !key.hasPrefix("src") else { return nil }
        return "https://raw.githubusercontent.com/pdone/lx-music-source/main/\(key)/latest.js"
    }

    /// 检查单个音源是否有新版本。返回 nil 表示无更新/无来源/请求失败。
    func checkUpdate(for key: String) async -> SourceUpdate? {
        guard let meta = sources.first(where: { $0.key == key }),
              let remote = remoteURL(for: key),
              let url = URL(string: remote) else { return nil }
        await MainActor.run { updatingKeys.insert(key) }
        defer { Task { @MainActor in self.updatingKeys.remove(key) } }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: request),
              ((resp as? HTTPURLResponse)?.statusCode ?? 200) == 200,
              let raw = String(data: data, encoding: .utf8), !raw.isEmpty else { return nil }
        let remoteMeta = LXSourceEngine.parseMeta(raw, key: key)
        guard Self.isNewer(remoteMeta.version, than: meta.version) else { return nil }
        return SourceUpdate(key: key, name: meta.name.isEmpty ? key : meta.name,
                            currentVersion: meta.version, remoteVersion: remoteMeta.version,
                            remoteURL: remote, raw: raw)
    }

    /// 检查全部音源更新，返回有更新的列表，并写入 availableUpdates 供 UI 标记。
    func checkAllUpdates() async -> [SourceUpdate] {
        var found: [SourceUpdate] = []
        for source in orderedSources {
            guard remoteURL(for: source.key) != nil else { continue }
            if let update = await checkUpdate(for: source.key) {
                found.append(update)
            }
        }
        let map = Dictionary(uniqueKeysWithValues: found.map { ($0.key, $0.remoteVersion) })
        await MainActor.run { availableUpdates = map }
        return found
    }

    /// 应用一个更新：覆盖脚本文件、重新加载、刷新元信息。
    @discardableResult
    func apply(_ update: SourceUpdate) async -> Bool {
        let trimmed = update.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try trimmed.write(to: fileURL(for: update.key), atomically: true, encoding: .utf8)
        } catch {
            await MainActor.run { lastError = "写入失败：\(error.localizedDescription)" }
            return false
        }
        await sharedEngine.loadScript(trimmed, key: update.key)
        await sharedEngine.waitForInit(timeout: 1.0)
        var meta = LXSourceEngine.parseMeta(trimmed, key: update.key)
        meta.remoteURL = update.remoteURL
        manifest[update.key] = ManifestEntry(remoteURL: update.remoteURL, importedAt: Date(), version: meta.version)
        saveManifest()
        await MainActor.run {
            if let idx = sources.firstIndex(where: { $0.key == update.key }) { sources[idx] = meta }
            availableUpdates.removeValue(forKey: update.key)
            testCache.removeValue(forKey: update.key)
        }
        failedSlots.removeAll()
        log.info("updated LX source \(update.key, privacy: .public) -> \(meta.version, privacy: .public)")
        return true
    }

    /// 一键更新全部已检测到的音源。返回 (成功数, 失败数)。
    func updateAll() async -> (ok: Int, failed: Int) {
        let updates = await checkAllUpdates()
        var ok = 0, failed = 0
        for update in updates {
            if await apply(update) { ok += 1 } else { failed += 1 }
        }
        return (ok, failed)
    }

    /// 版本号比较：按数字段比较，"v1.2.10" > "v1.2.9"；无法解析时退化为不相等即有更新。
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.trimmingCharacters(in: .whitespaces)
        let l = local.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return false }
        if r == l { return false }
        let rn = numbers(in: r), ln = numbers(in: l)
        if !rn.isEmpty, !ln.isEmpty {
            for i in 0..<max(rn.count, ln.count) {
                let a = i < rn.count ? rn[i] : 0
                let b = i < ln.count ? ln[i] : 0
                if a != b { return a > b }
            }
            return false
        }
        return true
    }

    private static func numbers(in s: String) -> [Int] {
        s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    // MARK: - URL 验证

    /// URL 探测结果。区分「格式不支持」与「地址无效」：
    /// 前者换音质档位还能救，后者只能换平台/音源。
    enum AudioProbe {
        case playable(URL)
        /// AVPlayer 解不了的容器（ogg/opus/webm/ape/wma）。酷我的 320k 就是 ogg，
        /// 旧实现只验证 HTTP 状态码，验证通过却播不出来 → 整首歌被跳过。
        case unsupportedFormat(String)
        /// 网页/纯文本/试听片段/时长明显不符/死链。带具体原因，诊断才有意义。
        case rejected(String)
    }

    /// 验证音源 URL 是否可播，并返回「最终可播的 URL」。
    /// 音源返回的可能是：直链音频 / 302 转发 / JSON API 端点（需解析出真实 url）。
    ///
    /// 用流式读取，最多读 2KB 就断开：旧实现用 data(for:) 会等待整个响应体，
    /// 遇到不支持 Range 的 CDN 等于把整首歌下载一遍，测试和播放都被拖到超时。
    /// 同时按时长过滤试听片段与明显错误的文件（"播放不相关音频"的最后一道闸）。
    private func probeAudioURL(_ url: URL, expectedSeconds: TimeInterval = 0,
                               quality: String = "320k", depth: Int = 0) async -> AudioProbe {
        if depth > 2 { return .rejected("重定向超过 2 层") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        // 不带 Referer：与播放/下载链路一致，且 music.163.com Referer 会触发酷我/网易防盗链。
        request.timeoutInterval = 6
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .rejected("非 HTTP 响应") }
            guard (200...206).contains(http.statusCode) else { return .rejected("HTTP \(http.statusCode)") }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let finalURL = response.url ?? url

            var head = Data()
            let isTextual = contentType.contains("json") || contentType.contains("javascript") || contentType.contains("text/")
            let cap = isTextual ? 65_536 : 2_048
            for try await byte in bytes {
                head.append(byte)
                if head.count >= cap { break }
            }

            if contentType.contains("json") || contentType.contains("javascript"),
               let obj = try? JSONSerialization.jsonObject(with: head) as? [String: Any] {
                for key in ["url", "data", "musicUrl", "link", "playUrl"] {
                    if let s = obj[key] as? String, let u = URL(string: s), s.hasPrefix("http") {
                        return await probeAudioURL(u, expectedSeconds: expectedSeconds,
                                                   quality: quality, depth: depth + 1)
                    }
                    if let nested = obj[key] as? [String: Any],
                       let s = nested["url"] as? String, let u = URL(string: s), s.hasPrefix("http") {
                        return await probeAudioURL(u, expectedSeconds: expectedSeconds,
                                                   quality: quality, depth: depth + 1)
                    }
                }
                return .rejected("JSON 里没有可用 url")
            }
            // 网页/纯文本错误页：拒绝
            if contentType.contains("text/html") || contentType.contains("text/plain") {
                return .rejected("网页/文本响应 \(contentType)")
            }
            guard !head.isEmpty else { return .rejected("响应体为空") }

            // 容器格式：AVPlayer 不支持 Ogg/Opus/WebM/APE/WMA。
            // 酷我 320k 接口固定返回 .ogg（audio/ogg），这是「验证通过却跳过」的元凶。
            if !Self.isPlayableContainer(contentType: contentType, url: finalURL) {
                return .unsupportedFormat("\(contentType.isEmpty ? "?" : contentType) .\(finalURL.pathExtension)")
            }

            // 总长度：优先 Content-Range，其次 Content-Length（200 响应）
            var total: Int64 = 0
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                total = Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)) ?? 0
            } else if http.statusCode == 200 {
                total = http.expectedContentLength
            }
            // 「仅可在XX最新版播放」这类提示音片段通常一百多 KB
            if total > 0, total < 400_000 { return .rejected("片段仅 \(total / 1024)KB") }
            // 时长合理性：按音质估算比特率，估算时长与歌曲时长差太多就是错误文件。
            // 无损按 1600kbps 估（实测 52MB/269s ≈ 1570kbps），用 900 会把正常 flac 误判成"过长"。
            if total > 0, expectedSeconds > 60 {
                let kbps: Double
                if quality.contains("flac24") { kbps = 3000 }
                else if quality.contains("flac") { kbps = 1600 }
                else if quality.contains("320") { kbps = 320 }
                else { kbps = 128 }
                let estimated = Double(total) * 8 / (kbps * 1000)
                if estimated < expectedSeconds * 0.4 {
                    return .rejected("估算时长 \(Int(estimated))s，歌曲 \(Int(expectedSeconds))s（片段）")
                }
                if estimated > expectedSeconds * 3.0 {
                    return .rejected("估算时长 \(Int(estimated))s，歌曲 \(Int(expectedSeconds))s（文件不符）")
                }
            }
            return .playable(finalURL)
        } catch {
            return .rejected(error.localizedDescription)
        }
    }

    /// AVPlayer 能解的容器白名单。未知类型放行，只拦明确不支持的。
    static func isPlayableContainer(contentType: String, url: URL) -> Bool {
        let ct = contentType.lowercased()
        let ext = url.pathExtension.lowercased()
        let badMarkers = ["ogg", "opus", "webm", "ape", "wma", "amr"]
        if badMarkers.contains(where: { ct.contains($0) }) { return false }
        if badMarkers.contains(ext) { return false }
        let goodMarkers = ["mpeg", "mp3", "mp4", "m4a", "aac", "flac", "wav", "aiff", "aif"]
        if goodMarkers.contains(where: { ct.contains($0) }) { return true }
        if ["mp3", "m4a", "aac", "flac", "wav", "aiff", "aif"].contains(ext) { return true }
        return true
    }
    // MARK: - 播放解析

    /// 平台尝试顺序：酷我第一。实测 suyin/qingliang/fish 的 kw 通道最容易出链，
    /// 而 wy 通道大量走第三方 API（oiapi 等）经常直接「获取失败」。
    /// 网易云 id 只有 wy 对得上，但 kw 脚本普遍按「歌名+专辑」搜索，反而更稳。
    private static let platformPriority = ["kw", "wy", "tx", "kg", "mg"]

    private func orderedPlatforms(_ reported: [String]) -> [String] {
        // local 是 LX 的本地文件平台，音源不该处理；helloworld 上报了它，
        // 每次调用都抛「[local] 不支持」，还把其它平台的错误盖掉。
        let usable = reported.filter { $0 != "local" }
        var result = Self.platformPriority.filter { usable.contains($0) }
        result += usable.filter { !Self.platformPriority.contains($0) }.sorted()
        return result
    }

    private func slot(_ key: String, _ platform: String) -> String { "\(key)|\(platform)" }

    private func inCooldown(_ key: String, _ platform: String) -> Bool {
        guard let at = failedSlots[slot(key, platform)] else { return false }
        return Date().timeIntervalSince(at) < failureCooldown
    }

    private func prefSeconds(_ key: String, _ fallback: Double) -> Double {
        if let d = UserDefaults.standard.object(forKey: key) as? Double { return d }
        if let i = UserDefaults.standard.object(forKey: key) as? Int { return Double(i) }
        return fallback
    }

    /// 用已启用的音源依次尝试解析歌曲播放地址。返回第一个「验证可播」者。
    /// - Parameter excluding: 本次播放已试过且失败的音源 key，URL 加载失败重试时用。
    func resolve(track: Track, quality: String = "128k",
                 excluding: Set<String> = []) async -> LXResolvedURL? {
        let diag = PlaybackDiagnostics.shared
        let now = Date()
        failedSlots = failedSlots.filter { now.timeIntervalSince($0.value) < failureCooldown }
        // 成功过的音源提前，其余保持用户排序（filter 保序，相当于稳定分区）。
        let base = enabledKeys.filter { !excluding.contains($0) }
        let keys = base.filter { (successScore[$0] ?? 0) > 0 }
                 + base.filter { (successScore[$0] ?? 0) <= 0 }
        let perSource = prefSeconds("lx.playTimeoutV2", 8)
        let totalBudget = max(perSource, prefSeconds("lx.totalTimeoutV2", 30))
        let hardDeadline = Date().addingTimeInterval(totalBudget)
        let keysLine = keys.joined(separator: ",")
        if keysLine != lastLoggedKeys {
            diag.log("音源", "解析启用 \(keys.count) 个: \(keysLine) 预算\(Int(perSource))s/源 总\(Int(totalBudget))s")
            lastLoggedKeys = keysLine
        } else {
            diag.log("音源", "解析开始 启用\(keys.count) 黑名单\(failedSlots.count)")
        }

        for key in keys {
            if Date() > hardDeadline {
                diag.log("音源", "总预算耗尽，停止尝试")
                break
            }
            guard let meta = sources.first(where: { $0.key == key }) else { continue }
            let sourceStart = Date()
            let sourceDeadline = min(hardDeadline, sourceStart.addingTimeInterval(perSource))
            let outcome = await resolveWithSource(meta, track: track, quality: quality,
                                                  deadline: sourceDeadline, tag: "音源",
                                                  engine: sharedEngine)
            if let hit = outcome.hit {
                successScore[key, default: 0] += 1
                return hit
            }
            successScore[key] = max(-2, (successScore[key] ?? 0) - 1)
            let elapsed = Date().timeIntervalSince(sourceStart)
            diag.log("音源", "✗ \(meta.name) key=\(key) 耗时\(String(format:"%.1f",elapsed))s 未取到可播地址 诊断=\(outcome.diag)")
        }
        return nil
    }

    /// 单个音源内部的解析：等 inited → 并发遍历平台（直接 id → 容器降档 → search 兜底）。
    ///
    /// 旧实现串行遍历，一个 2 秒超时的平台就把预算吃光：日志里 hyw 上报 9 个平台，
    /// 5 秒测试只试到 3 个；播放时 8 秒只试到 4 个。改成并发后 9 个平台能在 4 秒内试完。
    /// 并发是安全的：所有 JS 执行仍串行在 engine 的队列上，网络请求本身是异步的。
    private func resolveWithSource(_ meta: LXSourceMeta, track: Track, quality: String,
                                   deadline: Date, tag: String,
                                   engine: LXSourceEngine,
                                   ignoreCooldown: Bool = false) async -> (hit: LXResolvedURL?, diag: String) {
        let diag = PlaybackDiagnostics.shared
        let key = meta.key
        await engine.loadScript(meta.rawScript, key: key)
        let wait = min(1.5, max(0.3, deadline.timeIntervalSinceNow))
        let reported = await engine.waitForInit(timeout: wait)
        let platforms = orderedPlatforms(reported.isEmpty ? engine.availableSources() : reported)
        guard !platforms.isEmpty else {
            let msg = "未上报平台（脚本可能依赖远程配置）"
            diag.log(tag, "✗ \(meta.name) key=\(key) \(msg)")
            return (nil, msg)
        }

        // 音质阶梯：请求档 + 一个备用档。
        // 酷我 320k 固定返回 .ogg，AVPlayer 解不了；flac 档返回真 flac，可播。
        let fallbackQuality: String = {
            switch quality {
            case "flac24bit": return "flac"
            case "flac": return "320k"
            default: return "flac"
            }
        }()
        let ladder = quality == fallbackQuality ? [quality] : [quality, fallbackQuality]

        // 冷却中的平台不参与本次并发；测试路径忽略冷却
        let candidates = ignoreCooldown ? platforms : platforms.filter { !inCooldown(key, $0) }
        let cooled = platforms.count - candidates.count
        guard !candidates.isEmpty else {
            diag.log(tag, "⊘ \(meta.name) key=\(key) 全部平台在冷却中")
            return (nil, "全部平台在冷却中")
        }

        var hit: LXResolvedURL?
        var errors: [String] = []
        var failedPlatforms: [String] = []
        if cooled > 0 { errors.append("\(cooled) 个平台冷却中") }

        await withTaskGroup(of: PlatformAttempt.self) { group in
            var pending = candidates.makeIterator()
            var running = 0
            let maxConcurrent = 4

            // 不用嵌套函数：它会捕获 inout 的 group，Swift 直接拒绝编译。
            while running < maxConcurrent, let platform = pending.next() {
                group.addTask { [self] in
                    await attemptPlatform(meta, platform: platform, track: track,
                                          ladder: ladder, deadline: deadline, engine: engine)
                }
                running += 1
            }

            while let attempt = await group.next() {
                running -= 1
                if let result = attempt.hit {
                    hit = result
                    group.cancelAll()
                    break
                }
                if !attempt.error.isEmpty {
                    errors.append("\(attempt.platform): \(attempt.error)")
                }
                failedPlatforms.append(attempt.platform)
                if let platform = pending.next() {
                    group.addTask { [self] in
                        await attemptPlatform(meta, platform: platform, track: track,
                                              ladder: ladder, deadline: deadline, engine: engine)
                    }
                    running += 1
                }
            }
        }

        // 播放路径记录冷却：同一个坏平台 1 分钟内不再重试，否则每首歌都要白等 3 秒。
        // 测试路径不记录，否则一次测试就把后面所有平台判死。
        if !ignoreCooldown {
            let now = Date()
            for platform in failedPlatforms {
                failedSlots[slot(key, platform)] = now
            }
        }

        let summary = errors.prefix(6).joined(separator: " | ")
        if let hit {
            diag.log(tag, "✓ \(meta.name) platform=\(hit.sourceName) q=\(hit.quality ?? quality) host=\(hit.url.host() ?? "?")")
            return (hit, "")
        }
        // 失败详情只返回给调用方，由播放/测试各自汇总成一条，避免每个探针刷一遍
        return (nil, summary)
    }

    /// 单平台尝试结果（并发任务的返回类型，不触碰共享状态）。
    private struct PlatformAttempt: Sendable {
        let platform: String
        let hit: LXResolvedURL?
        let error: String
    }

    /// 尝试一个平台：直接 id 取链 → 容器不支持则降档 → 仍失败则 search 兜底。
    /// 过滤掉「已加载，平台: ...」这类初始化信息，只保留真正的失败原因。
    private func cleanDiagnostic(_ raw: String) -> String {
        let d = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.isEmpty || d.hasPrefix("已加载") || d.hasPrefix("脚本未上报") { return "无返回" }
        return d
    }

    private func attemptPlatform(_ meta: LXSourceMeta, platform: String, track: Track,
                                 ladder: [String], deadline: Date,
                                 engine: LXSourceEngine) async -> PlatformAttempt {
        var lastError = ""
        for q in ladder {
            guard Date() < deadline else { break }
            let budget = min(max(1.2, deadline.timeIntervalSinceNow), 4.0)
            guard let result = await engine.resolveForPlatform(
                platform, musicInfo: track.lxMusicInfo, quality: q, timeout: budget) else {
                lastError = cleanDiagnostic(engine.diagnostic())
                continue
            }
            switch await probeAudioURL(result.url, expectedSeconds: track.duration, quality: q) {
            case .playable(let finalURL):
                return PlatformAttempt(platform: platform,
                                       hit: LXResolvedURL(url: finalURL, sourceName: platform,
                                                          sourceLabel: meta.name, sourceKey: meta.key,
                                                          quality: q),
                                       error: "")
            case .unsupportedFormat(let why):
                lastError = "\(q) 容器不支持: \(why)"
                continue
            case .rejected(let why):
                lastError = "\(q) 不可播: \(why)"
                continue
            }
        }

        // search 兜底：用「歌名 + 歌手」拿平台原生 musicInfo，打分匹配后再取链
        if Date() < deadline, engine.supportsSearch(platform: platform) {
            let remain = max(1.5, deadline.timeIntervalSinceNow)
            let keyword = "\(track.name) \(track.artists.first?.name ?? "")"
                .trimmingCharacters(in: .whitespaces)
            let songs = await engine.search(platform: platform, keyword: keyword,
                                            timeout: min(3.0, remain))
            if let best = Self.bestMatch(in: songs, for: track) {
                for q in ladder {
                    guard Date() < deadline else { break }
                    let budget = min(max(1.2, deadline.timeIntervalSinceNow), 4.0)
                    guard let result = await engine.resolveForPlatform(
                        platform, musicInfo: best, quality: q, timeout: budget) else {
                        lastError = cleanDiagnostic(engine.diagnostic())
                        continue
                    }
                    switch await probeAudioURL(result.url, expectedSeconds: track.duration, quality: q) {
                    case .playable(let finalURL):
                        return PlatformAttempt(platform: platform,
                                               hit: LXResolvedURL(url: finalURL, sourceName: platform,
                                                                  sourceLabel: meta.name, sourceKey: meta.key,
                                                                  quality: q),
                                               error: "")
                    case .unsupportedFormat(let why):
                        lastError = "\(q)(search) 容器不支持: \(why)"
                        continue
                    case .rejected(let why):
                        lastError = "\(q)(search) 不可播: \(why)"
                        continue
                    }
                }
            } else {
                lastError = "[search] 无匹配结果"
            }
        }
        return PlatformAttempt(platform: platform, hit: nil, error: lastError.isEmpty ? "无返回" : lastError)
    }
    // MARK: - 搜索结果匹配

    /// 从脚本返回的搜索结果里挑出与 Track 最匹配的一条。
    /// 旧实现直接取第一条，命中「晴天 (Live)」「晴天 DJ版」就播放错误音频。
    static func bestMatch(in songs: [[String: Any]], for track: Track) -> [String: Any]? {
        var best: ([String: Any], Double)?
        for song in songs {
            let score = matchScore(song, track: track)
            if score >= 60, best == nil || score > best!.1 {
                best = (song, score)
            }
        }
        return best?.0
    }

    /// 匹配打分：歌名 50 / 歌手 25 / 专辑 10 / 时长 20，满分 105。
    /// 低于 60 视为不同歌曲，宁可失败也不播错。
    static func matchScore(_ candidate: [String: Any], track: Track) -> Double {
        func str(_ keys: [String]) -> String {
            for k in keys {
                if let s = candidate[k] as? String, !s.isEmpty { return s }
                if let n = candidate[k] as? NSNumber { return n.stringValue }
                // 部分音源把歌手/艺人返回成数组
                if let arr = candidate[k] as? [String], !arr.isEmpty {
                    return arr.joined(separator: "/")
                }
                if let arr = candidate[k] as? [[String: Any]] {
                    let names = arr.compactMap { $0["name"] as? String }.filter { !$0.isEmpty }
                    if !names.isEmpty { return names.joined(separator: "/") }
                }
            }
            if let meta = candidate["meta"] as? [String: Any] {
                for k in keys {
                    if let s = meta[k] as? String, !s.isEmpty { return s }
                }
            }
            return ""
        }
        let candName = normalize(str(["name", "songname", "title", "song"]))
        let trackName = normalize(track.name)
        guard !candName.isEmpty, !trackName.isEmpty else { return 0 }

        var score = 0.0
        if candName == trackName { score += 50 }
        else if candName.contains(trackName) || trackName.contains(candName) { score += 32 }
        else { return 0 }   // 歌名对不上，直接淘汰

        let candSinger = normalize(str(["singer", "artist", "artists"]))
        let trackSingers = track.artists.map { normalize($0.name) }.filter { !$0.isEmpty }
        if !candSinger.isEmpty, !trackSingers.isEmpty {
            if trackSingers.contains(where: { candSinger.contains($0) || $0.contains(candSinger) }) {
                score += 25
            } else {
                score -= 10   // 歌手不符，可能是翻唱
            }
        }

        let candAlbum = normalize(str(["albumName", "album"]))
        let trackAlbum = normalize(track.album.name)
        if !candAlbum.isEmpty, !trackAlbum.isEmpty,
           candAlbum == trackAlbum || candAlbum.contains(trackAlbum) || trackAlbum.contains(candAlbum) {
            score += 10
        }

        if let candSeconds = seconds(from: candidate), candSeconds > 30, track.duration > 30 {
            let diff = abs(candSeconds - track.duration)
            if diff <= 3 { score += 20 }
            else if diff <= 8 { score += 10 }
            else if diff > 20 { score -= 25 }   // 长度差太多：现场版/串烧/DJ版
        }
        return score
    }

    private static func seconds(from candidate: [String: Any]) -> Double? {
        for key in ["interval", "duration", "dt"] {
            if let s = candidate[key] as? String, s.contains(":") {
                let parts = s.split(separator: ":").compactMap { Double($0) }
                if parts.count >= 2 { return parts[0] * 60 + parts[1] }
            }
            if let n = candidate[key] as? NSNumber {
                let v = n.doubleValue
                if v > 10000 { return v / 1000 }
                if v > 0 { return v }
            }
            if let s = candidate[key] as? String, let v = Double(s) {
                return v > 10000 ? v / 1000 : v
            }
        }
        if let meta = candidate["meta"] as? [String: Any] {
            return seconds(from: meta)
        }
        return nil
    }

    /// 歌名规范化：全角转半角、去括号内容、去标点空格、小写。
    static func normalize(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        var out = s.lowercased()
        out = out.replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
        // 去掉括号及其内容（Live/Remix/伴奏/DJ版 等标记）
        out = out.replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "[^0-9a-z\\u4e00-\\u9fa5]", with: "", options: .regularExpression)
        return out
    }

    // MARK: - 测试

    /// 单个音质的测试结果（quality 为官方档位 key，显示用 displayName）。
    struct QualityResult: Identifiable, Sendable {
        let id = UUID()
        let quality: String
        var displayName: String { AudioQuality(rawValue: quality)?.displayName ?? quality }
        let ok: Bool
        let elapsed: TimeInterval
        let platform: String?
    }

    /// 音源可用性测试结果。
    struct TestResult: Identifiable, Sendable {
        let id = UUID()
        let key: String
        let name: String
        let ok: Bool
        let elapsed: TimeInterval
        let platform: String?
        let message: String
        var qualityResults: [QualityResult] = []
    }

    /// 音源测试档位与官方音质设置完全一致（标准/较高/极高/无损/Hi-Res）。
    static let testQualities = AudioQuality.allCases.map(\.rawValue)

    /// 测试完成后应用结果：按"成功优先、延迟从低到高"重排启用顺序。
    /// 测试通过的音源会自动启用——日志里 fish/suyin 明明 ✓，却不在 enabledKeys，
    /// 播放时 17 个音源全灭，这是「VIP 播不了」的直接原因之一。
    @discardableResult
    func applyTestResults(_ results: [TestResult]) -> [String] {
        failedSlots.removeAll()  // 测试结果刷新后重置冷却
        let okByKey = Dictionary(uniqueKeysWithValues: results.map { ($0.key, $0) })
        let disabled: [String] = []
        for r in results where r.ok {
            if !enabledKeys.contains(r.key) { enabledKeys.append(r.key) }
        }
        enabledKeys.sort { a, b in
            let ra = okByKey[a], rb = okByKey[b]
            switch (ra?.ok, rb?.ok) {
            case (true, true): return ra!.elapsed < rb!.elapsed
            case (true, false): return true
            case (false, true): return false
            default: return a < b
            }
        }
        sources.sort { a, b in
            let ia = enabledKeys.firstIndex(of: a.key) ?? Int.max
            let ib = enabledKeys.firstIndex(of: b.key) ?? Int.max
            return ia < ib
        }
        persistEnabled()
        return disabled
    }

    /// 按启用顺序排列的音源（UI 展示用）。
    var orderedSources: [LXSourceMeta] {
        sources.sorted { a, b in
            let ia = enabledKeys.firstIndex(of: a.key) ?? Int.max
            let ib = enabledKeys.firstIndex(of: b.key) ?? Int.max
            return ia == ib ? a.key < b.key : ia < ib
        }
    }

    /// 测试探针：多首完整字段的样例，覆盖中文/英文、男声/女声。
    /// 旧实现硬编码一个可能已失效的网易云 id（1295216600）且缺 albumName，
    /// 导致严格匹配的音源被误判失败。现在任一探针成功即视为可用。
    private static let probes: [(name: String, singer: String, album: String, durationMS: Int, id: Int)] = [
        ("晴天", "周杰伦", "叶惠美", 269_000, 186016),
        ("稻香", "周杰伦", "魔杰座", 223_000, 185809),
        ("起风了", "买辣椒也用券", "起风了", 325_000, 1330348068),
    ]

    private func probeTrack(_ p: (name: String, singer: String, album: String, durationMS: Int, id: Int)) -> Track {
        Track(probeID: p.id, name: p.name, singer: p.singer,
              albumName: p.album, durationMS: p.durationMS)
    }

    /// 对单个音源做实测：直接复用播放的解析实现（resolveWithSource）。
    /// 主探针吃 75% 预算、备用探针吃剩余 25%，任一成功即通过。
    /// 旧实现把预算平摊给三首探针（每首 1.7 秒），一个平台都没试完就超时，
    /// 日志里 hyw 上报 9 个平台却全判失败，就是这么来的。
    /// - Parameters:
    ///   - timeout: 单档音质的整体预算秒数（用户可调 3~20）。
    ///   - qualities: 要测试的官方音质档位 key 列表（用户可只选一档）。
    func testSource(_ key: String, timeout: TimeInterval = 8,
                    qualities: [String]? = nil,
                    engine: LXSourceEngine? = nil) async -> TestResult {
        let eng = engine ?? sharedEngine
        let testQualities = qualities ?? Self.testQualities
        guard let meta = sources.first(where: { $0.key == key }) else {
            return TestResult(key: key, name: key, ok: false, elapsed: 0,
                              platform: nil, message: "未找到音源")
        }
        let start = Date()
        let diag = PlaybackDiagnostics.shared
        diag.log("测试", "开始测试音源 \(meta.name) key=\(key)")
        await eng.loadScript(meta.rawScript, key: key)
        let reported = await eng.waitForInit(timeout: 2.0)
        let platforms = orderedPlatforms(reported.isEmpty ? eng.availableSources() : reported)
        diag.log("测试", "\(meta.name) 上报平台 \(platforms.count) 个\(platforms.isEmpty ? "" : ": " + platforms.joined(separator: ","))")

        var qualityResults: [QualityResult] = []
        var firstOK: LXResolvedURL?
        var lastDiag = ""

        for q in testQualities {
            let qStart = Date()
            let lxQ = Self.lxQuality(for: q)
            let budget = max(3, timeout)
            let deadline = qStart.addingTimeInterval(budget)
            var hit: LXResolvedURL?

            for (idx, probe) in Self.probes.enumerated() {
                guard Date() < deadline else { break }
                // 主探针 75%，备用探针吃剩余
                let share = idx == 0 ? deadline.timeIntervalSinceNow * 0.75
                                     : deadline.timeIntervalSinceNow
                let probeDeadline = min(deadline, Date().addingTimeInterval(max(2, share)))
                let outcome = await resolveWithSource(meta, track: probeTrack(probe),
                                                      quality: lxQ, deadline: probeDeadline,
                                                      tag: "测试", engine: eng,
                                                      ignoreCooldown: true)
                if let r = outcome.hit { hit = r; break }
                if !outcome.diag.isEmpty { lastDiag = outcome.diag }
            }

            let e = Date().timeIntervalSince(qStart)
            if let hit {
                qualityResults.append(QualityResult(quality: q, ok: true, elapsed: e, platform: hit.sourceName))
                diag.log("测试", "\(meta.name) \(q)(\(lxQ)) ✓ \(String(format:"%.1f",e))s platform=\(hit.sourceName) q=\(hit.quality ?? lxQ) host=\(hit.url.host() ?? "?")")
                if firstOK == nil { firstOK = hit }
            } else {
                qualityResults.append(QualityResult(quality: q, ok: false, elapsed: e, platform: nil))
                diag.log("测试", "\(meta.name) \(q)(\(lxQ)) ✗ \(String(format:"%.1f",e))s 全平台失败 诊断=\(lastDiag.isEmpty ? "无" : lastDiag)")
            }
            // 默认五档时：前三档有损全失败就跳过后两档无损；用户自定义时全测。
            if qualities == nil, q == Self.testQualities[2], firstOK == nil { break }
        }

        let ok = firstOK != nil
        let supported = qualityResults.filter(\.ok).map(\.quality).joined(separator: "/")
        let message: String
        if ok {
            message = "支持音质：\(supported.isEmpty ? "？" : supported)"
                + (firstOK?.url.host().map { " · \($0)" } ?? "")
        } else if platforms.isEmpty {
            message = "脚本未上报任何平台（需要联网拉取配置，或脚本已失效）"
        } else {
            message = lastDiag.isEmpty ? "全部音质解析失败（上报平台 \(platforms.count) 个）" : lastDiag
        }
        let result = TestResult(key: key,
                                name: meta.name.isEmpty ? key : meta.name,
                                ok: ok,
                                elapsed: Date().timeIntervalSince(start),
                                platform: firstOK?.sourceName,
                                message: message,
                                qualityResults: qualityResults)
        // 立即缓存到管理器，设置页列表可实时显示延迟与音质。
        await MainActor.run { self.testCache[key] = result }
        return result
    }

    /// 并发测试全部音源。每个音源一个独立 LXSourceEngine（独立 JSContext），
    /// 互不干扰；跑完立刻 releaseContext 还内存。
    /// 旧的串行测试：19 个音源 × 8 秒 ≈ 2.5 分钟，且一个卡住拖死整轮。
    func testAllConcurrently(timeout: TimeInterval = 8,
                             qualities: [String]? = nil,
                             maxConcurrent: Int = 3) async -> [TestResult] {
        let metas = orderedSources
        guard !metas.isEmpty else { return [] }
        let startedAt = Date()
        var results: [TestResult] = []
        await withTaskGroup(of: TestResult.self) { group in
            var iterator = metas.makeIterator()
            var running = 0
            while running < maxConcurrent, let meta = iterator.next() {
                group.addTask { [self] in
                    let eng = LXSourceEngine()
                    let r = await testSource(meta.key, timeout: timeout,
                                             qualities: qualities, engine: eng)
                    eng.releaseContext()
                    return r
                }
                running += 1
            }
            for await result in group {
                results.append(result)
                if let meta = iterator.next() {
                    group.addTask { [self] in
                        let eng = LXSourceEngine()
                        let r = await testSource(meta.key, timeout: timeout,
                                                 qualities: qualities, engine: eng)
                        eng.releaseContext()
                        return r
                    }
                }
            }
        }
        let okList = results.filter(\.ok)
        PlaybackDiagnostics.shared.log("测试",
            "全部完成：\(okList.count)/\(results.count) 可用 耗时\(Int(Date().timeIntervalSince(startedAt)))s"
            + (okList.isEmpty ? "" : " [" + okList.map(\.name).joined(separator: ",") + "]"))
        return results
    }

    /// 各音源 support 的 quality 名称可能不同，这里统一映射 kumone 音质到 LX 音质。
    static func lxQuality(for audioQuality: String) -> String {
        switch audioQuality.lowercased() {
        case "hires", "hr", "flac24bit": return "flac24bit"
        case "lossless", "sq", "flac": return "flac"
        // 官方五档与 lx 音质对齐：标准→128k，较高/极高→320k。
        case "standard", "128k": return "128k"
        case "higher", "high", "exhigh", "h", "320k": return "320k"
        default: return "320k"
        }
    }
}

// MARK: - 测试探针构造

extension Track {
    /// 构造一首只用于音源测试的完整 Track（字段与真实接口返回一致）。
    /// 旧实现用裸字典且缺 albumName，严格匹配的音源会误判失败。
    init(probeID: Int, name: String, singer: String, albumName: String, durationMS: Int) {
        self.id = probeID
        self.name = name
        self.artists = [ArtistRef(id: 0, name: singer)]
        self.album = AlbumRef(id: 0, name: albumName, picUrl: nil)
        self.durationMS = durationMS
        self.alias = []
        self.transNames = []
        self.fee = 0
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }
}
