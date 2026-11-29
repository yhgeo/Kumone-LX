import Foundation
import CryptoKit
import os.log

// MARK: - LX 自定义音源管理器
//
// 负责：音源脚本的持久化（导入/删除/启用列表）、把脚本交给引擎加载、
// 以及对外提供"用已启用音源解析歌曲播放地址"的统一入口。
// 脚本来源：pdone/lx-music-source 等仓库的 latest.js 原文。

final class LXSourceManager: ObservableObject {
    static let shared = LXSourceManager()

    @Published private(set) var sources: [LXSourceMeta] = []
    @Published private(set) var enabledKeys: [String] = []
    /// 最近一次测试结果，按音源 key 索引，供设置页列表直接展示延迟/音质。
    @Published var testCache: [String: TestResult] = [:]
    @Published var lastError: String?

    /// 本会话内解析失败/假 URL 的音源，短时间内跳过，避免每首都重复试错浪费时间。
    private var failedKeys: [String: Date] = [:]
    private let failureCooldown: TimeInterval = 300  // 5 分钟后允许重试，应对临时故障

    /// 手动测试后清空失败黑名单，让用户能立即重试。
    func resetFailures() {
        failedKeys.removeAll()
    }

    private let log = Logger(subsystem: "sb.moe.kumone", category: "lx-source-mgr")
    private let engine = LXSourceEngine.shared
    private let fm = FileManager.default
    private let root: URL
    private let enabledKey = "lx.enabledSources"

    init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        root = docs.appendingPathComponent("LXSources", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        loadPersisted()
        let saved = UserDefaults.standard.stringArray(forKey: enabledKey) ?? []
        enabledKeys = saved
    }

