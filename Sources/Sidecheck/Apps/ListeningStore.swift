import Foundation

/// One track heard on this Mac, accumulated from the MusicStore poll.
struct HeardTrack: Codable, Identifiable {
    var key: String // player|title|artist
    var title: String
    var artist: String
    var album: String
    var artworkURL: String?
    var player: String
    var firstHeard: Date
    var lastHeard: Date
    var seconds: Double
    var playCount: Int

    var id: String { key }

    private enum CodingKeys: String, CodingKey {
        case key, title, artist, album, artworkURL, player, firstHeard, lastHeard, seconds, playCount
    }

    init(key: String, title: String, artist: String, album: String, artworkURL: String?, player: String, firstHeard: Date, lastHeard: Date, seconds: Double, playCount: Int) {
        self.key = key
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.player = player
        self.firstHeard = firstHeard
        self.lastHeard = lastHeard
        self.seconds = seconds
        self.playCount = playCount
    }

    // Hand-rolled decode with decodeIfPresent — synthesized Codable would
    // brick persisted history whenever a field ships. (Backgrounds.swift
    // precedent.)
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decodeIfPresent(String.self, forKey: .key) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "Unknown"
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        album = try container.decodeIfPresent(String.self, forKey: .album) ?? ""
        artworkURL = try container.decodeIfPresent(String.self, forKey: .artworkURL)
        player = try container.decodeIfPresent(String.self, forKey: .player) ?? ""
        firstHeard = try container.decodeIfPresent(Date.self, forKey: .firstHeard) ?? Date()
        lastHeard = try container.decodeIfPresent(Date.self, forKey: .lastHeard) ?? Date()
        seconds = try container.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
        playCount = try container.decodeIfPresent(Int.self, forKey: .playCount) ?? 0
    }
}

/// One day's listening totals, for the Listening widget's week/today recap.
/// Lifetime per-track seconds (HeardTrack) can't answer "how much this week"
/// honestly — a track first heard yesterday carries its all-time seconds — so
/// per-day buckets accumulate alongside the history.
struct DayTrack: Codable {
    var seconds: Double = 0
    var plays: Int = 0

    private enum CodingKeys: String, CodingKey { case seconds, plays }

    init(seconds: Double = 0, plays: Int = 0) {
        self.seconds = seconds
        self.plays = plays
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seconds = try container.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
        plays = try container.decodeIfPresent(Int.self, forKey: .plays) ?? 0
    }
}

struct DayListen: Codable {
    var seconds: Double = 0
    var plays: Int = 0
    var tracks: [String: DayTrack] = [:]

    private enum CodingKeys: String, CodingKey { case seconds, plays, tracks }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seconds = try container.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
        plays = try container.decodeIfPresent(Int.self, forKey: .plays) ?? 0
        tracks = try container.decodeIfPresent([String: DayTrack].self, forKey: .tracks) ?? [:]
    }
}

/// One widget-ready read of the recap: week window (last 7 days), today so
/// far, and lifetime totals for the all-time fallback.
struct ListeningRecap {
    var weekSeconds: Double = 0
    var weekPlays: Int = 0
    var weekTop: (title: String, plays: Int)?
    var todaySeconds: Double = 0
    var todayPlays: Int = 0
    var allTimeSeconds: Double = 0
    var allTimeTracks: Int = 0

    /// The hero: this week's minutes, or lifetime when the week is empty.
    var heroSeconds: Double { weekSeconds > 0 ? weekSeconds : allTimeSeconds }
    /// True when neither the week nor the lifetime has any listening at all.
    var isEmpty: Bool { allTimeSeconds <= 0 && allTimeTracks == 0 }
}

/// The always-on listening history: every track the MusicStore poll observes
/// (panel open or closed) accumulates here, with play counts. Also feeds the
/// Music app's stats tabs directly — Top/History/Stats work with zero setup,
/// and stats.fm just enriches them. Per-day buckets (ListeningStore.dailyKey)
/// feed the Listening home widget's week/today recap.
@MainActor
final class ListeningStore: ObservableObject {
    static let historyKey = "listeningHistory"
    static let dailyKey = "listeningDaily"
    static let retentionDays = 180
    static let dailyRetentionDays = 90
    static let capacity = 500
    /// A session must reach this to count as a play (skips skipped songs).
    private static let minPlaySeconds: Double = 20

    @Published private(set) var history: [HeardTrack] = [] // lastHeard desc

    private var heard: [String: HeardTrack] = [:]
    /// Per-day listening totals ("yyyy-MM-dd") for the Listening widget.
    private var daily: [String: DayListen] = [:]
    /// The track currently accumulating (kept whole — its duration caps the
    /// session, including the gap slice credited when the session ends).
    private var currentTrack: TrackInfo?
    private var currentKey: String?
    private var currentSessionSeconds: Double = 0
    private var lastNote: Date?
    /// The player position as of the last note — a backwards jump starts a
    /// fresh listen session (replay detection).
    private var lastPosition: Double?
    private var dirty = false
    private var lastWrite = Date.distantPast
    private let defaults: UserDefaults

