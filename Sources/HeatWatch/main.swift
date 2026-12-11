import AppKit
import Foundation
import UserNotifications

struct ProcessSample {
    let pid: Int
    let ppid: Int
    let cpu: Double
    let memory: Double
    let command: String

    var executableName: String {
        URL(fileURLWithPath: command).lastPathComponent
    }

    var isSuggestd: Bool {
        executableName == "suggestd"
    }

    var displayName: String {
        let nsCommand = command as NSString
        let base = nsCommand.lastPathComponent
        if let range = command.range(of: #"/Applications/([^/]+)\.app/"#, options: .regularExpression) {
            let matched = String(command[range])
            let app = matched
                .replacingOccurrences(of: "/Applications/", with: "")
                .replacingOccurrences(of: ".app/", with: "")
            if app != base {
                return "\(app) - \(base)"
            }
        }
        return base
    }
}

struct AlertEvent: Codable {
    let date: Date
    let pid: Int
    let displayName: String
    let command: String
    let cpu: Double
    let peakCPU: Double
    let reason: String
    let action: String?
}

struct TrackRecord {
    let pid: Int
    let command: String
    var firstHigh: Date?
    var firstMid: Date?
    var lastNotify: Date?
    var peakCPU: Double
}

final class AppSettings {
    private let defaults = UserDefaults.standard

    var highCPU: Double {
        get { value("highCPU", fallback: 80) }
        set { defaults.set(newValue, forKey: "highCPU") }
    }

    var highSeconds: TimeInterval {
        get { value("highSeconds", fallback: 300) }
        set { defaults.set(newValue, forKey: "highSeconds") }
    }

    var midCPU: Double {
        get { value("midCPU", fallback: 50) }
        set { defaults.set(newValue, forKey: "midCPU") }
    }

    var midSeconds: TimeInterval {
        get { value("midSeconds", fallback: 600) }
        set { defaults.set(newValue, forKey: "midSeconds") }
    }

    var sampleInterval: TimeInterval {
        get { value("sampleInterval", fallback: 15) }
        set { defaults.set(max(5, newValue), forKey: "sampleInterval") }
    }

    var notifyCooldown: TimeInterval {
        get { value("notifyCooldown", fallback: 900) }
        set { defaults.set(max(60, newValue), forKey: "notifyCooldown") }
    }

    var ignoreText: String {
        get { defaults.string(forKey: "ignoreText") ?? "" }
        set { defaults.set(newValue, forKey: "ignoreText") }
    }

    var autoKillSuggestd: Bool {
        get { defaults.bool(forKey: "autoKillSuggestd") }
        set { defaults.set(newValue, forKey: "autoKillSuggestd") }
    }

    var ignorePatterns: [String] {
        ignoreText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func value(_ key: String, fallback: Double) -> Double {
        if defaults.object(forKey: key) == nil {
            return fallback
        }
        return defaults.double(forKey: key)
    }
}

enum ProcessSampler {
    static func sample() -> [ProcessSample] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,ppid=,pcpu=,pmem=,comm="]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        // 经 launchd 启动的 GUI app 可能继承 C locale（LANG 为空），此时 ps 会把
        // comm 字段里的中文高位字节转义成 M-x / M^X 形式，导致中文名乱码。
        // 显式为子进程注入 UTF-8 locale，保证 ps 输出原始 UTF-8 字节。
        var environment = ProcessInfo.processInfo.environment
        environment["LANG"] = "en_US.UTF-8"
        environment["LC_ALL"] = "en_US.UTF-8"
        task.environment = environment

        do {
            try task.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else {
            return []
        }

        return output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard parts.count == 5,
                  let pid = Int(parts[0]),
                  let ppid = Int(parts[1]),
                  let cpu = Double(parts[2]),
                  let memory = Double(parts[3]) else {
                return nil
            }
            let command = decodeMetaEscapedIfNeeded(String(parts[4]))
            return ProcessSample(pid: pid, ppid: ppid, cpu: cpu, memory: memory, command: command)
        }
    }