    private func fileURL(for key: String) -> URL {
        root.appendingPathComponent("\(key).js")
    }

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
    @discardableResult
    func importScript(_ raw: String, key providedKey: String? = nil) async -> LXSourceMeta? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            await MainActor.run { lastError = "脚本内容为空" }
            return nil
        }
        let meta0 = LXSourceEngine.parseMeta(trimmed, key: "tmp")
        let key = uniqueKey(providedKey, raw: trimmed, meta: meta0)
        await engine.loadScript(trimmed, key: key)
        let meta = LXSourceEngine.parseMeta(trimmed, key: key)
        try? trimmed.write(to: fileURL(for: key), atomically: true, encoding: .utf8)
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
    func importBatch(_ items: [(key: String, raw: String)]) async -> Int {
        var count = 0
        for item in items where !item.raw.trimmingCharacters(in: .whitespaces).isEmpty {
            if await importScript(item.raw, key: item.key) != nil { count += 1 }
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

        var items: [(key: String, raw: String)] = []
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
                items.append((key: name, raw: raw))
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
            loaded.append(metaFromComment(raw, key: key))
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

    /// 验证音源 URL 是否可播，并返回「最终可播的 URL」。
    /// 音源返回的可能是：直链音频 / 302 转发 / JSON API 端点（需解析出真实 url）。
    /// 用 Range 请求只取前 2KB，IAM 跟随重定向；JSON 则提取 url 字段递归验证。
    /// 返回 nil 表示不可用。
    private func verifyAudioURL(_ url: URL, depth: Int = 0) async -> URL? {
        if depth > 2 { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        // 不带 Referer：与播放/下载链路一致，且 music.163.com Referer 会触发酷我/网易防盗链。
        request.timeoutInterval = 4
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            guard (200...206).contains(http.statusCode) else { return nil }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            // 重定向到最终地址：URLSession 默认跟随，response.url 即最终地址
            let finalURL = response.url ?? url
            // JSON API 端点：解析常见字段里的真实 url，递归验证
            if contentType.contains("json") || contentType.contains("javascript"),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for key in ["url", "data", "musicUrl", "link", "playUrl"] {
                    if let s = obj[key] as? String, let u = URL(string: s), s.hasPrefix("http") {
                        return await verifyAudioURL(u, depth: depth + 1)
                    }
                    if let nested = obj[key] as? [String: Any],
                       let s = nested["url"] as? String, let u = URL(string: s), s.hasPrefix("http") {
                        return await verifyAudioURL(u, depth: depth + 1)
                    }
                }
                return nil
            }
            // 网页/纯文本错误页：拒绝
            if contentType.contains("text/html") || contentType.contains("text/plain") { return nil }
            // 识别「仅可在XX最新版播放」这类试听/提示音片段：
            // Content-Range 里的总长度通常只有一百多 KB（几十秒），远小于整曲。
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                let totalStr = range[range.index(after: slash)...]
                if let total = Int64(totalStr.trimmingCharacters(in: .whitespaces)),
                   total > 0, total < 400_000 {
                    return nil
                }
            }
            return data.isEmpty ? nil : finalURL
        } catch {
            return nil
        }
    }

    /// 用已启用的音源依次尝试解析歌曲播放地址。返回第一个「验证可播」者。
    /// 关键：音源返回的 URL 可能是无效网页/反爬地址（测试只看 scheme 会假阳性），
    /// 必须先验证再采用，否则 AVPlayer 加载失败就跳过整首歌。
    func resolve(track: Track, quality: String = "128k") async -> LXResolvedURL? {
        let diag = PlaybackDiagnostics.shared
        let now = Date()
        // 清掉过期的失败记录
        failedKeys = failedKeys.filter { now.timeIntervalSince($0.value) < failureCooldown }
        let keys = enabledKeys
        diag.log("音源", "播放解析启用音源 \(keys.count) 个: \(keys.joined(separator: ",")) 黑名单 \(failedKeys.count) 个")
        for key in keys {
            // 冷却中的音源直接跳过，避免每首歌重复试错（幻音/长青等假 URL 音源）
            if let failedAt = failedKeys[key], now.timeIntervalSince(failedAt) < failureCooldown {
                diag.log("音源", "⊘ \(key) 在失败冷却中，跳过")
                continue
            }
            guard let meta = sources.first(where: { $0.key == key }) else { continue }
            let start = Date()
            await engine.loadScript(meta.rawScript, key: key)
            try? await Task.sleep(for: .milliseconds(120))
            // 每个音源整体 2 秒超时（引擎内部实现）
            let result = try? await engine.resolve(musicInfo: track.lxMusicInfo, quality: quality, timeout: 2)
            let elapsed = Date().timeIntervalSince(start)
            guard let result else {
                failedKeys[key] = Date()
                diag.log("音源", "✗ \(meta.name) key=\(key) 耗时\(String(format:"%.1f",elapsed))s 未返回URL（加入冷却）")
                continue
            }
            // 验证 URL 真是音频，并用解析出的最终地址替换（JSON API 端点需解析）
            if let finalURL = await verifyAudioURL(result.url) {
                failedKeys.removeValue(forKey: key)  // 成功则移出黑名单
                diag.log("音源", "✓ \(meta.name) key=\(key) platform=\(result.sourceName) 耗时\(String(format:"%.1f",elapsed))s host=\(finalURL.host() ?? "?") 验证通过")
                return LXResolvedURL(url: finalURL, sourceName: result.sourceName, sourceLabel: meta.name)
            } else {
                failedKeys[key] = Date()
                diag.log("音源", "✗ \(meta.name) key=\(key) 返回URL验证失败 host=\(result.url.host() ?? "?") 加入冷却")
            }
        }
        return nil
    }

    /// 单个音质的测试结果（quality 为官方档位 key，显示用 displayName）。
    struct QualityResult: Identifiable {
        let id = UUID()
        let quality: String
        var displayName: String { AudioQuality(rawValue: quality)?.displayName ?? quality }
        let ok: Bool
        let elapsed: TimeInterval
    }

    /// 音源可用性测试结果。
    struct TestResult: Identifiable {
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

    /// 测试完成后应用结果：按"成功优先、延迟从低到高"重排启用顺序；
    /// 完全不通的音源自动取消启用。返回被禁用的音源名列表。
    @discardableResult
    func applyTestResults(_ results: [TestResult]) -> [String] {
        failedKeys.removeAll()  // 测试结果刷新后重置冷却
        let okByKey = Dictionary(uniqueKeysWithValues: results.map { ($0.key, $0) })
        // 只用《晴天》一首做探针，某首失败不等于音源不可用（很多音源靠歌名匹配）。
        // 因此不再自动停用失败音源，只把它们排到后面，由用户自己决定。
        let disabled: [String] = []
        // 成功且快的排前面，失败的排后面
        enabledKeys.sort { a, b in
            let ra = okByKey[a], rb = okByKey[b]
            switch (ra?.ok, rb?.ok) {
            case (true, true): return ra!.elapsed < rb!.elapsed
            case (true, false): return true
            case (false, true): return false
            default: return a < b
            }
        }
        // sources 也按同一顺序排，UI 顺序 = 播放顺序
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

    /// 对单个音源做实测：加载脚本 -> 逐音质解析样例歌 -> 记录耗时/结果。
    /// - Parameters:
    ///   - timeout: 单档音质的解析超时秒数（用户可调 1~15）。
    ///   - qualities: 要测试的官方音质档位 key 列表（用户可只选一档）。
    func testSource(_ key: String, timeout: TimeInterval = 3,
                    qualities: [String]? = nil) async -> TestResult {
        let testQualities = qualities ?? Self.testQualities
        guard let meta = sources.first(where: { $0.key == key }) else {
            return TestResult(key: key, name: key, ok: false, elapsed: 0,
                              platform: nil, message: "未找到音源")
        }
        // 测试探针：与真实播放完全相同的数字 id musicInfo。
        // 本地 node 实测（probe.js）：数字 id 在 suyin/fish 等音源能正常取到直链，
        // 而先 search 反而会命中「晴天 (Live)」等错误版本导致 musicUrl 失败。
        // 因此策略为：先用数字 id 遍历所有平台（= 播放行为）；全失败才用 search 兜底。
        let sample: [String: Any] = [
            "id": "1295216600", "songId": "1295216600", "songid": "1295216600",
            "name": "晴天", "songname": "晴天",
            "singer": "周杰伦", "artist": "周杰伦",
            "duration": 269000,
        ]
        let keyword = "晴天"
        let start = Date()
        let diag = PlaybackDiagnostics.shared
        diag.log("测试", "开始测试音源 \(meta.name) key=\(key)")
        await engine.loadScript(meta.rawScript, key: key)
        // 异步 inited 的音源轮询等平台上报（最多 300ms）。
        for _ in 0..<6 where engine.availableSources().isEmpty {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let platforms = engine.availableSources()
        let platformCount = platforms.count
        diag.log("测试", "\(meta.name) 上报平台 \(platformCount) 个")

        // 只做一次 search 兜底：数字 id 全平台失败时才用，避免每次都搜到 Live 版。
        var searchInfoByPlatform: [String: [String: Any]] = [:]

        var qualityResults: [QualityResult] = []
        var firstOK: LXResolvedURL?
        // 用官方五档逐档测；每档映射成 lx 音质值，显示用官方中文名。
        for q in testQualities {
            let qStart = Date()
            let lxQ = Self.lxQuality(for: q)
            var hit: LXResolvedURL?
            var lastDiag = ""
            // 整体 deadline：用户设的 timeout 是「这一档的总预算」，不是每个平台的预算。
            // 之前每平台各吃 timeout 导致串行累加（5平台×5s=25s），实际远超设定值。
            let deadline = qStart.addingTimeInterval(timeout)
            func remaining() -> TimeInterval { max(0, deadline.timeIntervalSinceNow) }

            // 第一轮：数字 id（与真实播放一致）
            for platform in platforms where remaining() > 0.3 {
                let budget = min(timeout, remaining())
                if let result = await engine.resolveForPlatform(platform, musicInfo: sample,
                                                                 quality: lxQ, timeout: budget),
                   let finalURL = await verifyAudioURL(result.url) {
                    hit = LXResolvedURL(url: finalURL, sourceName: result.sourceName, sourceLabel: meta.name)
                    break
                }
                lastDiag = engine.diagnostic()
            }
            // 第二轮兜底：仅当数字 id 全失败且音源支持 search，才用 search 的 musicInfo
            if hit == nil {
                for platform in platforms where engine.supportsSearch(platform: platform) && remaining() > 0.3 {
                    if searchInfoByPlatform[platform] == nil {
                        let songs = await engine.search(platform: platform, keyword: keyword,
                                                        timeout: min(3, remaining()))
                        if let first = songs.first { searchInfoByPlatform[platform] = first }
                    }
                    guard let info = searchInfoByPlatform[platform], remaining() > 0.3 else { continue }
                    if let result = await engine.resolveForPlatform(platform, musicInfo: info,
                                                                     quality: lxQ, timeout: min(timeout, remaining())),
                       let finalURL = await verifyAudioURL(result.url) {
                        hit = LXResolvedURL(url: finalURL, sourceName: result.sourceName, sourceLabel: meta.name)
                        break
                    }
                    lastDiag = engine.diagnostic()
                }
            }
            let e = Date().timeIntervalSince(qStart)
            if let result = hit {
                qualityResults.append(QualityResult(quality: q, ok: true, elapsed: e))
                diag.log("测试", "\(meta.name) \(q)(\(lxQ)) ✓ \(String(format:"%.1f",e))s platform=\(result.sourceName) host=\(result.url.host() ?? "?")")
                if firstOK == nil { firstOK = result }
            } else {
                qualityResults.append(QualityResult(quality: q, ok: false, elapsed: e))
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
        } else {
            let diag = engine.diagnostic()
            message = diag.isEmpty
                ? "全部音质解析失败（上报平台 \(platformCount) 个）"
                : diag
        }
        let result = TestResult(key: key,
                                name: meta.name.isEmpty ? key : meta.name,
                                ok: ok,
                                elapsed: Date().timeIntervalSince(start),
                                platform: firstOK?.sourceName,
                                message: message,
                                qualityResults: qualityResults)
        // 立即缓存到管理器，设置页列表可实时显示延迟与音质。
        Task { @MainActor in self.testCache[key] = result }
        return result
    }

    ///  dlopen 后各音源 support 的 quality 名称可能不同，这里统一映射 kumone 音质到 LX 音质。
    static func lxQuality(for audioQuality: String) -> String {
        switch audioQuality.lowercased() {
        case "hires", "hr", "flac24bit": return "flac24bit"
        case "lossless", "sq", "flac": return "flac"
        // 官方五档与 lx 音质对齐：标准→128k，较高/极高→320k。
        // 极高与较高同为 320k（多数音源最高就 320k），无损/Hi-Res 用 flac。
        case "standard", "128k": return "128k"
        case "higher", "high", "exhigh", "h", "320k": return "320k"
        default: return "320k"
        }
    }
}
