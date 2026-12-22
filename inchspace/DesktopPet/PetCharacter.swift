import Foundation

enum PetCategory: String, CaseIterable, Sendable {
    case anime = "二次元"
    case robot = "机器人"
    case companion = "动物与精灵"
}

/// Raw values are saved in preferences. The declaration order is the gallery order.
enum PetCharacter: String, CaseIterable, Sendable {
    case lingyin, nyako, sakuya, xiaocheng, dyt, aqua, iris, luna, jiajia, mei, basstt
    case rupet, robot, reachy
    case maltese, golden, lihua, woogi, polin

    struct Details: Sendable {
        let title: String
        let category: PetCategory
        let credit: String
        let source: URL?
        let license: String

        init(_ title: String, _ category: PetCategory, _ credit: String, _ repository: String?, _ license: String) {
            self.title = title
            self.category = category
            self.credit = credit
            self.source = repository.flatMap { URL(string: "https://github.com/\($0)") }
            self.license = license
        }
    }

    var title: String { details.title }
    var assetName: String { "Pet" + rawValue.capitalized }

    var details: Details {
        switch self {
        case .lingyin: .init("铃音", .anime, "铃音 · 原创音乐少女", nil, "AI 辅助绘制")
        case .nyako: .init("机械喵子", .anime, "Nyako Shigure · Nyakku", "moefyit/codex-pets", "CC0 1.0")
        case .sakuya: .init("时雨咲夜", .anime, "Sakuya Shigure · Nyakku", "moefyit/codex-pets", "CC0 1.0")
        case .xiaocheng: .init("小澄", .anime, "小澄·薄荷助手 by fichil", "fichil/codex-pets", "CC BY 4.0")
        case .dyt: .init("杜言她", .anime, "杜言她 · Manhao Yuan", "ymhlap/codex-pet-dyt", "MIT")
        case .aqua: .init("水蓝法师", .anime, "Aqua Mage · td2sk", "td2sk/codex-pet-aqua-mage", "CC0 1.0")
        case .iris: .init("Iris", .anime, "Iris Codex Pet contributors", "Iris-direct/iris-codex-pet", "MIT")
        case .luna: .init("露娜", .anime, "Luna · mengfusheng4", "mengfusheng4/luna-codex-pet", "MIT")
        case .jiajia: .init("佳佳", .anime, "Jiajia Codex Pet by HexJuly", "HexJuly/jiajia-codex-pet", "CC BY 4.0")
        case .mei: .init("梅小水", .anime, "梅小水 · wzf-cn", "wzf-cn/codex-opera-pets", "CC BY 4.0")
        case .basstt: .init("Basstt", .anime, "Basstt · Basstt ElSevic", "BassttElSevic/basstt-codex-pet", "CC BY 4.0")
        case .rupet: .init("小鲁", .robot, "ruPet · ruvnet", "ruvnet/ruPet", "MIT")
        case .robot: .init("小黄", .robot, "RobotExpressive · KanadeK", "KanadeK/robot-expressive-codex-pet", "CC0 1.0")
        case .reachy: .init("小瑞", .robot, "Reachy Mini · Pollen Robotics · mattt", "mattt/pollen-codex-pets", "Apache 2.0")
        case .maltese: .init("小白", .companion, "Maltese · dogovo", "dogovo/Codex-pets", "CC0 1.0")
        case .golden: .init("金毛", .companion, "Golden Retriever · dogovo", "dogovo/Codex-pets", "CC0 1.0")
        case .lihua: .init("狸花", .companion, "Lihua · Nyakku", "moefyit/codex-pets", "CC0 1.0")
        case .woogi: .init("白狐", .companion, "Woogi · Kwangnam Yu", "phykn/woogi", "MIT")
        case .polin: .init("小花粉", .companion, "Polín · Jose Oteros", "Oteros/polin-codex-pet", "CC0 1.0")
        }
    }

    static func characters(in category: PetCategory?) -> [Self] {
        guard let category else { return allCases }
        return allCases.filter { $0.details.category == category }
    }

    static func matching(_ text: String) -> [Self] {
        let query = PetSettingsQuery(text)
        return allCases.filter { query.matches([$0.title, $0.rawValue, $0.details.category.rawValue, $0.details.credit]) }
    }

    static let searchNames = allCases.map { "\($0.title) \($0.rawValue) \($0.details.credit)" }.joined(separator: " ")
}
