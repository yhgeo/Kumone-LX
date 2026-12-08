import SwiftUI

// MARK: - LX 自定义音源设置区
//
// 导入 pdone/lx-music-source 等仓库的音源脚本（latest.js 原文或在线 URL），
// 启用后当官方接口拿不到播放地址时用它解析。可对每个音源做可用性实测。

struct LXSourceSettingsSection: View {
    @StateObject private var manager = LXSourceManager.shared
    @State private var showImport = false
    @State private var importText = ""
    @State private var importURL = ""
    @State private var importing = false
    @State private var testingKey: String?
    @State private var testResults: [LXSourceManager.TestResult] = []
    @State private var showTestResult = false
    @State private var isTestingAll = false
    @State private var isImportingAll = false
    @State private var importAllResult: String?
    @State private var showImportAllResult = false
    /// 更新检查与更新执行
    @State private var checkingUpdates = false
    @State private var pendingUpdates: [LXSourceManager.SourceUpdate] = []
    @State private var showUpdates = false
    @State private var updateMessage: String?
    @State private var showUpdateMessage = false
    /// 测试参数：单档超时秒数、测试音质集合（可多选）。
    @AppStorage("lx.testTimeoutV2") private var testTimeout = 12
    @AppStorage("lx.testQualities") private var testQualityRaw = ""
    /// 播放解析预算：每个音源最多等多久、整首歌最多等多久。
    @AppStorage("lx.playTimeoutV2") private var playTimeout = 8
    @AppStorage("lx.totalTimeoutV2") private var totalTimeout = 30
    @AppStorage("lx.skipTrialPlayback") private var skipTrial = false
    private var selectedQualities: [String] {
        let all = AudioQuality.allCases.map(\.rawValue)
        guard !testQualityRaw.isEmpty else { return all }
        let chosen = Set(testQualityRaw.split(separator: ",").map(String.init))
        let filtered = all.filter { chosen.contains($0) }
        return filtered.isEmpty ? all : filtered
    }

