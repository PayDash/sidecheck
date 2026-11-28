import XCTest
@testable import Sidecheck

/// Pins the listening-credit logic: the per-listen cap, replay detection,
/// chunk clamps and play counting — the math that turns polls into stats —
/// plus the per-day buckets that power the Listening widget's week/today
/// recap. Each test drives its own UserDefaults suite, so nothing touches the
/// real persisted history. Assertions read `totalTrackedSeconds` /
/// `localTopTracks` / `recap(now:)` (all read the live stores — the published
/// `history` array only refreshes on track changes). Gap slices since the
/// previous poll always land on the track that was playing when a session
/// ends, never on the one that just started.
@MainActor
final class ListeningStoreTests: XCTestCase {
    /// duration 180 → per-listen cap max(180 × 1.25, 30) = 225 s.
    private let a = TrackInfo(title: "A", artist: "X", album: "", duration: 180, artworkURL: nil, player: "Spotify")
    private let b = TrackInfo(title: "B", artist: "X", album: "", duration: 200, artworkURL: nil, player: "Spotify")
    private let c = TrackInfo(title: "C", artist: "X", album: "", duration: 190, artworkURL: nil, player: "Spotify")

    private func freshStore() -> (store: ListeningStore, cleanup: () -> Void) {
        let suite = "sidecheck-listening-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (ListeningStore(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    private func playCount(_ store: ListeningStore, _ title: String) -> Int? {
        store.localTopTracks(range: .lifetime).first { $0.title == title }?.playCount
    }

    // MARK: Repeat listens

