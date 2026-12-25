import AppKit
import SwiftUI

// MARK: - Converged Design Tokens

enum AetherRadius {
    static let xs: CGFloat = 6
    static let sm: CGFloat = 8
    static let md: CGFloat = 10
    static let lg: CGFloat = 14
    static let xl: CGFloat = 16
}

enum AetherPalette {
    static let hairline = Color.primary.opacity(0.08)
    static let hairlineStrong = Color.primary.opacity(0.14)
    static let subtleSurface = Color.primary.opacity(0.04)
    static let hoverSurface = Color.primary.opacity(0.06)
    static let activeSurface = Color.accentColor.opacity(0.12)
    static let activeBorder = Color.accentColor.opacity(0.28)
}

struct HairlineDivider: View {
    var insetLeading: CGFloat = 0
    var insetTrailing: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(AetherPalette.hairline)
            .frame(height: 0.5)
            .padding(.leading, insetLeading)
            .padding(.trailing, insetTrailing)
    }
}

struct ModalBackdrop<Content: View>: View {
    let onDismiss: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture(perform: onDismiss)

            content()
                .background(
                    Color(nsColor: .windowBackgroundColor),
                    in: RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
                        .stroke(AetherPalette.hairlineStrong, lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.28), radius: 24, y: 8)
        }
    }
}

// MARK: - Provider & Formatting Helpers

extension ProviderKind {
    var badgeColor: Color {
        switch self {
        case .gmail: return Color(red: 0.86, green: 0.28, blue: 0.24)
        case .qq: return Color(red: 0.90, green: 0.58, blue: 0.10)
        case .outlook: return Color(red: 0.06, green: 0.45, blue: 0.80)
        case .netease163: return Color(red: 0.80, green: 0.22, blue: 0.18)
        case .icloud: return Color(red: 0.24, green: 0.50, blue: 0.92)
        case .customImap: return Color(red: 0.45, green: 0.46, blue: 0.52)
        }
    }

    var protocolTag: String {
        switch self {
        case .gmail: return "API"
        case .qq: return "IDLE"
        case .outlook: return "Graph"
        case .netease163: return "IMAP ID"
        case .icloud: return "IMAP"
        case .customImap: return "IMAP"
        }
    }
}

func avatarVisuals(for from: EmailAddress) -> (initials: String, tint: Color) {
    let source = (from.name?.isEmpty == false ? from.name! : from.address)
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()

    let initials: String = {
        if lower.contains("github") { return "GH" }
        if lower.contains("microsoft") { return "MS" }
        if lower.contains("apple") { return "" }
        return trimmed.first.map { String($0).uppercased() } ?? "A"
    }()

    // Restrained, low-saturation neutral palette so the mail list stays calm and scannable.
    let palette: [Color] = [
        Color(red: 0.30, green: 0.35, blue: 0.44),
        Color(red: 0.36, green: 0.34, blue: 0.42),
        Color(red: 0.28, green: 0.39, blue: 0.40),
        Color(red: 0.42, green: 0.35, blue: 0.33),
        Color(red: 0.33, green: 0.38, blue: 0.34)
    ]
    let hash = trimmed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
    let tint = palette[abs(hash) % palette.count]
    return (initials, tint)
}

func relativeTimestamp(_ date: Date) -> String {
    let delta = Date().timeIntervalSince(date)
    if delta < 180 { return "刚刚" }
    let cal = Calendar.current
    if cal.isDateInToday(date) {
        return date.formatted(date: .omitted, time: .shortened)
    }
    if cal.isDateInYesterday(date) {
        return "昨天"
    }
    return date.formatted(.dateTime.month().day())
}

func currencySymbol(for currencyCode: String) -> String {
    switch currencyCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
    case "USD": return "$"
    case "EUR": return "€"
    case "GBP": return "£"
    case "HKD": return "HK$"
    case "JPY", "CNY", "RMB", "": return "¥"
    default: return "\(currencyCode.uppercased()) "
    }
}
