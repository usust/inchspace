import Charts
import Foundation
import SwiftUI

/// Statistics and chart marks use the same bounded, single-target sample window.
struct NetworkTrendStats {
    struct Point: Identifiable {
        let sample: NetworkSample
        let segment: Int
        var id: UUID { sample.id }
    }

    let points: [Point]
    let lastSuccess: Date?
    let timeouts: Int
    let successRate: Double?
    let mean: Double?
    let minimum: Double?
    let maximum: Double?
    let deviation: Double?

    init(_ samples: [NetworkSample]) {
        let window = samples.suffix(60)
        var segment = 0
        points = window.map { sample in
            if !sample.success { segment += 1 }
            return Point(sample: sample, segment: segment)
        }
        let values = window.filter(\.success).compactMap(\.milliseconds)
        let attempts = window.filter { !$0.isInconclusive }.count
        lastSuccess = window.last(where: \.success)?.date
        timeouts = window.filter { $0.failure == .timeout }.count
        successRate = attempts == 0 ? nil : Double(values.count) / Double(attempts)
        minimum = values.min()
        maximum = values.max()
        let average = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        mean = average
        if let average, values.count > 1 {
            let squares = values.map { ($0 - average) * ($0 - average) }
            deviation = (squares.reduce(0, +) / Double(values.count)).squareRoot()
        } else { deviation = nil }
    }

    nonisolated static func ms(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value > 0 && value < 0.01 { return "<0.01 ms" }
        let digits = value < 1 ? 2 : value < 10 ? 1 : 0
        return value.formatted(.number.grouping(.never).precision(.fractionLength(0...digits))) + " ms"
    }

    static func reason(_ failure: NetworkFailure) -> String {
        switch failure {
        case .permission: "\(failure.title)。请检查「系统设置 → 隐私与安全性 → 本地网络」。"
        case .gatewaySilent: "\(failure.title)。部分网关会忽略 Ping，其他内网目标仍会单独检测。"
        case .http(405): "\(failure.title)，可能不支持 HEAD。"
        default: failure.title
        }
    }
}

struct NetworkTrendGraph: View {
    let stats: NetworkTrendStats
    var compact = false

    var body: some View {
        Chart(stats.points) { point in
            let sample = point.sample
            if sample.success, let milliseconds = sample.milliseconds {
                LineMark(x: .value("时间", sample.date), y: .value("毫秒", milliseconds),
                         series: .value("连续样本", point.segment))
                    .foregroundStyle(Color.accentColor)
                PointMark(x: .value("时间", sample.date), y: .value("毫秒", milliseconds))
                    .foregroundStyle(Color.accentColor).symbolSize(compact ? 4 : 20)
            } else {
                RuleMark(x: .value("时间", sample.date))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .foregroundStyle(sample.isInconclusive ? Color.secondary : Color.orange)
                    .accessibilityLabel(sample.failure?.title ?? "暂无结果")
            }
        }
        .chartYScale(domain: 0...max(1, (stats.maximum ?? 0) * 1.12))
        .chartYAxis(compact || stats.maximum == nil ? .hidden : .visible)
        .chartXAxis(compact ? .hidden : .visible)
        .chartLegend(.hidden)
    }
}

struct NetworkTrendDetail: View {
    let target: NetworkTarget
    let samples: [NetworkSample]
    let lastSuccess: Date?
    let recentAverage: Double?

    var body: some View {
        let stats = NetworkTrendStats(samples)
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text(verbatim: target.destination).font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
                .fixedSize(horizontal: false, vertical: true)
            Text("\(target.method.metric) · 超时 \(target.timeout) 秒 · \(target.alerts ? "参与提醒" : "不参与提醒")")
                .font(.caption).foregroundStyle(.secondary)
            if let recentAverage {
                Text("自动监测参考均值 \(NetworkTrendStats.ms(recentAverage)) · 取最近最多 20 次正常耗时")
                    .font(.callout).monospacedDigit()
            }
            if stats.points.isEmpty {
                Text("尚无样本。检测后可查看最近 60 次记录的延迟趋势。")
            } else {
                let date = (lastSuccess ?? stats.lastSuccess)?.formatted(date: .abbreviated, time: .standard) ?? "—"
                Text("最近成功 \(date) · 最近 \(stats.points.count) 次检测")
                    .font(.callout).monospacedDigit()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 8)], alignment: .leading, spacing: 8) {
                    metric("平均", NetworkTrendStats.ms(stats.mean))
                    metric("最低", NetworkTrendStats.ms(stats.minimum))
                    metric("最高", NetworkTrendStats.ms(stats.maximum))
                    metric("波动（标准差）", NetworkTrendStats.ms(stats.deviation))
                    metric("成功率", stats.successRate?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—")
                    metric("超时", "\(stats.timeouts) 次")
                }
                NetworkTrendGraph(stats: stats).frame(height: 132).accessibilityLabel("\(target.name)延迟趋势，单位为毫秒")
                Text("仅统计成功样本的耗时。橙色虚线表示失败，灰色虚线表示无法判定，后者不计入成功率。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(AppTokens.inlineGap).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.medium)).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}
