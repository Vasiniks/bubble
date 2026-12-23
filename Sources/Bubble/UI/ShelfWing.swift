import SwiftUI

/// The tucked menu bar icons, on the right of the collapsed notch: a few at a time, with the
/// rest a sideways swipe away. Muted until pointed at, so they sit with the readouts.
struct ShelfWing: View {
    let shelf: MenuBarShelf
    let visible: Int
    let height: CGFloat
    /// The leftmost icon in view.
    @State private var leading: ShelfItem.ID?

    var body: some View {
        let width = CGFloat(visible) * BubbleGeometry.shelfItemWidth
        let scrolls = shelf.items.count > visible

        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(shelf.items) { item in
                    ShelfButton(item: item)
                }
            }
            .scrollTargetLayout()
            .frame(height: height)
        }
        .scrollIndicators(.never)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $leading)
        .scrollDisabled(!scrolls)
        .frame(width: width, height: height)
        .overlay(alignment: .bottom) {
            if scrolls, pages <= 6 {
                PageDots(count: pages, current: page)
                    .padding(.bottom, 2.5)
            }
        }
        .padding(.horizontal, BubbleGeometry.shelfPadding)
    }

    private var pages: Int {
        (shelf.items.count + visible - 1) / max(1, visible)
    }

    /// The last page may start partway through one, so it counts as soon as the end is in view.
    private var page: Int {
        let index = shelf.items.firstIndex { $0.id == leading } ?? 0
        return index + visible >= shelf.items.count ? pages - 1 : index / max(1, visible)
    }
}

/// Takes the icons' place in the open notch while macOS won't let Bubble tuck any.
struct ShelfNotice: View {
    let problem: ShelfProblem
    @State private var isHovering = false

    var body: some View {
        Button {
            OverlayWindowController.shared.openShelfSettings(problem)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                Text(problem == .blocked ? "Icons blocked" : "Allow icons")
                    .font(.system(size: 10, weight: .medium))
            }
            .fixedSize()
            .foregroundStyle(isHovering ? Palette.primary : Palette.secondary)
            .frame(width: BubbleGeometry.shelfWidth(icons: BubbleGeometry.shelfPage), height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityHint(help)
    }

    private var help: String {
        switch problem {
        case .blocked: "macOS is blocking Bubble's menu bar item. Click, then under Allow in the Menu Bar turn on Bubble and any app you've opened it from."
        case .access: "Bubble needs Accessibility access to tuck menu bar icons. Click to allow it."
        }
    }
}

private struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == current ? Palette.secondary : Palette.track)
                    .frame(width: 2.5, height: 2.5)
            }
        }
        .animation(.smooth(duration: 0.16), value: current)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ShelfButton: View {
    let item: ShelfItem
    @State private var isHovering = false

    var body: some View {
        Button {
            OverlayWindowController.shared.openShelfItem(item)
        } label: {
            glyph
                .frame(width: 18, height: 18)
                .saturation(isHovering ? 1 : 0)
                .opacity(isHovering ? 1 : 0.72)
                .frame(width: BubbleGeometry.shelfItemWidth, height: 26)
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.white.opacity(isHovering ? 0.14 : 0))
                        .padding(.horizontal, 1)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { isHovering = inside }
        }
        .help(item.name)
        .accessibilityLabel(item.name)
    }

    @ViewBuilder
    private var glyph: some View {
        if let icon = item.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.primary)
        }
    }
}
