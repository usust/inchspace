import XCTest
@testable import inchspace

nonisolated final class FileSyncPreviewReviewModelTests: XCTestCase {
    private typealias Model = FileSyncPreviewReviewModel

    @MainActor private final class RequestState {
        var isCurrent = true
    }

    @MainActor private func fixture() async throws -> FileSyncPreview {
        let rows = (1...101).map { "INCH|>f+++++++++|2|new/\($0)" }
        return try await FileSyncPreview.parse((rows + ["*deleting prior/file", "INCH|>f.s.....|1|item"]).joined(separator: "\n"))
    }

    @MainActor private func trust(changed: Bool = false) -> PendingHostTrust {
        PendingHostTrust(host: "fixture.invalid", algorithm: "test", fingerprint: "test", keyLine: "test", changed: changed)
    }

    @MainActor func testReviewUsesWholePreviewBetweenPagesAndCannotRunReconnectOrConsumeAnOldAction() async throws {
        let preview = try await fixture()
        var loads = 0
        let id = UUID()
        let model = Model(requestID: id, isCurrent: { true }, load: { trust in
            XCTAssertNil(trust)
            loads += 1
            return preview
        })
        XCTAssertEqual(model.requestID, id)
        XCTAssertFalse(model.consumeRun(model.attempt))
        let load = try XCTUnwrap(model.start())
        XCTAssertNil(model.start())
        XCTAssertNil(model.restart(model.attempt))
        await load.value
        let snapshot = try XCTUnwrap(model.preview)
        let filtered = snapshot.page(1, matching: "new/", kind: .add)
        XCTAssertEqual(filtered.rows.count, 1)
        let parent = model.attempt
        let build = try XCTUnwrap(model.openReview(parent))
        let reviewing = model.attempt
        XCTAssertNotEqual(parent, reviewing)
        XCTAssertTrue(model.isReviewing)
        XCTAssertTrue(model.isBuilding)
        model.openEstimate(reviewing)
        XCTAssertNil(model.estimateBytes)
        XCTAssertNil(model.openReview(reviewing))
        XCTAssertNil(model.restart(reviewing))
        XCTAssertFalse(model.consumeRun(parent))
        XCTAssertFalse(model.consumeRun(reviewing))
        await build.value
        XCTAssertFalse(model.isBuilding)
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.changeCount, 103)
        XCTAssertEqual(review.groupCount, 3)
        model.openEstimate(reviewing)
        XCTAssertNil(model.estimateBytes)
        XCTAssertEqual(model.preview?.changes.map(\.id), preview.changes.map(\.id))
        XCTAssertNil(model.restart(reviewing))
        XCTAssertFalse(model.consumeRun(reviewing))
        model.endReview(parent)
        XCTAssertEqual(model.review?.id, review.id)
        model.endReview(reviewing)
        XCTAssertFalse(model.isReviewing)
        XCTAssertNil(model.review)
        XCTAssertEqual(model.preview?.page(1, matching: "new/", kind: .add).rows.map(\.id), filtered.rows.map(\.id))
        XCTAssertEqual(loads, 1)
        XCTAssertNil(model.restart(parent))
        XCTAssertNil(model.openReview(parent))
        XCTAssertFalse(model.consumeRun(parent))
        let current = model.attempt
        XCTAssertTrue(model.consumeRun(current))
        XCTAssertTrue(model.invalidated)
        XCTAssertFalse(model.consumeRun(current))
        XCTAssertNil(model.preview)
        XCTAssertNil(model.start())
        XCTAssertNil(model.restart(model.attempt))
        XCTAssertEqual(loads, 1)
    }

    @MainActor func testEstimateUsesAllKnownBytesKeepsTheSamePreviewAndBlocksRunUntilReturn() async throws {
        let preview = try await fixture()
        var loads = 0
        let model = Model(requestID: UUID(), isCurrent: { true }, load: { _ in
            loads += 1
            return preview
        })
        await model.start()?.value
        let old = model.attempt
        let last = preview.page(1, matching: "new/", kind: .add)
        XCTAssertEqual(last.rows.first?.bytes, 2)
        XCTAssertNil(model.estimateBytes)
        model.openEstimate(old)
        let estimating = model.attempt
        XCTAssertNotEqual(old, estimating)
        XCTAssertEqual(model.estimateBytes, 203)
        XCTAssertFalse(model.isReviewing)
        XCTAssertFalse(model.consumeRun(old))
        XCTAssertFalse(model.consumeRun(estimating))
        XCTAssertNil(model.start())
        XCTAssertNil(model.restart(estimating))
        XCTAssertNil(model.openReview(estimating))
        XCTAssertNil(model.acceptTrust(trust().id, attempt: estimating))
        model.openEstimate(estimating)
        model.endReview(estimating)
        model.endEstimate(old)
        XCTAssertEqual(model.attempt, estimating)
        XCTAssertEqual(model.estimateBytes, 203)
        model.endEstimate(estimating)
        let returned = model.attempt
        XCTAssertNil(model.estimateBytes)
        XCTAssertNotEqual(returned, estimating)
        XCTAssertEqual(model.preview?.page(1, matching: "new/", kind: .add).rows.map(\.id), last.rows.map(\.id))
        model.openEstimate(old)
        XCTAssertNil(model.estimateBytes)
        XCTAssertFalse(model.consumeRun(old))
        model.openEstimate(returned)
        model.endEstimate(estimating)
        XCTAssertEqual(model.estimateBytes, 203)
        model.endEstimate(model.attempt)
        XCTAssertTrue(model.consumeRun(model.attempt))
        XCTAssertEqual(loads, 1)
    }

    @MainActor func testEstimateDistinguishesUnknownAndZeroFromPositiveExactSourceSizes() async throws {
        let cases: [(String, Bool, Int64?)] = [
            ("", false, nil), ("*deleting old.txt", false, nil),
            ("INCH|.f..t......|999|timestamp", false, nil),
            ("INCH|>f+++++++++|0|empty", true, nil),
            ("INCH|>f.s.....|\(Int64.max)|large\n*deleting prior/file", true, .max)
        ]
        for (text, known, bytes) in cases {
            let preview = try await FileSyncPreview.parse(text)
            XCTAssertEqual(preview.hasSourceSizes, known)
            let model = Model(requestID: UUID(), isCurrent: { true }, load: { _ in preview })
            await model.start()?.value
            let token = model.attempt
            model.openEstimate(token)
            XCTAssertEqual(model.estimateBytes, bytes)
            XCTAssertEqual(model.attempt == token, bytes == nil)
            model.invalidate()
            model.endEstimate(model.attempt)
            XCTAssertNil(model.estimateBytes)
            XCTAssertNil(model.preview)
        }
    }

    @MainActor func testEstimateFailsClosedBeforeEntryAndOnReturnAfterTheRequestChanged() async throws {
        let preview = try await fixture()
        for changeBeforeEntry in [true, false] {
            let request = RequestState()
            let model = Model(requestID: UUID(), isCurrent: { request.isCurrent }, load: { _ in preview })
            await model.start()?.value
            if changeBeforeEntry { request.isCurrent = false }
            model.openEstimate(model.attempt)
            if !changeBeforeEntry {
                XCTAssertNotNil(model.estimateBytes)
                request.isCurrent = false
                model.endEstimate(model.attempt)
            }
            request.isCurrent = true
            XCTAssertTrue(model.invalidated)
            XCTAssertNil(model.estimateBytes)
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.consumeRun(model.attempt))
            XCTAssertNil(model.restart(model.attempt))
        }
    }

    @MainActor func testEmptyPreviewAllowsExplicitReloadButNotRunOrReview() async throws {
        let populated = try await fixture()
        var calls = 0
        let model = Model(requestID: UUID(), isCurrent: { true }, load: { _ in
            calls += 1
            return calls == 1 ? FileSyncPreview() : populated
        })
        await model.start()?.value
        let old = model.attempt
        XCTAssertEqual(model.preview?.count, 0)
        XCTAssertNil(model.openReview(old))
        XCTAssertFalse(model.consumeRun(old))
        let reload = try XCTUnwrap(model.restart(old))
        XCTAssertNil(model.preview)
        XCTAssertNil(model.restart(old))
        await reload.value
        XCTAssertEqual(model.preview?.count, populated.count)
        XCTAssertFalse(model.consumeRun(old))
        XCTAssertNil(model.openReview(old))
        XCTAssertEqual(calls, 2)
    }

    @MainActor func testTrustRequiresTheSameAttemptAndPromptAndOnlyTheAcceptedLoadReceivesIt() async throws {
        let first = trust(), changed = trust(changed: true)
        let preview = try await fixture()
        var accepted: [UUID?] = []
        let model = Model(requestID: UUID(), isCurrent: { true }, load: { trust in
            accepted.append(trust?.id)
            switch accepted.count {
            case 1: throw RemoteFileError.hostNotTrusted(first)
            case 2: throw RemoteFileError.hostKeyChanged(changed)
            case 3: throw RemoteFileError.timeout
            default: return preview
            }
        })
        await model.start()?.value
        let original = model.attempt
        XCTAssertEqual(model.pendingTrust?.id, first.id)
        model.openEstimate(original)
        XCTAssertNil(model.estimateBytes)
        XCTAssertNil(model.restart(original))
        XCTAssertNil(model.acceptTrust(changed.id, attempt: original))
        let prompt = try XCTUnwrap(model.acceptTrust(first.id, attempt: original))
        XCTAssertNil(model.pendingTrust)
        XCTAssertNil(model.acceptTrust(first.id, attempt: original))
        await prompt.value
        XCTAssertEqual(model.pendingTrust?.id, changed.id)
        XCTAssertNil(model.acceptTrust(changed.id, attempt: original))
        XCTAssertNil(model.acceptTrust(first.id, attempt: model.attempt))
        await model.acceptTrust(changed.id, attempt: model.attempt)?.value
        XCTAssertNil(model.pendingTrust)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.failure, RemoteFileError.timeout.localizedDescription)
        let failed = model.attempt
        XCTAssertFalse(model.consumeRun(failed))
        XCTAssertNil(model.openReview(failed))
        let retry = try XCTUnwrap(model.restart(failed))
        XCTAssertNil(model.failure)
        await retry.value
        XCTAssertEqual(accepted, [nil, first.id, changed.id, nil])
        XCTAssertNil(model.restart(failed))
        XCTAssertEqual(model.preview?.count, preview.count)
        XCTAssertFalse(model.consumeRun(failed))
    }

    @MainActor func testValidityIsRecheckedBeforeStartingAndBeforeConsumingOrAccepting() async throws {
        let preview = try await fixture()
        let pending = trust()
        for action in ["initial", "beforeLoad", "run", "restart", "review", "trust", "beforeAcceptedLoad"] {
            let request = RequestState()
            request.isCurrent = action != "initial"
            var loads = 0
            let model = Model(requestID: UUID(), isCurrent: { request.isCurrent }, load: { _ in
                loads += 1
                if action == "trust" || action == "beforeAcceptedLoad" { throw RemoteFileError.hostNotTrusted(pending) }
                return preview
            })
            let start = model.start()
            if action == "beforeLoad" { request.isCurrent = false }
            await start?.value
            let token = model.attempt
            if action == "beforeAcceptedLoad" {
                let accepting = try XCTUnwrap(model.acceptTrust(pending.id, attempt: token))
                request.isCurrent = false
                await accepting.value
            } else {
                request.isCurrent = false
                switch action {
                case "run": XCTAssertFalse(model.consumeRun(token))
                case "restart": XCTAssertNil(model.restart(token))
                case "review": XCTAssertNil(model.openReview(token))
                case "trust": XCTAssertNil(model.acceptTrust(pending.id, attempt: token))
                default: break
                }
            }
            request.isCurrent = true
            XCTAssertTrue(model.invalidated, action)
            XCTAssertNil(model.start())
            XCTAssertNil(model.restart(model.attempt))
            XCTAssertNil(model.preview)
            XCTAssertNil(model.pendingTrust)
            XCTAssertNil(model.review)
            XCTAssertEqual(loads, ["initial", "beforeLoad"].contains(action) ? 0 : 1)
        }
    }

    private actor Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        private var first = true
        func firstCall() -> Bool {
            defer { first = false }
            return first
        }
        func wait() async {
            if !released { await withCheckedContinuation { waiter = $0 } }
        }
        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    @MainActor func testStaleSuccessFailureAndTrustCannotRepopulateAnInvalidSheet() async throws {
        let preview = try await fixture(), prompt = trust()
        for action in ["success", "failure", "trust", "close", "cancel"] {
            let gate = Gate()
            let started = expectation(description: "preview loading")
            let request = RequestState()
            let model = Model(requestID: UUID(), isCurrent: { request.isCurrent }, load: { _ in
                started.fulfill()
                await gate.wait()
                switch action {
                case "trust": throw RemoteFileError.hostNotTrusted(prompt)
                case "failure": throw RemoteFileError.timeout
                default: return preview
                }
            })
            let task = try XCTUnwrap(model.start())
            await fulfillment(of: [started], timeout: 2)
            switch action {
            case "close": model.invalidate()
            case "cancel": task.cancel()
            default: request.isCurrent = false
            }
            await gate.release()
            await task.value
            request.isCurrent = true
            XCTAssertTrue(model.invalidated, action)
            XCTAssertNil(model.preview)
            XCTAssertNil(model.failure)
            XCTAssertNil(model.pendingTrust)
            XCTAssertNil(model.start())
            XCTAssertFalse(model.consumeRun(model.attempt))
        }
    }

    @MainActor func testReviewFailureDoesNotLeakAnErrorOrReloadAndCanBeDismissed() async throws {
        let preview = try await fixture()
        var loads = 0
        let model = Model(requestID: UUID(), isCurrent: { true }, load: { _ in
            loads += 1
            return preview
        }, build: { _ in throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "private-path"]) })
        await model.start()?.value
        await model.openReview(model.attempt)?.value
        XCTAssertTrue(model.isReviewing)
        XCTAssertFalse(model.isBuilding)
        XCTAssertFalse(try XCTUnwrap(model.reviewError).contains("private-path"))
        XCTAssertNil(model.failure)
        XCTAssertNil(model.review)
        XCTAssertNil(model.restart(model.attempt))
        XCTAssertFalse(model.consumeRun(model.attempt))
        model.endReview(model.attempt)
        XCTAssertEqual(model.preview?.count, preview.count)
        XCTAssertNil(model.reviewError)
        XCTAssertEqual(loads, 1)
    }

    @MainActor func testLateReviewCannotReplaceAnotherReviewOrSurviveAnInvalidRequest() async throws {
        let preview = try await fixture()
        let old = try await FileSyncDirectoryReview.build(preview)
        let latest = try await FileSyncDirectoryReview.build(preview)
        for action in ["back", "invalid", "close"] {
            let started = expectation(description: "directory index started")
            let gate = Gate()
            let request = RequestState()
            var loads = 0
            let model = Model(requestID: UUID(), isCurrent: { request.isCurrent }, load: { _ in
                loads += 1
                return preview
            }, build: { _ in
                guard await gate.firstCall() else { return latest }
                started.fulfill()
                await gate.wait()
                return old
            })
            await model.start()?.value
            let first = try XCTUnwrap(model.openReview(model.attempt))
            await fulfillment(of: [started], timeout: 2)
            let token = model.attempt
            switch action {
            case "back": model.endReview(token)
            case "close": model.invalidate()
            default: request.isCurrent = false
            }
            if action == "back" {
                await model.openReview(model.attempt)?.value
                model.endReview(token)
            }
            await gate.release()
            await first.value
            XCTAssertEqual(loads, 1)
            if action == "back" {
                XCTAssertTrue(first.isCancelled)
                XCTAssertEqual(model.review?.id, latest.id)
                XCTAssertFalse(model.invalidated)
            } else {
                XCTAssertTrue(model.invalidated)
                XCTAssertNil(model.review)
                XCTAssertNil(model.preview)
            }
        }
    }
}