    var body: some View {
        Section {
            // 顶部工具条：数量 + 检查更新。放在列表最上面，不用往下翻。
            HStack(spacing: 8) {
                Text("已导入 \(manager.sources.count) 个 · 启用 \(manager.enabledKeys.count) 个")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await checkUpdates() }
                } label: {
                    if checkingUpdates {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(checkingUpdates)
            }

            ForEach(manager.orderedSources) { source in
                HStack(spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { manager.enabledKeys.contains(source.key) },
                        set: { manager.setEnabled(source.key, enabled: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name.isEmpty ? source.key : source.name)
                                .font(.system(size: 14, weight: .medium))
                            if !source.author.isEmpty {
                                Text("by \(source.author) · v\(source.version)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            // 有新版：显示 旧版本 → 新版本
                            if let remote = manager.availableUpdates[source.key] {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.orange)
                                    Text("\(source.version.isEmpty ? "?" : source.version) → \(remote)")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.orange)
                                }
                            }
                            // 测试结果：延迟 + 各音质 ✓/✗（直接显示在列表中）
                            if let r = manager.testCache[source.key] {
                                HStack(spacing: 6) {
                                    Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(r.ok ? .green : .red)
                                    Text(String(format: "%.1fs", r.elapsed))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(r.ok ? .green : .secondary)
                                    ForEach(r.qualityResults) { q in
                                        Text("\(q.displayName) \(q.ok ? "✓" : "✗")")
                                            .font(.system(size: 9))
                                            .foregroundStyle(q.ok ? .green : .secondary)
                                    }
                                }
                            }
                        }
                    }
                    // 有新版时给一个一键更新按钮
                    if let update = pendingUpdates.first(where: { $0.key == source.key }) {
                        Button {
                            Task { await applyUpdate(update) }
                        } label: {
                            if manager.updatingKeys.contains(source.key) {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.circle")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                    Button {
                        Task { await test(source.key) }
                    } label: {
                        if testingKey == source.key {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(testingKey != nil)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        manager.removeSource(source.key)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }

            if !manager.sources.isEmpty {
                // 测试参数设置：超时 + 音质多选
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("每档超时").font(.caption)
                        Spacer()
                        Stepper("\(testTimeout) 秒", value: $testTimeout, in: 3...20)
                            .font(.caption)
                    }
                    Text("测试音质").font(.caption)
                    HStack(spacing: 6) {
                        ForEach(AudioQuality.allCases) { q in
                            let isOn = selectedQualities.contains(q.rawValue)
                            Button {
                                toggleQuality(q.rawValue)
                            } label: {
                                Text(q.displayName)
                                    .font(.caption2)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(isOn ? Color.accentColor : Color.secondary.opacity(0.15))
                                    .foregroundStyle(isOn ? .white : .primary)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 4)

                // 播放解析预算：每个音源等多久、整首歌最多等多久。
                // 旧版固定每源 2 秒，脚本一次远程请求就要 2 秒以上，可用音源被大量误杀。
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("播放解析·每源超时").font(.caption)
                        Spacer()
                        Stepper("\(playTimeout) 秒", value: $playTimeout, in: 3...20)
                            .font(.caption)
                    }
                    HStack {
                        Text("整首歌总预算").font(.caption)
                        Spacer()
                        Stepper("\(totalTimeout) 秒", value: $totalTimeout, in: 10...60)
                            .font(.caption)
                    }
                    Toggle(isOn: $skipTrial) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("不播放试听片段").font(.caption)
                            Text("音源全部失败时跳过 VIP 歌，而不是播 30 秒试听")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 4)

                Button {
                    Task { await testAll() }
                } label: {
                    if isTestingAll {
                        ProgressView("测试中…")
                    } else {
                        Label("测试全部音源", systemImage: "checkmark.circle")
                    }
                }
                .disabled(isTestingAll || testingKey != nil)
            }

            Button {
                Task { await importAll() }
            } label: {
                if isImportingAll {
                    ProgressView("正在从 GitHub 批量导入…")
                } else {
                    Label("一键导入全部音源", systemImage: "square.stack.3d.down.forward")
                }
            }
            .disabled(isImportingAll)

            Button {
                showImport = true
            } label: {
                Label("手动导入单个音源", systemImage: "plus.circle")
            }

            if let err = manager.lastError, !err.isEmpty {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            Text("测试走与播放完全相同的解析路径：多首探针（晴天/稻香/起风了）× 脚本上报的全部平台，任一命中即通过。每档受「每档超时」整体约束；结果直接显示在列表，可用且快的排前面。失败不代表该音源对其它歌不可用，故不自动停用。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("LX 自定义音源")
        } footer: {
            Text("播放选源规则：网易云官方拿不到完整地址（VIP/风控/试听）时，按下方列表从上到下逐个尝试 LX 音源。平台顺序固定为酷我→网易云→QQ→酷狗→咪咕；非网易云平台先按「歌名+专辑/歌手」搜索并打分匹配，再取链，避免播到翻唱/Live 版。LX 全失败再用内置解锁源，最后才退回官方试听。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .sheet(isPresented: $showImport) {
            importSheet
        }
        .sheet(isPresented: $showTestResult) {
            testResultSheet
        }
        .sheet(isPresented: $showImportAllResult) {
            importAllResultSheet
        }
        .sheet(isPresented: $showUpdates) {
            updatesSheet
        }
        .sheet(isPresented: $showUpdateMessage) {
            updateMessageSheet
        }
    }

    // MARK: - 音源更新

    private var updatesSheet: some View {
        NavigationStack {
            List {
                if pendingUpdates.isEmpty {
                    Text("全部音源都是最新版本")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                ForEach(pendingUpdates) { update in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(update.name).font(.system(size: 14, weight: .medium))
                            Text("\(update.currentVersion.isEmpty ? "?" : update.currentVersion) → \(update.remoteVersion)")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Button {
                            Task { await applyUpdate(update) }
                        } label: {
                            if manager.updatingKeys.contains(update.key) {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("更新")
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                if !pendingUpdates.isEmpty {
                    Button {
                        Task { await applyAllUpdates() }
                    } label: {
                        Label("全部更新", systemImage: "arrow.down.circle")
                    }
                }
            }
            .navigationTitle("音源更新")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showUpdates = false }
                }
            }
        }
    }

    private var updateMessageSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(updateMessage ?? "").font(.system(size: 14))
                Spacer()
            }
            .padding(20)
            .navigationTitle("更新结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showUpdateMessage = false }
                }
            }
        }
    }

    private func checkUpdates() async {
        await MainActor.run { checkingUpdates = true }
        let found = await manager.checkAllUpdates()
        await MainActor.run {
            checkingUpdates = false
            pendingUpdates = found
            showUpdates = true
        }
    }

    private func applyUpdate(_ update: LXSourceManager.SourceUpdate) async {
        let ok = await manager.apply(update)
        await MainActor.run {
            if ok {
                pendingUpdates.removeAll { $0.key == update.key }
                updateMessage = "《\(update.name)》已更新到 \(update.remoteVersion)"
            } else {
                updateMessage = "《\(update.name)》更新失败，请检查网络或脚本来源"
            }
            showUpdateMessage = true
        }
    }

    private func applyAllUpdates() async {
        let result = await manager.updateAll()
        await MainActor.run {
            pendingUpdates.removeAll()
            updateMessage = "更新完成：成功 \(result.ok) 个，失败 \(result.failed) 个"
            showUpdateMessage = true
        }
    }

    private var importAllResultSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(importAllResult ?? "")
                    .font(.system(size: 14))
                Text("已导入的音源可逐个点波形图标测试可用性；不可用的可左滑删除。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(20)
            .navigationTitle("批量导入结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showImportAllResult = false }
                }
            }
        }
    }

