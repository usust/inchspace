import XCTest
@testable import inchspace

@MainActor
final class RunnerLogSearchTests: XCTestCase {
    private func entry(_ message: String, error: Bool = false) -> RunnerLogEntry {
        RunnerLogEntry(timestamp: .now, message: message, isError: error)
    }

    func testCountsMatchingEntriesOnceAndKeepsContextInOriginalOrder() {
        let logs = [entry("before"), entry("Error ERROR"), entry("between"), entry("error", error: true)]
        let filtered = RunnerLogResults(logs: logs, search: "error")
        let context = RunnerLogResults(logs: logs, search: "error", context: true)
        XCTAssertEqual(filtered.entries.map(\.id), [logs[1].id, logs[3].id])
        XCTAssertEqual(context.matches.map(\.id), filtered.entries.map(\.id))
        XCTAssertEqual(context.entries.map(\.id), logs.map(\.id))
        XCTAssertEqual(filtered.countText, "匹配 2 条，共 4 条")
        XCTAssertEqual(context.countText, filtered.countText)
        XCTAssertTrue(filtered.clearMessage.contains("全部 4 条日志，包括未匹配的 2 条"))
        XCTAssertFalse(context.clearMessage.contains("未匹配"))
        XCTAssertTrue(context.clearMessage.contains("确认前新增"))
        XCTAssertTrue(context.clearMessage.contains("只有清空后的输出可写入历史"))
        XCTAssertTrue(context.clearMessage.contains("不会停止任务或删除已完成的运行历史"))
    }

    func testErrorsUseTheStreamFlagAloneOrInCombinationWithTheQuery() {
        let logs = [entry("Error"), entry("warning"), entry("warning", error: true),
                    entry("进度 50%", error: true), entry("任务已停止。")]
        let errors = RunnerLogResults(logs: logs, search: "", errorsOnly: true)
        XCTAssertTrue(errors.filtered)
        XCTAssertEqual(errors.entries.map(\.id), [logs[2].id, logs[3].id])
        XCTAssertEqual(errors.matches.map(\.id), errors.entries.map(\.id))
        XCTAssertEqual(errors.countText, "匹配 2 条，共 5 条")
        XCTAssertTrue(errors.clearMessage.contains("全部 5 条日志，包括未匹配的 3 条"))

        let both = RunnerLogResults(logs: logs, search: "WARN", errorsOnly: true)
        XCTAssertEqual(both.entries.map(\.id), [logs[2].id])
        XCTAssertTrue(both.clearMessage.contains("未匹配的 4 条"))
        let context = RunnerLogResults(logs: logs, search: "WARN", errorsOnly: true, context: true)
        XCTAssertEqual(context.matches.map(\.id), [logs[2].id])
        XCTAssertEqual(context.entries.map(\.id), logs.map(\.id))
        XCTAssertFalse(context.clearMessage.contains("未匹配"))
        let clearedTerm = RunnerLogResults(logs: logs, search: "", errorsOnly: true, context: true)
        XCTAssertTrue(clearedTerm.revision.context)
        XCTAssertEqual(clearedTerm.entries.map(\.id), logs.map(\.id))
        XCTAssertEqual(clearedTerm.matches.map(\.id), errors.matches.map(\.id))
        let clearedAll = RunnerLogResults(logs: logs, search: "", context: true)
        XCTAssertFalse(clearedAll.filtered)
        XCTAssertFalse(clearedAll.revision.context)
        XCTAssertTrue(clearedAll.matches.isEmpty)
    }

