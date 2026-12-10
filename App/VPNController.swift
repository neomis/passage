import Foundation
import AppKit
import ServiceManagement
import LocalAuthentication
import os

/// Reconnect decisions, in Console / `log show --predicate 'subsystem == "io.github.neomis.passage"'`.
private let log = Logger(subsystem: "io.github.neomis.passage", category: "reconnect")

/// Talks to the privileged helper over its Unix socket.
enum HelperClient {
    static let socketPath = "/var/run/passage.sock"
    static let expectedVersion = "9"

    struct Failure: Error { let message: String }

    static var socketExists: Bool { FileManager.default.fileExists(atPath: socketPath) }

    /// Sends a request and returns the final "ok:" text. Calls `progress` for "info:" lines.
    static func send(_ request: String, timeout: Int = 90,
                     progress: @escaping @Sendable (String) -> Void = { _ in }) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(message: "socket failed") }
        defer { close(fd) }

        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in path.enumerated() where i < buf.count - 1 { buf[i] = b }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { throw Failure(message: "Can't reach the Passage helper. Is it installed?") }

        let out = Array(request.utf8)
        var off = 0
        while off < out.count {
            let n = out[off...].withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { throw Failure(message: "Lost connection to the helper") }
            off += n
        }

        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        var result: String?
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[..<nl], as: UTF8.self)
                buffer.removeSubrange(...nl)
                if line.hasPrefix("info: ") { progress(String(line.dropFirst(6))) }
                else if line.hasPrefix("ok: ") { result = String(line.dropFirst(4)) }
                else if line.hasPrefix("error: ") { throw Failure(message: String(line.dropFirst(7))) }
            }
        }
        guard let r = result else { throw Failure(message: "The helper stopped without answering (timed out?)") }
        return r
    }
}

@MainActor
final class VPNController: ObservableObject {
    enum State: Equatable {
        case disconnected
        case connecting
        case disconnecting
        case connected(id: String, ip: String, since: Date)
    }

    enum HelperState: Equatable { case checking, notInstalled, outdated, ready }

    @Published var state: State = .disconnected
    @Published var helper: HelperState = .checking
    @Published var progress = ""
    @Published var lastError: String?
    @Published var now = Date()
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var requireTouchID = UserDefaults.standard.bool(forKey: "requireTouchID") {
        didSet { UserDefaults.standard.set(requireTouchID, forKey: "requireTouchID") }
    }

    /// Whether this Mac can do Touch ID (or a paired Apple Watch).
    var biometricsAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Trying to bring back a connection that dropped by itself.
    @Published private(set) var reconnecting = false
    /// The profile being connected, for display.
    @Published private(set) var connectingID: String?
    /// Finds a profile by ID; set by the app.
    var profileLookup: (String) -> Profile? = { _ in nil }

    private var lastConnectedID: String?
    private var attempts = 0
    private var stopRequested = false
    /// From going to sleep until a full wake. Brief background wakes in between are too short to connect in.
    private var asleep = false
    private var nextAttempt = Date.distantPast
    private static let maxAttempts = 20

    private var timer: Timer?
    private var ticks = 0

