import SwiftUI

/// Live frame of the image row the pointer is on, reported up to the page so
/// the hover preview can render OUTSIDE the ScrollView (a flyout anchored in
/// the list would be clipped by the viewport above the topmost row).
private struct HoverImageAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// The clipboard history app: searchable list of everything copied on the
/// system — text, images, and copied files. Tapping a row re-copies it;
/// hovering reveals delete; long items expand in place; image rows float a
/// full-size preview above the row.
struct ClipboardAppView: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var clipboard: ClipboardStore
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var hoveredImageID: Int?
    @State private var hoverImage: NSImage?

    private var filtered: [ClipboardStore.Item] {
        query.isEmpty
            ? clipboard.items
            : clipboard.items.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 10) {
            searchField

            HStack(spacing: 8) {
                Text("\(clipboard.items.count) item\(clipboard.items.count == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(theme.textTertiary)
                Spacer()
                if !clipboard.items.isEmpty {
                    Button {
                        clipboard.clear()
                    } label: {
                        Label("Clear", systemImage: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(theme.cardFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.cardStroke, lineWidth: 1))
                    }
                    .buttonStyle(.pressable)
                    .help("Clear clipboard history")
                }
            }

            if clipboard.items.isEmpty {
                emptyState
            } else if filtered.isEmpty {
                Text("No copies match “\(query)”")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if clipboard.isPaused { pausedChip }
                        ForEach(filtered) { item in
                            ClipboardRow(item: item, onImageHover: { hoveredImageID = $0 })
                        }
                    }
                }
            }
        }
        .padding(14)
        .overlayPreferenceValue(HoverImageAnchorKey.self) { anchor in
            hoverFlyout(anchor: anchor)
        }
        .onChange(of: hoveredImageID) { _, newID in
            guard let id = newID else {
                hoverImage = nil
                return
            }
            guard let item = clipboard.items.first(where: { $0.id == id }) else { return }
            Task {
                let image = await clipboard.fullImageAsync(for: item)
                if hoveredImageID == id { hoverImage = image }
            }
        }
    }

    // MARK: hover preview

    /// Cap the preview without upscaling (dimensions were stored at capture).
    private func hoverPreviewSize(for item: ClipboardStore.Item) -> CGSize? {
        guard let width = item.pixelWidth, let height = item.pixelHeight,
              width > 0, height > 0 else { return nil }
        let scale = min(1, 280 / CGFloat(width), 210 / CGFloat(height))
        return CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
    }

    /// Floats the hovered row's full image above the row, clamped to the page
    /// top so it never clips; anchored to the live row frame (scroll-safe).
    @ViewBuilder
    private func hoverFlyout(anchor: Anchor<CGRect>?) -> some View {
        GeometryReader { geo in
            if let anchor, let id = hoveredImageID,
               let item = clipboard.items.first(where: { $0.id == id }),
               let image = hoverImage,
               let size = hoverPreviewSize(for: item) {
                let rowFrame = geo[anchor]
                let height = min(size.height, max(80, rowFrame.minY - 24))
                let width = size.width * (height / size.height)
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.cardStroke, lineWidth: 1))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(theme.cardFill)
                        .padding(-6))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(theme.cardStroke, lineWidth: 1)
                        .padding(-6))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .position(x: rowFrame.midX, y: rowFrame.minY - 6 - height / 2)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: hoveredImageID)
    }

    // MARK: pieces

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textTertiary)
            TextField("Search copies", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(theme.textPrimary)
                .focused($searchFocused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
                .buttonStyle(.pressable)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(searchFocused ? theme.accent.opacity(0.5) : theme.cardStroke, lineWidth: 1)
        )
        .animation(PanelMotion.hover, value: searchFocused)
    }

    /// Paused is set in Settings — the chip exists so a forgotten pause is
    /// discoverable (and one tap undoes it).
    private var pausedChip: some View {
        Button {
            clipboard.isPaused = false
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Capture paused — tap to resume")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(theme.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(theme.accent.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(theme.accent.opacity(0.4), lineWidth: 1))
        }
        .buttonStyle(.pressable)
        .help("Resume clipboard capture")
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(theme.textTertiary)
                .themeGlow(theme)
            Text("Nothing copied yet")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Text("Everything you copy lands here automatically")
                .font(.system(size: 11))
                .foregroundStyle(theme.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One history row: tap to re-copy, hover to reveal delete, chevron to
/// expand long content in place. Hovering an image row reports upward so the
/// page floats a full-size preview above the row.
private struct ClipboardRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var clipboard: ClipboardStore
    let item: ClipboardStore.Item
    let onImageHover: (Int?) -> Void
    @State private var hovered = false
    @State private var expanded = false
    @State private var expandedImage: NSImage?

    private var isLink: Bool {
        let lowered = item.text.lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }

    private var linkDomain: String? {
        guard isLink else { return nil }
        return URL(string: item.text)?.host
    }

    private var isExpandable: Bool {
        switch item.kind {
        case .text: item.text.count > 140 || item.text.range(of: "\n") != nil
        case .image: true
        case .files: (item.filePaths?.count ?? 0) > 3
        }
    }

    private var isFlashing: Bool { clipboard.flashID == item.id }

    var body: some View {
        HStack(spacing: 6) {
                Button {
                    clipboard.recopy(item)
                } label: {
                    rowContent
                }
                .buttonStyle(.pressable)

                if isExpandable {
                    Button { toggleExpanded() } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(theme.textTertiary)
                            .padding(5)
                    }
                    .buttonStyle(.pressable)
                    .help(expanded ? "Collapse" : "Show full copy")
                }

                if hovered {
                    Button {
                        clipboard.remove(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(6)
                            .background(Circle().fill(theme.cardFill))
                            .overlay(Circle().strokeBorder(theme.cardStroke, lineWidth: 1))
                    }
                    .buttonStyle(.pressable)
                    .transition(.opacity)
                    .help("Remove from history")
                }
            }
        .onHover { entering in
            hovered = entering
            onImageHover(entering && item.kind == .image ? item.id : nil)
        }
        .anchorPreference(key: HoverImageAnchorKey.self, value: .bounds) {
            hovered && item.kind == .image ? $0 : nil
        }
    }

    private func toggleExpanded() {
        if !expanded, item.kind == .image, expandedImage == nil {
            expandedImage = clipboard.fullImage(for: item)
        }
        expanded.toggle()
    }

    @ViewBuilder
    private var rowContent: some View {
        HStack(spacing: 10) {
            kindIcon

            VStack(alignment: .leading, spacing: 4) {
                switch item.kind {
                case .text: textContent
                case .image: imageContent
                case .files: filesContent
                }
            }
            Spacer(minLength: 0)

            if isFlashing {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isFlashing ? theme.accent.opacity(0.14) : theme.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isFlashing ? theme.accent.opacity(0.5) : theme.cardStroke, lineWidth: 1)
        )
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFlashing)
    }

    @ViewBuilder
    private var kindIcon: some View {
        switch item.kind {
        case .text:
            Image(systemName: isLink ? "link" : "doc.on.doc")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.accent)
                .themeGlow(theme)
                .frame(width: 16)
        case .image:
            if let thumbnail = clipboard.thumbnail(for: item) {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 20, height: 20)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(theme.cardStroke, lineWidth: 1))
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .themeGlow(theme)
                    .frame(width: 16)
            }
        case .files:
            if let icon = clipboard.fileIcon(for: item) {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 17, height: 17)
            } else {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .themeGlow(theme)
                    .frame(width: 16)
            }
        }
    }

    @ViewBuilder
    private var textContent: some View {
        if expanded {
            ScrollView(.vertical, showsIndicators: false) {
                Text(item.text)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        } else {
            Text(item.text)
                .font(.system(size: 12))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        caption
    }

    @ViewBuilder
    private var imageContent: some View {
        if expanded, let image = expandedImage {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.cardStroke, lineWidth: 1))
        } else {
            HStack(spacing: 8) {
                Text("Image")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                if let width = item.pixelWidth, let height = item.pixelHeight, width > 0 {
                    Text("\(width) × \(height)")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
        caption
    }

    @ViewBuilder
    private var filesContent: some View {
        let paths = item.filePaths ?? []
        if expanded {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(paths, id: \.self) { path in
                    Text(path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } else {
            Text(item.displayTitle)
                .font(.system(size: 12))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        caption
    }

    private var caption: some View {
        HStack(spacing: 5) {
            if let domain = linkDomain {
                Text(domain)
                    .foregroundStyle(theme.textTertiary)
            }
            Text(item.date, format: .relative(presentation: .named))
                .monospacedDigit()
                .foregroundStyle(theme.textTertiary)
        }
        .font(.system(size: 10))
    }
}