    // 兜底：极少数情况下 ps 仍输出 cat -v 式 meta 转义（M-x / M^X），这里按逆规则
    // 还原成高位字节再按 UTF-8 解码；还原不出合法 UTF-8 时返回原串。
    private static func decodeMetaEscapedIfNeeded(_ string: String) -> String {
        guard string.contains("M-") || string.contains("M^") else { return string }

        var bytes: [UInt8] = []
        var i = string.startIndex
        while i < string.endIndex {
            let ch = string[i]
            let next = string.index(after: i)
            if ch == "M", next < string.endIndex, string[next] == "-" || string[next] == "^" {
                let mark = string[next]
                let x = string.index(after: next)
                if x < string.endIndex, let code = string[x].asciiValue {
                    let byte: UInt8 = mark == "^" ? (0x80 | (code & 0x1F)) : (0x80 | code)
                    bytes.append(byte)
                    i = string.index(after: x)
                    continue
                }
            }

            if let code = ch.asciiValue {
                bytes.append(code)
            } else {
                bytes.append(contentsOf: ch.utf8)
            }
            i = next
        }

        return String(data: Data(bytes), encoding: .utf8) ?? string
    }
}

enum ProcessTerminator {
    static func terminateSuggestd(_ sample: ProcessSample) -> String {
        guard sample.isSuggestd else {
            return "未执行：目标不是 suggestd"
        }

        // Re-check the PID immediately before signalling it so a reused PID cannot be terminated accidentally.
        guard let current = ProcessSampler.sample().first(where: { $0.pid == sample.pid }) else {
            return "未执行：suggestd 已退出"
        }
        guard current.isSuggestd else {
            return "未执行：PID \(sample.pid) 当前已不是 suggestd"
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/kill")
        task.arguments = ["-TERM", String(sample.pid)]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
                ? "已发送 SIGTERM"
                : "终止失败（kill 退出码 \(task.terminationStatus)）"
        } catch {
            return "终止失败：无法执行 kill"
        }
    }
}

final class EventStore {
    private let fileURL: URL
    private(set) var events: [AlertEvent] = []

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/HeatWatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("events.json")
        load()
    }

    func add(_ event: AlertEvent) {
        events.insert(event, at: 0)
        events = Array(events.prefix(100))
        save()
    }

    func clear() {
        events.removeAll()
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else {
            return
        }
        events = (try? JSONDecoder().decode([AlertEvent].self, from: data)) ?? []
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(events) else {
            return
        }
        try? data.write(to: fileURL, options: .atomic)
    }
}

@MainActor
final class MonitorController {
    let settings = AppSettings()
    let eventStore = EventStore()
    var onChange: (() -> Void)?

    private(set) var topSamples: [ProcessSample] = []
    private var records: [String: TrackRecord] = [:]
    private var timer: Timer?
    private var isPaused = false

    var paused: Bool {
        isPaused
    }

    func start() {
        requestNotificationPermission()
        reschedule()
        tick()
    }

    func togglePaused() {
        isPaused.toggle()
        onChange?()
    }

    func reschedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: settings.sampleInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func tick() {
        guard !isPaused else {
            return
        }

        let now = Date()
        let samples = ProcessSampler.sample()
            .filter { !isIgnored($0) && $0.pid != ProcessInfo.processInfo.processIdentifier }
        topSamples = Array(samples.sorted { $0.cpu > $1.cpu }.prefix(12))

        var nextRecords: [String: TrackRecord] = [:]
        for sample in samples where sample.cpu >= min(settings.midCPU, settings.highCPU) {
            let key = "\(sample.pid):\(sample.command)"
            var record = records[key] ?? TrackRecord(
                pid: sample.pid,
                command: sample.command,
                firstHigh: nil,
                firstMid: nil,
                lastNotify: nil,
                peakCPU: sample.cpu
            )

            record.peakCPU = max(record.peakCPU, sample.cpu)
            record.firstHigh = sample.cpu >= settings.highCPU ? (record.firstHigh ?? now) : nil
            record.firstMid = sample.cpu >= settings.midCPU ? (record.firstMid ?? now) : nil

            let highElapsed = record.firstHigh.map { now.timeIntervalSince($0) } ?? 0
            let midElapsed = record.firstMid.map { now.timeIntervalSince($0) } ?? 0
            let reason: String?
            if highElapsed >= settings.highSeconds {
                reason = "CPU >= \(Int(settings.highCPU))% 持续 \(formatMinutes(highElapsed))"
            } else if midElapsed >= settings.midSeconds {
                reason = "CPU >= \(Int(settings.midCPU))% 持续 \(formatMinutes(midElapsed))"
            } else {
                reason = nil
            }

            if let reason, shouldNotify(record.lastNotify, now: now) {
                sendAlert(sample: sample, record: record, reason: reason)
                record.lastNotify = now
            }
            nextRecords[key] = record
        }

        records = nextRecords
        onChange?()
    }