    init() {
        checkHelper()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.asleep = true; log.info("going to sleep") }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Try again promptly, once Wi-Fi has had a moment to come back.
                self?.asleep = false
                log.info("woke up")
                self?.attempts = 0
                self?.nextAttempt = Date().addingTimeInterval(3)
            }
        }
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        now = Date()
        ticks += 1
        if ticks % 2 == 0 { refreshStatus(); reconnectIfDropped() }
        if ticks % 30 == 0, helper != .ready { checkHelper() }
    }

    var isBusy: Bool { state == .connecting || state == .disconnecting }
    var connectedID: String? { if case .connected(let id, _, _) = state { id } else { nil } }

    // MARK: status

    /// The helper writes a world-readable status file; reading it needs no request.
    func refreshStatus() {
        guard !isBusy else { return }
        guard let text = try? String(contentsOfFile: "/var/run/passage.status", encoding: .utf8) else {
            state = .disconnected; return
        }
        var kv: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { kv[parts[0]] = parts[1] }
        }
        guard let id = kv["id"], let ifname = kv["ifname"], let ip = kv["ip"],
              let since = TimeInterval(kv["since"] ?? ""), Self.interfaceExists(ifname) else {
            state = .disconnected; return
        }
        state = .connected(id: id, ip: ip, since: Date(timeIntervalSince1970: since))
        lastConnectedID = id
        reconnecting = false
        attempts = 0
    }

    private static func interfaceExists(_ name: String) -> Bool {
        if_nametoindex(name) != 0
    }

    func checkHelper() {
        guard HelperClient.socketExists else { helper = .notInstalled; return }
        Task.detached {
            let v = try? HelperClient.send("cmd=version\n\n", timeout: 5)
            await MainActor.run {
                if v == nil { self.helper = .notInstalled }
                else if v == HelperClient.expectedVersion { self.helper = .ready }
                else { self.helper = .outdated }
            }
        }
    }

    // MARK: reconnecting

    /// The connection the helper says dropped by itself. Disconnecting clears this.
    private static func droppedID() -> String? {
        guard let text = try? String(contentsOfFile: "/var/run/passage.dropped", encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("id=") { return String(line.dropFirst(3)) }
        return nil
    }

    private func reconnectIfDropped() {
        guard state == .disconnected, let id = lastConnectedID else { return }
        guard Self.droppedID() == id else { reconnecting = false; return }
        guard let profile = profileLookup(id) else { stopReconnecting(); return }
        if requireTouchID || profile.askPasswordEachTime {
            log.info("dropped; needs Touch ID or a password, waiting for the user")
            stopReconnecting("\(profile.name) dropped. Click Connect to reconnect.")
            return
        }
        reconnecting = true
        guard helper == .ready, !asleep, Date() >= nextAttempt else { return }
        attempts += 1
        log.info("reconnect attempt \(self.attempts)")
        nextAttempt = Date().addingTimeInterval(min(60, 5 * pow(2, Double(min(attempts, 5) - 1))))
        lastError = nil
        send(profile, password: "")   // the helper uses the saved secrets
    }

    /// The Stop button. An attempt already under way is undone when it finishes.
    func cancelReconnect() {
        log.info("reconnect stopped by the user")
        stopRequested = state == .connecting
        stopReconnecting()
    }

    private func stopReconnecting(_ message: String? = nil) {
        reconnecting = false
        lastConnectedID = nil
        attempts = 0
        lastError = message
    }

    // MARK: connect / disconnect

    func connect(_ profile: Profile) {
        stopReconnecting()
        if let first = profile.problems.first { lastError = first; return }
        guard helper == .ready else { lastError = "Install the helper first"; return }
        guard requireTouchID else { startConnect(profile); return }

        // Touch ID, falling back to the Mac password if Touch ID isn't available.
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "connect to \(profile.name)") { ok, _ in
            Task { @MainActor in
                if ok { self.startConnect(profile) }
            }
        }
    }

    private func startConnect(_ profile: Profile) {

        // Saved secrets stay with the helper; the app only sends a password you type now.
        let saved = Secrets.status(profile)
        var password = ""
        if profile.askPasswordEachTime || !saved.password {
            guard let p = Self.askPassword(for: profile) else { return }
            password = p
        }
        if profile.ipsecEnabled && !saved.psk {
            lastError = "Add the IPsec pre-shared key in Settings"; return
        }

        send(profile, password: password)
    }

    private func send(_ profile: Profile, password: String) {
        state = .connecting
        connectingID = profile.id
        progress = "Starting…"
        let request = profile.helperRequest(password: password, psk: "")
        Task.detached {
            do {
                _ = try HelperClient.send(request) { line in
                    Task { @MainActor in self.progress = line }
                }
                await MainActor.run { self.finish(nil) }
            } catch let e as HelperClient.Failure {
                await MainActor.run { self.finish(e.message) }
            } catch {
                await MainActor.run { self.finish(error.localizedDescription) }
            }
        }
    }

    func disconnect() {
        stopReconnecting()
        state = .disconnecting
        progress = ""
        Task.detached {
            do {
                _ = try HelperClient.send("cmd=down\n\n", timeout: 30)
                await MainActor.run { self.finish(nil) }
            } catch let e as HelperClient.Failure {
                await MainActor.run { self.finish(e.message) }
            } catch {
                await MainActor.run { self.finish(error.localizedDescription) }
            }
        }
    }

    private func finish(_ error: String?) {
        state = .disconnected
        progress = ""
        lastError = error
        // Before refreshStatus, which clears `reconnecting` once connected.
        if reconnecting { log.info("reconnect result: \(error ?? "connected", privacy: .public)") }
        refreshStatus()
        if stopRequested {
            stopRequested = false
            lastError = nil
            if connectedID != nil { disconnect() }
            return
        }
        guard reconnecting, let error else { return }
        // Still offline: keep waiting, however long it takes.
        if error.contains("no network connection") || error.contains("could not resolve") {
            attempts = max(0, attempts - 1)
            nextAttempt = Date().addingTimeInterval(10)
            lastError = nil
            return
        }
        // Retrying can't fix these, and repeated wrong logins could lock the account.
        if error.contains("rejected") || error.contains("No saved") || attempts >= Self.maxAttempts {
            stopReconnecting("Couldn't reconnect: \(error)")
        } else {
            lastError = nil
        }
    }

    private static func askPassword(for p: Profile) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Password for \(p.name)"
        alert.informativeText = "Enter the VPN password for \(p.username)."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }

    // MARK: helper install

    /// Runs a bundled script as root via the standard macOS administrator prompt.
    private func runAsAdmin(_ script: String, args: String, prompt: String) {
        guard let path = Bundle.main.path(forResource: script, ofType: nil) else {
            lastError = "\(script) missing from app bundle"; return
        }
        let shell = "/bin/bash '\(path.replacingOccurrences(of: "'", with: "'\\''"))' \(args)"
        let apple = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with prompt \"\(prompt)\" with administrator privileges"
        helper = .checking
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", apple]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            try? p.run()
            p.waitUntilExit()
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            await MainActor.run {
                if p.terminationStatus != 0 && !msg.contains("User canceled") && !msg.contains("-128") {
                    self.lastError = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.checkHelper()
            }
        }
    }

    func installHelper() {
        runAsAdmin("install-helper.sh", args: String(getuid()),
                   prompt: "Passage needs to install a helper to manage VPN connections.")
    }

    func uninstallHelper() {
        runAsAdmin("uninstall-helper.sh", args: "",
                   prompt: "Passage wants to remove its helper.")
    }

    // MARK: misc

    func openLogs() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/var/log/passage"))
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Couldn't change login item: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
