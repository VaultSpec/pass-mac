import AppKit
import LocalAuthentication
import Observation
import PassCore
import VaultSpecPassCore

/// Agent access, kept and enforced by pass-core: the grants you've given, the agents that have connected, and the
/// activity log, in the sealed vault cache. Changing what agents may have asks for Touch ID (or the Mac password)
/// here first. This is the views' copy, read again whenever the core says something changed.
@Observable
final class AgentAccess {
    private(set) var state = AgentState()
    private(set) var events: [AgentEvent] = []
    private(set) var storageError: String?

    static let maxEvents = 500

    @ObservationIgnored private weak var store: PassStore?
    @ObservationIgnored private weak var control: ControlService?
    /// The core's ID of each grant shown (new grants use the Swift one).
    @ObservationIgnored private var coreIDs: [UUID: String] = [:]

    func attach(_ store: PassStore, control: ControlService) {
        self.store = store
        self.control = control
    }

    private var app: PassApp? { store?.app }

    func refresh() {
        guard let store, store.phase == .unlocked, !store.isDemo else {
            state = AgentState()
            events = []
            return
        }
        bringOver(store)
        let app = store.app
        var next = AgentState()
        coreIDs = [:]
        next.grants = ((try? app.agentGrants()) ?? []).map { row in
            let id = UUID(uuidString: row.id) ?? UUID()
            coreIDs[id] = row.id
            var grant = AgentGrant(vaultID: row.vaultId, itemID: row.itemId, clients: row.clients.isEmpty ? nil : Set(row.clients),
                                   write: row.write, approval: AgentApproval(row.approval))
            grant.id = id
            return grant
        }
        next.developmentVaults = Set((try? app.developmentVaults()) ?? [])
        next.clients = ((try? app.agentClients()) ?? []).map { AgentClient(key: $0.key, name: $0.name, verified: $0.recognised, detail: $0.detail) }
        state = next
        events = ((try? app.agentActivity()) ?? []).prefix(Self.maxEvents).map {
            AgentEvent(date: ControlService.date($0.date), client: $0.client, action: $0.action, item: $0.item, fields: $0.fields, allowed: $0.allowed)
        }
    }

    /// Earlier versions kept the grants in the Keychain; the core keeps them in the vault cache. Once, for this
    /// account, and never over what the core already has.
    private struct Kept: Codable { var account: String; var state: AgentState }

    private func bringOver(_ store: PassStore) {
        guard let data = Keychain.read(.agentState) else { return }
        if let kept = try? JSONDecoder().decode(Kept.self, from: data), kept.account == store.email {
            let grants = kept.state.grants.map { Self.row($0, id: $0.id.uuidString) }
            let clients = kept.state.clients.map { AgentClientRow(key: $0.key, name: $0.name, recognised: $0.verified, detail: $0.detail, connected: false) }
            guard (try? store.app.importAgentAccess(grants: grants, developmentVaults: kept.state.developmentVaults.sorted(), clients: clients)) != nil else { return }
        }
        _ = Keychain.delete(.agentState)
    }

    private static func row(_ grant: AgentGrant, id: String) -> AgentGrantRow {
        AgentGrantRow(id: id, vaultId: grant.vaultID, itemId: grant.itemID, vaultName: "", itemTitle: nil,
                      clients: grant.clients.map { $0.sorted() } ?? [], write: grant.write, approval: grant.approval.core)
    }

    // MARK: Changing access (always by you)

    /// Anything that gives agents more needs Touch ID or your password; taking access away doesn't.
    private func confirm(_ reason: String) async -> Bool {
        let context = LAContext()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    private func saving(_ work: () throws -> Void) {
        do {
            try work()
            storageError = nil
        } catch {
            storageError = "That couldn't be saved: \(SSHAgentService.message(error))"
        }
        control?.refresh()
    }

    func saveGrant(_ grant: AgentGrant, name: String) async -> Bool {
        guard await confirm("let agents \(grant.write ? "read and change" : "read") “\(PromptText.clean(name, 60))”"),
              let app, store?.phase == .unlocked else { return false }
        var saved = false
        saving {
            _ = try app.saveAgentGrantConfirmed(grant: Self.row(grant, id: coreIDs[grant.id] ?? grant.id.uuidString))
            saved = true
        }
        return saved
    }

    /// Removing an item's grant can widen access when its vault has one too, so that asks.
    func remove(_ grant: AgentGrant) async {
        guard let app, let id = coreIDs[grant.id] else { return }
        if (try? app.agentGrantRemovalNeedsPassword(id: id)) ?? true {
            guard await confirm("remove this item's own rule, so its vault's access applies to it") else { return }
        }
        saving { try app.removeAgentGrantConfirmed(id: id) }
    }

    func setDevelopment(_ vaultID: String, _ on: Bool, name: String) async {
        guard let app else { return }
        if on {
            guard await confirm("mark “\(PromptText.clean(name, 60))” as a development vault, where agents can be allowed without asking") else { return }
        }
        saving { try app.setDevelopmentVaultConfirmed(vaultId: vaultID, on: on) }
    }

    /// Ends the approvals given so far (agents' and terminals').
    func endApprovals() { control?.endAllSessions() }

    func clearLog() {
        events = []
        try? app?.clearAgentActivity()
    }
}

extension AgentApproval {
    nonisolated init(_ a: AgentApprovalChoice) {
        switch a {
        case .each: self = .each
        case .session: self = .session
        case .hours(let hours): self = .hours(Int(hours))
        case .whileUnlocked: self = .whileUnlocked
        }
    }

    nonisolated var core: AgentApprovalChoice {
        switch self {
        case .each: .each
        case .session: .session
        case .hours(let n): .hours(hours: UInt32(clamping: n))
        case .whileUnlocked: .whileUnlocked
        }
    }
}
