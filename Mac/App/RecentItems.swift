import Observation
import PassCore

/// Items you opened or copied from, newest first, for the menu bar. In memory, and forgotten on lock. pass-core keeps
/// the longer list Quick Access shows, so each use is passed on to it too.
@Observable
final class RecentItems {
    private(set) var ids: [String] = []

    func add(_ id: String) {
        AppServices.shared.store.app.noteItemUsed(itemId: id)
        if ids.first == id { return }
        ids = Array(([id] + ids.filter { $0 != id }).prefix(5))
    }

    func clear() { if !ids.isEmpty { ids = [] } }
}