    func sendTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = "HeatWatch 测试通知"
        content.body = "通知链路正常。"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "heatwatch-test-\(UUID().uuidString)",
            content: content,
            trigger: nil
        ))
    }

    private func isIgnored(_ sample: ProcessSample) -> Bool {
        let haystack = "\(sample.displayName)\n\(sample.command)".lowercased()
        return settings.ignorePatterns.contains { haystack.contains($0.lowercased()) }
    }

    private func shouldNotify(_ lastNotify: Date?, now: Date) -> Bool {
        guard let lastNotify else {
            return true
        }
        return now.timeIntervalSince(lastNotify) >= settings.notifyCooldown
    }

    private func sendAlert(sample: ProcessSample, record: TrackRecord, reason: String) {
        let action: String?
        if settings.autoKillSuggestd && sample.isSuggestd {
            action = ProcessTerminator.terminateSuggestd(sample)
        } else {
            action = nil
        }

        let event = AlertEvent(
            date: Date(),
            pid: sample.pid,
            displayName: sample.displayName,
            command: sample.command,
            cpu: sample.cpu,
            peakCPU: record.peakCPU,
            reason: reason,
            action: action
        )
        eventStore.add(event)

        let content = UNMutableNotificationContent()
        content.title = "高资源占用：\(sample.displayName)"
        content.subtitle = "PID \(sample.pid)"
        let actionText = action.map { " 自动处理：\($0)。" } ?? ""
        content.body = "\(reason)。当前 \(formatCPU(sample.cpu))，峰值 \(formatCPU(record.peakCPU))。\(actionText)"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "heatwatch-\(sample.pid)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

final class LoginAgentController {
    private let label = "com.tanghuaizhe.HeatWatch"

    var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    func setEnabled(_ enabled: Bool) {
        enabled ? install() : remove()
    }

    private func install() {
        guard let executable = executablePathForCurrentApp() else {
            return
        }

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            "StandardOutPath": FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/HeatWatch.launchd.log").path,
            "StandardErrorPath": FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/HeatWatch.launchd.log").path
        ]

        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else {
            return
        }

        try? FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: plistURL, options: .atomic)
        _ = runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
        _ = runLaunchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
    }

    private func remove() {
        _ = runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
        try? FileManager.default.removeItem(at: plistURL)
    }

    private func executablePathForCurrentApp() -> String? {
        let bundlePath = Bundle.main.bundlePath
        if bundlePath.hasSuffix(".app") {
            return URL(fileURLWithPath: bundlePath)
                .appendingPathComponent("Contents/MacOS/HeatWatch").path
        }
        return Bundle.main.executablePath
    }

    private func runLaunchctl(_ args: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }
}

@MainActor
final class PreferencesWindowController: NSWindowController {
    private let monitor: MonitorController
    private let highCPUField = NSTextField()
    private let highMinutesField = NSTextField()
    private let midCPUField = NSTextField()
    private let midMinutesField = NSTextField()
    private let intervalField = NSTextField()
    private let cooldownMinutesField = NSTextField()
    private let ignoreTextView = NSTextView()
    private let autoKillSuggestdButton = NSButton(
        checkboxWithTitle: "报警时自动终止 suggestd",
        target: nil,
        action: nil
    )

