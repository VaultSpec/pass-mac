import AppKit
import Carbon.HIToolbox
import Observation
import PassCore
import SwiftUI
import VaultSpecPassCore

/// ⌥⌘\ from any app: search, see an item, and copy a username, password or code without opening the window. The list,
/// its order and the suggestions for the app in front come from pass-core, so the Mac, Linux and Windows agree.
@Observable
final class QuickAccess {
    static let enabledKey = "mac.quickAccess"
    @ObservationIgnored private weak var store: PassStore?
    @ObservationIgnored private var panel: QuickPanel?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var hotKey: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var unlocking = false
    /// The shortcut belongs to another app.
    private(set) var unavailable = false

    var enabled: Bool {
        get { access(keyPath: \.enabled); return Shared.defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            withMutation(keyPath: \.enabled) { Shared.defaults.set(newValue, forKey: Self.enabledKey) }
            newValue ? register() : unregister()
        }
    }

    func attach(_ store: PassStore) {
        self.store = store
        if enabled { register() }
        watchLock()
    }

    private func watchLock() {
        withObservationTracking { _ = store?.phase } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.store?.phase != .unlocked {
                    // The unlock form stays up while it waits for the password.
                    if self.store?.phase != .locked || self.panel?.model?.page != .unlock { self.hide() }
                    AppServices.shared.recents.clear()
                }
                self.watchLock()
            }
        }
    }

    private func register() {
        guard hotKey == nil else { return }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                MainActor.assumeIsolated { AppServices.shared.quickAccess.toggle() }
                return noErr
            }, 1, &type, nil, &handler)
        }
        let id = EventHotKeyID(signature: 0x5653_5041, id: 1)
        unavailable = RegisterEventHotKey(UInt32(kVK_ANSI_Backslash), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey) != noErr
    }

    private func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        unavailable = false
    }

    func toggle() {
        if panel?.isVisible == true { hide() } else { show() }
    }

    /// Opens on the list when Pass is unlocked; when locked, Touch ID first, then the password in the panel.
    func show() {
        guard let store else { return }
        let context = Self.frontContext()
        if store.phase == .locked, store.biometricsEnabled { touchID(context) } else { present(context) }
    }

    private func touchID(_ context: QuickContext) {
        guard let store, !unlocking else { return }
        unlocking = true
        hide()
        Task {
            defer { unlocking = false }
            try? await store.unlockWithBiometrics()
            present(context)
        }
    }

    private func present(_ context: QuickContext) {
        guard let store else { return }
        hide()
        let page: QuickModel.Page = switch store.phase {
        case .unlocked: .list
        case .locked: .unlock
        default: .signedOut
        }
        let model = QuickModel(store: store, context: context, page: page,
                               close: { [weak self] in self?.hide() },
                               touchID: { [weak self] in self?.touchID(context) })
        let panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: QuickModel.width, height: QuickModel.height),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.title = "Quick Access"
        panel.model = model
        panel.closed = { [weak self] in self?.hide() }
        panel.contentView = NSHostingView(rootView: QuickAccessView(model: model).font(.pass(.body)).environment(store).tint(.passLink))
        // Centred on the screen with the pointer, a third of the way down.
        let mouse = NSEvent.mouseLocation
        if let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.midX - QuickModel.width / 2,
                                         y: screen.maxY - screen.height / 3 - QuickModel.height / 2))
        }
        self.panel = panel
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard let panel, event.window === panel, let model = panel.model, self != nil else { return event }
            return model.key(event) ? nil : event
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let panel else { return }
        self.panel = nil
        panel.closed = nil
        panel.model = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    /// What's in front: the app (its bundle ID, or the browser's short name pass-core knows, so the Pass extension's
    /// tab is used) and, for other apps, its name for matching an item's title. The panel doesn't take focus, so the
    /// front app is still the one you were in.
    static func frontContext() -> QuickContext {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = app.bundleIdentifier else { return QuickContext(appId: "", windowTitle: "", url: "") }
        if let browser = browsers[id] { return QuickContext(appId: browser, windowTitle: "", url: "") }
        return QuickContext(appId: id, windowTitle: app.localizedName ?? "", url: "")
    }

    private static let browsers: [String: String] = [
        "com.apple.Safari": "safari", "com.apple.SafariTechnologyPreview": "safari",
        "com.google.Chrome": "chrome", "com.google.Chrome.beta": "chrome", "com.google.Chrome.canary": "chrome",
        "org.chromium.Chromium": "chromium", "company.thebrowser.Browser": "chromium",
        "com.brave.Browser": "brave", "com.microsoft.edgemac": "msedge", "com.vivaldi.Vivaldi": "vivaldi",
        "com.operasoftware.Opera": "opera", "org.mozilla.firefox": "firefox",
        "org.mozilla.firefoxdeveloperedition": "firefox", "org.mozilla.nightly": "firefox",
        "app.zen-browser.zen": "zen", "io.gitlab.librewolf-community": "librewolf", "net.waterfox.waterfox": "waterfox",
    ]
}

