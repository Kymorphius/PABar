import Foundation

enum ItemVisibility: String, Codable, CaseIterable, Identifiable {
    case shown
    case tucked
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shown: "常驻"
        case .tucked: "折叠"
        case .hidden: "隐藏"
        }
    }

    var subtitle: String {
        switch self {
        case .shown: "始终出现在快捷面板"
        case .tucked: "展开后显示"
        case .hidden: "仅在搜索中显示"
        }
    }

    var symbol: String {
        switch self {
        case .shown: "pin.fill"
        case .tucked: "chevron.left.2"
        case .hidden: "eye.slash.fill"
        }
    }
}

struct MenuBarItem: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var detail: String
    var symbol: String
    var tintHex: String
    var visibility: ItemVisibility
    var isEnabled: Bool
    var order: Int

    init(
        id: UUID = UUID(),
        name: String,
        detail: String,
        symbol: String,
        tintHex: String,
        visibility: ItemVisibility,
        isEnabled: Bool = true,
        order: Int
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.symbol = symbol
        self.tintHex = tintHex
        self.visibility = visibility
        self.isEnabled = isEnabled
        self.order = order
    }
}

