import AppKit
import Foundation

/// Self-updater backed by GitHub Releases (same scheme as HideUtil, IVOL Bar and VideoLog).
/// - Checks `releases/latest` silently on launch, once every 24 hours, and on demand from the menu.
/// - Displays an "Обновление AU05" window with release notes of every newer version.
/// - "Обновить и перезапустить": downloads the release zip, unpacks, verifies bundle ID & version,
///   runs `beforeExit()`, and launches a detached swap script
///   that replaces the `.app` bundle in place and relaunches it.
@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    static let appName = "AU05"
    static let repo = "oiv-an/AU05"
    static let assetSuffix = "-macOS-arm64.zip"

    struct Release {
        let version: String
        let tag: String
        let notes: String
        let assetURL: URL
        let pageURL: URL
    }

    enum UpdateError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let lastCheckKey = "UpdaterLastCheck"
    private static let skippedKey = "UpdaterSkippedVersion"
    private static let announcedKey = "UpdaterAnnouncedVersion"

    /// Called right before exiting for the swap (e.g. release the vendor SDK).
    var beforeExit: () -> Void = {}
    /// Called whenever `available` changes so the menu item can show "Обновить до x.y.z…".
    var onChange: () -> Void = {}
    var log: (String) -> Void = { _ in }

    private(set) var available: Release? { didSet { onChange() } }
    private(set) var checking = false
    private var timer: Timer?
    private var window: UpdateWindowController?

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    func openAvailable() {
        if let r = available {
            showWindow(for: r)
        } else {
            check(userInitiated: true)
        }
    }

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkSilently()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.checkIfDue()
        }
        let t = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func checkSilently() {
        Task {
            if let r = try? await Self.fetchLatest() {
                available = Self.isNewer(r.version, than: Self.currentVersion) ? r : nil
            }
        }
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard Date().timeIntervalSince1970 - last >= Self.checkInterval else { return }
        check(userInitiated: false)
    }

    func check(userInitiated: Bool) {
        guard !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let release = try await Self.fetchLatest()
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                guard Self.isNewer(release.version, than: Self.currentVersion) else {
                    available = nil
                    if userInitiated { showUpToDate() }
                    return
                }
                available = release
                let d = UserDefaults.standard
                if userInitiated {
                    showWindow(for: release)
                } else if d.string(forKey: Self.skippedKey) != release.version,
                    d.string(forKey: Self.announcedKey) != release.version
                {
                    d.set(release.version, forKey: Self.announcedKey)
                    showWindow(for: release)
                }
            } catch {
                log("Updater: \(error.localizedDescription)")
                if userInitiated { showError(error) }
            }
        }
    }

    private static func request(_ url: String) -> URLRequest {
        var r = URLRequest(url: URL(string: url)!)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("\(appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        r.timeoutInterval = 20
        return r
    }

    static func fetchLatest() async throws -> Release {
        let (data, response) = try await URLSession.shared.data(
            for: request("https://api.github.com/repos/\(repo)/releases/latest"))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw UpdateError.message(
                code == 404
                    ? "Репозиторий или релизы \(repo) на GitHub ещё не опубликованы"
                    : "GitHub ответил кодом \(code)")
        }
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
            let assets = json["assets"] as? [[String: Any]]
        else {
            throw UpdateError.message("Не удалось разобрать ответ GitHub")
        }
        let asset = assets.first {
            guard let name = $0["name"] as? String else { return false }
            return name.hasSuffix(assetSuffix) || name.hasSuffix("-macOS-universal.zip")
        }
        guard
            let s = asset?["browser_download_url"] as? String,
            let assetURL = URL(string: s)
        else {
            throw UpdateError.message("В релизе \(tag) нет ZIP-архива для автообновления")
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let latestNotes = json["body"] as? String ?? ""
        let notes = (try? await changesSince(currentVersion)) ?? latestNotes
        return Release(
            version: version,
            tag: tag,
            notes: notes.isEmpty ? latestNotes : notes,
            assetURL: assetURL,
            pageURL: page)
    }

    /// Release notes of every published release newer than `installed`, newest first.
    static func changesSince(_ installed: String) async throws -> String {
        let (data, response) = try await URLSession.shared.data(
            for: request("https://api.github.com/repos/\(repo)/releases?per_page=100"))
        guard
            (response as? HTTPURLResponse)?.statusCode == 200,
            let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return ""
        }
        let items: [(String, String)] = list.compactMap { r in
            guard
                r["draft"] as? Bool != true,
                r["prerelease"] as? Bool != true,
                let tag = r["tag_name"] as? String
            else {
                return nil
            }
            let v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(v, than: installed) else { return nil }
            return (
                v, (r["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        .sorted { isNewer($0.0, than: $1.0) }
        guard !items.isEmpty else { return "" }
        let header =
            items.count > 1
            ? "Изменения с вашей версии \(installed) (\(items.count) обновлений):\n\n" : ""
        return header
            + items.map { "## \($0.0)\n\n\($0.1.isEmpty ? "—" : $0.1)" }.joined(separator: "\n\n")
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(separator: ".").map { part in
                let digits = part.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
        }
        let x = parts(a)
        let y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: - Install

    func install(_ release: Release, progress: @escaping (String) -> Void) async throws {
        let target = Bundle.main.bundleURL
        guard target.pathExtension == "app" else {
            throw UpdateError.message("Запущено не из .app")
        }
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError.message("Нет прав на запись в \(parent.path)")
        }
        progress("Скачивание \(release.version)…")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(Self.appName)Update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let (downloaded, response) = try await URLSession.shared.download(from: release.assetURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.message("Скачивание не удалось")
        }
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: downloaded, to: zip)
        progress("Распаковка…")
        let unpacked = work.appendingPathComponent("unpacked")
        try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: unpacked.path)) ?? []
        guard let appFile = apps.first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError.message("В архиве нет приложения .app")
        }
        let newApp = unpacked.appendingPathComponent(appFile)
        guard
            let info = NSDictionary(
                contentsOf: newApp.appendingPathComponent("Contents/Info.plist")),
            info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
            info["CFBundleShortVersionString"] as? String == release.version
        else {
            throw UpdateError.message("Архив не прошёл проверку идентификатора или версии")
        }
        try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
        _ = try? Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])
        progress("Перезапуск…")
        log("Updater: installing \(release.version) -> \(target.path)")
        try Self.launchSwapScript(newApp: newApp, target: target, work: work)
        beforeExit()
        exit(0)
    }

    private static func launchSwapScript(newApp: URL, target: URL, work: URL) throws {
        let script = """
            #!/bin/sh
            PID=\(ProcessInfo.processInfo.processIdentifier)
            NEW=\(q(newApp.path))
            DEST=\(q(target.path))
            WORK=\(q(work.path))
            i=0
            while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.2; i=$((i+1)); done
            kill -9 "$PID" 2>/dev/null
            rm -rf "$DEST.old"
            if mv "$DEST" "$DEST.old" && /usr/bin/ditto "$NEW" "$DEST"; then
              rm -rf "$DEST.old"
            else
              rm -rf "$DEST"; mv "$DEST.old" "$DEST"
            fi
            /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
            /usr/bin/open "$DEST"
            rm -rf "$WORK"
            """
        let url = work.appendingPathComponent("swap.sh")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try run("/bin/sh", ["-c", "nohup /bin/sh \(q(url.path)) >/dev/null 2>&1 &"])
    }

    private static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError.message("\(tool) завершился с кодом \(p.terminationStatus)")
        }
        return p.terminationStatus
    }

    // MARK: - UI

    private func showWindow(for release: Release) {
        if window == nil { window = UpdateWindowController() }
        window?.present(
            release: release,
            current: Self.currentVersion,
            onInstall: { [weak self] in self?.startInstall(release) },
            onSkip: { [weak self] in
                UserDefaults.standard.set(release.version, forKey: Self.skippedKey)
                self?.window?.close()
            },
            onLater: { [weak self] in self?.window?.close() })
    }

    private func startInstall(_ release: Release) {
        window?.setBusy(true, status: "Подготовка…")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.install(release) { [weak self] s in
                    self?.window?.setBusy(true, status: s)
                }
            } catch {
                self.window?.setBusy(false, status: "Ошибка: " + error.localizedDescription)
            }
        }
    }

    private func showUpToDate() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Установлена последняя версия"
        a.informativeText = "\(Self.appName) \(Self.currentVersion)"
        a.runModal()
    }

    private func showError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Не удалось проверить обновления"
        a.informativeText = error.localizedDescription
        a.alertStyle = .warning
        a.runModal()
    }
}

