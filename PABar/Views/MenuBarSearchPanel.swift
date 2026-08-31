import AppKit
import SwiftUI

@MainActor
final class MenuBarSearchSession: ObservableObject {
    @Published var query = ""
    @Published var selectedIndex = 0
    @Published private(set) var keyboardNavigationRevision = 0
    @Published private(set) var queryRevision = 0

    func reset() {
        let hadQuery = !query.isEmpty
        query = ""
        selectedIndex = 0
        if !hadQuery {
            queryRevision &+= 1
        }
    }

    func moveSelection(by offset: Int, resultCount: Int) {
        guard resultCount > 0 else {
            selectedIndex = 0
            return
        }

        selectedIndex = (selectedIndex + offset + resultCount) % resultCount
        keyboardNavigationRevision &+= 1
    }

    func select(index: Int, resultCount: Int) {
        guard resultCount > 0 else {
            selectedIndex = 0
            return
        }

        selectedIndex = min(max(index, 0), resultCount - 1)
    }

    func selectFirstForQuery(resultCount: Int) {
        select(index: 0, resultCount: resultCount)
        queryRevision &+= 1
    }

    func clampSelection(resultCount: Int) {
        guard resultCount > 0 else {
            selectedIndex = 0
            return
        }

        selectedIndex = min(selectedIndex, resultCount - 1)
    }
}

enum CapturedMenuBarSearch {
    private struct RankedItem {
        let item: CapturedMenuBarItem
        let score: Int
        let sourceIndex: Int
    }

    static func rankedItems(
        _ items: [CapturedMenuBarItem],
        query: String
    ) -> [CapturedMenuBarItem] {
        let normalizedQuery = normalized(query)
        guard !normalizedQuery.isEmpty else { return items }

        return items.enumerated().compactMap { element -> RankedItem? in
            let sourceIndex = element.offset
            let item = element.element
            guard let score = score(for: item, query: normalizedQuery) else {
                return nil
            }
            return RankedItem(item: item, score: score, sourceIndex: sourceIndex)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            return lhs.sourceIndex < rhs.sourceIndex
        }
        .map(\.item)
    }

    static func applicationIcon(for item: CapturedMenuBarItem) -> NSImage {
        let meaningfulNames = [item.name, item.ownerName]
            .filter { name in
                !name.isEmpty && ![
                    "系统项目",
                    "控制中心",
                    "时钟",
                    "Clock",
                    "BentoBox-0"
                ].contains(name)
            }

        for name in meaningfulNames {
            let matches = NSWorkspace.shared.runningApplications.filter {
                $0.localizedName == name
            }
            guard matches.count == 1, let icon = matches[0].icon?.copy() as? NSImage else {
                continue
            }
            icon.size = NSSize(width: 26, height: 26)
            return icon
        }

        if !item.ownerBundleIdentifier.isEmpty,
           let applicationURL = NSWorkspace.shared.urlForApplication(
               withBundleIdentifier: item.ownerBundleIdentifier
           ) {
            let icon = (NSWorkspace.shared.icon(forFile: applicationURL.path).copy() as? NSImage)
                ?? NSImage(size: NSSize(width: 26, height: 26))
            icon.size = NSSize(width: 26, height: 26)
            return icon
        }

        let fallback = NSImage(
            systemSymbolName: item.ownerBundleIdentifier.hasPrefix("com.apple.")
                ? "apple.logo"
                : "app.dashed",
            accessibilityDescription: item.ownerName
        ) ?? NSImage(size: NSSize(width: 26, height: 26))
        fallback.size = NSSize(width: 26, height: 26)
        return fallback
    }

    private static func score(
        for item: CapturedMenuBarItem,
        query: String
    ) -> Int? {
        let name = normalized(item.name)
        let owner = normalized(item.ownerName)
        let window = normalized(item.windowName)
        let bundle = normalized(item.ownerBundleIdentifier)
        let compactQuery = compactNormalized(query)
        let compactName = compactNormalized(item.name)
        let compactOwner = compactNormalized(item.ownerName)
        let compactWindow = compactNormalized(item.windowName)
        let compactBundle = compactNormalized(item.ownerBundleIdentifier)

        if name == query { return 0 }
        if name.hasPrefix(query) { return 10 }
        if name.contains(query) { return 20 }
        if !compactQuery.isEmpty, compactName == compactQuery { return 5 }
        if !compactQuery.isEmpty, compactName.hasPrefix(compactQuery) { return 15 }
        if !compactQuery.isEmpty, compactName.contains(compactQuery) { return 25 }
        if owner == query { return 30 }
        if owner.hasPrefix(query) { return 35 }
        if owner.contains(query) { return 40 }
        if !compactQuery.isEmpty, compactOwner == compactQuery { return 32 }
        if !compactQuery.isEmpty, compactOwner.hasPrefix(compactQuery) { return 37 }
        if !compactQuery.isEmpty, compactOwner.contains(compactQuery) { return 42 }
        if window == query { return 50 }
        if window.hasPrefix(query) { return 55 }
        if window.contains(query) { return 60 }
        if !compactQuery.isEmpty, compactWindow == compactQuery { return 52 }
        if !compactQuery.isEmpty, compactWindow.hasPrefix(compactQuery) { return 57 }
        if !compactQuery.isEmpty, compactWindow.contains(compactQuery) { return 62 }
        if bundle == query { return 70 }
        if bundle.hasPrefix(query) { return 75 }
        if bundle.contains(query) { return 80 }
        if !compactQuery.isEmpty, compactBundle == compactQuery { return 72 }
        if !compactQuery.isEmpty, compactBundle.hasPrefix(compactQuery) { return 77 }
        if !compactQuery.isEmpty, compactBundle.contains(compactQuery) { return 82 }
        return nil
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compactNormalized(_ value: String) -> String {
        let separators = CharacterSet.punctuationCharacters
            .union(.symbols)
            .union(.whitespacesAndNewlines)
        return normalized(value)
            .components(separatedBy: separators)
            .joined()
    }
}

struct CapturedMenuBarGlyph: View {
    let item: CapturedMenuBarItem
    var slotWidth: CGFloat = 30