    init(monitor: MonitorController) {
        self.monitor = monitor
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "HeatWatch 设置"
        window.center()
        super.init(window: window)
        buildUI()
        loadValues()
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func buildUI() {
        guard let contentView = window?.contentView else {
            return
        }

        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            root.topAnchor.constraint(equalTo: contentView.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        root.addArrangedSubview(formRow("高强度 CPU 阈值 (%)", highCPUField))
        root.addArrangedSubview(formRow("高强度持续时间 (分钟)", highMinutesField))
        root.addArrangedSubview(formRow("中强度 CPU 阈值 (%)", midCPUField))
        root.addArrangedSubview(formRow("中强度持续时间 (分钟)", midMinutesField))
        root.addArrangedSubview(formRow("采样间隔 (秒)", intervalField))
        root.addArrangedSubview(formRow("重复通知冷却 (分钟)", cooldownMinutesField))
        root.addArrangedSubview(autoKillSuggestdButton)

        let autoKillNote = NSTextField(labelWithString: "仅精确匹配进程名 suggestd；开启后报警时发送 SIGTERM。")
        autoKillNote.textColor = .secondaryLabelColor
        root.addArrangedSubview(autoKillNote)

        let ignoreLabel = NSTextField(labelWithString: "忽略列表，每行一个进程名或路径片段")
        root.addArrangedSubview(ignoreLabel)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = ignoreTextView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 120).isActive = true
        root.addArrangedSubview(scroll)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 10
        let save = NSButton(title: "保存", target: self, action: #selector(saveTapped))
        save.keyEquivalent = "\r"
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
        buttons.addArrangedSubview(NSView())
        buttons.addArrangedSubview(cancel)
        buttons.addArrangedSubview(save)
        root.addArrangedSubview(buttons)
    }

    private func formRow(_ title: String, _ field: NSTextField) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 180).isActive = true
        field.widthAnchor.constraint(equalToConstant: 120).isActive = true
        row.addArrangedSubview(label)
        row.addArrangedSubview(field)
        row.addArrangedSubview(NSView())
        return row
    }

    private func loadValues() {
        let settings = monitor.settings
        highCPUField.stringValue = clean(settings.highCPU)
        highMinutesField.stringValue = clean(settings.highSeconds / 60)
        midCPUField.stringValue = clean(settings.midCPU)
        midMinutesField.stringValue = clean(settings.midSeconds / 60)
        intervalField.stringValue = clean(settings.sampleInterval)
        cooldownMinutesField.stringValue = clean(settings.notifyCooldown / 60)
        ignoreTextView.string = settings.ignoreText
        autoKillSuggestdButton.state = settings.autoKillSuggestd ? .on : .off
    }

    @objc private func saveTapped() {
        let settings = monitor.settings
        settings.highCPU = highCPUField.doubleValue
        settings.highSeconds = highMinutesField.doubleValue * 60
        settings.midCPU = midCPUField.doubleValue
        settings.midSeconds = midMinutesField.doubleValue * 60
        settings.sampleInterval = intervalField.doubleValue
        settings.notifyCooldown = cooldownMinutesField.doubleValue * 60
        settings.ignoreText = ignoreTextView.string
        settings.autoKillSuggestd = autoKillSuggestdButton.state == .on
        monitor.reschedule()
        monitor.tick()
        close()
    }

    @objc private func cancelTapped() {
        close()
    }

    private func clean(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}

@MainActor
final class HistoryWindowController: NSWindowController {
    init(events: [AlertEvent]) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "HeatWatch 报警历史"
        window.center()
        super.init(window: window)
        buildUI(events: events)
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func buildUI(events: [AlertEvent]) {
        let textView = NSTextView()
        textView.isEditable = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = events.isEmpty ? "暂无报警历史。" : events.map(formatEvent).joined(separator: "\n\n")

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = textView
        window?.contentView = scroll
    }

    private func formatEvent(_ event: AlertEvent) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return """
        \(formatter.string(from: event.date))  \(event.displayName)
        PID \(event.pid)  当前 \(formatCPU(event.cpu))  峰值 \(formatCPU(event.peakCPU))
        \(event.reason)\(event.action.map { "\n自动处理：\($0)" } ?? "")
        \(event.command)
        """
    }
}

@MainActor
final class DashboardWindowController: NSWindowController {
    private let monitor: MonitorController
    private let textView = NSTextView()

