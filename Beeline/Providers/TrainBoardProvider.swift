import Foundation

/// One station's trains on one TfL line, as the station's own boards show them: where each is
/// going, from which platform and in how long. The Tube, DLR and trams have TfL's live arrivals
/// (Line/{id}/Arrivals), which also say where each train is now; the Elizabeth line and the
/// Overground have departure boards with the timetable, the estimate and cancellations
/// (StopPoint/{id}/ArrivalDepartures). Which trains call where you get off comes from the line's
/// station order, as the alerts server judges it (worker/src/trains.ts), so a Central line train
/// round the Hainault loop isn't yours.
struct TrainBoard: Hashable, Sendable {
    struct Train: Hashable, Sendable, Identifiable {
        var id: String
        /// When it leaves: the live estimate where there is one.
        var expected: Date
        /// The timetable's time, on boards that have one.
        var scheduled: Date?
        var cancelled: Bool
        /// As the platform's board says it: "Hainault via Newbury Park", "Shenfield".
        var destination: String
        /// TfL's id for where it ends, when it says.
        var destinationID: String?
        /// TfL's own: "Eastbound - Platform 3", "Platform B".
        var platformName: String
        /// Where it is now: "At Leyton", "Between Mile End and Stratford". The Tube's only.
        var location: String?
        /// Whether it calls where you get off; nil when that can't be told.
        var callsThere: Bool?

        /// Minutes behind the timetable, when it's at least one.
        var late: Int? {
            guard let scheduled, !cancelled else { return nil }
            let minutes = Int((expected.timeIntervalSince(scheduled) / 60).rounded())
            return minutes >= 1 ? minutes : nil
        }

        /// "3", "B".
        var platform: String? { TrainBoardProvider.platform(platformName) }

        /// "Eastbound", "Outer Rail": the half before the platform, when TfL gives one.
        var direction: String? {
            let parts = platformName.components(separatedBy: " - ")
            return parts.count > 1 ? parts[0].trimmingCharacters(in: .whitespaces) : nil
        }
    }

    var trains: [Train]
    var updated: Date
    var hasRoute: Bool

    /// The trains that go where you get off, soonest first. One TfL doesn't say the end of counts
    /// when it's on a platform the others going your way use.
    var yours: [Train] {
        let platforms = Set(trains.filter { $0.callsThere == true }.map(\.platformName).filter { !$0.isEmpty })
        return trains.filter { $0.callsThere == true || ($0.callsThere == nil && platforms.contains($0.platformName)) }
    }

    func matching(_ destination: String?) -> [Train] {
        guard let wanted = destination?.lowercased() else { return yours }
        return yours.filter {
            let sign = $0.destination.lowercased()
            return sign == wanted || (!wanted.contains(" via ") && sign.hasPrefix(wanted + " via "))
        }
    }

    /// Every train, by platform, as each platform's board shows them; the platform with the soonest
    /// of yours first.
    var platforms: [(name: String, trains: [Train])] {
        var order: [String] = []
        var groups: [String: [Train]] = [:]
        let mine = Set(yours.map(\.platformName))
        for train in trains.sorted(by: { (mine.contains($0.platformName) ? 0 : 1, $0.expected) < (mine.contains($1.platformName) ? 0 : 1, $1.expected) }) {
            if groups[train.platformName] == nil { order.append(train.platformName) }
            groups[train.platformName, default: []].append(train)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }
}

enum TrainBoardProvider {
    /// The trains from `follow`'s station on its line, in the order they leave, the ones gone
    /// more than half a minute ago left out.
    /// `needsRoute`: fail rather than leave every train's way unknown when the line's routes can't
    /// be had, for the Lock Screen, which would otherwise show no trains at all.
    @MainActor
    static func load(_ follow: NextTrainAttributes.Follow, appKey: String?, needsRoute: Bool = false, now: Date = .now) async throws -> TrainBoard {
        async let data = HTTP.data(for: URLRequest(url: url(follow, appKey: appKey)))
        let route: TfLLines.Route? = needsRoute ? try await TfLLines.route(follow.line.id) : try? await TfLLines.route(follow.line.id)
        let trains = try parse(try await data, mode: follow.mode)
        return board(trains, follow: follow, sequences: route?.sequences ?? [], stations: route?.stations.map(\.ids) ?? [], now: now)
    }

    nonisolated static func usesDepartureBoard(_ mode: String) -> Bool { mode == "elizabeth-line" || mode == "overground" }

