import Foundation

extension DeveloperToolbox.Mode {
    /// Menus and search results have room to identify the sheet on its parent page.
    var navigationTitle: String {
        switch self {
        case .time: "时间戳、时间间隔核对与跨时区排期"
        case .url: "URL 编码与网址参数核对"
        default: rawValue
        }
    }

    /// Only static labels enter either search index. A search result opens the
    /// existing draft with its chosen options, including the CSV/TSV delimiter.
    var searchAliases: [String] {
        switch self {
        case .json: ["格式化", "压缩", "校验", "JSON格式化", "JSON压缩", "JSON校验", "minify"]
        case .time: ["Unix", "timestamp", "日期", "ISO 8601", "ISO8601", "时区", "毫秒",
                     "时间戳与跨时区排期", "时间间隔核对", "时间差", "time intervals",
                     "跨时区排期", "时区换算", "世界时间", "夏令时", "DST", "IANA", "time zone", "timezone"]
        case .url: ["URL", "URL编码", "URL解码", "百分号", "编解码", "encode", "decode",
                    "网址参数", "网址参数核对", "核对网址参数", "网址参数对比", "查询参数", "URL参数", "URL 参数",
                    "URL query", "query string", "query parameters", "URLSearchParams"]
        case .comparison: ["文本比较", "差异", "diff", "compare"]
        case .table: ["CSV", "TSV", "表格转JSON", "CSV转JSON", "TSV转JSON", "逗号", "制表符"]
        case .lists: ["列表去重", "合并去重", "交集", "差集", "并集", "intersection", "union"]
        case .inspection: ["文本检查", "不可见字符", "行尾空白", "零宽空格", "BOM", "UTF-8", "Unicode", "Tab"]
        case .jsonLines: ["逐行 JSON", "逐行JSON", "JSON Lines", "JSONLines", "JSONL", "NDJSON", "JSON 数组", "JSON数组", "数组拆行"]
        case .colors: ["颜色", "颜色对比度", "文字对比度", "前景色", "背景色", "RGB", "sRGB", "CSS", "WCAG", "color", "contrast"]
        case .cron: ["Cron", "Cron预览", "crontab", "Cron 表达式", "Cron表达式", "定时表达式", "触发时间预览", "Cron触发时间预览", "定时任务预览", "cron schedule"]
        }
    }

    /// Exact titles outrank resources. An alias ranks below an exact resource
    /// name, but ahead of a prefix. The shared parent label alone never matches.
    func searchScore(words: [String]) -> Int? {
        let terms = words.filter { !["开发工具箱", "工具箱", "工具", "开发"].contains($0) }
        guard !terms.isEmpty else { return nil }
        let query = terms.joined(separator: " ")
        // Keep bare HEX out of the parent tool's aliases. It belongs to the radix calculator.
        if self == .colors, ["hex颜色", "颜色hex", "hex色值"].contains(terms.joined()) { return 350 }
        let title = rawValue.lowercased()
        if title == query || navigationTitle.lowercased() == query { return 600 }
        let aliases = searchAliases.map { $0.lowercased() }
        if aliases.contains(query) { return 350 }
        if title.hasPrefix(query) { return 300 }
        if terms.allSatisfy({ title.contains($0) }) { return 200 }
        let context = ([title] + aliases).joined(separator: " ")
        return terms.allSatisfy { context.contains($0) } ? 100 : nil
    }
}