    func testChangingErrorFilterInvalidatesMiddleSelectionEvenWithTheSameEndpoints() {
        let logs = [entry("x", error: true), entry("x"), entry("x", error: true)]
        let original = RunnerLogResults(logs: logs, search: "x")
        let filtered = RunnerLogResults(logs: logs, search: "x", errorsOnly: true)
        XCTAssertEqual(original.revision.firstMatch, filtered.revision.firstMatch)
        XCTAssertEqual(original.revision.lastEntry, filtered.revision.lastEntry)
        XCTAssertNotEqual(original.revision, filtered.revision)
        var navigation = RunnerLogNavigation()
        XCTAssertEqual(navigation.move(by: -1, in: original), .match(logs[1].id))
        XCTAssertEqual(navigation.update(from: original.revision, to: filtered), .latest(logs[2].id))
        XCTAssertEqual(navigation.index(in: filtered), 1)
        XCTAssertTrue(navigation.following)
        navigation.autoScroll = false
        XCTAssertEqual(navigation.update(from: filtered.revision, to: original), .match(logs[2].id))
        XCTAssertEqual(navigation.index(in: original), 2)
        XCTAssertFalse(navigation.following)
    }

    func testErrorNavigationFollowsLastVisibleEntryAndPreservesPinnedMatchAcrossLayoutChanges() {
        let logs = [entry("first", error: true), entry("last", error: true), entry("out")]
        var navigation = RunnerLogNavigation()
        let all = RunnerLogResults(logs: logs, search: "")
        let errors = RunnerLogResults(logs: logs, search: "", errorsOnly: true)
        let context = RunnerLogResults(logs: logs, search: "", errorsOnly: true, context: true)
        XCTAssertEqual(navigation.update(from: all.revision, to: errors), .latest(logs[1].id))
        XCTAssertEqual(navigation.update(from: errors.revision, to: context), .match(logs[1].id))
        XCTAssertFalse(navigation.following)
        XCTAssertEqual(navigation.move(by: -1, in: context), .match(logs[0].id))
        XCTAssertEqual(navigation.update(from: context.revision, to: errors), .match(logs[0].id))
        XCTAssertEqual(navigation.update(from: errors.revision, to: context), .match(logs[0].id))
        let appended = logs + [entry("new error", error: true), entry("new context")]
        let more = RunnerLogResults(logs: appended, search: "", errorsOnly: true, context: true)
        XCTAssertNil(navigation.update(from: context.revision, to: more))
        XCTAssertEqual(navigation.index(in: more), 0)
        XCTAssertEqual(navigation.latest(in: more), .latest(appended[4].id))
        XCTAssertTrue(navigation.following)
        let newest = RunnerLogResults(logs: appended + [entry("more")], search: "", errorsOnly: true, context: true)
        XCTAssertEqual(navigation.update(from: more.revision, to: newest), .latest(newest.entries.last!.id))
        let only = RunnerLogResults(logs: appended, search: "", errorsOnly: true)
        XCTAssertEqual(navigation.latest(in: only), .latest(appended[3].id))
        XCTAssertEqual(only.revision, RunnerLogResults(logs: appended + [entry("ignored")], search: "", errorsOnly: true).revision)
    }

    func testNoMatchesStillDescribeClearingTheWholeSessionAndFirstErrorRestoresContext() {
        var snapshot = RunnerTaskSnapshot(id: UUID())
        snapshot.appendLogs([entry("x"), entry("ok")])
        let empty = RunnerLogResults(logs: snapshot.logs, search: "", errorsOnly: true, context: true)
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertEqual(empty.emptyMessage, "当前会话暂无错误输出。")
        XCTAssertEqual(empty.countText, "匹配 0 条，共 2 条")
        XCTAssertTrue(empty.clearMessage.contains("全部 2 条日志，包括未匹配的 2 条"))
        XCTAssertTrue(empty.clearMessage.contains("确认前新增"))
        XCTAssertTrue(empty.clearMessage.contains("只有清空后的输出可写入历史"))
        let missing = RunnerLogResults(logs: snapshot.logs, search: "x", errorsOnly: true)
        XCTAssertEqual(missing.emptyMessage, "没有匹配的错误输出。")
        var navigation = RunnerLogNavigation()
        snapshot.appendLogs([entry("x", error: true), entry("done")])
        let first = RunnerLogResults(logs: snapshot.logs, search: "", errorsOnly: true, context: true)
        XCTAssertEqual(navigation.update(from: empty.revision, to: first), .match(snapshot.logs[2].id))
        XCTAssertFalse(navigation.following)
        snapshot.clearLogs()
        let cleared = RunnerLogResults(logs: snapshot.logs, search: "", errorsOnly: true, context: true)
        XCTAssertNil(navigation.update(from: first.revision, to: cleared))
        XCTAssertTrue(navigation.following)
        XCTAssertEqual(cleared.total, 0)
        XCTAssertNil(navigation.index(in: cleared))
    }

