import Foundation
import Testing
@testable import Aerial

/// What `DownloadCoordinator` does when a selection on screen has nothing
/// downloaded. Rule and tests from the Magic Window Air fork (2026-12):
/// shuffling a collection with nothing downloaded waited the full 3 s before
/// fetching a video; a screen saver started in that window showed a video
/// from the old collection until the first one landed.
@Suite("Downloads for a selection with nothing downloaded")
struct SelectionDownloadRuleTests {
    private typealias Rule = CriticalDownloadRule
    private let debounce: TimeInterval = 3
    private let urgent: TimeInterval = 0.5

    private func video(_ id: String, downloaded: Bool = false) -> Rule.Candidate {
        .init(id: id, downloaded: downloaded)
    }

    private func delay(_ selections: [[Rule.Candidate]]) -> TimeInterval {
        Rule.delay(selections: selections, debounce: debounce, urgent: urgent)
    }

    // MARK: - Wait

    /// Short, not zero: a quick run of picks through undownloaded
    /// collections still folds into one pass instead of downloading (and
    /// possibly evicting) for every collection passed through.
    @Test func selectionWithNothingDownloadedUsesTheShortWait() {
        #expect(delay([[video("a"), video("b")]]) == urgent)
    }

    @Test func anyScreenWithNothingDownloadedUsesTheShortWait() {
        #expect(delay([[video("a", downloaded: true), video("b")], [video("c")]]) == urgent)
    }

    @Test func selectionsWithSomethingDownloadedKeepTheWait() {
        #expect(delay([[video("a", downloaded: true), video("b")], [video("c", downloaded: true)]]) == debounce)
    }

    /// Nothing matches, so there is nothing to download: no reason to hurry.
    @Test func emptySelectionKeepsTheWait() {
        #expect(delay([[]]) == debounce)
        #expect(delay([]) == debounce)
    }

    // MARK: - Which selections count

    @Test func scopesAreSharedPlusAttachedScreens() {
        #expect(Rule.scopes(attachedScreens: ["A", "B"]) == [nil, "A", "B"])
        #expect(Rule.scopes(attachedScreens: []) == [nil])
    }

    /// A stored playlist for a disconnected display isn't asked for; a
    /// screen with no filter of its own (user playlist, or none yet) adds
    /// nothing.
    @Test func onScreenFiltersSkipDisconnectedAndFilterlessScreens() {
        let stored: [String?: Rule.Filter] = [
            nil: (.location, ["shared"]),
            "A": (.scene, ["a"]),
            "GONE": (.scene, ["stale"]),
        ]
        let filters = Rule.onScreenFilters(
            attachedScreens: ["A", "USER-PLAYLIST"],
            filterInfo: { stored[$0] },
            fallback: (.everything, ["prefs"])
        )
        #expect(filters.map(\.filterStrings) == [["shared"], ["a"]])
    }

    /// First launch: no playlist exists yet, so the global prefs count.
    @Test func onScreenFiltersFallBackToPrefsWhenNoPlaylistExists() {
        let filters = Rule.onScreenFilters(
            attachedScreens: ["A"],
            filterInfo: { _ in nil },
            fallback: (.everything, ["prefs"])
        )
        #expect(filters.map(\.filterStrings) == [["prefs"]])
    }

    // MARK: - One video per starved selection

    /// The cross-screen case: the shared playlist has videos, one screen's
    /// new collection has none. Judged together, nothing was urgent and
    /// that screen could get no download at all.
    @Test func starvedScreenGetsAVideoEvenWhenAnotherHasSome() {
        let picks = Rule.criticalPicks(selections: [
            [video("s1", downloaded: true), video("s2")],
            [video("n1"), video("n2")],
        ])
        #expect(picks == ["n1"])
    }

    @Test func eachStarvedSelectionGetsOneVideo() {
        let picks = Rule.criticalPicks(selections: [[video("a1"), video("a2")], [video("b1")]])
        #expect(picks == ["a1", "b1"])
    }

    /// Two screens starved on overlapping collections share one download.
    @Test func overlappingStarvedSelectionsShareOneDownload() {
        let picks = Rule.criticalPicks(selections: [[video("x"), video("y")], [video("z"), video("x")]])
        #expect(picks == ["x"])
    }

    @Test func noPicksWhenEverySelectionHasSomethingOrNothingMatches() {
        let picks = Rule.criticalPicks(selections: [[video("a", downloaded: true)], []])
        #expect(picks.isEmpty)
    }

    // MARK: - Failing downloads

    /// A pick whose download failed for good is passed over for the next video in its
    /// selection, so a broken file doesn't force an eviction on every pass.
    @Test func recentlyFailedPickIsPassedOver() {
        let picks = Rule.criticalPicks(selections: [[video("broken"), video("ok")]], avoiding: ["broken"])
        #expect(picks == ["ok"])
    }

    @Test func noPickWhenEveryCandidateFailedRecently() {
        let picks = Rule.criticalPicks(selections: [[video("a"), video("b")]], avoiding: ["a", "b"])
        #expect(picks.isEmpty)
    }
}

extension SelectionDownloadRuleTests {
    @Test func firstPickPassesOverRecentFailures() {
        #expect(CriticalDownloadRule.firstPick(["a", "b"], avoiding: ["a"]) == "b")
        #expect(CriticalDownloadRule.firstPick(["a"], avoiding: ["a"]) == nil)
        #expect(CriticalDownloadRule.firstPick([], avoiding: []) == nil)
    }
}
