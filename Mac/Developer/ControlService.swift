import AppKit
import LocalAuthentication
import Observation
import PassCore
import Security
import VaultSpecPassCore

/// The app's end of `vsp`, coding agents and the browser extensions, run by pass-core: it answers
/// `~/.vaultspec/control.sock` and Safari's socket in the App Group container. Only the vsp inside this app's bundle
/// (and our signed Safari extension) may connect; each terminal session is approved with Touch ID (or the Mac
/// password) for 10 minutes. The prompts and the code-signature checks are the app's, here.
@Observable
final class ControlService {
    struct Event: Identifiable {
        let id = UUID()
        let date: Date
        let command: String
        let terminal: String
        let allowed: Bool
    }

    /// An approved terminal session.
    struct Session: Identifiable {
        let id: String
        let terminal: String
        let until: Date
    }

    static let enabledKey = "mac.control.enabled"
    static let displayPath = "~/.vaultspec/control.sock"
    /// Set once the settings, pairings and grants earlier versions kept have moved into the core.
    private static let movedKey = "mac.control.movedToCore"

    private(set) var isRunning = false
    private(set) var error: String?
    private(set) var events: [Event] = []
    private(set) var activeSessions: [Session] = []
    private(set) var vspEnabled = true

    /// What `vsp mcp` may see and do.
    let agents = AgentAccess()
    /// The browser extensions.
    let browser = BrowserService()

    @ObservationIgnored private weak var store: PassStore?
    @ObservationIgnored private var delegate: ControlPrompts?

    var enabled: Bool {
        get { vspEnabled }
        set { apply(vsp: newValue, browsers: browser.enabled) }
    }

    func attach(_ store: PassStore) {
        guard self.store == nil else { return }
        self.store = store
        agents.attach(store, control: self)
        browser.attach(store, control: self)
        watchLock()
        start()
    }

    private var app: PassApp? { store?.app }

    /// Starts the core's sockets as its settings say (vsp, browsers, or both), with the app's checks and prompts.
    private func start() {
        guard let app, delegate == nil else { return }
        let prompts = ControlPrompts(ControlRef(self))
        app.controlSetCallerCheck(check: CallerCheck(Self.allowedClient()))
        ExtraAgents.core = app
        ExtraAgents.apply()
        do {
            try app.controlSetSafariSocket(path: BrowserService.safariSocketPath)
            try app.controlStart(delegate: prompts, vspPaths: Self.allowedClient().paths.sorted(), hostPath: Self.bundledCLI.path,
                                 appVersion: Self.appVersion)
            delegate = prompts
            error = nil
        } catch {
            self.error = SSHAgentService.message(error)
        }
        bringOver()
        refresh()
    }

    /// Once, after an update: the switches and paired browsers earlier versions kept in the shared preferences.
    private func bringOver() {
        guard let app, !Shared.defaults.bool(forKey: Self.movedKey) else { return }
        let vsp = Shared.defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let browsers = Shared.defaults.bool(forKey: BrowserService.enabledKey)
        do {
            try app.importBrowserPairings(pairings: BrowserService.keptPairings())
            _ = try app.setControlSettings(settings: ControlSettings(vspEnabled: vsp, browserEnabled: browsers))
            Shared.defaults.removeObject(forKey: BrowserService.pairingsKey)
            Shared.defaults.set(true, forKey: Self.movedKey)
        } catch {
            self.error = SSHAgentService.message(error)
        }
    }

    func apply(vsp: Bool, browsers: Bool) {
        guard let app else { return }
        do {
            browser.installedIn = try app.setControlSettings(settings: ControlSettings(vspEnabled: vsp, browserEnabled: browsers))
            browser.error = nil
        } catch {
            browser.error = SSHAgentService.message(error)
        }
        refresh()
    }

    /// What the core shows now: the switches, sessions, activity, paired browsers and agent access.
    func refresh() {
        guard let app else { return }
        let settings = app.controlSettings()
        vspEnabled = settings.vspEnabled
        isRunning = app.controlRunning()
        activeSessions = app.controlSessions().map { Session(id: $0.key, terminal: $0.terminal, until: Self.date($0.until)) }
        events = app.controlActivity().map { Event(date: Self.date($0.date), command: $0.command, terminal: $0.terminal, allowed: $0.allowed) }
        browser.refresh(settings.browserEnabled)
        agents.refresh()
    }

