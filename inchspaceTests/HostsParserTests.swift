import Foundation
import Testing
@testable import inchspace

struct HostsParserTests {
    private let parser = HostsParser()

    @Test func preservesRawDocumentExactly() {
        let source = "# macOS hosts\n\n127.0.0.1 localhost # loopback\n::1 localhost\n192.168.1.20 app.local api.local # staging api\n"
        let document = parser.parse(source)
        #expect(document.rendered == source)
        #expect(document.entries.count == 3)
        #expect(document.entries.last?.hostnames == ["app.local", "api.local"])
        #expect(document.entries.last?.comment == "staging api")
    }

    @Test func parsesIPv4IPv6AndProtectsSystemEntries() {
        let document = parser.parse("127.0.0.1 localhost\n255.255.255.255 broadcasthost\n::1 localhost\n2001:db8::1 api.internal\n")
        #expect(document.entries.count == 4)
        #expect(document.entries.prefix(3).allSatisfy { $0.isSystem })
        #expect(document.entries.last?.isSystem == false)
    }

    @Test func disableEnableRoundTripPreservesMeaningAndComment() throws {
        let service = HostsService()
        var document = parser.parse("# before\n192.168.1.20 app.local api.local # staging api\n# after\n")
        let original = try #require(document.entries.first)
        try service.setEnabled(false, for: original, in: &document)
        #expect(document.rendered.contains("# inchspace:disabled 192.168.1.20\tapp.local\tapi.local # staging api"))
        let disabled = try #require(document.entries.first)
        try service.setEnabled(true, for: disabled, in: &document)
        #expect(document.entries.first?.hostnames == ["app.local", "api.local"])
        #expect(document.entries.first?.comment == "staging api")
        #expect(document.lines.first?.raw == "# before")
        #expect(document.lines.last?.raw == "# after")
    }

    @Test func addEditDeleteChangesOnlyTargetLine() throws {
        let service = HostsService()
        var document = parser.parse("# untouched\n127.0.0.1 localhost\n\n")
        try service.add(address: "127.0.0.1", hostnames: ["测试.local", "api.local"], comment: "本地开发", to: &document)
        let added = try #require(document.entries.last)
        try service.update(added, address: "192.168.1.100", hostnames: ["test.local"], comment: "updated", in: &document)
        #expect(document.rendered.hasPrefix("# untouched\n127.0.0.1 localhost\n\n"))
        let updated = try #require(document.entries.last)
        try service.delete(updated, from: &document)
        #expect(document.lines.first?.raw == "# untouched")
        #expect(document.entries.count == 1)
    }

    @Test func validatesAddressAndHostname() throws {
        try parser.validate(address: "127.0.0.1", hostnames: ["localhost", "dev.local"])
        try parser.validate(address: "2001:db8::1", hostnames: ["api.internal"])
        #expect(throws: HostsError.self) { try parser.validate(address: "999.1.1.1", hostnames: ["api.local"]) }
        #expect(throws: HostsError.self) { try parser.validate(address: "127.0.0.1", hostnames: ["bad host"] ) }
    }

    @Test func systemEntryCannotBeDisabledOrDeleted() throws {
        let service = HostsService()
        var document = parser.parse("127.0.0.1 localhost\n")
        let entry = try #require(document.entries.first)
        #expect(throws: HostsError.self) { try service.setEnabled(false, for: entry, in: &document) }
        #expect(throws: HostsError.self) { try service.delete(entry, from: &document) }
    }
}


extension HostsParserTests {
    @Test func validHostsImportRoundTripsAndRejectsMalformedLines() throws {
        let rows = try parser.importedEntries("# 开发环境\r\n192.0.2.1 app.test api.test # 测试\r\n# inchspace:disabled 192.0.2.2\tbuild.test\r\n")
        #expect(rows.count == 2)
        #expect(!rows[1].enabled)
        let exported = try parser.importedEntries(parser.export(rows))
        #expect(exported.map(\.id) == rows.map(\.id))
        #expect(exported[0].comment == "测试")
        #expect(throws: HostsError.self) { try parser.importedEntries("127.0.0.1 app.test\nnot an address") }
    }

    @Test @MainActor func batchUsesOneWriteAndPreservesProtectedRows() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = "# header\n127.0.0.1 localhost\n192.0.2.1 dev.test\n192.0.2.2 qa.test\n"
        let model = HostsViewModel { changed, baseline in
            #expect(baseline == fixture)
            try changed.rendered.write(to: root.appending(path: UUID().uuidString), atomically: true, encoding: .utf8)
        }
        model.document = parser.parse(fixture)
        let before = model.document.entries
        let result = try await model.batchChange(.disable, ids: before.map(\.id))
        #expect(result[before[0].id] == .skipped("localhost · 系统记录受保护"))
        #expect(model.document.entries.map(\.id) == before.map(\.id))
        #expect(model.document.entries.map(\.enabled) == [true, false, false])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
        var doc = model.document
        _ = HostsService().change(.delete, ids: Set(before.map(\.id)), in: &doc)
        #expect(doc.rendered == "# header\n127.0.0.1 localhost\n")
    }
}