@MainActor
final class UpdateWindowController: NSWindowController {
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let notesView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let installButton = NSButton(
        title: "Обновить и перезапустить", target: nil, action: nil)
    private let laterButton = NSButton(title: "Позже", target: nil, action: nil)
    private let skipButton = NSButton(title: "Пропустить версию", target: nil, action: nil)
    private var onInstall: (() -> Void)?
    private var onSkip: (() -> Void)?
    private var onLater: (() -> Void)?

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = "Обновление \(Updater.appName)"
        window.isReleasedWhenClosed = false
        window.level = .floating
        super.init(window: window)
        build(in: window.contentView!)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func build(in content: NSView) {
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.frame = NSRect(x: 20, y: 412, width: 520, height: 26)
        content.addSubview(titleLabel)

        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.frame = NSRect(x: 20, y: 390, width: 520, height: 18)
        content.addSubview(subtitleLabel)

        let whatsNew = NSTextField(labelWithString: "Что нового:")
        whatsNew.font = .systemFont(ofSize: 13, weight: .medium)
        whatsNew.frame = NSRect(x: 20, y: 362, width: 520, height: 18)
        content.addSubview(whatsNew)

        let scroll = NSScrollView(frame: NSRect(x: 20, y: 80, width: 520, height: 276))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        notesView.isEditable = false
        notesView.textContainerInset = NSSize(width: 8, height: 8)
        notesView.autoresizingMask = [.width]
        notesView.frame = NSRect(origin: .zero, size: scroll.contentSize)
        scroll.documentView = notesView
        content.addSubview(scroll)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 20, y: 52, width: 16, height: 16)
        content.addSubview(spinner)

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.frame = NSRect(x: 42, y: 51, width: 498, height: 18)
        content.addSubview(statusLabel)

