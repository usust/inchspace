import XCTest
@testable import inchspace

@MainActor
final class ConfigurationBackupComparisonTests: XCTestCase {
    private typealias Comparison = ConfigurationBackupComparison
    private typealias Snapshot = Comparison.Snapshot
    private let preferences = PortableAppPreferences(hidesAfterOpen: true, windowPosition: .lastPosition)
    private let tools = ConfigurationBackup.ToolPreferences(archiveLayout: "list", petSize: "medium", bubbleSeconds: 8,
                                                           chatSidebarVisible: true)

    private func site(_ name: String, position: Int = 0, id: UUID = UUID()) -> LaunchItem {
        LaunchItem(id: id, name: name, category: .website, target: .website(url: "https://example.invalid/\(id)"),
                   orderIndex: position)
    }

    private func snapshot(_ library: LaunchpadLibrary? = nil, preferences: PortableAppPreferences? = nil,
                          layout: ConfigurationBackup.Layout? = nil, tools: ConfigurationBackup.ToolPreferences? = nil,
                          version: String = "0.0.24") throws -> Snapshot {
        let document = ConfigurationBackup(library: library, preferences: preferences, layout: layout, tools: tools,
                                           appVersion: version)
        return try Snapshot(ConfigurationBackup.decode(document.encoded()))
    }

