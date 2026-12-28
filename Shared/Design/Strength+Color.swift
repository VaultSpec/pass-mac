import SwiftUI
import PassCore

extension Strength {
    var color: Color {
        switch self {
        case .weak: Color(red: 1, green: 0x5A / 255, blue: 0x5F / 255)
        case .fair: Color(red: 1, green: 0xB0 / 255, blue: 0x20 / 255)
        case .good: Color(hex: 0xE6C619)
        case .strong: Color(red: 0x34 / 255, green: 0xD3 / 255, blue: 0x99 / 255)
        }
    }
}

extension Strength {
    /// The strength in words by day, deeper than the bars so it reads on paper.
    var word: Color {
        switch self {
        case .weak: Color(hex: 0xB3261E)
        case .fair: Color(hex: 0x8A5800)
        case .good: Color(hex: 0x6E5B00)
        case .strong: Color(hex: 0x1B7A52)
        }
    }
}

/// Small coloured meter under a new password.
struct StrengthMeter: View {
    let password: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let strength = Strength(password)
        HStack(spacing: 8) {
            ForEach(0..<4) { i in
                Capsule().fill(i <= strength.rawValue ? strength.color : Color.passMuted.opacity(0.25))
                    .frame(height: 5)
            }
            Text(password.isEmpty ? " " : strength.label)
                .font(.pass(.caption, weight: .semibold))
                .foregroundStyle(scheme == .dark ? strength.color : strength.word)
                .frame(width: 52, alignment: .trailing)
        }
        .animation(.smooth, value: strength)
        .opacity(password.isEmpty ? 0.4 : 1)
    }
}