private final class QuickPanel: NSPanel {
    var closed: (() -> Void)?
    var model: QuickModel?
    override var canBecomeKey: Bool { true }
    override func resignKey() { super.resignKey(); closed?() }
    override func cancelOperation(_ sender: Any?) { closed?() }
}

// MARK: - Model

/// The panel's state and its keys. Keys arrive from an event monitor, so the search field never sees ↑ ↓ ↩ or Tab.
@MainActor @Observable
final class QuickModel {
    static let width: CGFloat = 760
    static let height: CGFloat = 460

    enum Page: Equatable { case list, large, create, unlock, signedOut }

    struct Action: Identifiable {
        let id: Int
        let icon: String
        let label: String
        let run: () -> Void
    }

    @ObservationIgnored let store: PassStore
    @ObservationIgnored let context: QuickContext
    @ObservationIgnored let close: () -> Void
    @ObservationIgnored let touchID: () -> Void

    var page: Page
    var query = "" { didSet { if query != oldValue { reload() } } }
    private(set) var rows: [QuickRow] = []
    private(set) var site: String?
    var selected = 0 { didSet { loadDetail() } }
    private(set) var detail: QuickDetail?
    private(set) var inActions = false
    private(set) var actionIndex = 0
    /// The secret large type shows.
    private(set) var large = ""

    // The new login form.
    var newTitle = ""
    var newWebsite = ""
    var newUsername = ""
    var newPassword = ""
    var newVault = ""
    var createError: String?
    var saving = false

    // The unlock form.
    var password = ""
    var unlockError: String?
    var unlocking = false

    init(store: PassStore, context: QuickContext, page: Page, close: @escaping () -> Void, touchID: @escaping () -> Void) {
        self.store = store
        self.context = context
        self.page = page
        self.close = close
        self.touchID = touchID
        if page == .list { reload() }
    }

    func reload() {
        site = store.app.quickContextSite(context: context)
        rows = (try? store.app.quickResults(query: query, context: context)) ?? []
        inActions = false
        selected = 0
    }

    private func loadDetail() {
        inActions = false
        detail = rows.indices.contains(selected) ? try? store.app.quickDetail(itemId: rows[selected].item.id) : nil
    }

    // MARK: The selected item's fields

    /// The field ↩ copies: the first secret (the password), else the code.
    var primary: QuickField? {
        guard let fields = detail?.fields else { return nil }
        return fields.first { $0.kind == .concealed && !$0.key.hasPrefix("field:") } ?? fields.first { $0.kind == .code }
    }

    var username: QuickField? { detail?.fields.first { $0.key == "username" || $0.key == "email" } }
    var code: QuickField? { detail?.fields.first { $0.kind == .code } }
    var website: String? { detail?.fields.first { $0.key.hasPrefix("url:") }?.value }