    func testLegacyAndModularBackupsCompareOnlyTheDeclaredIntersection() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let original = ConfigurationBackup(library: .init(items: [site("本机资料")]), preferences: preferences,
                                           appVersion: "0.0.13", exportedAt: date)
        let a = try Snapshot(ConfigurationBackup.decode(original.encoded()))
        let b = try snapshot(preferences: preferences, tools: tools)
        XCTAssertEqual(a.exportedAt, date)
        XCTAssertEqual(a.appVersion, "0.0.13")
        XCTAssertEqual(a.sections, [.library, .preferences])
        let report = try await Comparison.compare(a, b)
        XCTAssertEqual(report.shared, [.preferences])
        XCTAssertEqual(report.onlyA, [.library])
        XCTAssertEqual(report.onlyB, [.tools])
        XCTAssertEqual(report.count(), 0)
        let page = try await report.page(99, section: .library, filter: .onlyA, query: "")
        XCTAssertEqual(page.index, 0)
        XCTAssertEqual(page.pages, 1)
        XCTAssertEqual(page.count, 0)
        XCTAssertTrue(page.rows.isEmpty)
    }

    func testNoCommonSectionsDoNotProduceDefaultPreferencesOrEmptyLibraryDifferences() async throws {
        let a = try snapshot(.init(items: [site("收藏")]), tools: tools)
        let b = try snapshot(preferences: .init(hidesAfterOpen: false, windowPosition: .nearPointer),
                             layout: .init(pinnedTools: "runner", overviewModules: OverviewModules().rawValue, showsFavorites: true))
        let report = try await Comparison.compare(a, b)
        XCTAssertTrue(report.shared.isEmpty)
        XCTAssertEqual(report.onlyA, [.library, .tools])
        XCTAssertEqual(report.onlyB, [.preferences, .layout])
        XCTAssertTrue(Comparison.Filter.allCases.allSatisfy { report.count($0) == 0 })
    }

    func testFreshReportsIgnoreDeprecatedLayoutDefaultsAndFilteredIconReferences() async throws {
        let original = ConfigurationBackup(library: .init(items: [site("示例网站")]), preferences: preferences,
                                           appVersion: "1.0")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original.encoded()) as? [String: Any])
        var payload = try XCTUnwrap(object["payload"] as? [String: Any])
        var library = try XCTUnwrap(payload["library"] as? [String: Any])
        var items = try XCTUnwrap(library["items"] as? [[String: Any]])
        items[0]["iconReference"] = "file:///unavailable/fixture.png"
        library["items"] = items
        library.removeValue(forKey: "layout")
        payload["library"] = library
        object["payload"] = payload
        let a = try Snapshot(ConfigurationBackup.decode(JSONSerialization.data(withJSONObject: object)))
        let b = try snapshot(original.library, preferences: preferences)
        let first = try await Comparison.compare(a, b)
        let second = try await Comparison.compare(a, b)
        XCTAssertEqual(first.count(), 0)
        XCTAssertEqual(second.count(), 0)
        XCTAssertNotEqual(first.id, second.id)
    }

    func testVersionsAndMetadataAreBoundedAndNeverCompared() async throws {
        let a = try snapshot(tools: tools, version: "1.23.456")
        XCTAssertEqual(a.appVersion, "1.23.456")
        for raw in ["", "1..3", ".12", "1.", "1.2.3.4", "v1.2", "https://example.invalid", "1\n9",
                    String(repeating: "9", count: 25), "١.٢"] {
            let b = try snapshot(tools: tools, version: raw)
            XCTAssertEqual(b.appVersion, "未知")
            let report = try await Comparison.compare(a, b)
            XCTAssertEqual(report.count(), 0)
        }
    }

    func testRowsUseKindAndCompleteIDWithUniqueStablePublicNumbers() async throws {
        let id1 = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAA1"))
        let id2 = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAA2"))
        let left = site("相同名称", id: id1)
        var right = site("相同名称", id: id2)
        right.target = left.target
        let a = try snapshot(.init(items: [left]))
        let b = try snapshot(.init(items: [right]))
        let report = try await Comparison.compare(a, b)
        let all = try await report.page(0, section: nil, filter: .all, query: "相同名称")
        XCTAssertEqual(all.rows.map(\.id), [1, 2])
        XCTAssertEqual(all.rows.map(\.kind), [.onlyA, .onlyB])
        XCTAssertEqual(all.rows.map(\.title), ["网站 · 入口 #1", "网站 · 入口 #2"])
        XCTAssertNil(all.rows.first?.b)
        XCTAssertNil(all.rows.last?.a)
        let filtered = try await report.page(0, section: .library, filter: .onlyB, query: "#2")
        XCTAssertEqual(filtered.rows.map(\.id), [2])
        let id = try await report.page(0, section: nil, filter: .all, query: "AAAAAAAA")
        XCTAssertEqual(id.count, 0)
    }

    func testChangedFieldsAreCountedOnceUsingExactTargetsAndSavedPositions() async throws {
        var old = site("旧名称")
        old.target = .website(url: "https://example.invalid/Case")
        old.iconReference = "https://icon.invalid/a.png"
        var current = old
        current.target = .website(url: "https://example.invalid/case")
        current.iconReference = "https://icon.invalid/b.png"
        current.name = "新名称"
        current.orderIndex = 1
        let a = try snapshot(.init(items: [old]))
        let b = try snapshot(.init(items: [site("插入的入口"), current]))
        let report = try await Comparison.compare(a, b)
        XCTAssertEqual(report.count(.changed), 1)
        XCTAssertEqual(report.count(.onlyB, section: .library), 1)
        let matching = try await report.page(0, section: .library, filter: .changed, query: "保存位置")
        let row = try XCTUnwrap(matching.rows.first)
        XCTAssertEqual(row.fields, ["名称", "目标", "图标来源", "保存位置"])
        XCTAssertEqual(row.a, "旧名称")
        XCTAssertEqual(row.b, "新名称")
        let secret = try await report.page(0, section: nil, filter: .all, query: "invalid")
        XCTAssertEqual(secret.count, 0)
    }

    func testDirectoryAndApplicationChangesDoNotExposePrivateInformation() async throws {
        let folder = LaunchItem(name: "文件夹", category: .directory, target: .directory(path: "/private/tmp/caf\u{E9}"))
        var updated = folder
        updated.target = .directory(path: "/private/tmp/cafe\u{301}")
        let app = LaunchItem(name: "PrivateIdentifier", category: .application,
                             target: .application(bundleIdentifier: "PrivateIdentifier", path: nil))
        var relocated = app
        relocated.target = .application(bundleIdentifier: "PrivateIdentifier", path: "/private/tmp/PrivatePath")
        let a = try snapshot(.init(items: [folder, app]))
        let b = try snapshot(.init(items: [updated, relocated]))
        let report = try await Comparison.compare(a, b)
        let page = try await report.page(0, section: .library, filter: .changed, query: "")
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page.rows.map(\.fields), [["目标"], ["目标"]])
        for phrase in ["private", "PrivateIdentifier", "café", "tmp", "PrivatePath"] {
            let result = try await report.page(0, section: nil, filter: .all, query: phrase)
            XCTAssertEqual(result.count, 0)
        }
    }

    func testNamesOmitAddressesControlCharactersAndWholeOverlongValuesFromDisplayAndSearch() async throws {
        let prefix = "SensitiveName"
        let names = ["https://\(prefix).invalid/", "\(prefix).org", "\(prefix)@host", "\(prefix)/x", "C:\\\(prefix)",
                     "\(prefix)\u{202E}suffix", "\(prefix)\n", "\(prefix)\u{200B}", "\(prefix)\u{0000}",
                     prefix + String(repeating: "a", count: 100), prefix + String(repeating: "\u{301}", count: 1024)]
        let items = (names + ["开发工具 2", "   "]).enumerated().map { site($0.element, position: $0.offset) }
        let report = try await Comparison.compare(snapshot(.init(items: items)), snapshot(.init()))
        let page = try await report.page(0, section: .library, filter: .onlyA, query: "")
        XCTAssertEqual(page.rows.count, items.count)
        XCTAssertTrue(page.rows.prefix(names.count).allSatisfy { $0.a == "名称已隐藏" })
        XCTAssertEqual(page.rows.suffix(2).map(\.a), ["开发工具 2", "未命名"])
        let hidden = try await report.page(0, section: nil, filter: .all, query: prefix)
        XCTAssertEqual(hidden.count, 0)
        let redacted = try await report.page(0, section: .library, filter: .all, query: "名称已隐藏")
        XCTAssertEqual(redacted.count, names.count)
    }

    func testHiddenRenamesCountAndCannotBeSearchedByOriginalSpelling() async throws {
        let old = site("https://hidden-name.invalid")
        var update = old
        update.name = " \(old.id.uuidString) "
        let report = try await Comparison.compare(snapshot(.init(items: [old])), snapshot(.init(items: [update])))
        let page = try await report.page(0, section: .library, filter: .changed, query: "")
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.fields, ["名称"])
        XCTAssertEqual(row.a, "名称已隐藏")
        XCTAssertEqual(row.b, "名称已隐藏")
        for phrase in ["hidden-name", old.id.uuidString, String(repeating: "a", count: 4096)] {
            let matches = try await report.page(0, section: nil, filter: .all, query: phrase)
            XCTAssertEqual(matches.count, 0)
        }
    }

    func testGroupingUsesOrderedMembershipAndDoesNotTreatItemAndGroupAsSameRecord() async throws {
        let groupID = UUID()
        var x = site("A"), y = site("B", position: 1)
        x.groupID = groupID
        y.groupID = groupID
        let group = LaunchGroup(id: groupID, name: "站点", category: .website, itemIDs: [x.id, y.id])
        let a = try snapshot(.init(items: [x, y], groups: [group]))
        var reversed = group
        reversed.itemIDs.reverse()
        x.orderIndex = 1
        y.orderIndex = 0
        let b = try snapshot(.init(items: [y, x], groups: [reversed]))
        let report = try await Comparison.compare(a, b)
        XCTAssertEqual(report.count(.changed), 3)
        let sequence = try await report.page(0, section: .library, filter: .changed, query: "成员顺序")
        XCTAssertEqual(sequence.count, 1)
        XCTAssertTrue(sequence.rows.first?.title.contains("分组") == true)
        let positions = try await report.page(0, section: .library, filter: .changed, query: "保存位置")
        XCTAssertEqual(positions.count, 2)

        x.groupID = nil
        y.groupID = nil
        let ungrouped = try snapshot(.init(items: [x, y, site("站点", id: groupID)]))
        let removed = try await Comparison.compare(b, ungrouped)
        XCTAssertEqual(removed.count(.onlyA), 1)
        XCTAssertEqual(removed.count(.onlyB), 1)
        let members = try await removed.page(0, section: .library, filter: .changed, query: "所属分组")
        XCTAssertEqual(members.count, 2)
    }

    func testIgnoringStorageOrderLocalAuthorizationAndSelectedPages() async throws {
        var item = LaunchItem(name: "应用", category: .application, target: .application(bundleIdentifier: "test.mock", path: nil))
        let next = site("网站")
        let a = try snapshot(.init(items: [item, next], selectedPages: [.application: 1]))
        item.isAvailable = false
        item.bookmarkData = Data([1, 2, 3])
        let b = try snapshot(.init(items: [next, item], selectedPages: [.website: 2]))
        let report = try await Comparison.compare(a, b)
        XCTAssertEqual(report.shared, [.library])
        XCTAssertEqual(report.count(), 0)
    }

    func testAllSettingsShowConcreteValuesAndHiddenModuleOrderIsCompared() async throws {
        var modules = OverviewModules()
        modules.hidden = [.activity, .projects]
        let old = ConfigurationBackup.Layout(pinnedTools: "terminal,runner", overviewModules: modules.rawValue, showsFavorites: false)
        modules.order.swapAt(1, 2)
        modules.hidden.insert(.summary)
        let new = ConfigurationBackup.Layout(pinnedTools: "runner,terminal", overviewModules: modules.rawValue, showsFavorites: true)
        let a = try snapshot(.init(), preferences: preferences, layout: old, tools: tools)
        let b = try snapshot(.init(layout: .init(rows: 3, columns: 8)),
                             preferences: .init(hidesAfterOpen: false, windowPosition: .screenCenter), layout: new,
                             tools: .init(archiveLayout: "icons", petSize: "large", bubbleSeconds: 32, chatSidebarVisible: false))
        let report = try await Comparison.compare(a, b)
        XCTAssertEqual(report.shared, Comparison.Section.allCases)
        XCTAssertEqual(report.count(.changed), 11)
        XCTAssertEqual(report.count(section: .preferences), 2)
        XCTAssertEqual(report.count(section: .layout), 4)
        XCTAssertEqual(report.count(section: .tools), 4)
        let all = try await report.page(0, section: nil, filter: .all, query: "")
        XCTAssertTrue(all.rows.allSatisfy { $0.a != nil && $0.b != nil && $0.a != $0.b && $0.fields.isEmpty })
        XCTAssertEqual(all.rows.first?.a, "4 行 × 6 列")
        XCTAssertEqual(all.rows.first?.b, "3 行 × 8 列")
        let left = try await report.page(0, section: .layout, filter: .changed, query: "收藏工具")
        XCTAssertEqual(left.rows.first?.a, "终端 → 运行中心")
        XCTAssertEqual(left.rows.first?.b, "运行中心 → 终端")
    }

    func testPagingClampsAndSearchUsesVisibleValuesOnly() async throws {
        let items = (0..<207).map { site("Item \($0)", position: $0) }
        let a = try snapshot(.init(items: Array(items.reversed())))
        let b = try snapshot(.init())
        let report = try await Comparison.compare(a, b)
        let first = try await report.page(.min, section: nil, filter: .all, query: "   ")
        let middle = try await report.page(1, section: .library, filter: .onlyA, query: "item")
        let last = try await report.page(.max, section: nil, filter: .all, query: "")
        XCTAssertEqual(first.count, 207)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(first.rows.count, Comparison.Page.size)
        XCTAssertEqual(middle.index, 1)
        XCTAssertEqual(middle.rows.first?.a, "Item 100")
        XCTAssertEqual(last.index, 2)
        XCTAssertEqual(last.pages, 3)
        XCTAssertEqual(last.rows.count, 7)
        XCTAssertEqual((first.rows + middle.rows + last.rows).map(\.id), Array(1...207))
        let hidden = try await report.page(3, section: .tools, filter: .all, query: "item")
        XCTAssertEqual(hidden.count, 0)
        XCTAssertEqual(hidden.pages, 1)
        XCTAssertEqual(hidden.index, 0)
    }

    func testCancellationOfComparisonAndFiltering() async throws {
        let a = try snapshot(.init(items: [site("网站")]))
        let b = try snapshot(.init())
        let report = try await Comparison.compare(a, b)
        let compare = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Comparison.compare(a, b)
        }
        let filter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await report.page(0, section: .library, filter: .onlyA, query: "网站")
        }
        do {
            _ = try await compare.value
            XCTFail("Cancelled comparison produced a report")
        } catch is CancellationError {}
        do {
            _ = try await filter.value
            XCTFail("Cancelled filter produced a page")
        } catch is CancellationError {}
    }
}