    /// Injectable defaults so tests drive their own suite (the persisted
    /// history lives under one key; tests must not touch the real one).
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.historyKey)
            ?? defaults.string(forKey: Self.historyKey)?.data(using: .utf8),
           let saved = try? JSONDecoder().decode([String: HeardTrack].self, from: data) {
            heard = saved
        }
        if let data = defaults.data(forKey: Self.dailyKey)
            ?? defaults.string(forKey: Self.dailyKey)?.data(using: .utf8),
           let saved = try? JSONDecoder().decode([String: DayListen].self, from: data) {
            daily = saved
        }
        prune()
        republishHistory()
    }

    // MARK: Accumulation (called by MusicStore on every poll)

    /// Folds one poll into the history. A listen session ends on a track
    /// change or a position rewind (replay, scrub back, player relaunch) —
    /// the slice since the previous poll is credited to the session that
    /// ENDED (that's where the time was spent), the ended session is
    /// finalized (play count), and the new session starts at this poll.
    func note(track: TrackInfo, isPlaying: Bool, position: Double, at date: Date) {
        let key = "\(track.player)|\(track.title)|\(track.artist)"

        let rewound: Bool
        if isPlaying, key == currentKey, let last = lastPosition {
            rewound = position < last - 1
        } else {
            rewound = false
        }
        let sessionEnded = key != currentKey || rewound

        if sessionEnded {
            if isPlaying, let last = lastNote, let endingKey = currentKey {
                credit(min(date.timeIntervalSince(last), 30), capOf: currentTrack?.duration ?? 0, to: endingKey, at: date)
            }
            finalizeCurrent(at: date)
        }

        if key != currentKey {
            writeHistory(force: true) // bound crash/SIGTERM loss to the current track
            currentKey = key
            currentTrack = track
            currentSessionSeconds = 0
            var entry = heard[key] ?? HeardTrack(
                key: key,
                title: track.title,
                artist: track.artist,
                album: track.album,
                artworkURL: track.artworkURL,
                player: track.player,
                firstHeard: date,
                lastHeard: date,
                seconds: 0,
                playCount: 0
            )
            entry.album = track.album // titles update (e.g. after metadata loads)
            entry.artworkURL = entry.artworkURL ?? track.artworkURL
            entry.lastHeard = date
            heard[key] = entry
            dirty = true
            republishHistory()
        }

        if isPlaying, !sessionEnded, let last = lastNote {
            credit(min(date.timeIntervalSince(last), 30), capOf: track.duration, to: key, at: date)
        }
        lastPosition = position
        lastNote = date
        // Periodic durability: SIGTERM kills skip applicationWillTerminate,
        // so writes can't rely on quit — throttle to one encode per 30 s.
        writeHistory()
    }

    /// Credits seconds of listening to a session, capped at 1.25× its track's
    /// own length per listen — bounds damage from a stalled player reporting
    /// "playing". Session-scoped on purpose: repeat listens legitimately
    /// exceed the length, and a rewind (session end) starts a fresh session.
    private func credit(_ seconds: Double, capOf duration: Double, to key: String, at date: Date) {
        guard seconds > 0, var entry = heard[key] else { return }
        let cap = max(duration * 1.25, 30)
        let credited = min(seconds, max(0, cap - currentSessionSeconds))
        guard credited > 0 else { return }
        entry.seconds += credited
        currentSessionSeconds += credited
        entry.lastHeard = date
        heard[key] = entry
        recordDaily(seconds: credited, key: key, at: date)
        dirty = true
    }

    /// Called when the observed track changes: count a play if the session
    /// earned it.
    private func finalizeCurrent(at date: Date) {
        guard let key = currentKey, currentSessionSeconds >= Self.minPlaySeconds, var entry = heard[key] else {
            currentSessionSeconds = 0
            return
        }
        entry.playCount += 1
        entry.lastHeard = date
        heard[key] = entry
        recordDaily(seconds: 0, key: key, at: date, plays: 1)
        currentSessionSeconds = 0
        dirty = true
    }

    /// Folds credited seconds / finished plays into the per-day bucket the
    /// Listening widget reads. A slice crossing midnight lands wholly in the
    /// slice's END day (≤30 s of drift, invisible in a minutes-scale widget).
    private func recordDaily(seconds: Double, key: String, at date: Date, plays: Int = 0) {
        let dayKey = ScreenTimeStore.dayKey(date)
        var day = daily[dayKey] ?? DayListen()
        day.seconds += seconds
        day.plays += plays
        var track = day.tracks[key] ?? DayTrack()
        track.seconds += seconds
        track.plays += plays
        day.tracks[key] = track
        daily[dayKey] = day
    }

    // MARK: Stats queries (read by the Music app's stats tabs)

    /// Sync variant for view bodies (local data is in-memory already).
    func localTopTracks(range: StatsRange) -> [TrackRank] {
        let cutoff = range.windowStart
        return heard.values
            .filter { cutoff == nil || $0.lastHeard >= cutoff! }
            .sorted { ($0.seconds, $0.playCount) > ($1.seconds, $1.playCount) }
            .prefix(8)
            .map {
                TrackRank(id: $0.key, title: $0.title, artist: $0.artist, artworkURL: $0.artworkURL, playCount: $0.playCount)
            }
    }

    func localTopArtists(range: StatsRange) -> [ArtistRank] {
        let cutoff = range.windowStart
        var grouped: [String: (seconds: Double, plays: Int, artwork: String?)] = [:]
        for entry in heard.values where cutoff == nil || entry.lastHeard >= cutoff! {
            let name = entry.artist
            var bucket = grouped[name] ?? (0, 0, nil)
            bucket.seconds += entry.seconds
            bucket.plays += entry.playCount
            bucket.artwork = bucket.artwork ?? entry.artworkURL
            grouped[name] = bucket
        }
        return grouped
            .sorted { ($0.value.seconds, $0.value.plays) > ($1.value.seconds, $1.value.plays) }
            .prefix(8)
            .map { ArtistRank(id: $0.key.lowercased(), name: $0.key, artworkURL: $0.value.artwork, playCount: $0.value.plays) }
    }

    /// Total tracked listening seconds (all time) for the Stats card.
    var totalTrackedSeconds: Double {
        heard.values.reduce(0) { $0 + $1.seconds }
    }

    var totalTrackCount: Int { heard.count }

    // MARK: Listening-widget recap

    /// One read for the Listening widget: last-7-day totals (day-keyed, so
    /// the window rolls at midnight), today so far, and lifetime fallbacks.
    func recap(now: Date = Date()) -> ListeningRecap {
        var recap = ListeningRecap()
        recap.allTimeSeconds = totalTrackedSeconds
        recap.allTimeTracks = totalTrackCount

        let calendar = Calendar.current
        let todayKey = ScreenTimeStore.dayKey(now)
        let weekKeys = Set(((-6)...0).compactMap {
            calendar.date(byAdding: .day, value: $0, to: calendar.startOfDay(for: now))
        }.map { ScreenTimeStore.dayKey($0) })

        var trackPlays: [String: Int] = [:]
        var trackSeconds: [String: Double] = [:]
        for (key, day) in daily where weekKeys.contains(key) {
            recap.weekSeconds += day.seconds
            recap.weekPlays += day.plays
            for (trackKey, track) in day.tracks {
                trackPlays[trackKey] = (trackPlays[trackKey] ?? 0) + track.plays
                trackSeconds[trackKey] = (trackSeconds[trackKey] ?? 0) + track.seconds
            }
            if key == todayKey {
                recap.todaySeconds = day.seconds
                recap.todayPlays = day.plays
            }
        }

        // Week's top track by plays (seconds break ties). Display title comes
        // from the history entry when it still exists; the key's own title
        // field covers pruned entries.
        if let topKey = trackPlays.max(by: {
            ($0.value, trackSeconds[$0.key] ?? 0) < ($1.value, trackSeconds[$1.key] ?? 0)
        })?.key {
            let title = heard[topKey]?.title
                ?? topKey.split(separator: "|").dropFirst(1).first.map(String.init)
                ?? topKey
            recap.weekTop = (title, trackPlays[topKey] ?? 0)
        }
        return recap
    }

    // MARK: Persistence

    func flushNow() {
        finalizeCurrent(at: Date()) // the track playing at quit still counts
        writeHistory(force: true)
    }

    private func writeHistory(force: Bool = false) {
        guard dirty else { return }
        if force { prune() } // retention/cap hold while running, not just at launch
        guard force || Date().timeIntervalSince(lastWrite) >= 30 else { return }
        lastWrite = Date()
        dirty = false
        if let data = try? JSONEncoder().encode(heard) {
            defaults.set(data, forKey: Self.historyKey)
        }
        if let data = try? JSONEncoder().encode(daily) {
            defaults.set(data, forKey: Self.dailyKey)
        }
    }

    private func prune() {
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.retentionDays, to: Date())
        var changed = false
        for (key, entry) in heard where entry.lastHeard < cutoff ?? .distantPast {
            heard.removeValue(forKey: key)
            changed = true
        }
        if heard.count > Self.capacity {
            let keep = Set(heard.values.sorted { $0.lastHeard > $1.lastHeard }.prefix(Self.capacity).map(\.key))
            heard = heard.filter { keep.contains($0.key) }
            changed = true
        }
        // Daily buckets: the widget reads a 7-day window — 90 days is headroom.
        let dailyCutoff = Calendar.current.date(byAdding: .day, value: -Self.dailyRetentionDays, to: Date()).map { ScreenTimeStore.dayKey($0) }
        for key in daily.keys where key < dailyCutoff ?? "" {
            daily.removeValue(forKey: key)
            changed = true
        }
        if changed { dirty = true } // a pruned-only change must still persist
    }

    private func republishHistory() {
        history = heard.values.sorted { $0.lastHeard > $1.lastHeard }
    }
}