    /// Tab moves into these: each field to copy, then large type, the website and opening the item.
    var actions: [Action] {
        guard let detail else { return [] }
        var out: [Action] = detail.fields.enumerated().map { i, f in
            Action(id: i, icon: "doc.on.doc", label: "Copy \(Self.label(f))") { [weak self] in self?.copy(f) }
        }
        if let secret = primary, secret.kind == .concealed {
            out.append(Action(id: out.count, icon: "textformat.size", label: "Show in Large Type") { [weak self] in self?.showLarge(secret) })
        }
        if website != nil {
            out.append(Action(id: out.count, icon: "globe", label: "Open Website and Copy Password") { [weak self] in self?.openWebsite() })
        }
        out.append(Action(id: out.count, icon: "arrow.up.forward.app", label: "Open in VaultSpec Pass") { [weak self] in self?.openInPass() })
        return out
    }

    static func label(_ f: QuickField) -> String { f.kind == .code ? "One-time code" : f.label }

    var hint: String {
        switch page {
        case .large: return "↩ or esc  Back to results"
        case .create: return "↩ Save and copy password   ·   esc  Back to results"
        case .unlock, .signedOut: return "esc  Close"
        case .list: break
        }
        if inActions { return "↩ Do it   ·   ↑ ↓ Move   ·   tab or esc  Back to results" }
        guard detail != nil else { return "⌘N  New item   ·   esc  Close" }
        var parts: [String] = []
        if let p = primary { parts.append("↩ Copy \(Self.label(p).lowercased())") }
        if username != nil { parts.append("⇧↩ Username") }
        if code != nil, primary?.kind != .code { parts.append("⌥↩ Code") }
        parts.append(website != nil ? "⌘↩ Open website" : "⌘↩ Open")
        parts.append("tab Actions")
        parts.append("⌘N New")
        return parts.joined(separator: "   ·   ")
    }

    // MARK: Keys

    /// True when the key was used.
    func key(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let code = Int(event.keyCode)
        let enter = code == kVK_Return || code == kVK_ANSI_KeypadEnter
        switch page {
        case .large:
            if code == kVK_Escape || enter { page = .list; return true }
            return false
        case .create:
            if code == kVK_Escape { page = .list; return true }
            return false
        case .unlock, .signedOut:
            if code == kVK_Escape { close(); return true }
            return false
        case .list:
            break
        }
        switch code {
        case kVK_Escape: if inActions { inActions = false } else { close() }
        case kVK_Tab:
            if inActions { inActions = false } else if detail != nil && !mods.contains(.shift) { inActions = true; actionIndex = 0 }
        case kVK_UpArrow: step(-1)
        case kVK_DownArrow: step(1)
        case kVK_PageUp: step(-8)
        case kVK_PageDown: step(8)
        case _ where enter: self.enter(mods)
        default:
            guard mods.contains(.command), let c = event.charactersIgnoringModifiers?.lowercased() else { return false }
            switch c {
            case "n": startCreate()
            case "o": openInPass()
            default: return false
            }
        }
        return true
    }

    private func step(_ by: Int) {
        if inActions {
            let count = actions.count
            if count > 0 { actionIndex = min(max(actionIndex + by, 0), count - 1) }
        } else if !rows.isEmpty {
            selected = min(max(selected + by, 0), rows.count - 1)
        }
    }

    private func enter(_ mods: NSEvent.ModifierFlags) {
        if inActions {
            let list = actions
            if list.indices.contains(actionIndex) { list[actionIndex].run() }
            return
        }
        guard detail != nil else { return NSSound.beep() }
        if mods.contains(.command) { website != nil ? openWebsite() : openInPass() }
        else if mods.contains(.option) { copy(code) }
        else if mods.contains(.shift) { copy(username) }
        else { copy(primary) }
    }

    // MARK: Actions

    /// Copies a field (the current code for a code field) and closes. pass-core counts it as using the item.
    func copy(_ field: QuickField?) {
        guard let field, let id = detail?.item.id, let value = try? store.app.quickValue(itemId: id, key: field.key), !value.isEmpty else {
            return NSSound.beep()
        }
        Clipboard.copy(value, secret: field.kind == .concealed || field.kind == .code)
        used(id)
        close()
    }

    private func used(_ id: String) {
        AppServices.shared.recents.add(id)
        let app = store.app
        Task.detached { app.sendReports() }
    }

