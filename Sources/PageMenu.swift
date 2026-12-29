import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case cut = "Cut", edit = "Edit", color = "Color", chat = "Чат"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .cut: return "scissors"
        case .edit: return "slider.horizontal.below.rectangle"
        case .color: return "circle.hexagongrid"
        case .chat: return "bubble.left.and.text.bubble.right"
        }
    }
}

/// Меню страниц: свёрнуто в кнопку справа внизу, раскрывается поверх экрана и ничего не сдвигает.
struct PageMenu: View {
    /// Место, которое страницы оставляют снизу под свёрнутую кнопку. Остальная её часть лежит в отступе под полосой «домой».
    static let inset: CGFloat = 20

    @Binding var page: Page
    @State private var open = false

    var body: some View {
        GeometryReader { geometry in
            let dip = min(26, geometry.safeAreaInsets.bottom)
            ZStack(alignment: .bottomTrailing) {
                if open {
                    Color.black.opacity(0.001)
                        .onTapGesture { toggle() }
                        .accessibilityHidden(true)
                }
                HStack(spacing: 0) {
                    if open {
                        ForEach(Page.allCases) { item($0) }
                    }
                    Button { toggle() } label: {
                        Image(systemName: open ? "chevron.right" : "square.grid.2x2.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 46, height: open ? 58 : 40)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(open ? Color.secondary : .accentColor)
                    .accessibilityLabel(open ? "Свернуть меню" : "Меню страниц")
                    .accessibilityIdentifier("pages")
                }
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 1))
                .padding(.trailing, 12)
                .offset(y: open ? 0 : dip)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
    }

    private func item(_ item: Page) -> some View {
        Button {
            page = item
            toggle()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.icon).font(.system(size: 19))
                Text(item.rawValue).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .contentShape(Rectangle())
        }
        .foregroundStyle(item == page ? Color.accentColor : .primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.rawValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("page-\(item)")
    }

    private func toggle() { withAnimation(.snappy(duration: 0.25)) { open.toggle() } }
}
