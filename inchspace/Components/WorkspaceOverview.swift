import SwiftUI

struct WorkspaceOverview: View {
    @ObservedObject var repository: LaunchpadRepository
    @ObservedObject var runner: RunnerStore
    @ObservedObject var servers: ServerManager
    @ObservedObject var sync: FileSyncStore
    @Environment(\.openDestination) private var open

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = geometry.size.width < 720 ? 20 : 30
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    HStack(alignment: .firstTextBaseline) {
                        AppFeatureTitle("空间总览")
                        Spacer()
                        TimelineView(.everyMinute) { context in
                            Label {
                                Text(context.date.formatted(.dateTime.month().day().weekday(.wide).locale(Locale(identifier: "zh_CN"))))
                            } icon: {
                                Image(systemName: "calendar")
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    launchpadCover(height: min(267, max(192, (geometry.size.width - inset * 2) * 0.275)))

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            sectionTitle("快捷工具")
                            Spacer()
                            Button { open(.catalog) } label: {
                                HStack(spacing: 4) {
                                    Text("全部工具")
                                    Image(systemName: "arrow.right").imageScale(.small)
                                }
                                .foregroundStyle(AppPalette.pine)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 12) {
                            ForEach(SidebarDestination.quickTools) { item in
                                Button { open(item) } label: {
                                    VStack(alignment: .leading, spacing: 0) {
                                        HStack(alignment: .top) {
                                            AppIconTile(symbol: item.systemImage, color: item.color, size: 43)
                                            Spacer(minLength: 0)
                                            Image(systemName: "arrow.up.right").font(.caption.weight(.medium)).foregroundStyle(.tertiary)
                                        }
                                        Text(item.title).font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(AppPalette.ink).padding(.top, 14)
                                        Text(item.summary).font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).padding(.top, 4)
                                    }
                                    .padding(16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .appSurface()
                                }
                                .buttonStyle(AppCardButtonStyle())
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle("我的资源")
                        VStack(spacing: 0) {
                            resourceRow(.servers, value: "\(servers.servers.count) 台主机", detail: "SSH 连接与主机配置")
                            Divider().padding(.leading, 62)
                            resourceRow(.runner, value: runner.runningCount > 0 ? "\(runner.runningCount) 个运行中" : "\(runner.tasks.count) 个任务", detail: "命令任务与后台服务")
                            Divider().padding(.leading, 62)
                            resourceRow(.fileSync, value: "\(sync.tasks.count) 个任务", detail: "本地与远程目录同步")
                        }
                        .appSurface()
                    }
                }
                .frame(maxWidth: AppLayout.contentMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, inset)
                .padding(.top, 17)
                .padding(.bottom, 28)
            }
        }
    }

    private var collectionSummary: String {
        let items = repository.library.items
        guard !items.isEmpty else { return "收藏常用的应用、目录和网站。" }
        return LaunchItemCategory.allCases.map { category in
            "\(items.lazy.filter { $0.category == category }.count) 个\(category.title)"
        }.joined(separator: "  ·  ")
    }

    private func launchpadCover(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return ZStack(alignment: .leading) {
            GeometryReader { proxy in
                Image("WorkspaceLandscape")
                    .resizable().scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped().accessibilityHidden(true)
            }
            LinearGradient(stops: [
                .init(color: Color(red: 0.035, green: 0.105, blue: 0.105).opacity(0.83), location: 0),
                .init(color: .black.opacity(0.42), location: 0.34),
                .init(color: .clear, location: 0.74)
            ], startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "square.grid.2x2").font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9)).accessibilityHidden(true)
                Text("我的启动台")
                    .font(.system(size: 34, weight: .bold)).foregroundStyle(.white)
                    .padding(.top, 9)
                Text(collectionSummary).font(.callout).foregroundStyle(.white.opacity(0.95)).padding(.top, 6)
                Button { open(.workspace) } label: {
                    HStack(spacing: 10) {
                        Text("打开启动台")
                        Image(systemName: "arrow.right").imageScale(.small)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent).controlSize(.large)
                .tint(Color(red: 0.16, green: 0.39, blue: 0.31))
                .padding(.top, 19)
            }
            .padding(.horizontal, 30)
        }
        .frame(height: height)
        .background(Color(red: 0.13, green: 0.28, blue: 0.25))
        .clipShape(shape)
        .overlay { shape.strokeBorder(.black.opacity(0.08)).allowsHitTesting(false) }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 18, weight: .semibold))
            .foregroundStyle(AppPalette.ink).accessibilityAddTraits(.isHeader)
    }

    private func resourceRow(_ destination: SidebarDestination, value: String, detail: String) -> some View {
        Button { open(destination) } label: {
            HStack(spacing: 12) {
                AppIconTile(symbol: destination.systemImage, color: destination.color, size: 32)
                Text(destination.title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16).frame(minHeight: 49).contentShape(Rectangle())
        }
        .buttonStyle(AppCardButtonStyle())
    }
}