        for (b, x, w, sel) in [
            (skipButton, 14.0, 170.0, #selector(skipTapped)),
            (laterButton, 254.0, 90.0, #selector(laterTapped)),
            (installButton, 346.0, 200.0, #selector(installTapped)),
        ] {
            b.frame = NSRect(x: x, y: 12, width: w, height: 32)
            b.bezelStyle = .rounded
            b.target = self
            b.action = sel
            content.addSubview(b)
        }
        installButton.keyEquivalent = "\r"
    }

    func present(
        release: Updater.Release,
        current: String,
        onInstall: @escaping () -> Void,
        onSkip: @escaping () -> Void,
        onLater: @escaping () -> Void
    ) {
        self.onInstall = onInstall
        self.onSkip = onSkip
        self.onLater = onLater
        titleLabel.stringValue = "Доступна новая версия \(Updater.appName) \(release.version)"
        subtitleLabel.stringValue = "У вас установлена версия \(current)."
        notesView.textStorage?.setAttributedString(Self.render(release.notes))
        setBusy(false, status: "")
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func setBusy(_ busy: Bool, status: String) {
        statusLabel.stringValue = status
        installButton.isEnabled = !busy
        laterButton.isEnabled = !busy
        skipButton.isEnabled = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private static func render(_ markdown: String) -> NSAttributedString {
        let body = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: 13)
        for rawLine in markdown.components(separatedBy: .newlines) {
            var line = rawLine
            var font = baseFont
            if let m = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                line.removeSubrange(m)
                font = .systemFont(ofSize: 14, weight: .semibold)
            } else if let m = line.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) {
                line.replaceSubrange(m, with: "•  ")
            }
            let rendered =
                (try? AttributedString(
                    markdown: line,
                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                .map { NSMutableAttributedString($0) } ?? NSMutableAttributedString(string: line)
            let range = NSRange(location: 0, length: rendered.length)
            rendered.addAttribute(.font, value: font, range: range)
            rendered.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
            body.append(rendered)
            body.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
        }
        return body
    }

    @objc private func installTapped() { onInstall?() }
    @objc private func laterTapped() { onLater?() }
    @objc private func skipTapped() { onSkip?() }
}
