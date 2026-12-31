import SwiftUI
import AppKit
import Combine

struct Feature: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let description: String
    let group: String?
    let enabled: Bool

    init(id: String, name: String, description: String, group: String? = nil, enabled: Bool) {
        self.id = id
        self.name = name
        self.description = description
        self.group = group
        self.enabled = enabled
    }

    var groupKey: String { (group ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
}

final class Model: ObservableObject {
    @Published var features: [Feature] = []
    @Published var agentRunning = false
    @Published var trusted = false
    @Published var note: String = ""

    private let fm = FileManager.default
    let configDir: URL
    private var startingAgent = false
    private var lastStartAttempt = Date.distantPast
    private var spawnedAgent: Process?

    init() {
        configDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".config/toolbox", isDirectory: true)
        refresh()
    }

    func refresh() {
        loadRegistry()
        loadStatus()
        if !agentRunning { ensureAgentRunning() }
    }

    // 面板打开时若发现后台宿主不在运行，自动把它拉起来（Process 启动后独立于面板存活）
    private func ensureAgentRunning() {
        guard !startingAgent, Date().timeIntervalSince(lastStartAttempt) > 6 else { return }
        let agentPath = Bundle.main.bundlePath + "/Contents/MacOS/ToolboxAgent"
        guard fm.isExecutableFile(atPath: agentPath) else { return }
        startingAgent = true
        lastStartAttempt = Date()
        let logPath = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Toolbox.log").path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: agentPath)
            if !FileManager.default.fileExists(atPath: logPath) {
                FileManager.default.createFile(atPath: logPath, contents: nil)
            }
            if let fh = FileHandle(forWritingAtPath: logPath) {
                fh.seekToEndOfFile()
                proc.standardOutput = fh
                proc.standardError = fh
            }
            proc.terminationHandler = { _ in }
            do {
                try proc.run()
                DispatchQueue.main.async { self?.spawnedAgent = proc }
            } catch {
                // 启动失败，等下一次定时刷新再试
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self?.startingAgent = false
            }
        }
    }

    private func loadRegistry() {
        let url = configDir.appendingPathComponent("registry.json")
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Feature].self, from: data) else { return }
        if list != features { features = list }
    }

    private func loadStatus() {
        let url = configDir.appendingPathComponent("status.json")
        var running = false
        var ok = false
        if let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let pid = obj["pid"] as? Int32 {
            running = kill(pid, 0) == 0
            ok = (obj["trusted"] as? Bool ?? false) && (obj["ready"] as? Bool ?? false)
        }
        if running != agentRunning { agentRunning = running }
        if ok != trusted { trusted = ok }
    }

    func setEnabled(_ id: String, _ on: Bool) {
        let url = configDir.appendingPathComponent("features.json")
        var dict: [String: Bool] = [:]
        if let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Bool] {
            dict = obj
        }
        let target = features.first { $0.id == id }
        let key = target?.groupKey ?? ""
        var autoOff: [String] = []
        if on, !key.isEmpty {
            for f in features where f.id != id && f.groupKey == key && f.enabled {
                dict[f.id] = false
                autoOff.append(f.name)
            }
        }
        dict[id] = on
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        features = features.map { f in
            var en = f.id == id ? on : f.enabled
            if on, !key.isEmpty, f.id != id, f.groupKey == key { en = false }
            return Feature(id: f.id, name: f.name, description: f.description, group: f.group, enabled: en)
        }
        DistributedNotificationCenter.default().post(name: Notification.Name("local.toolbox.configChanged"), object: nil)
        if autoOff.isEmpty {
            note = "已保存，后台服务正在重载脚本…"
        } else {
            note = "已自动关闭同组的「\(autoOff.joined(separator: "、"))」"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.refresh()
            self?.note = ""
        }
    }

    func openScriptsFolder() {
        NSWorkspace.shared.open(configDir.appendingPathComponent("scripts"))
    }

    func openConfigFolder() {
        NSWorkspace.shared.open(configDir)
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if model.features.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("尚未发现功能脚本")
                        .font(.headline)
                    Text("把 .js 文件放进脚本目录，后台服务会自动注册到面板。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.features.enumerated()), id: \.element.id) { idx, f in
                            FeatureRow(feature: f) { on in
                                model.setEnabled(f.id, on)
                            }
                            if idx < model.features.count - 1 { Divider().padding(.leading, 16) }
                        }
                    }
                }
            }
            Divider()
            footer
        }
        .frame(width: 540, height: 480)
        .onReceive(timer) { _ in model.refresh() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            if let img = NSApp.applicationIconImage {
                Image(nsImage: img)
                    .resizable()
                    .frame(width: 34, height: 34)
            } else {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Toolbox 功能面板")
                    .font(.title3.weight(.semibold))
                Text("一个后台进程，共享权限；功能以脚本形式即插即用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
        }
        .padding(16)
    }

    private var statusBadge: some View {
        let color: Color
        let text: String
        if !model.agentRunning {
            color = .red; text = "后台服务未运行"
        } else if !model.trusted {
            color = .orange; text = "等待辅助功能授权"
        } else {
            color = .green; text = "后台服务运行中"
        }
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if !model.note.isEmpty {
                Text(model.note).font(.caption).foregroundStyle(.secondary)
            } else if !model.agentRunning {
                Text("后台服务未能自动启动，请重新打开 Toolbox 或重新登录。").font(.caption).foregroundStyle(.orange)
            } else if !model.trusted {
                Text("请到 系统设置 → 隐私与安全性 → 辅助功能 打开 Toolbox。").font(.caption).foregroundStyle(.orange)
            } else {
                Text("共 \(model.features.count) 项功能，\(model.features.filter { $0.enabled }.count) 项已开启")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("脚本目录") { model.openScriptsFolder() }
            Button("配置目录") { model.openConfigFolder() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

struct FeatureRow: View {
    let feature: Feature
    let onChange: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(feature.name)
                    .font(.body.weight(.medium))
                Text(feature.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(feature.id)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                    if !feature.groupKey.isEmpty {
                        Text("互斥组 · 单选")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
            }
            Spacer(minLength: 12)
            Toggle("", isOn: Binding(get: { feature.enabled }, set: { onChange($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

@main
struct ToolboxPanelApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup("Toolbox 功能面板") {
            ContentView(model: model)
        }
        .windowResizability(.contentSize)
    }
}
