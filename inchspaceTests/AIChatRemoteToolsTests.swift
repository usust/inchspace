import XCTest
@testable import inchspace

@MainActor
final class AIChatRemoteToolsTests: XCTestCase {
    private let model = TestRemoteQueue()
    private var tools: AIChatRemoteTools { AIChatRemoteTools(model: model) }

    private func rejected(_ target: AIChatToolTarget?, tool: AIChatTool = .cancelTransfer,
                          file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await tools.execute(tool, target: target)
            XCTFail("失效的传输操作应被拒绝", file: file, line: line)
        } catch AIChatToolError.staleTarget {}
    }

    private func wait(until ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AIChatToolError.timeout
    }

    func testSummaryIncludesOnlyAnonymousConnectionAndQueueCounts() async throws {
        model.connectionState = .disconnected
        let empty = try await tools.execute(.remoteSummary, target: nil)
        XCTAssertTrue(empty.summary.contains("未连接"))
        XCTAssertTrue(empty.summary.contains("共 0 项"))
        XCTAssertTrue(try tools.targets(for: .remoteSummary).isEmpty)

        model.connectionState = .failed("private-host-error")
        let completed = try model.enqueue(.upload, wait: false)
        let failed = try model.enqueue(.download, failFirst: true, wait: false)
        try await wait { self.model.state(completed) == .completed && self.model.state(failed) == .failed }
        XCTAssertTrue(try tools.targets(for: .cancelTransfer).isEmpty)
        let output = try await tools.execute(.remoteSummary, target: nil)
        for label in ["连接失败", "共 2 项", "上传 1 项", "下载 1 项", "已完成 1", "失败 1"] {
            XCTAssertTrue(output.summary.contains(label))
        }
        XCTAssertFalse(output.summary.contains("private"))
        XCTAssertFalse(output.summary.contains(failed.uuidString))
        XCTAssertFalse(output.summary.contains(try XCTUnwrap(model.selectedServerID?.uuidString)))
        XCTAssertNil(output.file)
        XCTAssertFalse(output.submitted)
    }

    func testCancellingOneOfTwoIdenticalTransfersLeavesTheOtherActive() async throws {
        defer { model.finish() }
        let chosen = try model.enqueue(.upload)
        let unrelated = try model.enqueue(.upload)
        let selections = try tools.targets(for: .cancelTransfer)
        let approval = try XCTUnwrap(selections.last)
        XCTAssertEqual(selections.count, 2)
        XCTAssertNotEqual(approval, selections.first)
        XCTAssertTrue(approval.title.contains("上传"))
        XCTAssertTrue(approval.detail.contains("private-source"))
        XCTAssertTrue(approval.detail.contains("private-destination"))
        try await rejected(nil)
        try await rejected(approval, tool: .remoteSummary)
        try await wait { self.model.transfers.transfers.last?.transferredBytes == 42 }
        let result = try await tools.execute(.cancelTransfer, target: approval)
        XCTAssertTrue(result.submitted)
        XCTAssertTrue(result.summary.contains("取消选中的上传"))
        XCTAssertFalse(result.summary.contains("private"))
        XCTAssertEqual(model.state(chosen), .cancelled)
        XCTAssertEqual(model.state(unrelated), .transferring)
        try await rejected(approval)
        XCTAssertEqual(try tools.targets(for: .cancelTransfer).count, 1)
    }

    func testChangedConnectionOrServerInvalidatesSelection() async throws {
        defer { model.finish() }
        let chosen = try model.enqueue(.download)
        let approval = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        let server = model.selectedServerID
        model.selectedServerID = UUID()
        try await rejected(approval)
        model.selectedServerID = server
        model.connectionState = .connecting
        try await rejected(approval)
        model.connectionState = .connected
        model.connectionGeneration = UUID()
        try await rejected(approval)
        XCTAssertEqual(model.state(chosen), .transferring)
    }

    func testWaitingTransferNeedsFreshSelectionAfterStarting() async throws {
        defer { model.finish() }
        let first = try model.enqueue(.upload)
        _ = try model.enqueue(.upload)
        _ = try model.enqueue(.upload)
        let queued = try model.enqueue(.download)
        XCTAssertEqual(model.state(queued), .waiting)
        let waiting = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        model.transfers.cancel(first)
        XCTAssertEqual(model.state(queued), .transferring)
        try await rejected(waiting)
        let running = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        _ = try await tools.execute(.cancelTransfer, target: running)
        XCTAssertEqual(model.state(queued), .cancelled)
    }

    func testRetryPreservesRowAndRevokesCancellationForThePreviousAttempt() async throws {
        defer { model.finish() }
        let id = try model.enqueue(.download, failFirst: true)
        let firstAttempt = try XCTUnwrap(model.transfers.transfers.first?.attemptID)
        let oldApproval = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        try await wait { self.model.state(id) == .failed }
        model.transfers.retry(id)
        XCTAssertEqual(model.transfers.transfers.first?.id, id)
        XCTAssertNotEqual(model.transfers.transfers.first?.attemptID, firstAttempt)
        let retryApproval = try XCTUnwrap(tools.targets(for: .cancelTransfer).first)
        XCTAssertNotEqual(retryApproval, oldApproval)
        try await rejected(oldApproval)
        XCTAssertEqual(model.state(id), .transferring)
        _ = try await tools.execute(.cancelTransfer, target: retryApproval)
        XCTAssertEqual(model.state(id), .cancelled)
    }
}

/// Exercise the real scheduler without creating a remote browser or reading its saved folders.
@MainActor
private final class TestRemoteQueue: AIChatRemoteModel {
    var connectionState: RemoteConnectionState = .connected
    var connectionGeneration = UUID()
    var selectedServerID: UUID? = UUID()
    let transfers = TransferManager()
    private var pending: [AsyncStream<Void>.Continuation] = []

    func enqueue(_ direction: TransferDirection, failFirst: Bool = false, wait: Bool = true) throws -> UUID {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        if wait { pending.append(continuation) }
        var shouldFail = failFirst
        transfers.enqueue(direction: direction, source: "/private-source/file", destination: "/private-destination/file",
                          totalBytes: 100, progressSize: { 42 }) { _ in
            if shouldFail {
                shouldFail = false
                throw RemoteFileError.processFailed("private-transfer-error")
            }
            if wait { for await _ in stream {} }
        }
        return try XCTUnwrap(transfers.transfers.first?.id)
    }

    func state(_ id: UUID) -> TransferState? { transfers.transfers.first { $0.id == id }?.state }
    func finish() { for continuation in pending { continuation.finish() } }
}
