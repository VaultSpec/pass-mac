import AppKit
import Observation
import PassCore
import VaultSpecPassCore

/// Git signing, ssh setup checks and the GitHub test, for Settings ▸ Developer and the setup assistant.
@Observable
final class DeveloperSetup {
    private(set) var git = GitSigning.Status.off
    private(set) var usesPass = SSHAgentService.sshConfig.usesPass
    /// The agent ssh used before Pass (from ~/.ssh/config), and the keys it holds.
    private(set) var otherAgent: String?
    private(set) var otherAgentKeys: [String] = []
    /// What's running now, and how the last thing went, so each step shows its own result.
    private(set) var working: Job?
    private(set) var outcome: Outcome?
    /// The fingerprint of the key GitHub accepted in the last test, so the assistant can name it and sign with it.
    private(set) var gitHubKey: String?

    enum Job: Equatable { case git, test, github, ssh, key }

    struct Outcome: Equatable {
        let job: Job
        let text: String
        let failed: Bool
    }

    func outcome(for job: Job) -> Outcome? { outcome?.job == job ? outcome : nil }

    /// pass-core signs commits: its script and remembered settings are in ~/Library/Application Support/VaultSpec Pass,
    /// where earlier versions kept them.
    private var core: PassApp { AppServices.shared.store.app }
    private static let previousSigning = URL.applicationSupportDirectory.appending(path: "VaultSpec Pass/previous-git-signing.json")

    func refresh() {
        let config = SSHAgentService.sshConfig
        usesPass = config.usesPass
        otherAgent = config.otherAgent
        let other = otherAgent
        let core = core
        Task {
            let (info, keys) = await Task.detached { () -> (GitSigningInfo, [String]) in
                (core.gitSigningStatus(), other.map(SSHConfigFile.publicKeys(inAgent:)) ?? [])
            }.value
            git = Self.status(info)
            otherAgentKeys = keys
        }
    }

    private static func status(_ info: GitSigningInfo) -> GitSigning.Status {
        var status = GitSigning.Status.off
        guard info.gitInstalled else { return status }
        status.enabled = info.enabled
        status.signsTags = info.signsTags
        status.publicKey = info.publicKey
        status.email = info.email
        status.otherSetup = info.enabled ? nil : info.otherSetup
        status.restoresPrevious = FileManager.default.fileExists(atPath: previousSigning.path)
        return status
    }

    var otherAgentName: String? { otherAgent.map(SSHConfigFile.agentName) }

    /// Keys in the other agent that Pass doesn't have: they stop working once ssh uses Pass.
    func keysOnlyInOtherAgent(_ passKeys: [SSHAgentService.KeyStatus]) -> [String] {
        let ours = Set(passKeys.compactMap { SSHKeys.publicBlob($0.publicKey) })
        return otherAgentKeys.filter { line in SSHKeys.publicBlob(line).map { !ours.contains($0) } ?? false }
            .map { line in
                let parts = line.split(separator: " ", maxSplits: 2)
                return parts.count > 2 ? String(parts[2]) : (SSHKeys.fingerprint(line) ?? "unnamed key")
            }
    }

    // MARK: ssh

    func useForSSH(_ on: Bool) {
        do {
            if on { try SSHAgentService.sshConfig.addBlock() } else { try SSHAgentService.sshConfig.removeBlock() }
            outcome = nil
        } catch {
            outcome = Outcome(job: .ssh, text: error.localizedDescription, failed: true)
        }
        refresh()
    }

    /// `ssh -T git@github.com` through the agent. GitHub answers "Hi <name>! You've successfully authenticated".
    func testGitHub() {
        run(.github) {
            let (_, output) = try await Task.detached {
                try GitSigning.run(URL(fileURLWithPath: "/usr/bin/ssh"),
                                   ["-v", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "git@github.com"])
            }.value
            let lines = output.components(separatedBy: .newlines)
            let text = lines.filter { !$0.hasPrefix("debug") && !$0.hasPrefix("OpenSSH_") }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if let line = lines.first(where: { $0.contains("successfully authenticated") }) {
                // ssh -v names the key the server took: "debug1: Server accepts key: <comment> <type> SHA256:… agent".
                self.gitHubKey = lines.first { $0.contains("Server accepts key:") }?
                    .split(separator: " ").first { $0.hasPrefix("SHA256:") }.map(String.init)
                return line.replacingOccurrences(of: " but GitHub does not provide shell access.", with: "")
            }
            if text.contains("Permission denied") {
                throw Failure("GitHub didn't accept the key. Add its public key in GitHub ▸ Settings ▸ SSH keys, as an Authentication key.")
            }
            if text.contains("Host key verification failed") {
                throw Failure("This Mac hasn't connected to GitHub before. Run `ssh -T git@github.com` in Terminal once to check and save GitHub's host key.")
            }
            throw Failure(text.isEmpty ? "ssh couldn't connect to GitHub." : text)
        }
    }

    // MARK: Git

    func setGitSigning(_ on: Bool, publicKey: String?, signTags: Bool) {
        run(.git) { [core] in
            try await Task.detached {
                do {
                    if on, let publicKey { _ = try core.enableGitSigning(publicKey: publicKey, signTags: signTags) } else { _ = try core.disableGitSigning() }
                } catch {
                    throw Failure(SSHAgentService.message(error))
                }
            }.value
            return on ? "Git signs your commits\(signTags ? " and tags" : "") with this key." : nil
        }
    }

    func testSigning(publicKey: String) {
        run(.test) { [core] in
            // ssh-keygen asks this app's own agent, whose prompt needs the main thread: wait elsewhere.
            if let problem = await Task.detached(operation: { core.testGitSigning(publicKey: publicKey) }).value { throw Failure(problem) }
            return "Signed and checked a test message."
        }
    }

    // MARK: Keys

    /// Makes an Ed25519 key in Pass, ready for GitHub and servers.
    func createKey(in store: PassStore, name: String) {
        run(.key) {
            guard let vault = store.vaults.first(where: { $0.id == store.selectedVaultID && $0.canEdit })
                    ?? store.vaults.first(where: \.canEdit) else { throw Failure("There's no vault you can add items to.") }
            let comment = "\(NSUserName())@\(Host.current().localizedName ?? "Mac")"
            let pair = await Task.detached { generateSshKey(comment: comment) }.value
            let payload = ItemPayload(type: .sshKey).edited(
                title: name, values: ["private_key": pair.privateKey, "public_key": pair.publicKey, "key_type": "ssh-ed25519"],
                urls: [], notes: "", favorite: false, customFields: [])
            try await store.save(payload, existing: nil, vaultID: vault.id)
            return "Created “\(name)” in \(vault.name)."
        }
    }

    // MARK: Helpers

    nonisolated struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func run(_ job: Job, _ body: @escaping () async throws -> String?) {
        working = job
        outcome = nil
        Task {
            do {
                if let text = try await body() { outcome = Outcome(job: job, text: text, failed: false) }
            } catch {
                outcome = Outcome(job: job, text: error.localizedDescription, failed: true)
            }
            working = nil
            refresh()
        }
    }
}
