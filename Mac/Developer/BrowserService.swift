import AppKit
import Observation
import PassCore
import VaultSpecPassCore

/// The browser extensions, run by pass-core: pairing, unlocking an extension with Touch ID or the Mac
/// password, and telling it when Pass locks. Chrome-family browsers and Firefox come through `vsp` on the control
/// socket; Safari's extension handler through a socket of its own in the App Group container. Off until
/// Settings ▸ Browser Extensions turns it on. This is the views' copy of what the core keeps.
@Observable
final class BrowserService {
    struct Pairing: Codable, Identifiable, Equatable {
        /// The extension's X-Wing public key, base64url.
        var publicKey: String
        var browser: String
        var paired: Date
        /// The code both sides showed when pairing, from the core.
        var code = ""
        var id: String { publicKey }

        private enum CodingKeys: String, CodingKey { case publicKey, browser, paired }
    }

    /// Where earlier versions kept the switch and the paired browsers (ControlService brings them over once).
    static let enabledKey = "mac.browser.enabled"
    static let pairingsKey = "mac.browser.pairings"

    private(set) var enabled = false
    private(set) var pairings: [Pairing] = []
    /// The browsers that have a host manifest.
    var installedIn: [String] = []
    var error: String?

    @ObservationIgnored private weak var store: PassStore?
    @ObservationIgnored private weak var control: ControlService?

    func attach(_ store: PassStore, control: ControlService) {
        self.store = store
        self.control = control
    }

    /// Turns browser extensions on or off: the core sets up or removes the browsers' host manifests and Safari's socket.
    func setEnabled(_ on: Bool) {
        guard let control else { return }
        control.apply(vsp: control.enabled, browsers: on)
    }

    func refresh(_ on: Bool) {
        enabled = on
        guard let app = store?.app else { return }
        pairings = app.browserPairings().map { Pairing(publicKey: $0.publicKey, browser: $0.browser, paired: ControlService.date($0.paired), code: $0.code) }
        if on, installedIn.isEmpty { installedIn = app.browserHostsInstalled() }
        if !on { installedIn = [] }
    }

    func remove(_ pairing: Pairing) {
        guard let app = store?.app else { return }
        do {
            try app.removeBrowserPairing(publicKey: pairing.publicKey)
        } catch {
            self.error = SSHAgentService.message(error)
        }
        control?.refresh()
    }

    /// What earlier versions kept in the shared preferences, for the core.
    static func keptPairings() -> [BrowserPairing] {
        guard let data = Shared.defaults.data(forKey: pairingsKey),
              let kept = try? JSONDecoder().decode([Pairing].self, from: data) else { return [] }
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return kept.map { BrowserPairing(publicKey: $0.publicKey, browser: $0.browser, paired: dates.string(from: $0.paired), code: "") }
    }

    // MARK: Safari

    static var safariSocketPath: String { Shared.container.appending(path: "browser.sock").path }
    nonisolated static let safariExtensionID = "com.vaultspec.pass.mac.safari"
}