    private func importAll() async {
        await MainActor.run { isImportingAll = true }
        let result = await manager.importAllFromGitHub()
        let text = "成功导入 \(result.ok) / \(result.total) 个音源"
            + (result.failures.isEmpty ? "" : "\n失败：\n" + result.failures.prefix(10).joined(separator: "\n"))
        await MainActor.run {
            isImportingAll = false
            importAllResult = text
            showImportAllResult = true
        }
    }

    // MARK: - 测试结果弹窗

    private var testResultSheet: some View {
        NavigationStack {
            List {
                ForEach(testResults.sorted { a, b in
                    if a.ok != b.ok { return a.ok }
                    return a.elapsed < b.elapsed
                }) { r in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(r.ok ? .green : .red)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(r.name).font(.system(size: 14, weight: .medium))
                            Text("\(r.ok ? "可用" : "不可用") · 耗时 \(String(format: "%.1f", r.elapsed))s"
                                 + (r.platform.map { " · 平台 \($0)" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                            Text(r.message)
                                .font(.caption2).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            // 各音质测试结果
                            HStack(spacing: 8) {
                                ForEach(r.qualityResults) { q in
                                    Text("\(q.displayName) \(q.ok ? "✓" : "✗")")
                                        .font(.system(size: 10))
                                        .foregroundStyle(q.ok ? .green : .secondary)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("音源测试结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showTestResult = false }
                }
            }
        }
    }

    /// 切换某个测试音质；空集合视为全选，因此点最后一个时会保留它自己。
    private func toggleQuality(_ raw: String) {
        var current = selectedQualities
        if current.contains(raw) {
            if current.count > 1 { current.removeAll { $0 == raw } }
        } else {
            current.append(raw)
        }
        // 按官方档位顺序存，保证稳定
        testQualityRaw = AudioQuality.allCases.map(\.rawValue)
            .filter { current.contains($0) }.joined(separator: ",")
    }

    private func test(_ key: String) async {
        await MainActor.run { testingKey = key }
        let result = await manager.testSource(key, timeout: TimeInterval(testTimeout),
                                              qualities: selectedQualities)
        await MainActor.run {
            manager.applyTestResults([result])
            testingKey = nil
            testResults = [result]
            showTestResult = true
            
        }
    }

    private func testAll() async {
        await MainActor.run { isTestingAll = true }
        var results: [LXSourceManager.TestResult] = []
        // 全部测试只跑第一档音质：目的是排序与筛掉坏源，五档细测留给单个音源。
        // 17 个音源 × 5 档 × 8 秒 = 11 分钟，没人会等。
        // 用「当前播放音质」测，而不是固定第一档：
        // 音源在不同档位的行为完全不同（酷我 128k 返 410 死链、320k 返 ogg、flac 正常）。
        let quickQualities = [SettingsManager.shared.audioQuality.rawValue]
        // 全部测试给 8 秒上限：19 个音源 × 12 秒要接近 4 分钟，没必要。
        let quickTimeout = min(TimeInterval(testTimeout), 8)
        for source in manager.orderedSources {
            results.append(await manager.testSource(source.key, timeout: quickTimeout,
                                                    qualities: quickQualities))
        }
        await MainActor.run {
            isTestingAll = false
            // 应用结果：成功且快的排前面
            manager.applyTestResults(results)
            testResults = results
            showTestResult = true
        }
    }

    // MARK: - 导入

    private var importSheet: some View {
        NavigationStack {
            Form {
                Section("在线 URL") {
                    TextField("https://.../latest.js", text: $importURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    Button("从 URL 导入") {
                        guard let url = URL(string: importURL.trimmingCharacters(in: .whitespaces)),
                              url.scheme?.hasPrefix("http") == true else {
                            manager.lastError = "请输入有效的 http(s) 地址"
                            return
                        }
                        importing = true
                        Task {
                            let text = await fetchText(url)
                            await importRaw(text, key: suggestedKey(from: url))
                        }
                    }
                    .disabled(importing || importURL.isEmpty)
                }
                Section("粘贴脚本原文") {
                    TextEditor(text: $importText)
                        .frame(minHeight: 160)
                        .font(.system(size: 12, design: .monospaced))
                    Button("导入脚本") {
                        importing = true
                        Task { await importRaw(importText) }
                    }
                    .disabled(importing || importText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if importing {
                    ProgressView("导入中…")
                }
            }
            .navigationTitle("导入 LX 音源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showImport = false }
                }
            }
        }
    }

    private func fetchText(_ url: URL) async -> String {
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        } catch {
            await MainActor.run { manager.lastError = "下载失败：\(error.localizedDescription)" }
            return ""
        }
    }

    private func importRaw(_ raw: String, key: String? = nil) async {
        await manager.importScript(raw, key: key)
        await MainActor.run {
            importing = false
            if manager.lastError == nil {
                importText = ""
                showImport = false
            }
        }
    }

    private func suggestedKey(from url: URL) -> String {
        let last = url.deletingPathExtension().lastPathComponent
        return last.isEmpty ? "source" : last
    }
}
