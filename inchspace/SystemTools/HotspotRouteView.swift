import SwiftUI

struct HotspotRouteView: View {
    private enum Mode: Hashable { case current, example, preview(String) }

    let network: HotspotNetwork
    @State private var mode = Mode.current

    private static let example = HotspotNetwork.RouteDiagram(
        guestPorts: [.init(device: "en5", name: "USB Wi-Fi", kind: .wifi)],
        uplink: .init(device: "en0", name: "Wi-Fi", kind: .wifi)
    )

    private var route: HotspotNetwork.RouteDiagram {
        switch mode {
        case .current: network.routeDiagram()
        case .example: Self.example
        case let .preview(device): network.routeDiagram(previewUplink: device)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("热点路径示意").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("显示接法", selection: $mode) {
                    Text("当前接法").tag(Mode.current)
                    if network.radios.count > 1 {
                        ForEach(network.radios, id: \.device) { port in
                            Text("预览：\(port.label) 作出口").tag(Mode.preview(port.device))
                        }
                    }
                    Text("双 Wi-Fi 示例").tag(Mode.example)
                }
                .labelsHidden().fixedSize()
            }
            let route = route
            HotspotPathDrawing(route: route)
            switch mode {
            case .current:
                Text("按当前连接推算接口角色。访客入口以系统「互联网共享」中勾选的端口为准。")
                    .font(.callout).foregroundStyle(.secondary)
            case .example:
                Text("示例中，客人连到 USB Wi-Fi，Mac 通过 en0 上网。请按自己机器的接口名称设置。")
                    .font(.callout).foregroundStyle(.secondary)
            case .preview:
                Text("正在预览所选接法。请在系统「互联网共享」中选择对应的来源和端口。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
        .onChange(of: network.radios.map(\.device).sorted()) { _, devices in
            if case let .preview(device) = mode, devices.count < 2 || !devices.contains(device) { mode = .current }
        }
    }
}

struct HotspotPathDrawing: View {
    let route: HotspotNetwork.RouteDiagram

    var body: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                AppIconTile(symbol: "iphone")
                arrow(connected: !route.guestPorts.isEmpty)
                AppIconTile(symbol: "desktopcomputer")
                arrow(connected: route.uplink != nil)
                AppIconTile(symbol: "globe")
            }
            GridRow(alignment: .top) {
                Text("客人设备")
                role("访客入口", ports: route.guestPorts, empty: "待确认")
                Text("Mac")
                role("上网出口", ports: route.uplink.map { [$0] } ?? [], empty: "待确认")
                Text("互联网")
            }
            .font(.callout.weight(.medium))
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func role(_ title: String, ports: [HotspotInterface], empty: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.callout.bold()).foregroundStyle(.primary)
            Text(ports.isEmpty ? empty : ports.map(\.label).joined(separator: " 或 "))
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func arrow(connected: Bool) -> some View {
        Image(systemName: connected ? "arrow.right" : "minus.dashed")
            .foregroundStyle(connected ? Color.accentColor : .secondary)
            .accessibilityHidden(true)
    }
}