    var body: some View {
        Group {
            if item.windowName == "Clock" {
                Image(systemName: "clock")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if let image = item.image {
                if image.isTemplate {
                    Image(nsImage: image)
                        .renderingMode(.template)
                        .foregroundStyle(.primary)
                } else {
                    Image(nsImage: image)
                        .renderingMode(.original)
                }
            } else {
                Image(systemName: "circle.grid.2x2.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: slotWidth, height: 29, alignment: .center)
        .clipped()
    }
}

struct CapturedMenuBarSearchRow: View {
    let item: CapturedMenuBarItem
    let onActivate: () -> Void

    var body: some View {
        Button(action: onActivate) {
            HStack(spacing: 10) {
                Image(nsImage: CapturedMenuBarSearch.applicationIcon(for: item))
                    .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if !item.ownerName.isEmpty {
                        Text(item.ownerName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)
                CapturedMenuBarGlyph(item: item)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 42, maxHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(0.38), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct MenuBarSearchPanel: View {
    @ObservedObject var store: MenuBarStore
    @ObservedObject var session: MenuBarSearchSession
    let onActivate: (CapturedMenuBarItem) -> Void
    let onClose: () -> Void

    @FocusState private var searchFocused: Bool

    private var results: [CapturedMenuBarItem] {
        CapturedMenuBarSearch.rankedItems(
            store.capturedSystemItems,
            query: session.query
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            Divider().opacity(0.7)

            if store.capturedSystemItems.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.isCapturingSystemItems ? "正在读取菜单栏项目…" : "暂时没有可搜索的菜单栏项目")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView("没有匹配项目", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultList
            }
        }
        .frame(width: 440, height: 416)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.7)
        )
        .shadow(color: .black.opacity(0.26), radius: 24, y: 12)
        .onAppear {
            searchFocused = true
            session.clampSelection(resultCount: results.count)
        }
        .onChange(of: session.query) { _, _ in
            session.selectFirstForQuery(resultCount: results.count)
        }
        .onReceive(store.$capturedSystemItems) { _ in
            session.clampSelection(resultCount: results.count)
        }
        .onExitCommand(perform: onClose)
    }

    private var searchHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 23, weight: .regular))
                .foregroundStyle(.secondary)

            TextField("搜索菜单栏项目", text: $session.query)
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .regular))
                .focused($searchFocused)

            Image(systemName: "rectangle.3.group.fill")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .padding(.horizontal, 15)
        .frame(height: 56)
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        searchResultRow(item: item, index: index)
                            .id(item.id)
                            .onHover { hovering in
                                guard hovering else { return }
                                session.select(index: index, resultCount: results.count)
                            }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onAppear {
                guard let first = results.first else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    proxy.scrollTo(first.id, anchor: .top)
                }
            }
            .onChange(of: session.keyboardNavigationRevision) { _, _ in
                guard results.indices.contains(session.selectedIndex) else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(results[session.selectedIndex].id, anchor: nil)
                }
            }
            .onChange(of: session.queryRevision) { _, _ in
                guard let first = results.first else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    proxy.scrollTo(first.id, anchor: .top)
                }
            }
        }
    }

    private func searchResultRow(
        item: CapturedMenuBarItem,
        index: Int
    ) -> some View {
        let selected = session.selectedIndex == index

        return Button {
            onActivate(item)
        } label: {
            HStack(spacing: 9) {
                Text(selected ? "↵" : (index < 9 ? "⌘\(index + 1)" : ""))
                    .font(.system(size: 17, weight: .medium, design: .rounded))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .frame(width: 35, alignment: .center)

                Image(nsImage: CapturedMenuBarSearch.applicationIcon(for: item))
                    .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    Text("显示菜单栏项目并打开")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .opacity(selected ? 1 : 0)
                        .accessibilityHidden(!selected)
                }

                Spacer(minLength: 4)
                CapturedMenuBarGlyph(item: item)
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            selected
                ? Color.accentColor.opacity(0.20)
                : Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }
}
