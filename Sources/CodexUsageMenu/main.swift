import AppKit
import Foundation

struct UsageSnapshot: Codable {
    let fetchedAt: Date
    let response: GetAccountRateLimitsResponse

    var codexLimit: RateLimitSnapshot {
        response.rateLimitsByLimitId?["codex"] ?? response.rateLimits
    }

    var constrainedUsedPercent: Double? {
        let windows = [codexLimit.primary?.usedPercent, codexLimit.secondary?.usedPercent].compactMap { $0 }
        return windows.max()
    }

    var remainingPercent: Int? {
        guard let used = constrainedUsedPercent else {
            return nil
        }

        return max(0, min(100, Int((100 - used).rounded())))
    }
}

struct GetAccountRateLimitsResponse: Codable {
    let rateLimits: RateLimitSnapshot
    let rateLimitsByLimitId: [String: RateLimitSnapshot]?
}

struct RateLimitSnapshot: Codable {
    let limitId: String?
    let limitName: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: CreditsSnapshot?
    let planType: String?
    let rateLimitReachedType: String?
}

struct RateLimitWindow: Codable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Int?
}

struct CreditsSnapshot: Codable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
}

enum CodexUsageError: LocalizedError {
    case launchFailed(String)
    case timedOut
    case rpcError(String)
    case missingResult(String)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let details):
            return "Could not start Codex app-server. \(details)"
        case .timedOut:
            return "Timed out while reading Codex usage."
        case .rpcError(let message):
            return message
        case .missingResult(let details):
            return "Codex did not return usage data. \(details)"
        }
    }
}

final class UsageCache {
    private let cacheURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("CodexUsageMenu", isDirectory: true)

        cacheURL = directory.appendingPathComponent("cache.json")

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func load() -> UsageSnapshot? {
        guard let data = try? Data(contentsOf: cacheURL) else {
            return nil
        }

        return try? decoder.decode(UsageSnapshot.self, from: data)
    }

    func save(_ snapshot: UsageSnapshot) {
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let data = try encoder.encode(snapshot)
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            NSLog("Could not save Codex usage cache: \(error.localizedDescription)")
        }
    }
}

final class CodexRateLimitFetcher {
    func fetch(timeout: TimeInterval = 20) throws -> UsageSnapshot {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        let queue = DispatchQueue(label: "CodexUsageMenu.Fetcher")
        let semaphore = DispatchSemaphore(value: 0)

        var outputBuffer = ""
        var stderrBuffer = ""
        var result: Result<GetAccountRateLimitsResponse, Error>?
        var didSignal = false

        func finish(_ newResult: Result<GetAccountRateLimitsResponse, Error>) {
            queue.async {
                guard !didSignal else {
                    return
                }

                didSignal = true
                result = newResult
                semaphore.signal()
            }
        }

        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else {
                return
            }

            queue.async {
                outputBuffer += chunk

                while let newline = outputBuffer.firstIndex(of: "\n") {
                    let line = String(outputBuffer[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
                    outputBuffer.removeSubrange(...newline)

                    guard !line.isEmpty else {
                        continue
                    }

                    do {
                        if let decoded = try Self.decodeRateLimitResponse(from: line) {
                            finish(.success(decoded))
                        }
                    } catch {
                        finish(.failure(error))
                    }
                }
            }
        }

        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else {
                return
            }

            queue.async {
                stderrBuffer += chunk
            }
        }

        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "\(codexCommand()) app-server --listen stdio://"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { process in
            queue.async {
                guard !didSignal else {
                    return
                }

                didSignal = true
                result = .failure(CodexUsageError.launchFailed(stderrBuffer.trimmingCharacters(in: .whitespacesAndNewlines)))
                semaphore.signal()
            }
        }

        do {
            try process.run()
        } catch {
            throw CodexUsageError.launchFailed(error.localizedDescription)
        }

        let requests = [
            #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-usage-menu","title":"Codex Usage Menu","version":"0.1.0"},"capabilities":{"experimentalApi":true,"requestAttestation":false,"optOutNotificationMethods":[]}}}"#,
            #"{"id":2,"method":"account/rateLimits/read"}"#
        ].joined(separator: "\n") + "\n"

        stdin.fileHandleForWriting.write(Data(requests.utf8))

        let waitResult = semaphore.wait(timeout: .now() + timeout)

        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        try? stdin.fileHandleForWriting.close()

        if process.isRunning {
            process.terminate()
        }

        if waitResult == .timedOut {
            throw CodexUsageError.timedOut
        }

        switch result {
        case .success(let response):
            return UsageSnapshot(fetchedAt: Date(), response: response)
        case .failure(let error):
            throw error
        case .none:
            throw CodexUsageError.missingResult(stderrBuffer.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func decodeRateLimitResponse(from line: String) throws -> GetAccountRateLimitsResponse? {
        guard
            let data = line.data(using: .utf8),
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = (object["id"] as? NSNumber)?.intValue,
            id == 2
        else {
            return nil
        }

        if let error = object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Codex returned an unknown JSON-RPC error."
            throw CodexUsageError.rpcError(message)
        }

        guard let resultObject = object["result"] else {
            throw CodexUsageError.missingResult(line)
        }

        let resultData = try JSONSerialization.data(withJSONObject: resultObject)
        return try JSONDecoder().decode(GetAccountRateLimitsResponse.self, from: resultData)
    }

    private func codexCommand() -> String {
        let candidates = [
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ]

        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return shellQuote(path)
        }

        return "codex"
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

final class UsageBarView: NSView {
    private let usedPercent: Double
    private let fillColor: NSColor

    init(usedPercent: Double, fillColor: NSColor) {
        self.usedPercent = max(0, min(100, usedPercent))
        self.fillColor = fillColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        let trackRect = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - 8) / 2))
        NSColor.separatorColor.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: 4, yRadius: 4).fill()