    func testErrorFilterSurvivesRollingLimitAndRecoversAfterAllMatchesAreEvicted() {
        var snapshot = RunnerTaskSnapshot(id: UUID())
        let noise = (0..<4_000).map { _ in entry("x") }
        snapshot.appendLogs([entry("x", error: true), entry("x", error: true)] + noise.dropLast(2))
        var navigation = RunnerLogNavigation()
        let initial = RunnerLogResults(logs: snapshot.logs, search: "x", errorsOnly: true)
        XCTAssertEqual(navigation.move(by: -1, in: initial), .match(initial.matches[0].id))
        snapshot.appendLogs([entry("x")])
        let shifted = RunnerLogResults(logs: snapshot.logs, search: "x", errorsOnly: true)
        XCTAssertEqual(initial.revision.lastEntry, shifted.revision.lastEntry)
        XCTAssertEqual(navigation.update(from: initial.revision, to: shifted), .match(initial.matches[1].id))
        snapshot.appendLogs([entry("x")])
        let empty = RunnerLogResults(logs: snapshot.logs, search: "x", errorsOnly: true)
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertNil(navigation.update(from: shifted.revision, to: empty))
        XCTAssertTrue(navigation.following)
        snapshot.appendLogs([entry("x", error: true), entry("x")])
        let next = RunnerLogResults(logs: snapshot.logs, search: "x", errorsOnly: true)
        XCTAssertEqual(navigation.update(from: empty.revision, to: next), .latest(snapshot.logs[3_998].id))
        XCTAssertEqual(next.countText, "匹配 1 条，共 4000 条")
    }

    func testJumpPinsEntryAcrossModeChangesAndNewOutputUntilReturningToLatest() {
        let logs = [entry("hit 1"), entry("context"), entry("hit 2")]
        let filtered = RunnerLogResults(logs: logs, search: "hit")
        let context = RunnerLogResults(logs: logs, search: "hit", context: true)
        var navigation = RunnerLogNavigation()
        XCTAssertEqual(navigation.index(in: filtered), 1)
        XCTAssertNil(navigation.move(by: 1, in: filtered))
        XCTAssertNil(navigation.move(by: Int.max, in: filtered))
        XCTAssertEqual(navigation.move(by: -1, in: filtered), .match(logs[0].id))
        XCTAssertNil(navigation.move(by: -1, in: filtered))
        XCTAssertNil(navigation.move(by: Int.min, in: filtered))
        XCTAssertFalse(navigation.following)
        XCTAssertTrue(navigation.showResume)
        XCTAssertEqual(navigation.update(from: filtered.revision, to: context), .match(logs[0].id))
        navigation.updateDistance(away: true)
        XCTAssertTrue(navigation.showJump)
        XCTAssertFalse(navigation.showResume)
        let newer = RunnerLogResults(logs: logs + [entry("hit 3"), entry("newest")], search: "hit", context: true)
        XCTAssertNil(navigation.update(from: context.revision, to: newer))
        XCTAssertEqual(navigation.index(in: newer), 0)
        XCTAssertEqual(navigation.move(by: 1, in: newer), .match(logs[2].id))
        XCTAssertEqual(navigation.latest(in: newer), .latest(newer.entries[4].id))
        XCTAssertEqual(navigation.index(in: newer), 2)
        XCTAssertTrue(navigation.following)
    }

