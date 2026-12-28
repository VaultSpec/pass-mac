import AppKit
import LocalAuthentication
import Observation
import PassCore
import VaultSpecPassCore

/// The SSH agent in the Mac app, run by pass-core: it serves the SSH key items of the unlocked vault on
/// `~/.vaultspec/agent.sock`, keeps the settings and the activity log in the sealed vault cache, and asks here
/// (Touch ID or the Mac password, in Pass's own panel) before a key is used.
@Observable
final class SSHAgentService {
    struct Event: Identifiable {
        var id = UUID()
        let date: Date
        let keyName: String
        let client: String
        let purpose: String
        let allowed: Bool
    }

    /// An SSH key item and whether the agent can use it.
    struct KeyStatus: Identifiable {
        let id: String
        let vaultID: String
        let title: String
        let fingerprint: String
        let type: String
        let problem: String?
        /// The authorized_keys line, as the agent offers it.
        let publicKey: String
    }

    static let enabledKey = "mac.sshAgent.enabled"
    static let maxEvents = 500

    /// Short, so it fits a Unix socket path, and the same on every Mac.
    static let socketPath = URL.homeDirectory.appending(path: ".vaultspec/agent.sock").path
    static let displayPath = "~/.vaultspec/agent.sock"

    private(set) var isRunning = false
    private(set) var error: String?
    private(set) var events: [Event] = []
    private(set) var keyStatuses: [KeyStatus] = []
    /// A copy of the core's, for the views; changed only through `change`.
    private(set) var settings = SSHAgentSettings()
    private(set) var storageError: String?

    @ObservationIgnored private weak var store: PassStore?
    @ObservationIgnored private var delegate: AgentDelegate?
    /// Bumped by each reload, so an older one finishing late doesn't win.
    @ObservationIgnored private var reloads = 0

    var enabled: Bool {
        get { access(keyPath: \.enabled); return Shared.defaults.bool(forKey: Self.enabledKey) }
        set {
            withMutation(keyPath: \.enabled) { Shared.defaults.set(newValue, forKey: Self.enabledKey) }
            newValue ? start() : stop()
        }
    }

    private var app: PassApp? { store?.app }
    /// A demo vault isn't in the core: its keys are listed but never served, and its settings last until Pass quits.
    private var isDemo: Bool { store?.isDemo != false }

    func attach(_ store: PassStore) {
        guard self.store == nil else { return }
        self.store = store
        // The core's socket and its git signing script use this path, which ~/.ssh/config names.
        setenv("VAULTSPEC_SSH_SOCK", Self.socketPath, 1)
        watch()
        reload()
        if enabled { start() }
    }

    /// Locking, unlocking and changed items: watched here rather than in a view, because the window may be closed or
    /// hidden while the agent runs.
    private func watch() {
        let ref = WeakRef(self)
        withObservationTracking { _ = store?.phase; _ = store?.items } onChange: {
            Task { @MainActor in
                guard let agent = ref.value else { return }
                agent.reload()
                agent.watch()
            }
        }
    }

    /// The keys, settings and log, read from the core off the main thread (reading the keys parses them).
    private func reload() {
        reloads += 1
        let reload = reloads
        guard let store, store.phase == .unlocked else {
            keyStatuses = []
            events = []
            if case .welcome = store?.phase { settings = SSHAgentSettings() }
            return
        }
        if store.isDemo {
            keyStatuses = Self.demoKeys(store.items)
            return
        }
        let app = store.app
        Task {
            let read = await Task.detached { () -> ([SshKeyStatus], SshSettings?, [SshEvent])? in
                Self.bringOver(app)
                guard let keys = try? app.sshKeys() else { return nil }
                return (keys, try? app.sshSettings(), (try? app.sshActivity()) ?? [])
            }.value
            guard reload == reloads, let read else { return }
            let (keys, saved, log) = read
            keyStatuses = keys.map(KeyStatus.init)
            if let saved { settings = SSHAgentSettings(saved) }
            events = log.prefix(Self.maxEvents).map(Event.init)
        }
    }

