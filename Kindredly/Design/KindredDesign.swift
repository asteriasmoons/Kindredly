import SwiftUI
import UIKit

extension KindredPalette {
    var tint: Color {
        switch self {
        case .rose: Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.70, blue: 0.74, alpha: 1) : UIColor(red: 0.53, green: 0.22, blue: 0.34, alpha: 1) })
        case .lilac: Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.81, green: 0.75, blue: 1, alpha: 1) : UIColor(red: 0.36, green: 0.29, blue: 0.63, alpha: 1) })
        case .moss: Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.72, green: 0.85, blue: 0.64, alpha: 1) : UIColor(red: 0.26, green: 0.39, blue: 0.21, alpha: 1) })
        case .honey: Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.81, blue: 0.49, alpha: 1) : UIColor(red: 0.49, green: 0.30, blue: 0.13, alpha: 1) })
        case .tide: Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.65, green: 0.85, blue: 0.91, alpha: 1) : UIColor(red: 0.15, green: 0.39, blue: 0.45, alpha: 1) })
        }
    }

    var cover: Color {
        switch self {
        case .rose: Color(red: 0.96, green: 0.78, blue: 0.79)
        case .lilac: Color(red: 0.83, green: 0.80, blue: 0.94)
        case .moss: Color(red: 0.82, green: 0.88, blue: 0.73)
        case .honey: Color(red: 0.96, green: 0.84, blue: 0.64)
        case .tide: Color(red: 0.74, green: 0.87, blue: 0.91)
        }
    }
}

enum KindredDesign {
    static let canvas = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(red: 0.10, green: 0.08, blue: 0.12, alpha: 1) :
            UIColor(red: 0.98, green: 0.96, blue: 0.94, alpha: 1)
    })
    static let paper = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(red: 0.16, green: 0.13, blue: 0.18, alpha: 1) :
            UIColor(red: 1, green: 0.995, blue: 0.98, alpha: 1)
    })
    static let line = Color.primary.opacity(0.10)
    static let contentWidth: CGFloat = 740
    static let spacing: CGFloat = 16
    static let avatars = ["smile-2", "smile-3", "smile-4", "cool", "happy-3", "love-2", "laughing-3", "flower"]
    static let spaceIcons = ["flower", "starwindow", "sunflower", "openlovebook", "starchat", "lovemusicnote", "heartfill", "moonsparkle"]
    static let emoji = ["💛", "✨", "💖", "🙌", "😂", "🌿", "🥹", "🔥"]
    static let inkOnCover = Color(red: 0.24, green: 0.14, blue: 0.22)
}

struct AssetIcon: View {
    var name: String
    var size: CGFloat = 21

    init(_ name: String, size: CGFloat = 21) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct AssetLabel: View {
    var title: String
    var icon: String
    var size: CGFloat = 19

    init(_ title: String, _ icon: String, size: CGFloat = 19) {
        self.title = title
        self.icon = icon
        self.size = size
    }

    var body: some View {
        Label { Text(title) } icon: { AssetIcon(icon, size: size) }
    }
}

struct IconButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AssetIcon(icon)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct KindredAvatar: View {
    var name: String
    var icon: String
    var palette: KindredPalette
    var media: BlockMedia?
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 42

    init(_ person: Person) {
        name = person.name
        icon = person.avatar
        palette = person.palette
        media = person.avatarMedia
    }

    init(name: String, icon: String, palette: KindredPalette, media: BlockMedia? = nil) {
        self.name = name
        self.icon = icon
        self.palette = palette
        self.media = media
    }

    var body: some View {
        ZStack {
            Circle().fill(palette.cover)
            if let media {
                KindredImage(item: media, compact: true)
            } else {
                AssetIcon(icon, size: diameter * 0.58)
                    .foregroundStyle(KindredDesign.inkOnCover)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct KindredBanner: View {
    var palette: KindredPalette
    var icon: String
    var media: BlockMedia?

    var body: some View {
        ZStack(alignment: .trailing) {
            LinearGradient(colors: [palette.cover.opacity(0.72), palette.cover], startPoint: .leading, endPoint: .trailing)
            if let media {
                KindredImage(item: media, compact: true)
            } else {
                AssetIcon(icon, size: 84)
                    .rotationEffect(.degrees(-11))
                    .padding(.trailing, 32)
                    .foregroundStyle(KindredDesign.inkOnCover.opacity(0.74))
            }
        }
        .frame(height: 132)
        .clipped()
        .accessibilityHidden(true)
    }
}

struct PageContent<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: KindredDesign.spacing) {
                content
            }
            .frame(maxWidth: KindredDesign.contentWidth)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.vertical, 18)
        }
        .background(KindredDesign.canvas)
    }
}

struct KindredEmpty: View {
    var title: String
    var detail: String
    var icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            AssetIcon(icon, size: 30).foregroundStyle(.tint)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .kindredCard()
    }
}

struct SectionHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.title2.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

struct SearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 10) {
            AssetIcon("searchwavy", size: 17).foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: { AssetIcon("closearrow", size: 17) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(13)
        .background(KindredDesign.paper, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(KindredDesign.line))
    }
}

extension View {
    func kindredCard(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(KindredDesign.paper, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(KindredDesign.line).allowsHitTesting(false))
    }

    func kindredClose(_ action: @escaping () -> Void) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            IconButton(title: "Close", icon: "closearrow", action: action)
        }
    }
}