    init(monitor: MonitorController) {
        self.monitor = monitor
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "HeatWatch"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI()
        refresh()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func refresh() {
        textView.string = [
            statusSection(),
            topProcessSection(),
            alertSection()
        ].joined(separator: "\n\n")
    }

    private func buildUI() {
        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "HeatWatch")
        title.font = NSFont.systemFont(ofSize: 24, weight: .semibold)

        let subtitle = NSTextField(labelWithString: "持续监控长时间高 CPU 占用；默认只提醒，可单独开启 suggestd 自动终止。")
        subtitle.textColor = .secondaryLabelColor

        textView.isEditable = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 10)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = textView

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let refresh = NSButton(title: "立即刷新", target: self, action: #selector(refreshTapped))
        let settings = NSButton(title: "设置", target: self, action: #selector(settingsTapped))
        let history = NSButton(title: "历史", target: self, action: #selector(historyTapped))
        buttons.addArrangedSubview(refresh)
        buttons.addArrangedSubview(settings)
        buttons.addArrangedSubview(history)
        buttons.addArrangedSubview(NSView())

        root.addArrangedSubview(title)
        root.addArrangedSubview(subtitle)
        root.addArrangedSubview(scroll)
        root.addArrangedSubview(buttons)

        window?.contentView?.addSubview(root)
        if let contentView = window?.contentView {
            NSLayoutConstraint.activate([
                root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                root.topAnchor.constraint(equalTo: contentView.topAnchor),
                root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
                scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 320)
            ])
        }
    }

    private func statusSection() -> String {
        let settings = monitor.settings
        return """
        状态
        监控状态: \(monitor.paused ? "已暂停" : "运行中")
        规则: CPU >= \(Int(settings.highCPU))% 持续 \(formatMinutes(settings.highSeconds))；CPU >= \(Int(settings.midCPU))% 持续 \(formatMinutes(settings.midSeconds))
        采样间隔: \(Int(settings.sampleInterval)) 秒
        重复通知冷却: \(formatMinutes(settings.notifyCooldown))
        suggestd 自动终止: \(settings.autoKillSuggestd ? "已开启" : "已关闭")
        """
    }

    private func topProcessSection() -> String {
        let rows = monitor.topSamples.prefix(12).map { sample in
            String(format: "%6.1f%%  %5.1f%% mem  PID %-7d %@",
                   sample.cpu,
                   sample.memory,
                   sample.pid,
                   sample.displayName)
        }
        return "当前 Top 进程\n" + (rows.isEmpty ? "暂无采样数据" : rows.joined(separator: "\n"))
    }

    private func alertSection() -> String {
        let rows = monitor.eventStore.events.prefix(8).map { event in
            let action = event.action.map { "\n  自动处理：\($0)" } ?? ""
            return "\(shortDate(event.date))  PID \(event.pid)  \(formatCPU(event.cpu))  \(event.displayName)\n  \(event.reason)\(action)"
        }
        return "最近报警\n" + (rows.isEmpty ? "暂无报警" : rows.joined(separator: "\n"))
    }

    @objc private func refreshTapped() {
        monitor.tick()
        refresh()
    }

    @objc private func settingsTapped() {
        NSApp.sendAction(#selector(AppDelegate.showPreferences), to: nil, from: self)
    }

    @objc private func historyTapped() {
        NSApp.sendAction(#selector(AppDelegate.showHistory), to: nil, from: self)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor = MonitorController()
    private let loginAgent = LoginAgentController()
    private var dashboardWindow: DashboardWindowController?
    private var preferencesWindow: PreferencesWindowController?
    private var historyWindow: HistoryWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        configureApplicationMenu()
        configureStatusItem()
        monitor.onChange = { [weak self] in
            self?.rebuildMenu()
            self?.dashboardWindow?.refresh()
        }
        monitor.start()
        rebuildMenu()
        showDashboard()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    private func configureApplicationMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let dashboardItem = NSMenuItem(title: "打开仪表盘", action: #selector(showDashboard), keyEquivalent: "o")
        dashboardItem.target = self
        appMenu.addItem(dashboardItem)
        let preferencesItem = NSMenuItem(title: "设置...", action: #selector(showPreferences), keyEquivalent: ",")
        preferencesItem.target = self
        appMenu.addItem(preferencesItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "隐藏 HeatWatch", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(NSMenuItem(title: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"))
        appMenu.items.last?.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(NSMenuItem(title: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出 HeatWatch", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "查看")
        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        viewMenu.addItem(refreshItem)
        let historyItem = NSMenuItem(title: "报警历史...", action: #selector(showHistory), keyEquivalent: "")
        historyItem.target = self
        viewMenu.addItem(historyItem)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(NSMenuItem(title: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else {
            return
        }
        button.image = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: "HeatWatch")
        button.image?.isTemplate = true
        button.title = " HeatWatch"
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        let topTitle = monitor.paused ? "HeatWatch 已暂停" : "HeatWatch 正在监控"
        let titleItem = NSMenuItem(title: topTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(NSMenuItem.separator())

        let topHeader = NSMenuItem(title: "当前 Top 进程", action: nil, keyEquivalent: "")
        topHeader.isEnabled = false
        menu.addItem(topHeader)
        if monitor.topSamples.isEmpty {
            let item = NSMenuItem(title: "暂无采样数据", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for sample in monitor.topSamples.prefix(8) {
                let title = String(format: "%5.1f%%  %@  PID %d", sample.cpu, sample.displayName, sample.pid)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.toolTip = sample.command
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(NSMenuItem.separator())
        let eventHeader = NSMenuItem(title: "最近报警", action: nil, keyEquivalent: "")
        eventHeader.isEnabled = false
        menu.addItem(eventHeader)
        let events = monitor.eventStore.events.prefix(5)
        if events.isEmpty {
            let item = NSMenuItem(title: "暂无报警", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for event in events {
                let item = NSMenuItem(
                    title: "\(shortTime(event.date))  \(event.displayName)  \(formatCPU(event.cpu))",
                    action: nil,
                    keyEquivalent: ""
                )
                item.toolTip = "\(event.reason)\n\(event.command)"
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "打开仪表盘", action: #selector(showDashboard), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: monitor.paused ? "继续监控" : "暂停监控", action: #selector(togglePaused), keyEquivalent: "p"))
        menu.addItem(NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "测试通知", action: #selector(testNotification), keyEquivalent: "t"))
        menu.addItem(NSMenuItem(title: "设置...", action: #selector(showPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "报警历史...", action: #selector(showHistory), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "清空报警历史", action: #selector(clearHistory), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(
            title: loginAgent.isEnabled ? "关闭登录启动" : "开启登录启动",
            action: #selector(toggleLoginAgent),
            keyEquivalent: ""
        ))
        menu.addItem(NSMenuItem(title: "退出 HeatWatch", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil {
            item.target = self
        }
        statusItem.menu = menu
    }

    @objc private func togglePaused() {
        monitor.togglePaused()
        rebuildMenu()
    }

    @objc private func refreshNow() {
        monitor.tick()
    }

    @objc private func testNotification() {
        monitor.sendTestNotification()
    }

    @objc private func showDashboard() {
        if dashboardWindow == nil {
            dashboardWindow = DashboardWindowController(monitor: monitor)
        }
        dashboardWindow?.refresh()
        dashboardWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showPreferences() {
        preferencesWindow = PreferencesWindowController(monitor: monitor)
        preferencesWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showHistory() {
        historyWindow = HistoryWindowController(events: monitor.eventStore.events)
        historyWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func clearHistory() {
        monitor.eventStore.clear()
        rebuildMenu()
    }

    @objc private func toggleLoginAgent() {
        loginAgent.setEnabled(!loginAgent.isEnabled)
        rebuildMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

func formatCPU(_ value: Double) -> String {
    String(format: "%.1f%% CPU", value)
}

func formatMinutes(_ seconds: TimeInterval) -> String {
    String(format: "%.1f 分钟", seconds / 60)
}

func shortDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter.string(from: date)
}

if CommandLine.arguments.contains("--sample-once") {
    for sample in ProcessSampler.sample().sorted(by: { $0.cpu > $1.cpu }).prefix(10) {
        print(String(format: "%6d %6.1f%% %5.1f%% %@", sample.pid, sample.cpu, sample.memory, sample.displayName))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