    func testRepeatListenAcrossOtherTracksCountsBothPlays() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        // First listen: 6 polls × 30 s apart → 150 s credited (t=0 primes).
        for i in 0..<6 {
            store.note(track: a, isPlaying: true, position: Double(i * 30 + 3), at: start.addingTimeInterval(Double(i * 30)))
        }
        store.note(track: b, isPlaying: true, position: 5, at: start.addingTimeInterval(180)) // finalize A → play 1
        // Second listen: 4 polls → 90 s more, then a finalizing B note.
        for i in 0..<4 {
            store.note(track: a, isPlaying: true, position: Double(i * 30 + 3), at: start.addingTimeInterval(Double(210 + i * 30)))
        }
        store.note(track: b, isPlaying: true, position: 5, at: start.addingTimeInterval(330)) // finalize A → play 2
        XCTAssertEqual(playCount(store, "A"), 2)
        // A: 150 + 30 (gap at the switch) + 90 + 30 (gap at the switch back)
        // = 300. B: its own 30 s gap credit at the second switch. The gap
        // slices land on the track that was playing, not the new one.
        XCTAssertEqual(store.totalTrackedSeconds, 330, accuracy: 0.001)
    }

    func testContinuousLoopKeepsCountingPastTheCap() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        // First pass: 150 s credited.
        for i in 0..<6 {
            store.note(track: a, isPlaying: true, position: Double(i * 30 + 3), at: start.addingTimeInterval(Double(i * 30)))
        }
        // The track loops: same key, position jumps back to 5 → fresh session.
        store.note(track: a, isPlaying: true, position: 5, at: start.addingTimeInterval(180))
        // Second pass: 4 more polls → 120 s more.
        for i in 0..<4 {
            store.note(track: a, isPlaying: true, position: Double(i * 30 + 8), at: start.addingTimeInterval(Double(210 + i * 30)))
        }
        store.note(track: b, isPlaying: true, position: 5, at: start.addingTimeInterval(360)) // finalize A → play 2
        XCTAssertEqual(playCount(store, "A"), 2)
        // A: 150 + 30 (rewind gap) + 120 + 30 (switch gap) = 330 — the old
        // lifetime cap would have stopped at 225.
        XCTAssertEqual(store.totalTrackedSeconds, 330, accuracy: 0.001)
    }

    // MARK: Stalled player

    func testStuckPlayerStopsAtTheSessionCap() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        // Position frozen while "playing": 9 crediting polls × 30 s would be
        // 270 s uncapped — the per-listen cap stops it at 225.
        for i in 0..<10 {
            store.note(track: a, isPlaying: true, position: 60, at: start.addingTimeInterval(Double(i * 30)))
        }
        XCTAssertEqual(store.totalTrackedSeconds, 225, accuracy: 0.001)
        XCTAssertEqual(playCount(store, "A"), 0)
    }

    // MARK: Play counting

    func testShortSessionDoesNotCountAPlay() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        store.note(track: a, isPlaying: true, position: 3, at: start) // prime
        store.note(track: a, isPlaying: true, position: 13, at: start.addingTimeInterval(10)) // 10 s
        store.note(track: b, isPlaying: true, position: 5, at: start.addingTimeInterval(12)) // finalize
        XCTAssertEqual(playCount(store, "A"), 0) // 12 s < the 20 s minimum
        // A 10 s + the 2 s gap at the switch — both land on A.
        XCTAssertEqual(store.totalTrackedSeconds, 12, accuracy: 0.001)
    }

    // MARK: Gap clamp

    func testLongGapCreditsAtMostThirtySeconds() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        store.note(track: a, isPlaying: true, position: 3, at: start) // prime
        // 150 s pass (player quit and came back, say) — credit at most 30 s.
        store.note(track: a, isPlaying: true, position: 10, at: start.addingTimeInterval(150))
        XCTAssertEqual(store.totalTrackedSeconds, 30, accuracy: 0.001)
    }

    // MARK: Per-day buckets (Listening widget)

    /// Five 30 s polls = 120 s credited; the switch to `next` adds the 30 s
    /// gap slice and finalizes a play.
    private func playTrack(_ store: ListeningStore, _ track: TrackInfo, next: TrackInfo, from start: Date) {
        for i in 0..<5 {
            store.note(track: track, isPlaying: true, position: Double(i * 30 + 3), at: start.addingTimeInterval(Double(i * 30)))
        }
        store.note(track: next, isPlaying: true, position: 5, at: start.addingTimeInterval(150))
    }

    func testDailyBucketsAccrueTodaySecondsAndPlays() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let start = Date()
        playTrack(store, a, next: b, from: start) // A: 120 s + 30 s gap, 1 play
        store.note(track: c, isPlaying: true, position: 5, at: start.addingTimeInterval(180)) // finalize B

        let recap = store.recap(now: Date())
        // A: 150 (120 + gap), B: 30 (gap at its switch) → 180 today.
        XCTAssertEqual(recap.todaySeconds, 180, accuracy: 0.001)
        XCTAssertEqual(recap.todayPlays, 2) // A and B both finalized
        XCTAssertEqual(recap.weekSeconds, 180, accuracy: 0.001) // same day
        // Top track: A (150 s) beats B (30 s) on the plays tie.
        XCTAssertEqual(recap.weekTop?.title, "A")
        XCTAssertEqual(recap.weekTop?.plays, 1)
    }

    func testWeekRecapSpansDaysButTodayStaysToday() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        let day2 = calendar.date(byAdding: .day, value: -2, to: todayStart)!.addingTimeInterval(10 * 3600)
        let now = Date()

        playTrack(store, a, next: b, from: day2)            // two days ago: A 150 s, B primes
        // Today: continue B with FORWARD positions — a position ≤ the day-2
        // poll's 5 would count as a rewind (new session, extra finalize).
        for i in 0..<5 {
            store.note(track: b, isPlaying: true, position: Double(200 + i * 30), at: now.addingTimeInterval(Double(i * 30 - 90)))
        }
        store.note(track: c, isPlaying: true, position: 5, at: now.addingTimeInterval(60)) // finalize B

        let recap = store.recap(now: now)
        XCTAssertEqual(recap.weekSeconds, 330, accuracy: 0.001) // both days inside the 7-day window
        XCTAssertEqual(recap.weekPlays, 2) // A on day-2, B today
        // Today: 30 s (first-poll gap since day-2) + 120 s session + 30 s
        // switch gap — slices land on their end day.
        XCTAssertEqual(recap.todaySeconds, 180, accuracy: 0.001)
        XCTAssertEqual(recap.todayPlays, 1)
        // Top: A ×1 (150 s) vs B ×1 (180 s) — seconds break the plays tie.
        XCTAssertEqual(recap.weekTop?.title, "B")
        XCTAssertEqual(recap.weekTop?.plays, 1)
    }

    func testMidnightSliceLandsOnTheEndDay() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        // Prime just before midnight; the next poll's 30 s slice ENDS after
        // midnight — the whole slice lands on the end day (≤30 s of drift).
        let beforeMidnight = calendar.date(byAdding: .second, value: -20, to: todayStart)!
        store.note(track: a, isPlaying: true, position: 3, at: beforeMidnight)
        store.note(track: a, isPlaying: true, position: 25, at: todayStart.addingTimeInterval(10))

        let recap = store.recap(now: todayStart.addingTimeInterval(20))
        XCTAssertEqual(recap.todaySeconds, 30, accuracy: 0.001)
        let yesterdayView = store.recap(now: calendar.date(byAdding: .day, value: -1, to: todayStart)!)
        XCTAssertEqual(yesterdayView.todaySeconds, 0, accuracy: 0.001)
    }

    func testWeekEmptyFallsBackToAllTime() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let calendar = Calendar.current
        // Listen 8 days ago — inside lifetime retention, outside the week.
        let old = calendar.startOfDay(for: Date()).addingTimeInterval(-8 * 86_400 + 10 * 3600)
        playTrack(store, a, next: b, from: old)

        let recap = store.recap(now: Date())
        XCTAssertEqual(recap.weekSeconds, 0, accuracy: 0.001)
        XCTAssertNil(recap.weekTop)
        XCTAssertFalse(recap.isEmpty)
        XCTAssertEqual(recap.heroSeconds, store.totalTrackedSeconds, accuracy: 0.001)
        XCTAssertEqual(recap.allTimeTracks, 2)
    }

    func testFreshStoreRecapIsEmpty() {
        let (store, cleanup) = freshStore(); defer { cleanup() }
        let recap = store.recap(now: Date())
        XCTAssertTrue(recap.isEmpty)
        XCTAssertNil(recap.weekTop)
        XCTAssertEqual(recap.heroSeconds, 0, accuracy: 0.001)
    }

    func testDailyBucketsPersistAndPruneAcrossInstances() {
        let suite = "sidecheck-listening-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ListeningStore(defaults: defaults)
        playTrack(store, a, next: b, from: Date())
        store.flushNow() // force write + prune

        // Persisted daily JSON carries today's bucket.
        var decoded = try? JSONDecoder().decode([String: DayListen].self, from: defaults.data(forKey: ListeningStore.dailyKey) ?? Data())
        let todayKey = ScreenTimeStore.dayKey(Date())
        XCTAssertEqual(decoded?[todayKey]?.seconds ?? 0, 150, accuracy: 0.001)

        // A bucket older than the 90-day retention is dropped on prune.
        let calendar = Calendar.current
        let ancient = ScreenTimeStore.dayKey(calendar.date(byAdding: .day, value: -100, to: Date())!)
        decoded?[ancient] = DayListen()
        decoded?[ancient]?.seconds = 500
        defaults.set(try? JSONEncoder().encode(decoded), forKey: ListeningStore.dailyKey)

        let reloaded = ListeningStore(defaults: defaults) // init prunes
        reloaded.flushNow()
        decoded = try? JSONDecoder().decode([String: DayListen].self, from: defaults.data(forKey: ListeningStore.dailyKey) ?? Data())
        XCTAssertNil(decoded?[ancient], "daily buckets prune at 90 days")
        XCTAssertNotNil(decoded?[todayKey])
    }

    func testDailyDecodeToleratesPartialEntries() {
        let suite = "sidecheck-listening-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // A store version that wrote fewer fields must decode with defaults.
        let legacy = """
        {"\(ScreenTimeStore.dayKey(Date()))": {"seconds": 60}}
        """
        defaults.set(Data(legacy.utf8), forKey: ListeningStore.dailyKey)

        let store = ListeningStore(defaults: defaults)
        let recap = store.recap(now: Date())
        XCTAssertEqual(recap.todaySeconds, 60, accuracy: 0.001)
        XCTAssertEqual(recap.todayPlays, 0)
        XCTAssertNil(recap.weekTop) // no track buckets in the legacy entry
    }
}