    nonisolated static func url(_ follow: NextTrainAttributes.Follow, appKey: String?) -> URL {
        // A station's ids, the one on the line's routes first ("910GPADTLL|910GPADTON").
        let stop = follow.from.id.split(separator: "|").first.map(String.init) ?? follow.from.id
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        let line = follow.line.id.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let at = stop.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        var components = URLComponents(string: usesDepartureBoard(follow.mode)
            ? "https://api.tfl.gov.uk/StopPoint/\(at)/ArrivalDepartures"
            : "https://api.tfl.gov.uk/Line/\(line)/Arrivals/\(at)")!
        var items: [URLQueryItem] = usesDepartureBoard(follow.mode) ? [URLQueryItem(name: "lineIds", value: follow.line.id)] : []
        if let appKey, !appKey.isEmpty { items.append(URLQueryItem(name: "app_key", value: appKey)) }
        components.queryItems = items.isEmpty ? nil : items
        return components.url!
    }

    nonisolated static func parse(_ data: Data, mode: String) throws -> [TrainBoard.Train] {
        usesDepartureBoard(mode) ? try parseDepartures(data) : try parseArrivals(data)
    }

    /// Line/{id}/Arrivals: when each is expected and where it is, nothing about the timetable.
    nonisolated static func parseArrivals(_ data: Data) throws -> [TrainBoard.Train] {
        struct Arrival: Decodable {
            var id: String?
            var vehicleId: String?
            var expectedArrival: String?
            var destinationName: String?
            var destinationNaptanId: String?
            var towards: String?
            var platformName: String?
            var currentLocation: String?
        }
        return try HTTP.decode([Arrival].self, from: data).enumerated().compactMap { index, a in
            guard let expected = date(a.expectedArrival) else { return nil }
            let location = a.currentLocation?.trimmingCharacters(in: .whitespaces)
            return TrainBoard.Train(
                id: a.id ?? a.vehicleId ?? "\(index)", expected: expected, scheduled: nil, cancelled: false,
                destination: place(a.towards) ?? place(a.destinationName) ?? "Check front of train",
                destinationID: a.destinationNaptanId.flatMap { $0.isEmpty ? nil : $0 }, platformName: a.platformName ?? "",
                location: location?.isEmpty == false ? location : nil)
        }
    }

    /// StopPoint/{id}/ArrivalDepartures: the timetable, the estimate and whether it runs. Trains
    /// that end here have no departure and are left out.
    nonisolated static func parseDepartures(_ data: Data) throws -> [TrainBoard.Train] {
        struct Departure: Decodable {
            var scheduledTimeOfDeparture: String?
            var estimatedTimeOfDeparture: String?
            var departureStatus: String?
            var destinationName: String?
            var destinationNaptanId: String?
            var platformName: String?
        }
        return try HTTP.decode([Departure].self, from: data).compactMap { d in
            guard let scheduled = date(d.scheduledTimeOfDeparture) else { return nil }
            let cancelled = d.departureStatus == "Cancelled"
            let expected = cancelled ? scheduled : date(d.estimatedTimeOfDeparture) ?? scheduled
            return TrainBoard.Train(
                id: "\(d.destinationNaptanId ?? "")@\(scheduled.timeIntervalSince1970)", expected: expected, scheduled: scheduled, cancelled: cancelled,
                destination: place(d.destinationName) ?? "Check front of train",
                destinationID: d.destinationNaptanId.flatMap { $0.isEmpty ? nil : $0 }, platformName: d.platformName ?? "", location: nil)
        }
    }

    /// The board: soonest first, the ones gone left out, each marked with whether it calls where
    /// you get off by the line's routes (`sequences`, station ids in order; `stations`, each
    /// station's ids, since one station can have several).
    nonisolated static func board(_ trains: [TrainBoard.Train], follow: NextTrainAttributes.Follow, sequences: [[String]], stations: [[String]],
                                  now: Date) -> TrainBoard {
        let ids = { (id: String) -> Set<String> in
            let given = Set(id.split(separator: "|").map(String.init))
            return stations.first { !given.isDisjoint(with: $0) }.map(Set.init) ?? given
        }
        let from = ids(follow.from.id), to = ids(follow.to.id)
        let hasRoute = sequences.contains { $0.contains(where: from.contains) && $0.contains(where: to.contains) }
        var kept: [TrainBoard.Train] = []
        for var train in trains.sorted(by: { $0.expected < $1.expected }) where train.expected > now.addingTimeInterval(-30) {
            // Predictions sometimes list one train twice, under two vehicle ids.
            if kept.contains(where: { $0.destinationID == train.destinationID && $0.platformName == train.platformName
                && $0.scheduled == train.scheduled && abs($0.expected.timeIntervalSince(train.expected)) < 30 }) { continue }
            train.callsThere = train.destinationID.flatMap { callsAt(sequences, from: from, to: to, end: ids($0)) }
            kept.append(train)
        }
        return TrainBoard(trains: kept, updated: now, hasRoute: hasRoute)
    }