        let fillWidth = trackRect.width * (usedPercent / 100)
        guard fillWidth > 0 else {
            return
        }

        let fillRect = NSRect(x: trackRect.minX, y: trackRect.minY, width: fillWidth, height: trackRect.height)
        fillColor.setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: 4, yRadius: 4).fill()
    }
}

final class UsageMenuPanelView: NSView {
    private let contentWidth: CGFloat = 304

    init(snapshot: UsageSnapshot?, isRefreshing: Bool, lastError: String?, dateFormatter: DateFormatter) {
        let height: CGFloat
        if snapshot == nil {
            height = lastError == nil ? 154 : 214
        } else {
            height = lastError == nil ? 344 : 404
        }

        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: height))
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16)
        ])

        if let snapshot {
            stack.addArrangedSubview(makeHeader(snapshot: snapshot, isRefreshing: isRefreshing))
            stack.addArrangedSubview(makeMiniStats(snapshot: snapshot))
            stack.addArrangedSubview(makeWindowRow(
                title: "Short window",
                window: snapshot.codexLimit.primary,
                fillColor: .systemGreen,
                dateFormatter: dateFormatter
            ))
            stack.addArrangedSubview(makeWindowRow(
                title: "Long window",
                window: snapshot.codexLimit.secondary,
                fillColor: .systemBlue,
                dateFormatter: dateFormatter
            ))
            stack.addArrangedSubview(makeUpdatedRow(snapshot: snapshot, dateFormatter: dateFormatter))
        } else {
            stack.addArrangedSubview(makeEmptyState(isRefreshing: isRefreshing))
        }

        if let lastError {
            stack.addArrangedSubview(makeErrorBox(lastError))
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func makeHeader(snapshot: UsageSnapshot, isRefreshing: Bool) -> NSView {
        let card = roundedContainer(color: NSColor.controlAccentColor.withAlphaComponent(0.12), radius: 12)
        card.heightAnchor.constraint(equalToConstant: 104).isActive = true

        let title = label("CODEX USAGE", size: 10, weight: .semibold, color: .secondaryLabelColor)
        title.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)

        let remaining = label(snapshot.remainingPercent.map { "\($0)%" } ?? "--", size: 38, weight: .bold, color: .labelColor)
        remaining.font = NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .bold)

        let caption = label("remaining", size: 13, weight: .regular, color: .secondaryLabelColor)
        let status = pill(isRefreshing ? "Refreshing" : statusText(for: snapshot), color: isRefreshing ? .systemOrange : statusColor(for: snapshot))

        card.addSubview(title)
        card.addSubview(remaining)
        card.addSubview(caption)
        card.addSubview(status)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),

            remaining.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            remaining.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),

            caption.leadingAnchor.constraint(equalTo: remaining.trailingAnchor, constant: 8),
            caption.firstBaselineAnchor.constraint(equalTo: remaining.firstBaselineAnchor),

            status.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            status.topAnchor.constraint(equalTo: card.topAnchor, constant: 14)
        ])

        return fixedWidth(card)
    }

    private func makeMiniStats(snapshot: UsageSnapshot) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.distribution = .fillEqually
        row.translatesAutoresizingMaskIntoConstraints = false

        row.addArrangedSubview(statBox(title: "Plan", value: displayPlan(snapshot.codexLimit.planType)))
        row.addArrangedSubview(statBox(title: "Credits", value: creditsValue(snapshot.codexLimit.credits)))

        return fixedWidth(row)
    }

    private func makeWindowRow(title: String, window: RateLimitWindow?, fillColor: NSColor, dateFormatter: DateFormatter) -> NSView {
        let box = roundedContainer(color: NSColor.controlBackgroundColor, radius: 10)
        box.heightAnchor.constraint(equalToConstant: 72).isActive = true

        let titleLabel = label(title, size: 12, weight: .semibold, color: .labelColor)
        let percentLabel = label(window.map { "\(Int($0.usedPercent.rounded()))% used" } ?? "--", size: 12, weight: .semibold, color: .secondaryLabelColor)
        percentLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

        let bar = UsageBarView(usedPercent: window?.usedPercent ?? 0, fillColor: fillColor)
        let reset = label(resetText(for: window, dateFormatter: dateFormatter), size: 11, weight: .regular, color: .tertiaryLabelColor)

        box.addSubview(titleLabel)
        box.addSubview(percentLabel)
        box.addSubview(bar)
        box.addSubview(reset)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            titleLabel.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),

            percentLabel.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            percentLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),

            bar.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            bar.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 11),
            bar.heightAnchor.constraint(equalToConstant: 8),

            reset.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            reset.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            reset.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8)
        ])

        return fixedWidth(box)
    }

    private func makeUpdatedRow(snapshot: UsageSnapshot, dateFormatter: DateFormatter) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = NSColor.systemGreen.cgColor

        let updated = label("Updated \(dateFormatter.string(from: snapshot.fetchedAt))", size: 11, weight: .regular, color: .secondaryLabelColor)

        row.addArrangedSubview(dot)
        row.addArrangedSubview(updated)

        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])

        return fixedWidth(row)
    }

    private func makeEmptyState(isRefreshing: Bool) -> NSView {
        let box = roundedContainer(color: NSColor.controlBackgroundColor, radius: 12)
        box.heightAnchor.constraint(equalToConstant: 122).isActive = true

        let title = label(isRefreshing ? "Reading Codex usage" : "No usage data yet", size: 18, weight: .semibold, color: .labelColor)
        let detail = label(isRefreshing ? "This usually takes a few seconds." : "Use Refresh to read your local Codex rate limits.", size: 12, weight: .regular, color: .secondaryLabelColor)
        detail.lineBreakMode = .byWordWrapping

        box.addSubview(title)
        box.addSubview(detail)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            title.topAnchor.constraint(equalTo: box.topAnchor, constant: 24),

            detail.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8)
        ])

        return fixedWidth(box)
    }

    private func makeErrorBox(_ message: String) -> NSView {
        let box = roundedContainer(color: NSColor.systemRed.withAlphaComponent(0.12), radius: 10)
        box.heightAnchor.constraint(equalToConstant: 48).isActive = true

        let error = label(message, size: 11, weight: .regular, color: .labelColor)
        error.lineBreakMode = .byTruncatingTail
        box.addSubview(error)

        NSLayoutConstraint.activate([
            error.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            error.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            error.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])

        return fixedWidth(box)
    }

    private func statBox(title: String, value: String) -> NSView {
        let box = roundedContainer(color: NSColor.controlBackgroundColor, radius: 10)
        box.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let titleLabel = label(title, size: 10, weight: .medium, color: .secondaryLabelColor)
        let valueLabel = label(value, size: 14, weight: .semibold, color: .labelColor)
        valueLabel.lineBreakMode = .byTruncatingTail

        box.addSubview(titleLabel)
        box.addSubview(valueLabel)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            titleLabel.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),

            valueLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            valueLabel.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            valueLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4)
        ])

        return box
    }

    private func fixedWidth(_ view: NSView) -> NSView {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        return view
    }

    private func roundedContainer(color: NSColor, radius: CGFloat) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        view.layer?.cornerRadius = radius
        return view
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private func pill(_ text: String, color: NSColor) -> NSView {
        let box = roundedContainer(color: color.withAlphaComponent(0.16), radius: 9)
        let textLabel = label(text, size: 11, weight: .semibold, color: color)

        box.addSubview(textLabel)

        NSLayoutConstraint.activate([
            textLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            textLabel.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            textLabel.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.heightAnchor.constraint(equalToConstant: 20)
        ])

        return box
    }

    private func statusText(for snapshot: UsageSnapshot) -> String {
        if snapshot.codexLimit.rateLimitReachedType != nil {
            return "Limited"
        }

        guard let remaining = snapshot.remainingPercent else {
            return "Ready"
        }

        if remaining < 20 {
            return "Low"
        }

        return "Ready"
    }

    private func statusColor(for snapshot: UsageSnapshot) -> NSColor {
        if snapshot.codexLimit.rateLimitReachedType != nil {
            return .systemRed
        }

        guard let remaining = snapshot.remainingPercent else {
            return .systemBlue
        }

        if remaining < 20 {
            return .systemOrange
        }

        return .systemGreen
    }

    private func resetText(for window: RateLimitWindow?, dateFormatter: DateFormatter) -> String {
        guard let reset = window?.resetsAt else {
            return "Reset time unavailable"
        }

        let date = Date(timeIntervalSince1970: TimeInterval(reset))
        return "Resets \(dateFormatter.string(from: date))"
    }

    private func creditsValue(_ credits: CreditsSnapshot?) -> String {
        guard let credits else {
            return "--"
        }

        if credits.unlimited {
            return "Unlimited"
        }

        return credits.balance ?? "0"
    }

    private func displayPlan(_ plan: String?) -> String {
        guard let plan else {
            return "--"
        }

        return plan
            .split(separator: "_")
            .map { $0.capitalized }
            .joined(separator: " ")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var snapshot: UsageSnapshot?
    private var isRefreshing = false
    private var lastError: String?

    private let cache = UsageCache()
    private let fetcher = CodexRateLimitFetcher()
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        statusItem.button?.image = NSImage(systemSymbolName: "bolt.circle.fill", accessibilityDescription: "Codex usage")
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.imagePosition = .imageLeading

        snapshot = cache.load()
        renderMenu()
        refresh()
    }

    @objc private func refreshFromMenu() {
        refresh()
    }

    @objc private func openCodex() {
        if let url = URL(string: "https://chatgpt.com/codex") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func refresh() {
        guard !isRefreshing else {
            return
        }

        isRefreshing = true
        lastError = nil
        renderMenu()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                return
            }

            let result = Result {
                try self.fetcher.fetch()
            }

            DispatchQueue.main.async {
                self.isRefreshing = false

                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    self.cache.save(snapshot)
                    self.lastError = nil
                case .failure(let error):
                    self.lastError = error.localizedDescription
                }

                self.renderMenu()
            }
        }
    }

    private func renderMenu() {
        statusItem.button?.title = statusTitle()

        let menu = NSMenu()
        let panelItem = NSMenuItem()
        panelItem.view = UsageMenuPanelView(
            snapshot: snapshot,
            isRefreshing: isRefreshing,
            lastError: lastError,
            dateFormatter: dateFormatter
        )
        menu.addItem(panelItem)

        menu.addItem(NSMenuItem.separator())

        let refreshItem = NSMenuItem(title: isRefreshing ? "Refreshing..." : "Refresh", action: #selector(refreshFromMenu), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.isEnabled = !isRefreshing
        refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
        refreshItem.image?.isTemplate = true
        menu.addItem(refreshItem)

        let openItem = NSMenuItem(title: "Open Codex", action: #selector(openCodex), keyEquivalent: "")
        openItem.target = self
        openItem.image = NSImage(systemSymbolName: "safari", accessibilityDescription: "Open Codex")
        openItem.image?.isTemplate = true
        menu.addItem(openItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: "Quit")
        quitItem.image?.isTemplate = true
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func statusTitle() -> String {
        if isRefreshing, snapshot == nil {
            return "Codex ..."
        }

        guard let snapshot, let remaining = snapshot.remainingPercent else {
            return "Codex --"
        }

        return "Codex \(remaining)%"
    }
}

if CommandLine.arguments.contains("--print-once") {
    do {
        let snapshot = try CodexRateLimitFetcher().fetch()
        let remaining = snapshot.remainingPercent.map { "\($0)%" } ?? "--"
        print("Codex remaining: \(remaining)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