    /// Earlier versions kept the settings in the Keychain; the core keeps them in the vault cache. Once, after an
    /// update: they move as they were (they were confirmed when they were made).
    private nonisolated static func bringOver(_ app: PassApp) {
        guard let data = Keychain.read(.sshAgentSettings) else { return }
        if let saved = try? JSONDecoder().decode(SSHAgentSettings.self, from: data) {
            guard (try? app.setSshSettingsConfirmed(settings: saved.core)) != nil else { return }
        }
        _ = Keychain.delete(.sshAgentSettings)
    }

    /// Changes the settings. Anything looser than now (a key offered again, an approval lasting longer) needs Touch ID
    /// or the Mac password first. Approvals given so far end.
    func change(_ reason: String, stricter: Bool = false, _ edit: (inout SSHAgentSettings) -> Void) async {
        guard let store, store.phase == .unlocked else { return }
        var next = settings
        edit(&next)
        let looser = store.isDemo ? !stricter : ((try? store.app.sshSettingsNeedPassword(settings: next.core)) ?? true)
        if looser {
            let context = LAContext()
            guard (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true,
                  store.phase == .unlocked else { return }
        }
        if store.isDemo {
            settings = next
            return
        }
        do {
            try store.app.setSshSettingsConfirmed(settings: next.core)
            settings = next
            storageError = nil
        } catch {
            storageError = "These choices couldn't be saved: \(Self.message(error))"
        }
        reload()
    }

    func clearLog() {
        events = []
        guard !isDemo else { return }
        try? app?.clearSshActivity()
    }

    func start() {
        guard delegate == nil, let app else { return }
        let delegate = AgentDelegate(WeakRef(self))
        do {
            _ = try app.sshAgentStart(delegate: delegate)
            self.delegate = delegate
            isRunning = true
            error = nil
        } catch {
            self.error = Self.message(error)
            isRunning = false
        }
    }

    func stop() {
        app?.sshAgentStop()
        delegate = nil
        isRunning = false
    }

    nonisolated static func message(_ error: Error) -> String { ((error as? PassError)?.forApp ?? error).localizedDescription }

    // MARK: Keys

    /// Whether the agent hands this key to ssh (its own switch and its vault's are on).
    func offers(_ key: KeyStatus) -> Bool { settings.offers(item: key.id, vault: key.vaultID) }

    private static func demoKeys(_ items: [Item]) -> [KeyStatus] {
        items.filter { $0.payload.type == .sshKey }.map { item in
            let p = item.payload, publicKey = p.text("public_key")
            return KeyStatus(id: item.id, vaultID: item.vaultID, title: p.displayTitle, fingerprint: SSHKeys.fingerprint(publicKey) ?? "",
                             type: SSHKeys.describe(publicKey) ?? "", problem: "The demo vault's keys aren't served.", publicKey: publicKey)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // MARK: The core asks

    /// Pass's prompt for a key about to sign. The core already knows whether an earlier approval covers it, and
    /// keeps the answer.
    fileprivate func approve(_ request: SshApprovalRequest) async -> SshApproval? {
        let warning = request.forwarded ? ". This connection was forwarded: the request may come from another computer" : ""
        let reason = "let \(request.appName) use the SSH key “\(request.keyName)” to \(request.purpose)\(warning)"
        let answer = await ApprovalPanel.ask(.init(
            appName: request.appName, appPID: pid_t(request.appPid), keyName: request.keyName, action: request.purpose,
            forwarded: request.forwarded, lasts: SSHApproval(request.suggested), reason: reason))
        if answer != nil, let store, let item = store.items.first(where: { $0.id == request.itemId }) { store.report(.used, item) }
        return answer?.core
    }

    /// Pass is locked and a program wants its keys: Touch ID if it's on; failing that, the window comes forward (even
    /// after a login launch in the background) and the agent waits up to a minute. Signing then asks as usual.
    fileprivate func unlock(_ request: SshUnlockRequest) async -> SshUnlock {
        guard let store, !store.isDemo else { return .denied }
        if store.phase == .locked, store.biometricsEnabled {
            try? await store.unlockWithBiometrics(reason: "unlock VaultSpec Pass so \(request.appName) can use your SSH keys")
        }
        if store.phase != .unlocked {
            MainWindowOpener.show()
            for _ in 0..<120 where store.phase != .unlocked { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return store.phase == .unlocked ? .unlocked : .denied
    }

    fileprivate func activityChanged() { reload() }

    // MARK: Setup

    /// ~/.ssh/config, where ssh learns to use the agent.
    static let sshConfig = SSHConfigFile(socketDisplayPath: displayPath)

    /// Asks for an SSH key once: the first time the agent is turned on, the setup assistant opens.
    static let setupShownKey = "mac.sshAgent.setupShown"
}

/// The core calls in on its own threads, and waits for the answer: each call hops to the main actor here.
private nonisolated final class AgentDelegate: SshAgentDelegate, @unchecked Sendable {
    private let agent: WeakRef
    init(_ agent: WeakRef) { self.agent = agent }

    func approve(request: SshApprovalRequest) -> SshApproval? {
        let agent = agent
        return onMain { await agent.value?.approve(request) }
    }

    func unlock(request: SshUnlockRequest) -> SshUnlock {
        let agent = agent
        return onMain { await agent.value?.unlock(request) ?? .denied }
    }

    func activityChanged() {
        let agent = agent
        Task { @MainActor in agent.value?.activityChanged() }
    }

    /// Never called on the main thread: the core's agent threads only.
    private func onMain<T: Sendable>(_ work: @escaping @MainActor () async -> T) -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.value = await work()
            done.signal()
        }
        done.wait()
        return box.value!
    }

    private final class Box<T>: @unchecked Sendable { var value: T? }
}

private nonisolated struct WeakRef: @unchecked Sendable {
    weak var value: SSHAgentService?
    init(_ value: SSHAgentService) { self.value = value }
}

// MARK: The core's types

private extension SSHAgentService.KeyStatus {
    init(_ k: SshKeyStatus) {
        self.init(id: k.itemId, vaultID: k.vaultId, title: k.title, fingerprint: k.fingerprint,
                  type: SSHKeys.describe(k.publicKey) ?? k.keyType, problem: k.problem, publicKey: k.publicKey)
    }
}

private extension SSHAgentService.Event {
    nonisolated(unsafe) static let dates: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(_ e: SshEvent) {
        self.init(date: Self.dates.date(from: e.date) ?? ISO8601DateFormatter().date(from: e.date) ?? .distantPast,
                  keyName: e.keyName, client: e.client, purpose: e.purpose, allowed: e.allowed)
    }
}

extension SSHApproval {
    nonisolated init(_ a: SshApproval) {
        switch a {
        case .everyTime: self = .everyTime
        case .minutes(let minutes): self = .minutes(Int(minutes))
        case .untilAppQuits: self = .untilAppQuits
        case .untilLocked: self = .untilLocked
        }
    }

    nonisolated var core: SshApproval {
        switch self {
        case .everyTime: .everyTime
        case .minutes(let n): .minutes(minutes: UInt32(clamping: n))
        case .untilAppQuits: .untilAppQuits
        case .untilLocked: .untilLocked
        }
    }
}

extension SSHAgentSettings {
    nonisolated init(_ s: SshSettings) {
        self.init()
        approval = SSHApproval(s.approval)
        keys = Dictionary(s.keys.map { ($0.itemId, Key(off: $0.off, approval: $0.approval.map(SSHApproval.init))) }) { $1 }
        hiddenVaults = Set(s.hiddenVaults)
    }

    nonisolated var core: SshSettings {
        SshSettings(approval: approval.core,
                    keys: keys.sorted { $0.key < $1.key }.map { SshKeySetting(itemId: $0.key, off: $0.value.off, approval: $0.value.approval?.core) },
                    hiddenVaults: hiddenVaults.sorted())
    }
}