    func openWebsite() {
        guard let site = website else { return NSSound.beep() }
        if let url = URL(string: site.contains("://") ? site : "https://\(site)") { NSWorkspace.shared.open(url) }
        if let p = primary { copy(p) } else { close() }
    }

    func openInPass() {
        guard let id = detail?.item.id else { return NSSound.beep() }
        close()
        AppServices.shared.recents.add(id)
        ItemWindow.open(id)
    }

    func showLarge(_ field: QuickField) {
        guard let id = detail?.item.id, let value = try? store.app.quickValue(itemId: id, key: field.key) else { return NSSound.beep() }
        used(id)
        large = value
        page = .large
    }

    var editableVaults: [VaultInfo] { store.vaults.filter(\.canEdit) }

    func startCreate() {
        let vaults = editableVaults
        guard !vaults.isEmpty else { return NSSound.beep() }
        let typed = query.split(separator: " ").filter { !$0.lowercased().hasPrefix("v:") && !$0.lowercased().hasPrefix("t:") }.joined(separator: " ")
        newTitle = typed.isEmpty ? (site ?? "") : typed
        newWebsite = site.map { "https://\($0)" } ?? ""
        newUsername = ""
        newPassword = Self.generate()
        newVault = vaults.first { $0.id == store.selectedVaultID }?.id ?? vaults[0].id
        createError = nil
        inActions = false
        page = .create
    }

    static func generate() -> String {
        PasswordGenerator(length: 20, uppercase: true, lowercase: true, digits: true, symbols: true, avoidAmbiguous: true).generate()
    }

    func save() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { createError = "Give it a title."; return }
        guard !saving else { return }
        let website = newWebsite.trimmingCharacters(in: .whitespaces), secret = newPassword
        let payload = ItemPayload(type: .login).edited(
            title: title, values: ["username": newUsername.trimmingCharacters(in: .whitespaces), "password": secret],
            urls: website.isEmpty ? [] : [website], notes: "", favorite: false, customFields: [])
        saving = true
        Task {
            defer { saving = false }
            do {
                let item = try await store.save(payload, existing: nil, vaultID: newVault)
                Clipboard.copy(secret, secret: true)
                AppServices.shared.recents.add(item.id)
                close()
            } catch {
                createError = error.localizedDescription
            }
        }
    }

    func unlock() {
        guard !password.isEmpty, !unlocking else { return }
        unlocking = true
        unlockError = nil
        Task {
            defer { unlocking = false }
            do {
                try await store.unlock(password: password)
                password = ""
                guard store.phase == .unlocked else { return close() }
                page = .list
                reload()
            } catch {
                unlockError = error.localizedDescription
                password = ""
            }
        }
    }
}

// MARK: - Views

private struct QuickAccessView: View {
    @Environment(PassStore.self) private var store
    @Bindable var model: QuickModel

    var body: some View {
        VStack(spacing: 0) {
            switch model.page {
            case .list: ListPage(model: model)
            case .large: LargeTypePage(value: model.large)
            case .create: CreatePage(model: model)
            case .unlock: UnlockPage(model: model)
            case .signedOut: SignedOutPage(model: model)
            }
            Divider()
            Text(model.hint)
                .font(.pass(.caption)).foregroundStyle(Color.passMuted).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 9)
        }
        .frame(width: QuickModel.width, height: QuickModel.height)
        .background(Color.passPage, in: .rect(cornerRadius: 16))
        .clipShape(.rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.passStrong) }
    }
}

private struct ListPage: View {
    @Environment(PassStore.self) private var store
    @Bindable var model: QuickModel
    @FocusState private var focused: Bool

    var body: some View {
        let items = Dictionary(store.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.passMuted)
                TextField("Search VaultSpec Pass", text: $model.query)
                    .textFieldStyle(.plain).font(.pass(.title3)).focused($focused)
            }
            .padding(16)
            Divider()
            HStack(spacing: 0) {
                results(items).frame(width: 320)
                Divider()
                preview(items).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { focused = true }
    }

    private func header(_ group: QuickGroup) -> String? {
        switch group {
        case .suggested: model.site.map { "Suggested for \($0)" } ?? "Suggested"
        case .recent: "Recent"
        case .favorite: "Favourites"
        case .other: "All Items"
        case .match: nil
        }
    }

