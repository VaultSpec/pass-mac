import AppKit
import SwiftUI

/// The family's colours as the Mac uses them: each one follows light, dark and the Increase Contrast setting by
/// itself, so a view needs no palette of its own. The values are the Linux app's.
extension Color {
    /// `nonisolated`: AppKit asks for the colour from whichever thread is drawing.
    nonisolated private static func family(_ light: UInt32, _ dark: UInt32, strongLight: UInt32? = nil, strongDark: UInt32? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { @Sendable appearance in
            let names: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
            let hex: UInt32 = switch appearance.bestMatch(from: names) {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: strongLight ?? light
            case .accessibilityHighContrastDarkAqua: strongDark ?? dark
            default: light
            }
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    nonisolated static let passPage = family(0xFBFBF8, 0x0D1322)
    nonisolated static let passSide = family(0xF1F3F7, 0x111A2C)
    /// Behind the cards of a form, where a white card needs something to stand on.
    nonisolated static let passFormPage = family(0xF1F3F7, 0x0D1322)
    nonisolated static let passSurface = family(0xFFFFFF, 0x152035)
    nonisolated static let passRaised = family(0xEEF0F4, 0x1C2842)
    nonisolated static let passPressed = family(0xE4E8EF, 0x24314F, strongLight: 0xD9DEE8, strongDark: 0x24314F)
    nonisolated static let passOutline = family(0xE1E5EC, 0x222E47, strongLight: 0x626B82, strongDark: 0x8E99B2)
    nonisolated static let passStrong = family(0xC6CDD9, 0x34425F, strongLight: 0x56607A, strongDark: 0xA0AAC0)

    nonisolated static let passText = family(0x16213A, 0xEEF1F7)
    nonisolated static let passMuted = family(0x56607A, 0xA0AAC0, strongLight: 0x333C56, strongDark: 0xD6DDEC)
    nonisolated static let passFaint = family(0x626B82, 0x8E99B2, strongLight: 0x333C56, strongDark: 0xD6DDEC)
    nonisolated static let passLink = family(0x24448A, 0xA9BFF2)
    nonisolated static let passAccentText = family(0xBF3010, 0xFF8A66)

    nonisolated static let passDanger = family(0xB3261E, 0xF07A72, strongLight: 0x8E1912, strongDark: 0xFFA19B)
    /// Under white text, so it stays deep at night too.
    nonisolated static let passDangerFill = family(0xB3261E, 0xC0392B)
    /// Deeper than the family's amber by day, which is too pale for text on paper.
    nonisolated static let passWarning = family(0x8A5800, 0xE5B350)
    nonisolated static let passSuccess = family(0x1B7A52, 0x34D399)
    nonisolated static let passFavorite = family(0xC98A1E, 0xE5B350, strongLight: 0x8A5800)
}

extension View {
    /// The main action of a window or sheet: solid ember, or red for one that destroys something.
    func passPrimary(destructive: Bool = false) -> some View {
        buttonStyle(.borderedProminent).tint(destructive ? Color.passDangerFill : Ember)
    }

    /// A borderless button or text link in link blue.
    func passLinkButton() -> some View {
        buttonStyle(.borderless).foregroundStyle(Color.passLink)
    }

    /// A sheet's own page, under its form and the buttons below it.
    func passSheet() -> some View {
        presentationBackground(Color.passFormPage).tint(.passLink)
    }

    /// Rows and page of a `List` on one of the family's colours instead of the system's.
    func passListPage(_ page: Color) -> some View {
        scrollContentBackground(.hidden).background { page.ignoresSafeArea() }
    }

    /// A list row that shows it's selected with a soft slate block, as on Linux, not the system's solid accent.
    func passRow(selected: Bool, on page: Color) -> some View {
        listRowBackground(SoftSelection(selected: selected, page: page))
    }

    /// The short note at the bottom of a window.
    func passToast() -> some View {
        font(.pass(.callout, weight: .medium))
            .foregroundStyle(Color.passText)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Color.passRaised, in: .capsule)
            .overlay { Capsule().strokeBorder(Color.passStrong, lineWidth: 1) }
            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }
}

// MARK: - Selection

/// The page's colour covers whatever the system draws for a selected row, and the slate block goes on top. Selecting,
/// arrow keys and drag and drop stay the list's own.
private struct SoftSelection: View {
    let selected: Bool
    let page: Color
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            page
            RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
                .fill(selected ? Color.passPressed : .clear)
                .strokeBorder(selected && contrast == .increased ? Color.passOutline : .clear, lineWidth: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 1)
            PlainSelection().allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// Turns off the table's own highlight, so the system doesn't switch a selected row's text to white either.
private struct PlainSelection: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            var view = superview
            while let current = view, !(current is NSTableView) { view = current.superview }
            guard let table = view as? NSTableView, table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }
}

// MARK: - Forms

/// Settings, editors and sheets: the system's grouped form, with the family's page and cards.
struct PassGroupedForm: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        Form {
            configuration.content.listRowBackground(Color.passSurface)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background { Color.passFormPage.ignoresSafeArea() }
        .tint(.passLink)
    }
}

/// The item page: each section is a white card with a hairline edge, its rows split by hairlines.
struct PassCardForm: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(sections: configuration.content) { section in
                    VStack(alignment: .leading, spacing: 7) {
                        if !section.header.isEmpty {
                            section.header
                                .font(.pass(.subheadline, weight: .semibold))
                                .foregroundStyle(Color.passFaint)
                                .padding(.horizontal, 4)
                                .accessibilityAddTraits(.isHeader)
                        }
                        VStack(spacing: 0) {
                            ForEach(section.content) { row in
                                if row.id != section.content.first?.id {
                                    Rectangle().fill(Color.passOutline).frame(height: 1).padding(.leading, 14)
                                }
                                row
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                            }
                        }
                        .passCard()
                        if !section.footer.isEmpty {
                            section.footer
                                .foregroundStyle(Color.passMuted)
                                .padding(.horizontal, 4)
                        }
                    }
                }
            }
            .labeledContentStyle(CardRow())
            .frame(maxWidth: 680)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background { Color.passPage.ignoresSafeArea() }
        .tint(.passLink)
    }

    /// Label on the left, value on the right, as a grouped form lays them out.
    private struct CardRow: LabeledContentStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 12) {
                configuration.label.foregroundStyle(Color.passText)
                Spacer(minLength: 8)
                configuration.content.foregroundStyle(Color.passMuted)
            }
        }
    }
}

extension FormStyle where Self == PassGroupedForm {
    static var pass: PassGroupedForm { .init() }
}

extension FormStyle where Self == PassCardForm {
    static var passCards: PassCardForm { .init() }
}
