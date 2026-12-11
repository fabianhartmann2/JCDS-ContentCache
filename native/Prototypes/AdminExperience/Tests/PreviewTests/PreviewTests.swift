import Testing
@testable import JCDSAdminPreview

@MainActor
struct PreferenceTests {
    @Test func localOverrideReturnsAfterRemovingProfile() {
        let preferences = Preferences()
        preferences.set(.maxConcurrentFills, to: "9")
        #expect(preferences.active[.maxConcurrentFills] == "6")
        preferences.apply()
        preferences.changeProfile(.valid)
        preferences.set(.maxConcurrentFills, to: "11")
        #expect(preferences.displayed(.maxConcurrentFills) == "12")
        #expect(preferences.active[.maxConcurrentFills] == "12")
        preferences.changeProfile(nil)
        #expect(preferences.displayed(.maxConcurrentFills) == "9")
        #expect(preferences.active[.maxConcurrentFills] == "9")
    }

    @Test func invalidProfilePreservesTheEntireActiveConfiguration() {
        let preferences = Preferences()
        preferences.changeProfile(.valid)
        let lastValid = preferences.active
        preferences.changeProfile(.invalid)
        #expect(preferences.notice == .invalidProfile)
        #expect(preferences.displayed(.listenPort) == "70000")
        #expect(preferences.problems[.listenPort] != nil)
        #expect(preferences.active == lastValid)
        #expect(!preferences.canApply)
    }

    @Test func profilePreservesAnUncommittedDraftAsAnUncommittedDraft() {
        let preferences = Preferences()
        preferences.set(.maxConcurrentFills, to: "9")
        preferences.changeProfile(.valid)
        preferences.set(.listenPort, to: "9443")
        preferences.apply()
        preferences.changeProfile(nil)
        #expect(preferences.active[.listenPort] == "9443")
        #expect(preferences.active[.maxConcurrentFills] == "6")
        #expect(preferences.displayed(.maxConcurrentFills) == "9")
        #expect(preferences.hasChanges)
    }

    @Test func supportsZeroFreeSpaceThresholdAndFractionalQuota() {
        let preferences = Preferences()
        preferences.set(.minimumFreeBytes, to: "0")
        preferences.set(.maximumCacheBytes, to: "0.25")
        #expect(preferences.canApply)
        preferences.apply()
        #expect(preferences.active[.maximumCacheBytes] == "0.25")
        preferences.set(.maximumCacheBytes, to: "0")
        #expect(preferences.problems[.maximumCacheBytes] != nil)
    }

    @Test func invalidLocalDraftCannotChangeActiveSettingsAndCanBeDiscarded() {
        let preferences = Preferences()
        preferences.set(.listenPort, to: "70000")
        preferences.apply()
        #expect(!preferences.canApply)
        #expect(preferences.active[.listenPort] == "8443")
        preferences.discard()
        #expect(preferences.displayed(.listenPort) == "8443")
        #expect(preferences.problems.isEmpty)
    }
}

struct MeasurementTests {
    @Test(arguments: TimeRange.allCases)
    func resultIntervalsConserveCounterDeltas(range: TimeRange) throws {
        let readings = DemoFeed.standard.samples(in: range)
        let first = try #require(readings.first)
        let last = try #require(readings.last)
        let intervals = DemoFeed.resultIntervals(in: readings, range: range)
        #expect(intervals.count == range.hours * 60 / range.resultMinutes)
        #expect(intervals.last?.time == last.time)
        #expect(intervals.reduce(0) { $0 + $1.completed } == last.totals.completed - first.totals.completed)
        #expect(intervals.reduce(0) { $0 + $1.failed } == last.totals.failed - first.totals.failed)
    }
}