    private func results(_ items: [String: Item]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.rows.enumerated()), id: \.element.item.id) { index, row in
                        if index == 0 || model.rows[index - 1].group != row.group, let title = header(row.group) {
                            Text(title).font(.pass(.caption, weight: .semibold)).foregroundStyle(Color.passMuted)
                                .padding(.horizontal, 10).padding(.top, index == 0 ? 2 : 10).padding(.bottom, 2)
                                .accessibilityAddTraits(.isHeader)
                        }
                        HStack(spacing: 10) {
                            if let item = items[row.item.id] { ItemIcon(payload: item.payload, size: 28) }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.item.title).foregroundStyle(Color.passText).lineLimit(1)
                                if !row.item.subtitle.isEmpty {
                                    Text(row.item.subtitle).font(.pass(.caption)).foregroundStyle(Color.passMuted).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(index == model.selected ? Ember.opacity(model.inActions ? 0.08 : 0.16) : .clear, in: .rect(cornerRadius: 8))
                        .contentShape(.rect)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(index == model.selected ? [.isButton, .isSelected] : .isButton)
                        .onTapGesture { if model.selected == index { model.copy(model.primary) } else { model.selected = index } }
                        .id(row.item.id)
                    }
                    if model.rows.isEmpty {
                        Text(model.query.isEmpty ? "No items yet" : "No items match")
                            .foregroundStyle(Color.passMuted).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(8)
            }
            .onChange(of: model.selected) { if model.rows.indices.contains(model.selected) { proxy.scrollTo(model.rows[model.selected].item.id) } }
        }
    }

    @ViewBuilder
    private func preview(_ items: [String: Item]) -> some View {
        if let d = model.detail {
            let actions = model.actions
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            if let item = items[d.item.id] { ItemIcon(payload: item.payload, size: 40) }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.item.title).font(.passTitle(.title3)).foregroundStyle(Color.passText).lineLimit(1)
                                Text(d.vaultName).font(.pass(.caption)).foregroundStyle(Color.passMuted)
                            }
                        }
                        .padding(.bottom, 10)
                        ForEach(Array(d.fields.enumerated()), id: \.offset) { i, f in
                            ActionRow(on: model.inActions && model.actionIndex == i, run: actions[i].run) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(f.label).font(.pass(.caption)).foregroundStyle(Color.passMuted)
                                    HStack {
                                        FieldValue(field: f, itemID: d.item.id)
                                        Spacer(minLength: 8)
                                        Text("Copy").font(.pass(.caption)).foregroundStyle(Color.passMuted)
                                    }
                                }
                            }
                            .id(i)
                        }
                        Divider().padding(.vertical, 6)
                        ForEach(actions.dropFirst(d.fields.count)) { a in
                            ActionRow(on: model.inActions && model.actionIndex == a.id, run: a.run) {
                                Label(a.label, systemImage: a.icon).foregroundStyle(Color.passText)
                            }
                            .id(a.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: model.actionIndex) { proxy.scrollTo(model.actionIndex) }
            }
        } else {
            VStack(spacing: 6) {
                Text("No items match").font(.passTitle(.title3)).foregroundStyle(Color.passText)
                Text("Press ⌘N to create one.").foregroundStyle(Color.passMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct ActionRow<Content: View>: View {
    let on: Bool
    let run: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(on ? Ember.opacity(0.16) : .clear, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
            .onTapGesture(perform: run)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

private struct FieldValue: View {
    @Environment(PassStore.self) private var store
    let field: QuickField
    let itemID: String

    var body: some View {
        switch field.kind {
        case .concealed:
            Text("••••••••••••").foregroundStyle(Color.passMuted).accessibilityLabel("Hidden")
        case .code:
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let c = try? store.app.itemTotp(itemId: itemID) {
                    let half = c.code.index(c.code.startIndex, offsetBy: c.code.count / 2)
                    HStack(spacing: 8) {
                        Text("\(c.code[..<half]) \(c.code[half...])").font(.passMono(.body, weight: .medium)).foregroundStyle(Color.passText)
                        Text("\(c.secondsLeft)s").font(.pass(.caption).monospacedDigit()).foregroundStyle(Color.passMuted)
                    }
                }
            }
        case .text, .url:
            Text(field.value ?? "").foregroundStyle(Color.passText).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// The password in large type, each character numbered, for reading it out or typing it on another device.
private struct LargeTypePage: View {
    let value: String

    var body: some View {
        let chars = Array(value)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 6)], spacing: 10) {
                ForEach(Array(chars.enumerated()), id: \.offset) { i, c in
                    VStack(spacing: 2) {
                        Text(c == " " ? "␣" : String(c)).font(.passMono(size: 34, weight: .medium))
                            .foregroundStyle(c.isNumber ? Color.passLink : c.isLetter ? Color.passText : Ember)
                        Text("\(i + 1)").font(.pass(.caption2)).foregroundStyle(Color.passMuted)
                    }
                    .frame(minWidth: 46, minHeight: 64)
                    .background(i % 2 == 0 ? Color.passStrong.opacity(0.25) : .clear, in: .rect(cornerRadius: 6))
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(value.map(String.init).joined(separator: " "))
    }
}

private struct CreatePage: View {
    @Bindable var model: QuickModel
    @FocusState private var focus: Field?
    enum Field { case title, website, username, password }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Login").font(.passTitle(.title3)).foregroundStyle(Color.passText)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                row("Title") { TextField("Title", text: $model.newTitle).focused($focus, equals: .title) }
                row("Website") { TextField("https://", text: $model.newWebsite).focused($focus, equals: .website) }
                row("Username") { TextField("Username or email", text: $model.newUsername).focused($focus, equals: .username) }
                row("Password") {
                    HStack(spacing: 6) {
                        TextField("Password", text: $model.newPassword).font(.passMono(.body)).focused($focus, equals: .password)
                        Button { model.newPassword = QuickModel.generate() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("Generate another").accessibilityLabel("Generate another")
                    }
                }
                row("Vault") {
                    Picker("Vault", selection: $model.newVault) {
                        ForEach(model.editableVaults, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit(model.save)
            if let error = model.createError { Text(error).foregroundStyle(Ember).font(.pass(.callout)) }
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") { model.page = .list }
                Button("Save and Copy Password", action: model.save).buttonStyle(.borderedProminent).disabled(model.saving)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { focus = model.newTitle.isEmpty ? .title : .username }
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        GridRow {
            Text(label).foregroundStyle(Color.passMuted).gridColumnAlignment(.trailing)
            content()
        }
    }
}

private struct UnlockPage: View {
    @Environment(PassStore.self) private var store
    @Bindable var model: QuickModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
            Text("Unlock VaultSpec Pass").font(.passTitle(.title3)).foregroundStyle(Color.passText)
            if !store.shownEmail.isEmpty { Text(store.shownEmail).foregroundStyle(Color.passMuted) }
            SecureField("Password", text: $model.password)
                .textFieldStyle(.roundedBorder).frame(width: 280).focused($focused)
                .onSubmit(model.unlock).disabled(model.unlocking)
            if let error = model.unlockError { Text(error).foregroundStyle(Ember).font(.pass(.callout)) }
            HStack(spacing: 10) {
                if store.biometricsEnabled {
                    Button { model.touchID() } label: { Label("Use Touch ID", systemImage: "touchid") }
                }
                Button("Unlock", action: model.unlock).buttonStyle(.borderedProminent).disabled(model.password.isEmpty || model.unlocking)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }
}

private struct SignedOutPage: View {
    let model: QuickModel

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
            Text("Sign in to VaultSpec Pass to use Quick Access.").foregroundStyle(Color.passText)
            Button("Open VaultSpec Pass") { model.close(); MainWindowOpener.show() }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the copy commands copy, wherever they are.
enum ItemClipboard {
    static func username(_ item: Item) -> String { item.payload.username.isEmpty ? item.payload.text("email") : item.payload.username }
    static func code(_ item: Item) -> String? { item.payload.oneTimeSetup.flatMap { OneTimeCode($0) }?.code() }
}