    func testRollingWindowKeepsTheSameIDThenSelectsTheFirstRemainingMatch() {
        var snapshot = RunnerTaskSnapshot(id: UUID())
        snapshot.appendLogs([entry("hit"), entry("hit"), entry("hit")] + (3..<4000).map { _ in entry("noise") })
        let initial = RunnerLogResults(logs: snapshot.logs, search: "hit")
        var navigation = RunnerLogNavigation()
        XCTAssertEqual(navigation.move(by: -1, in: initial), .match(initial.matches[1].id))
        snapshot.appendLogs([entry("hit")])
        let shifted = RunnerLogResults(logs: snapshot.logs, search: "hit")
        XCTAssertEqual(shifted.countText, initial.countText)
        XCTAssertNil(navigation.update(from: initial.revision, to: shifted))
        XCTAssertEqual(navigation.index(in: shifted), 0)
        snapshot.appendLogs([entry("noise")])
        let evicted = RunnerLogResults(logs: snapshot.logs, search: "hit")
        XCTAssertEqual(shifted.revision.lastEntry, evicted.revision.lastEntry)
        XCTAssertNotEqual(shifted.revision, evicted.revision)
        XCTAssertEqual(navigation.update(from: shifted.revision, to: evicted), .match(initial.matches[2].id))
        XCTAssertEqual(navigation.index(in: evicted), 0)
    }

    func testEmptyResultsClearThePinAndFirstIncomingMatchCanBeLocated() {
        let logs = [entry("before"), entry("hit")]
        let filtered = RunnerLogResults(logs: logs, search: "hit")
        let empty = RunnerLogResults(logs: logs, search: "later", context: true)
        var navigation = RunnerLogNavigation()
        XCTAssertEqual(navigation.move(by: 0, in: filtered), .match(logs[1].id))
        navigation.finishScroll(away: true)
        XCTAssertNil(navigation.update(from: filtered.revision, to: empty))
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertNil(navigation.index(in: empty))
        XCTAssertNil(navigation.move(by: 0, in: empty))
        XCTAssertFalse(navigation.showJump)
        XCTAssertTrue(navigation.following)
        let updated = RunnerLogResults(logs: logs + [entry("later"), entry("after")], search: "later", context: true)
        XCTAssertEqual(navigation.update(from: empty.revision, to: updated), .match(updated.entries[2].id))
        let cleared = RunnerLogResults(logs: updated.entries, search: "")
        XCTAssertEqual(navigation.update(from: updated.revision, to: cleared), .latest(updated.entries[3].id))
        XCTAssertTrue(navigation.following)
        XCTAssertNil(navigation.index(in: cleared))
    }

    func testManualScrollingAndShortContentDoNotOverrideTheAutomaticPreference() {
        let logs = [entry("first")]
        let initial = RunnerLogResults(logs: logs, search: "")
        let next = RunnerLogResults(logs: logs + [entry("second")], search: "")
        var navigation = RunnerLogNavigation()
        navigation.autoScroll = false
        XCTAssertFalse(navigation.showJump)
        XCTAssertNil(navigation.update(from: initial.revision, to: next))
        navigation.updateDistance(away: true)
        XCTAssertTrue(navigation.showJump)
        XCTAssertEqual(navigation.latest(in: next), .latest(next.entries[1].id))
        navigation.updateDistance(away: false)
        XCTAssertFalse(navigation.showJump)
        XCTAssertFalse(navigation.following)
        navigation.autoScroll = true
        navigation.scrolling = true
        XCTAssertFalse(navigation.following)
        navigation.finishScroll(away: true)
        XCTAssertTrue(navigation.showJump)
        XCTAssertFalse(navigation.following)
        navigation.updateDistance(away: false)
        XCTAssertFalse(navigation.showJump)
        XCTAssertTrue(navigation.following)
        XCTAssertEqual(navigation.update(from: initial.revision, to: next), .latest(next.entries[1].id))
    }
}