    /// Whether a train from `from` that ends at `end` calls at `to` on the way, on any of the
    /// line's routes. Nil when where it ends isn't on them.
    nonisolated static func callsAt(_ sequences: [[String]], from: Set<String>, to: Set<String>, end: Set<String>) -> Bool? {
        guard sequences.contains(where: { $0.contains(where: end.contains) }) else { return nil }
        return sequences.contains { route in
            guard let i = route.firstIndex(where: from.contains), let j = route.firstIndex(where: to.contains),
                  let k = route.firstIndex(where: end.contains), i != j else { return false }
            return i < j ? j <= k : j >= k
        }
    }

    /// What the Live Activity shows of a board: your next four, with the trouble it had before.
    nonisolated static func state(_ board: TrainBoard, keeping before: NextTrainAttributes.ContentState?, destination: String? = nil) -> NextTrainAttributes.ContentState {
        let trains = board.matching(destination).prefix(4).map { train in
            NextTrainAttributes.ContentState.Train(at: train.expected.timeIntervalSince1970.rounded(), cancelled: train.cancelled, late: train.late,
                                                   to: train.destination, platform: train.platform)
        }
        return .init(trains: Array(trains), notice: before?.notice, trouble: before?.trouble, updated: board.updated.timeIntervalSince1970, live: true)
    }

    /// "Heathrow Terminal 4 Rail Station" → "Heathrow Terminal 4"; "Abbey Wood (London)" → "Abbey Wood".
    nonisolated static func place(_ name: String?) -> String? {
        guard var name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        name = name.replacingOccurrences(of: #"\s+(Underground|Rail|DLR|Tram|Overground)?\s*Station$"#, with: "", options: [.regularExpression, .caseInsensitive])
        name = name.replacingOccurrences(of: #"\s*\(London\)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        guard !name.isEmpty, name.range(of: "check front of train", options: .caseInsensitive) == nil else { return nil }
        return name
    }

    /// "Outer Rail - Platform 1" → "1"; "Platform B" → "B"; nothing for one TfL doesn't know yet.
    nonisolated static func platform(_ name: String?) -> String? {
        guard let name, let match = name.firstMatch(of: /(?i)platform\s+([A-Za-z0-9]{1,3})\b/) else { return nil }
        let value = String(match.1).uppercased()
        return value.hasPrefix("TB") || value.hasPrefix("UN") ? nil : value
    }

    nonisolated static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty, !text.hasPrefix("0001") else { return nil }
        let zoned = text.range(of: #"([zZ]|[+-]\d\d:?\d\d)$"#, options: .regularExpression) != nil ? text : text + "Z"
        if let date = try? Date(zoned, strategy: .iso8601) { return date }
        return try? Date(zoned, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    // MARK: The line's status

    /// TfL's word on the line now, when it isn't good service: "Severe delays", and why.
    struct Status: Hashable, Sendable {
        var summary: String
        var reason: String?
        /// 10 is good service; lower is worse.
        var severity: Int
    }

    @MainActor
    static func status(_ lineId: String, appKey: String?) async -> Status? {
        var components = URLComponents(string: "https://api.tfl.gov.uk/Line/\(lineId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) ?? "")/Status")!
        if let appKey, !appKey.isEmpty { components.queryItems = [URLQueryItem(name: "app_key", value: appKey)] }
        guard let url = components.url, let data = try? await HTTP.data(for: URLRequest(url: url)) else { return nil }
        return parseStatus(data)
    }

    nonisolated static func parseStatus(_ data: Data) -> Status? {
        struct Line: Decodable { var lineStatuses: [Entry]? }
        struct Entry: Decodable { var statusSeverity: Int?; var statusSeverityDescription: String?; var reason: String? }
        guard let lines = try? JSONDecoder().decode([Line].self, from: data) else { return nil }
        let worst = lines.flatMap { $0.lineStatuses ?? [] }.min { ($0.statusSeverity ?? 10) < ($1.statusSeverity ?? 10) }
        guard let worst, let severity = worst.statusSeverity, severity < 10, let summary = worst.statusSeverityDescription else { return nil }
        return Status(summary: summary, reason: worst.reason?.trimmingCharacters(in: .whitespacesAndNewlines), severity: severity)
    }
}
