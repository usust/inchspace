import XCTest
@testable import inchspace

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testAmbiguousShortcutsUseOnlyShortParentSuffixOrSafeWebsiteHostBeforeNumbering() {
        let folders = ["东区/资料", "西区/资料", "北区"].map {
            LaunchItem(name: "发布文档", category: .directory, target: .directory(path: "/Users/private-name/company/\($0)/docs"))
        }
        let websites = ["docs.test/a", "help.test/b", "help.test/c"].map {
            LaunchItem(name: "站点", category: .website, target: .website(url: "https://private-name:secret@\($0)?query=hidden#value"))
        }
        let library = LaunchpadLibrary(items: folders + websites)
        let rows = WorkspaceEntry.distinguished(library.searchCatalog).map(\.subtitle)
        XCTAssertEqual(Array(rows.prefix(3)), ["目录 · 东区/资料", "目录 · 西区/资料", "目录 · 北区"])
        XCTAssertEqual(Array(rows.suffix(3)), ["网站 · docs.test", "网站 · help.test · 同名 1/2", "网站 · help.test · 同名 2/2"])
        XCTAssertTrue(library.searchEntries(matching: ["secret"]).isEmpty)
        XCTAssertTrue(WorkspaceSearchKind.global.contains(.conversation))
    }

    func testHistoryRestoresObjectsOnSamePageAndSkipsExpiredOrClosedTargets() {
        var history = WorkspaceHistory()
        let first = WorkspaceEntry.Target.task(UUID()), second = WorkspaceEntry.Target.task(UUID())
        let deleted = WorkspaceEntry.Target.project(UUID())
        history.visit(from: .overview, target: first)
        history.visit(from: .overview, to: .runner)
        history.visit(from: .runner, target: deleted)
        history.visit(from: .projects, target: second)
        XCTAssertEqual(history.moveTarget(.back) { $0 != deleted }, first)
        XCTAssertEqual(history.moveTarget(.forward) { $0 != deleted }, second)
        history.remove(.runner, selecting: .overview)
        XCTAssertNil(history.moveTarget(.back) { $0 != deleted })
    }

    func testOverviewLayoutKeepsOrderHidesAndRepairsMissingOrUnknownRows() {
        let configuration = OverviewModules(rawValue: "runner,connections,-summary,runner,unknown")
        XCTAssertEqual(OverviewModules.rows(configuration.visible).first, [.runner, .connections])
        XCTAssertEqual(configuration.hidden, [.summary])
        XCTAssertEqual(configuration.order.count, OverviewModule.allCases.count)
        XCTAssertEqual(OverviewModules(rawValue: configuration.rawValue), configuration)
        let allHidden = OverviewModule.allCases.map { "-" + $0.rawValue }.joined(separator: ",")
        XCTAssertEqual(OverviewModules(rawValue: allHidden).visible, OverviewModule.allCases)
    }

    func testSearchRankingFilteringAndInvalidationKeepOnlyIdentifiersInHistory() {
        let index = WorkspaceSearchIndex()
        let first = WorkspaceEntry(id: .server(UUID()), title: "North", subtitle: "服务器")
        let second = WorkspaceEntry(id: .server(UUID()), title: "North", subtitle: "服务器")
        let project = WorkspaceEntry(id: .project(UUID()), title: "North production", subtitle: "项目")
        let entries = [project, first, second]
        let hits = index.matches("north", entries: entries)
        XCTAssertEqual(hits.map(\.id), [first.id, second.id, project.id])
        XCTAssertNotEqual(hits[0].subtitle, hits[1].subtitle)
        XCTAssertEqual(index.matches("north", entries: entries, kind: .project).map(\.id), [project.id])
        XCTAssertEqual(index.matches("north", entries: entries, recent: [second.id]).first?.id, second.id)
        XCTAssertTrue(index.matches("north", entries: [.init(id: first.id, title: "South", subtitle: first.subtitle)]).isEmpty)
        var recent = WorkspaceRecentResources()
        for _ in 0...15 { recent.record(.task(UUID())) }
        [first.id, second.id, first.id, .tool(.fileSync), .approval(UUID())].forEach { recent.record($0) }
        XCTAssertEqual(recent.targets.count, 12)
        XCTAssertEqual(Array(recent.targets.prefix(2)), [first.id, second.id])
        XCTAssertFalse(recent.rawValue.contains(first.title))
        XCTAssertEqual(WorkspaceRecentResources(rawValue: recent.rawValue), recent)
    }

    func testTrustOutranksWatchFailureAndOnlyShortReasonsAreDisplayed() {
        var task = FileSyncTask(serverID: UUID(), realtime: .init())
        func items(trust: Set<UUID> = []) -> [WorkspaceEntry] {
            WorkspaceActivity.failures(tasks: [], snapshots: [:], sync: [task], running: [], trust: trust,
                                       watchFailures: [task.id: "timeout: hidden-host"])
        }
        XCTAssertEqual(items().map(\.subtitle), ["监听异常 · 连接超时"])
        task.log = "同步失败：permission denied: /hidden-path"
        XCTAssertEqual(items().map(\.subtitle), ["同步失败 · 权限不足"])
        XCTAssertEqual(items(trust: [task.id]).map(\.subtitle), ["文件同步 · 待确认服务器身份"])
        task.enabled = false
        task.log = ""
        XCTAssertTrue(items().isEmpty)
    }

    func testHistoryCapAndDuplicateVisitsKeepBothDirectionsConsistent() {
        var history = WorkspaceHistory()
        let pages: [SidebarDestination] = [.overview, .workspace, .terminal, .runner]
        for index in 1...80 {
            let page = pages[index % pages.count]
            history.visit(from: pages[(index - 1) % pages.count], to: page)
            history.visit(from: page, to: page)
        }
        XCTAssertNil(history.destination(.forward))
        for index in (17..<80).reversed() {
            XCTAssertEqual(history.move(.back), pages[index % pages.count])
        }
        XCTAssertNil(history.move(.back))
        for index in 18...80 {
            XCTAssertEqual(history.move(.forward), pages[index % pages.count])
        }
        XCTAssertNil(history.move(.forward))
    }

    func testOnlyRunnerIsADefaultSidebarShortcut() {
        let defaults = WorkspaceSidebarItems(pins: PinnedTools())
        XCTAssertEqual(defaults.shortcuts, [.runner])
        XCTAssertTrue(defaults.favorites.isEmpty)

        let pinned = WorkspaceSidebarItems(pins: PinnedTools(rawValue: "runner,servers,fileSync,terminal"))
        XCTAssertTrue(pinned.shortcuts.isEmpty)
        XCTAssertEqual(pinned.favorites, [.runner, .servers, .fileSync, .terminal])
    }

    func testShortSidebarReservesOpenPageRowsAndNeverAllocatesAPartialFavorite() {
        let items = WorkspaceSidebarItems(pins: PinnedTools(rawValue: "terminal,servers,fileSync,remoteFiles"))
        // 2 headers, 1 default shortcut, 4 open pages, and space for 3 favorites.
        let threeRows = CGFloat(34 * 2 + 33 * 8)
        XCTAssertEqual(items.visibleFavorites(height: threeRows, row: 33, heading: 34, opened: 8), 3)
        XCTAssertEqual(items.visibleFavorites(height: threeRows + 32, row: 33, heading: 34, opened: 8), 3)
        XCTAssertEqual(items.visibleFavorites(height: threeRows + 33, row: 33, heading: 34, opened: 8), 4)
        XCTAssertEqual(items.visibleFavorites(height: threeRows, row: 33, heading: 34, opened: 1), 4)
        XCTAssertEqual(items.visibleFavorites(height: 0, row: 33, heading: 34, opened: 8), 0)
    }

    func testOpenPagesIncludeEveryFeatureOnceWithoutReorderingShortcutsOrFavorites() {
        let all = OverviewToolLibrary.matches("")
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
        var previous = SidebarDestination.overview
        for item in all + all.reversed() + [.overview] {
            navigation.visit(from: previous, to: item)
            previous = item
        }
        XCTAssertEqual(navigation.openPages, all)
        let pinned = [PinnedTools(), PinnedTools(rawValue: "terminal,appLanguage,runner,hotspot"),
                      PinnedTools(rawValue: all.map(\.rawValue).joined(separator: ","))]
        for pins in pinned {
            let rows = WorkspaceSidebarItems(pins: pins)
            let shortcuts = SidebarDestination.workspaceItems + rows.shortcuts + rows.favorites
            XCTAssertEqual(Set(shortcuts).count, shortcuts.count)
            XCTAssertEqual(rows.favorites, pins.destinations)
            XCTAssertTrue(shortcuts.filter { $0 != .overview }.allSatisfy(navigation.openPages.contains))
        }
    }

    func testRestoredPageIsClosableAndLastCloseReturnsToOverview() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .radixCalculator, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.radixCalculator])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .overview)
        navigation.visit(from: .radixCalculator, to: .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
        XCTAssertNil(navigation.history.destination(.back))
        XCTAssertNil(navigation.history.destination(.forward))
    }

    func testClosingCurrentPrefersNextThenPreviousAndReopeningAppends() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .terminal)
        navigation.visit(from: .terminal, to: .radixCalculator)
        navigation.visit(from: .radixCalculator, to: .servers)
        navigation.visit(from: .servers, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.terminal, .radixCalculator, .servers])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .servers)
        navigation.visit(from: .radixCalculator, to: .servers)
        XCTAssertEqual(navigation.history.destination(.back), .terminal)
        navigation.visit(from: .servers, to: .radixCalculator)
        XCTAssertEqual(navigation.openPages, [.terminal, .servers, .radixCalculator])
        XCTAssertEqual(navigation.close(.radixCalculator, selection: .radixCalculator), .servers)
        XCTAssertEqual(navigation.close(.terminal, selection: .servers), .servers)
        XCTAssertEqual(navigation.close(.terminal, selection: .servers), .servers)
        XCTAssertEqual(navigation.openPages, [.servers])
        XCTAssertEqual(navigation.close(.servers, selection: .servers), .overview)
        XCTAssertTrue(navigation.openPages.isEmpty)
    }

    func testBackgroundClosePrunesRepeatedVisitsAndPreservesForwardHistory() {
        var navigation = WorkspaceNavigation()
        navigation.visit(from: .overview, to: .terminal)
        navigation.visit(from: .terminal, to: .runner)
        navigation.visit(from: .runner, to: .terminal)
        navigation.visit(from: .terminal, to: .servers)
        XCTAssertEqual(navigation.history.move(.back), .terminal)
        navigation.visit(from: .servers, to: .terminal)
        XCTAssertEqual(navigation.close(.runner, selection: .terminal), .terminal)
        XCTAssertEqual(navigation.history.destination(.back), .overview)
        XCTAssertEqual(navigation.history.destination(.forward), .servers)
        XCTAssertEqual(navigation.openPages, [.terminal, .servers])
        XCTAssertEqual(navigation.close(.servers, selection: .terminal), .terminal)
        XCTAssertNil(navigation.history.destination(.forward))
        XCTAssertEqual(navigation.history.move(.back), .overview)
        XCTAssertEqual(navigation.close(.terminal, selection: .overview), .overview)
        XCTAssertNil(navigation.history.destination(.forward))
    }

    func testOnlyLeavingDirtyPageRequiresConfirmation() {
        XCTAssertTrue(WorkspaceChange.close(.appLanguage).leaves(.appLanguage))
        XCTAssertFalse(WorkspaceChange.close(.terminal).leaves(.appLanguage))
        XCTAssertFalse(WorkspaceChange.open(WorkspaceRoute(destination: .appLanguage)).leaves(.appLanguage))
        XCTAssertTrue(WorkspaceChange.open(WorkspaceRoute(destination: .runner)).leaves(.appLanguage))
    }

    func testLaunchpadStaysInFixedNavigationRegardlessOfStoredPinsAndSelection() {
        let pins = PinnedTools(rawValue: "workspace,runner,terminal,overview")
        XCTAssertEqual(pins.destinations, [.runner, .terminal])
        let rows = WorkspaceSidebarItems(pins: pins)
        XCTAssertFalse(rows.shortcuts.contains(.workspace))
        XCTAssertFalse(rows.favorites.contains(.workspace))
        XCTAssertEqual(SidebarDestination.workspaceItems, [.overview, .workspace, .aiChat])
    }

    func testAIChatIsPermanentSearchableAndParticipatesInNavigation() {
        let pins = PinnedTools(rawValue: "aiChat,terminal")
        XCTAssertEqual(pins.destinations, [.terminal])
        XCTAssertTrue(SidebarDestination.workspaceItems.contains(.aiChat))
        XCTAssertEqual(SidebarDestination.aiChat.systemImage, "sparkles")
        for term in ["AI", "问答", "聊天", "Chat", "Ollama"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .aiChat, term)
        }
        var history = WorkspaceHistory()
        history.visit(from: .workspace, to: .aiChat)
        history.visit(from: .aiChat, to: .codexChats)
        XCTAssertEqual(history.move(.back), .aiChat)
        XCTAssertEqual(history.move(.forward), .codexChats)
    }

    func testConfirmingLaunchpadAfterInlineEditingPreservesHistoryInBothDirections() {
        var history = WorkspaceHistory()
        history.visit(from: .appLanguage, to: .workspace)
        history.visit(from: .workspace, to: .environmentVariables)
        let request = LaunchpadNavigation.history(.back)
        XCTAssertEqual(history.destination(.back), .workspace)
        XCTAssertNil(history.destination(.forward))
        XCTAssertEqual(request.confirm(in: &history), .workspace)
        history.visit(from: .environmentVariables, to: .workspace)
        XCTAssertEqual(history.destination(.forward), .environmentVariables)
        XCTAssertEqual(history.move(.back), .appLanguage)
        XCTAssertEqual(LaunchpadNavigation.history(.forward).confirm(in: &history), .workspace)
        history.visit(from: .appLanguage, to: .workspace)
        XCTAssertEqual(history.destination(.forward), .environmentVariables)
        XCTAssertNil(request.confirm(in: &history), "A stale request must not move to another tool")
        XCTAssertEqual(history.move(.forward), .environmentVariables)
        XCTAssertEqual(LaunchpadNavigation.direct.confirm(in: &history), .workspace)
        history.visit(from: .environmentVariables, to: .workspace)
        XCTAssertEqual(history.destination(.back), .environmentVariables)
    }

    func testSidebarContainsEveryDestinationOnce() {
        let items = SidebarDestination.workspaceItems + ToolSection.allCases.flatMap(\.destinations)
        XCTAssertEqual(items.count, 34)
        XCTAssertEqual(Set(items), Set(SidebarDestination.allCases))
    }

    func testMacLinkSearchAndShortcutsOpenOnlyTheTool() {
        XCTAssertEqual(SidebarDestination.macLink.section, .connections)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["Mac 互联", "Mac互联", "文件共享", "屏幕共享", "远程协助", "远程登录", "Bonjour", "SMB", "VNC", "screen sharing",
                     "公网访问", "公网 SSH", "异地访问", "异地互联", "跨网", "我的设备", "iCloud 云盘"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.macLink), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.macLink), term)
            XCTAssertNil(match?.action, term)
            XCTAssertNil(match?.petQuery, term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "macLink").destinations, [.macLink])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.macLink)))
    }

    func testNetworkHealthIsSearchableWithoutStartingAMonitor() {
        XCTAssertEqual(SidebarDestination.networkHealth.section, .connections)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["网络状态", "网络监测", "网络延迟", "内网", "公网", "外网", "网络检测", "网络监控", "Ping"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.networkHealth), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.networkHealth), term)
            XCTAssertNil(match?.action)
        }
        XCTAssertEqual(PinnedTools(rawValue: "networkHealth").destinations, [.networkHealth])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.networkHealth)))
    }

    func testLocalComparisonIsAnIndependentFileTool() {
        XCTAssertEqual(SidebarDestination.directoryComparison.section, .files)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["本机目录对比", "目录比较", "文件夹对比", "文件夹差异", "容量变化", "文件大小变化", "目录容量",
                     "按原因核对未比较项", "未比较原因", "跳过原因", "folder diff", "directory compare"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.directoryComparison), term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.target, .tool(.directoryComparison), term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "directoryComparison").destinations, [.directoryComparison])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.directoryComparison)))
        XCTAssertEqual(index.matches("diff", entries: catalog).first?.id, .toolboxMode(.comparison))
    }

    func testResourceUsageSearchOpensProjectsWithoutOpeningAnyResource() {
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["项目资源引用", "资源引用", "共用资源", "资源关联项目"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.projects), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.projects), term)
            XCTAssertNil(match?.action, term)
        }
    }

    func testFailureSearchOpensRunnerAndSettingsOpensTheFullHistory() {
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["按任务排查失败", "失败排查", "启动失败", "运行失败"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.runner), term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.target, .tool(.runner), term)
        }
    }

    func testPDFPageSizesAreAnIndependentReadOnlyFileTool() {
        XCTAssertEqual(SidebarDestination.pdfPageSizes.section, .files)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["PDF 页面尺寸检查", "PDF尺寸", "纸张大小", "纸张尺寸", "横竖混排", "A4", "MediaBox", "cropbox", "PDF page size"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.pdfPageSizes), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.pdfPageSizes), term)
            XCTAssertNil(match?.action)
            XCTAssertNil(match?.petQuery)
        }
        XCTAssertEqual(PinnedTools(rawValue: "pdfPageSizes").destinations, [.pdfPageSizes])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.pdfPageSizes)))
        let model = PDFPageSizesModel()
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.isChoosing)
        XCTAssertNil(model.report)
    }

    func testFileEncodingInspectsASelectedFileAndLeavesPasteInspectionSearchIntact() {
        XCTAssertEqual(SidebarDestination.fileEncoding.section, .files)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["文本文件编码检查", "文件编码", "文本编码", "文件 BOM", "UTF-16", "UTF32", "零字节", "无效序列", "file encoding"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.fileEncoding), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.fileEncoding), term)
            XCTAssertNil(match?.action)
            XCTAssertNil(match?.petQuery)
        }
        for term in ["文本检查", "BOM", "UTF-8"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .toolboxMode(.inspection), term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.target, .toolboxMode(.inspection), term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "fileEncoding").destinations, [.fileEncoding])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.fileEncoding)))
        let model = FileEncodingModel()
        XCTAssertFalse(model.isChoosing || model.isBusy)
        XCTAssertNil(model.report)
    }

    func testQRCodeReaderOpensAsAProductivityToolAndHasNoAutomaticInput() {
        XCTAssertEqual(SidebarDestination.qrCodeReader.section, .productivity)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["图片二维码读取器", "二维码", "扫码", "识别二维码", "二维码识别", "图片扫码", "QR", "qr code", "QRCode"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.qrCodeReader), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.qrCodeReader), term)
            XCTAssertNil(match?.petQuery)
            XCTAssertNil(match?.action)
        }
        XCTAssertEqual(SettingsSearchEntry.matches("剪贴板智能识别").first?.page, .desktopPet)
        XCTAssertEqual(PinnedTools(rawValue: "qrCodeReader").destinations, [.qrCodeReader])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.qrCodeReader)))
    }

    func testReviewAndLookupSearchResultsOnlyNavigateToTheParentPage() {
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        let cases: [(SidebarDestination, [String])] = [
            (.terminal, ["查找已打开的标签页", "查找标签页", "终端标签", "标签页查找"]),
            (.environmentVariables, ["查看引用关系", "变量引用", "引用链", "环境变量依赖"]),
            (.autoArchive, ["核对整批", "归档撤销", "撤销整批", "整批撤销", "整理记录"])
        ]
        for (page, terms) in cases {
            for term in terms {
                XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(page), term)
                let match = SettingsSearchEntry.matches(term).first
                XCTAssertEqual(match?.target, .tool(page), term)
                XCTAssertNil(match?.action)
            }
        }
    }

    func testImageMetadataIsSearchableAndOpensWithoutSelectingAnImage() {
        XCTAssertEqual(SidebarDestination.imageMetadata.section, .productivity)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["图片元数据检查", "图片元数据", "照片元数据", "图片隐私", "照片隐私", "照片定位", "EXIF", "GPS", "iptc", "image metadata"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.imageMetadata), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.imageMetadata), term)
            XCTAssertNil(match?.petQuery)
            XCTAssertNil(match?.action)
        }
        XCTAssertEqual(index.matches("压缩包清理", entries: catalog).first?.id, .tool(.archiveCleaner))
        XCTAssertEqual(index.matches("图片扫码", entries: catalog).first?.id, .tool(.qrCodeReader))
        XCTAssertEqual(PinnedTools(rawValue: "imageMetadata").destinations, [.imageMetadata])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.imageMetadata)))
        let model = ImageMetadataModel()
        XCTAssertFalse(model.isChoosing)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.report)
    }

    func testTimeIntervalSearchUsesTheExistingToolboxDestination() {
        XCTAssertTrue(SidebarDestination.toolbox.summary.contains("时间间隔核对"))
        for term in ["时间间隔核对", "时间差", "time intervals", "时间戳与跨时区排期"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .toolbox, term)
        }
    }

    func testWorkdaysOpensAPrivateProductivityDraftWithoutRunningACalculation() {
        XCTAssertEqual(SidebarDestination.workdays.section, .productivity)
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["工作日计算器", "工作天数", "工作日", "休息日", "调休", "补班", "周末", "business days", "workdays",
                     "工作日推算", "推算日期", "倒推工期", "截止日", "第几个工作日", "统计区间"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.workdays), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.workdays), term)
            XCTAssertNil(match?.petQuery)
            XCTAssertNil(match?.action)
        }
        XCTAssertEqual(PinnedTools(rawValue: "workdays").destinations, [.workdays])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.workdays)))
        let model = WorkdaysModel()
        XCTAssertFalse(model.processing)
        XCTAssertEqual(model.mode, .range)
        XCTAssertFalse(model.hasResult)
        XCTAssertEqual(model.restWeekdays, [6, 7])
        XCTAssertEqual(index.matches("日期", entries: catalog).first?.id, .toolboxMode(.time))
        XCTAssertEqual(index.matches("Cron", entries: catalog).first?.id, .toolboxMode(.cron))
    }

    func testTransferEstimateAndSyncReviewSearchOnlyOpenTheirTools() {
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        XCTAssertEqual(SidebarDestination.transferEstimate.section, .productivity)
        for term in ["传输用时估算", "估算用时", "所需速率", "带宽估算", "传输时间", "下载时间", "上传时间",
                     "网速换算", "Mbps", "MB/s", "MiB/s", "Gbps", "transfer time", "bandwidth"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.transferEstimate), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.transferEstimate), term)
            XCTAssertNil(match?.action)
        }
        for term in ["核对全部目录", "目录核对", "同步预览", "预览变更", "同步用时", "同步耗时估算"] {
            XCTAssertEqual(index.matches(term, entries: catalog).first?.id, .tool(.fileSync), term)
            let match = SettingsSearchEntry.matches(term).first
            XCTAssertEqual(match?.target, .tool(.fileSync), term)
            XCTAssertNil(match?.action)
        }
        XCTAssertEqual(PinnedTools(rawValue: "transferEstimate").destinations, [.transferEstimate])
        XCTAssertTrue(ToolTrigger.choices.contains(.tool(.transferEstimate)))
        let model = TransferEstimateModel()
        XCTAssertEqual(model.mode, .duration)
        XCTAssertFalse(model.canCalculate)
        XCTAssertNil(model.output)
    }

    func testRadixCalculatorIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.radixCalculator.section, .development)
        for term in ["程序员计算器", "进制计算器", "二进制转换", "位运算", "小数转换", "浮点数", "类型推测", "IEEE 754", "IEEE754", "HEX", "binary"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .radixCalculator, term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "radixCalculator").destinations, [.radixCalculator])
        var recent = RecentTools()
        recent.record(.radixCalculator)
        XCTAssertEqual(RecentTools(rawValue: recent.rawValue).destinations, [.radixCalculator])
    }

    func testDesktopPetIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.desktopPet.section, .productivity)
        for term in ["桌宠", "耳机", "喇叭", "音响", "Codex pet", "AirPods", "二次元", "美少女", "机器人", "机械喵子", "Nyako", "小澄", "白狐", "新邮件提醒", "Apple Mail"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .desktopPet, term)
        }
        XCTAssertEqual(PinnedTools(rawValue: "desktopPet").destinations, [.desktopPet])
    }

    func testBitwardenIsSearchableAndPinnable() {
        XCTAssertEqual(SidebarDestination.bitwarden.section, .productivity)
        for term in ["Bitwarden", "密码查询", "密码库", "复制密码", "效率 密码", "bw", "Password", "vault"] {
            XCTAssertEqual(OverviewToolLibrary.matches(term).first, .bitwarden, term)
        }
        let pins = PinnedTools(rawValue: "bitwarden")
        XCTAssertEqual(WorkspaceSidebarItems(pins: pins).favorites, [.bitwarden])
        XCTAssertEqual(OverviewShortcuts(recent: RecentTools(), pins: pins, showFavorites: true).items, [.bitwarden])
    }

    func testSearchFindsFunctionsByExistingNameProtocolAndCategory() {
        XCTAssertTrue(SidebarDestination.developer.matches("开发工具"))
        XCTAssertTrue(SidebarDestination.remoteFiles.matches(" sftp   文件 "))
        XCTAssertTrue(SidebarDestination.servers.matches("XEN"))
        XCTAssertTrue(SidebarDestination.environmentVariables.matches("开发 PATH"))
        XCTAssertFalse(SidebarDestination.autoArchive.matches("PATH"))
        XCTAssertTrue(SidebarDestination.allCases.allSatisfy { $0.matches($0.title) })
    }

    func testRecentToolsRestoreExistingHistoryAndKeepSixDistinctTools() {
        var recent = RecentTools(rawValue: "settings,runner,removed,terminal,runner,catalog,servers,autoArchive,remoteFiles,portManager")
        XCTAssertEqual(recent.destinations, [.runner, .terminal, .servers, .autoArchive, .remoteFiles, .portManager])
        recent.record(.terminal)
        recent.record(.codexChats)
        recent.record(.overview)
        XCTAssertEqual(RecentTools(rawValue: recent.rawValue).destinations,
                       [.codexChats, .terminal, .runner, .servers, .autoArchive, .remoteFiles])
    }

    func testPinsRememberInsertionOrderAndCanBeRemoved() {
        var pins = PinnedTools()
        XCTAssertTrue(pins.destinations.isEmpty)
        pins.pin(.portManager)
        pins.pin(.terminal)
        pins.pin(.portManager)
        var restored = PinnedTools(rawValue: pins.rawValue)
        XCTAssertEqual(restored.destinations, [.portManager, .terminal])
        restored.unpin(.portManager)
        XCTAssertEqual(PinnedTools(rawValue: restored.rawValue).destinations, [.terminal])
    }

    func testRestoringPinsSkipsUnknownToolsDuplicatesAndNonToolPages() {
        let pins = PinnedTools(rawValue: "catalog,runner,removedTool,settings,runner,,remoteFiles")
        XCTAssertEqual(pins.destinations, [.runner, .remoteFiles])
    }
}
