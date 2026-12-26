import Foundation

/// A user-copyable, privacy-minimised description of a completed local scan.
///
/// Artifacts contain aggregate counts and classifications only. File names, paths, byte
/// fragments, metadata values, page text and image content are intentionally excluded.
nonisolated struct ReportArtifact: Equatable, Sendable {
    let title: String
    let fields: [String]

    var plainText: String {
        ([title] + fields).joined(separator: "\n")
    }
}

nonisolated enum LocalReportArtifact {
    static func directoryComparison(_ report: DirectoryComparison.Report) -> ReportArtifact {
        let review = report.skipped
        let sizes = report.sizes
        return ReportArtifact(
            title: "本机目录对比摘要",
            fields: [
                "差异：\(report.count(.differences)) 项",
                "未比较：\(review.total) 项",
                "A 侧普通文件：\(sizes.a.files) 个",
                "B 侧普通文件：\(sizes.b.files) 个",
                "A 侧逻辑大小：\(sizes.a.bytes) 字节",
                "B 侧逻辑大小：\(sizes.b.bytes) 字节",
                "净变化（B − A）：\(sizes.difference) 字节"
            ]
        )
    }

    static func pdfPageSizes(_ report: PDFPageSizeReport) -> ReportArtifact {
        var fields = [
            "页数：\(report.pages.count)",
            "规格种类：\(report.groups.count)",
            "已裁切：\(report.croppedCount) 页",
            "无法判定：\(report.unknownCount) 页"
        ]
        if let main = report.mainSize {
            fields.append("主规格：\(main.label)")
        } else {
            fields.append("主规格：无法唯一判定")
        }
        return ReportArtifact(title: "PDF 页面尺寸摘要", fields: fields)
    }

    static func fileEncoding(_ report: FileEncodingReport) -> ReportArtifact {
        var fields = [
            "文件大小：\(report.byteCount) 字节",
            "BOM：\(report.bom?.rawValue ?? "无")",
            "是否纯 ASCII：\(report.isASCII ? "是" : "否")",
            "原始零字节：\(report.zeroByteCount) 个"
        ]
        fields.append(report.firstZeroByte.map { "首个零字节：第 \($0) 字节" } ?? "首个零字节：无")
        fields.append(report.firstInvalidByte.map { "首个无效序列：第 \($0) 字节" } ?? "首个无效序列：无")
        fields.append(report.nullScalarCount.map { "解码后的空字符：\($0) 个" } ?? "解码后的空字符：无法统计")
        return ReportArtifact(title: "文本编码检查摘要", fields: fields)
    }

    static func imageMetadata(_ report: ImageMetadataReport) -> ReportArtifact {
        let counts = Dictionary(grouping: ImageMetadataReport.Category.allCases, by: report.status)
            .mapValues(\.count)
        var fields = [
            "格式：\(report.format.rawValue)",
            "显示尺寸：\(report.width) × \(report.height) 像素",
            "文件大小：\(report.byteCount) 字节"
        ]
        for category in ImageMetadataReport.Category.allCases {
            fields.append("\(category.rawValue)：\(report.status(category).rawValue)")
        }
        fields.append("汇总：已发现 \(counts[.found, default: 0]) 类，未发现 \(counts[.notFound, default: 0]) 类，无法判定 \(counts[.unknown, default: 0]) 类")
        return ReportArtifact(title: "图片元数据检查摘要", fields: fields)
    }
}