    /// Locking ends every approval in the core; here, what's shown follows.
    private func watchLock() {
        let ref = ControlRef(self)
        withObservationTracking { _ = store?.phase } onChange: {
            Task { @MainActor in
                guard let service = ref.value else { return }
                service.refresh()
                service.watchLock()
            }
        }
    }

    func endAllSessions() {
        app?.endControlSessions()
        refresh()
    }

    static func shorten(_ command: String) -> String {
        command.count > 80 ? String(command.prefix(79)) + "…" : command
    }

    nonisolated static func date(_ text: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? .distantPast
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    // MARK: The core asks

    /// Asks with Touch ID or the Mac password, unlocking first when Pass is locked.
    fileprivate func approve(_ prompt: ControlPrompt) async -> Bool {
        #if DEBUG
        // Automated checks only; never compiled into a release.
        if ProcessInfo.processInfo.arguments.contains("-approveAgentsForTesting"), prompt.kind == .agent { return true }
        #endif
        let context = LAContext()
        context.localizedCancelTitle = switch prompt.kind {
        case .delete: "Keep It"
        case .browserUnlock: "Don't Unlock"
        default: "Deny"
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: prompt.text)) ?? false
    }

    /// Pass is locked: Touch ID with this reason counts as the approval; without it, the window comes forward (even
    /// after a login launch in the background) and the request waits up to a minute.
    fileprivate func unlock(_ reason: String) async -> Bool {
        guard let store, !store.isDemo else { return false }
        if store.phase == .locked, store.biometricsEnabled {
            try? await store.unlockWithBiometrics(reason: reason)
        }
        if store.phase != .unlocked {
            MainWindowOpener.show()
            for _ in 0..<120 where store.phase != .unlocked { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return store.phase == .unlocked
    }

    fileprivate func pair(_ browserName: String, _ code: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Connect \(browserName) to VaultSpec Pass?"
        alert.informativeText = """
            Check that \(browserName) shows the same code:

            \(code)

            Once connected, the VaultSpec Pass extension in \(browserName) can ask to be unlocked with Touch ID or your Mac password.
            """
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Don't Connect")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Sessions, activity, pairings or an item vsp saved: show them.
    fileprivate func changed() {
        store?.rebuild()
        refresh()
    }

    // MARK: Who may connect

    /// Our own vsp: the one in this app's Contents/MacOS, signed by the same team when the app is signed.
    nonisolated struct AllowedClient: Sendable {
        let paths: Set<String>
        let teamID: String?

        func accepts(path: String, auditToken: Data) -> Bool {
            guard paths.contains(Self.real(path)) else { return false }
            guard let teamID else { return true }
            return Self.signedByTeam(auditToken: auditToken, teamID: teamID)
        }

        static func real(_ path: String) -> String {
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }

        static func signedByTeam(auditToken: Data, teamID: String) -> Bool {
            signed(auditToken: auditToken, requirement: "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\"")
        }

        /// Whether the process meets a code requirement, as it is now.
        static func signed(auditToken: Data, requirement text: String) -> Bool {
            guard auditToken.count == 32 else { return false }
            var code: SecCode?
            let attributes = [kSecGuestAttributeAudit: auditToken] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
            return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
    }

    static var bundledCLI: URL { Bundle.main.bundleURL.appending(path: "Contents/MacOS/vsp") }

    static func allowedClient() -> AllowedClient {
        var paths: Set<String> = [AllowedClient.real(bundledCLI.path)]
        #if DEBUG
        // Debug builds: a vsp built from pass-core (cargo build -p vsp) can be allowed with -allowVSP <path>.
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-allowVSP"), index + 1 < args.count { paths.insert(AllowedClient.real(args[index + 1])) }
        #endif
        return AllowedClient(paths: paths, teamID: ownTeamID())
    }

    private static func ownTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    // MARK: Installing vsp

    enum InstallResult: Equatable { case installed(String), alreadyThere(String), failed(String) }

    /// Where `vsp` is linked from, if it's on the PATH a terminal would use.
    static var installedLink: String? {
        candidates.first { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) == bundledCLI.path }
    }

    private static var candidates: [String] {
        ["/opt/homebrew/bin/vsp", "/usr/local/bin/vsp", URL.homeDirectory.appending(path: ".local/bin/vsp").path]
    }

    /// Links vsp into the first folder that's writable without an administrator password.
    static func install() -> InstallResult {
        if let link = installedLink { return .alreadyThere(link) }
        guard FileManager.default.isExecutableFile(atPath: bundledCLI.path) else {
            return .failed("This copy of VaultSpec Pass doesn't include vsp.")
        }
        for link in candidates {
            let dir = (link as NSString).deletingLastPathComponent
            if link.hasPrefix(URL.homeDirectory.path) { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            guard FileManager.default.isWritableFile(atPath: dir) else { continue }
            if FileManager.default.fileExists(atPath: link) || (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) != nil {
                continue // Something else called vsp; leave it alone.
            }
            do {
                try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: bundledCLI.path)
                return .installed(link)
            } catch { continue }
        }
        return .failed("No folder on your PATH could be written without an administrator password. Run: sudo ln -s \"\(bundledCLI.path)\" /usr/local/bin/vsp")
    }
}

/// The core's questions, on its own threads: each waits for the answer on the main actor.
private nonisolated final class ControlPrompts: ControlDelegate, @unchecked Sendable {
    private let service: ControlRef
    init(_ service: ControlRef) { self.service = service }

    func approve(prompt: ControlPrompt) -> Bool {
        let service = service
        return onMain { await service.value?.approve(prompt) ?? false }
    }

    func pairBrowser(browser: String, code: String) -> Bool {
        let service = service
        return onMain { service.value?.pair(browser, code) ?? false }
    }

    func unlock(reason: String) -> Bool {
        let service = service
        return onMain { await service.value?.unlock(reason) ?? false }
    }

    /// Mounted .env files are Linux-only.
    func readEnv(request: EnvReadRequest) -> Bool { false }

    func changed() {
        let service = service
        Task { @MainActor in service.value?.changed() }
    }
}

/// Who may connect, by code signature: our vsp, and our Safari extension. Agents are named by their signature.
private nonisolated final class CallerCheck: ControlCallerCheck, @unchecked Sendable {
    private let allowed: ControlService.AllowedClient
    private let pluginsFolder = Bundle.main.bundleURL.appending(path: "Contents/PlugIns", directoryHint: .isDirectory).path + "/"
    init(_ allowed: ControlService.AllowedClient) { self.allowed = allowed }

    func allows(caller: ControlCaller) -> Bool {
        let token = Data(caller.auditToken)
        switch caller.socket {
        case .vsp:
            return allowed.accepts(path: caller.executable, auditToken: token)
        case .safari:
            // Our Safari Web Extension: signed by our team with its own identifier. Unsigned builds: the one in our bundle.
            guard let teamID = allowed.teamID else { return ControlService.AllowedClient.real(caller.executable).hasPrefix(pluginsFolder) }
            return ControlService.AllowedClient.signed(auditToken: token, requirement:
                "identifier \"\(BrowserService.safariExtensionID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\"")
        }
    }

    /// The first program above vsp, named by who signed it. This names the app honestly; it isn't what keeps a
    /// hostile program out, since that could drive an allowed app. Your approval is.
    func signedClient(pid: Int32, executable: String) -> SignedClient? {
        // An interpreter's signature says nothing about the script it's running.
        let interpreters = ["node", "python", "ruby", "deno", "bun", "java", "perl", "osascript"]
        let file = (executable as NSString).lastPathComponent.lowercased()
        guard !interpreters.contains(where: { file.hasPrefix($0) }), let (team, identifier) = Self.signature(pid) else { return nil }
        let bundle = executable.range(of: ".app/").map { String(executable[..<$0.lowerBound]) + ".app" }
        let name = bundle.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? (executable as NSString).lastPathComponent
        return SignedClient(key: "\(team)/\(identifier)", name: name, detail: "\(identifier) · signed by team \(team)")
    }

    private static func signature(_ pid: Int32) -> (team: String, identifier: String)? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              let identifier = dict[kSecCodeInfoIdentifier as String] as? String else { return nil }
        return (team, identifier)
    }
}

/// Never called on the main thread: the core's socket threads only.
nonisolated func onMain<T: Sendable>(_ work: @escaping @MainActor () async -> T) -> T {
    let box = OnMainBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task { @MainActor in
        box.value = await work()
        done.signal()
    }
    done.wait()
    return box.value!
}

private nonisolated final class OnMainBox<T>: @unchecked Sendable { var value: T? }

nonisolated struct ControlRef: @unchecked Sendable {
    weak var value: ControlService?
    init(_ value: ControlService) { self.value = value }
}

/// Names shown in a Touch ID or password prompt.
enum PromptText {
    /// One line, no control or direction-changing characters, no quotes that could end ours early.
    nonisolated static func clean(_ text: String, _ limit: Int) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse: out.append(" ")
            default: out.append("“”\"".unicodeScalars.contains(scalar) ? "'" : scalar)
            }
        }
        let line = String(out).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }
}
