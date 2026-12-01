import ActivityKit
import Foundation

/// The next few trains from one station, on the Lock Screen and in the Dynamic Island: where each
/// is going, from which platform, and in how long, as the station's board says it. Started from a
/// line near you, a departure board, a journey, or by the alerts server at a saved line's travel
/// times; kept up to date by that server's pushes (worker/src/activities.ts), which write this
/// same JSON: `BeelineTests/Fixtures/next-train-contract.json`. So times are seconds since 1970,
/// not `Date`s. A tap opens the station's whole board in Beeline (`boardURL`). Compiled into both
/// the app and the widget extension.
struct NextTrainAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        static let predictionLifetime: TimeInterval = 2 * 60

        /// Soonest first. The Lock Screen shows the first three still to leave.
        var trains: [Train]
        /// Trouble on the way, in a few words: "Severe delays".
        var notice: String?
        /// That trouble drawn: where on your ride it is, and why. Only the server says it; without
        /// it the notice shows as a line under the trains.
        var trouble: Trouble?
        /// When these times were worked out, seconds since 1970.
        var updated: Double
        /// Live estimates (TfL's), rather than the timetable.
        var live: Bool

        struct Train: Codable, Hashable {
            /// When it leaves, seconds since 1970.
            var at: Double
            var cancelled: Bool
            /// Minutes behind the timetable, when it's at least one.
            var late: Int?
            /// Where it's going, as the station's board says it: "Hainault via Newbury Park".
            var to: String?
            /// Which platform: "2", "B".
            var platform: String?

            var date: Date { Date(timeIntervalSince1970: at) }

            /// "Due", "1 min", "6 min", as a platform's board counts down.
            func minutes(at now: Date) -> String {
                let minutes = Int(date.timeIntervalSince(now) / 60)
                return minutes < 1 ? "Due" : "\(minutes) min"
            }
        }

        struct Trouble: Codable, Hashable {
            /// "minor", "delays" or "closed", as the alerts server grades it.
            var severity: String
            /// The ends of the stretch TfL names: "Leytonstone", "Hainault".
            var from: String?
            var to: String?
            /// "Signal failure at Leytonstone".
            var cause: String?
            /// Where it is on your ride, as shares of the way from where you board to where you get
            /// off: [0.4, 1] is the last three fifths. Nil is the whole ride.
            var span: [Double]?

            /// The part of the ride it covers, in order and within the ride; the whole of it when
            /// the server didn't say, or said something that isn't a stretch.
            var stretch: ClosedRange<Double> {
                guard let span, span.count == 2, span.allSatisfy({ $0.isFinite }) else { return 0...1 }
                let a = min(max(min(span[0], span[1]), 0), 1), b = min(max(max(span[0], span[1]), 0), 1)
                return a...b
            }

            /// For where there's room for one word: "Severe", "Minor", "Closed", "Delays".
            func word(for notice: String?) -> String {
                let said = notice?.lowercased() ?? ""
                if said.contains("severe") { return "Severe" }
                if said.contains("minor") || severity == "minor" { return "Minor" }
                return severity == "closed" ? "Closed" : "Delays"
            }
        }

        /// The trouble in one line: "Severe delays · Leytonstone – Hainault · Train cancellations".
        var troubleLine: String? {
            guard let notice else { return nil }
            var parts = [notice]
            if let from = trouble?.from, let to = trouble?.to { parts.append("\(from) – \(to)") }
            if let cause = trouble?.cause { parts.append(cause) }
            return parts.joined(separator: " · ")
        }

        /// The trains still to leave at `now` (one leaving this moment counts), soonest first.
        func upcoming(at now: Date, count: Int = 3) -> [Train] {
            Array(trains.filter { $0.at >= now.timeIntervalSince1970 - 15 }.prefix(count))
        }

        func hasOutdatedPredictions(at now: Date) -> Bool {
            live && !trains.isEmpty && now.timeIntervalSince1970 - updated >= Self.predictionLifetime
        }

        /// Let iOS mark the snapshot stale when the first visible train leaves or the live
        /// predictions age out. The alerts server uses the same deadline for its pushes.
        func staleDate(after now: Date) -> Date {
            let departureDeadline = upcoming(at: now, count: 1).first?.date.addingTimeInterval(30) ?? now.addingTimeInterval(600)
            let freshnessDeadline = live && !trains.isEmpty
                ? Date(timeIntervalSince1970: updated + Self.predictionLifetime)
                : now.addingTimeInterval(15 * 60)
            return min(departureDeadline, freshnessDeadline)
        }
    }

    /// What the alerts server follows: TfL's line, and its ids for where you board and get off.
    struct Follow: Codable, Hashable, Sendable {
        struct Line: Codable, Hashable, Sendable { var id: String; var name: String }
        struct Station: Codable, Hashable, Sendable { var id: String; var name: String }
        var line: Line
        /// TfL's mode: tube, dlr, elizabeth-line, overground, tram.
        var mode: String
        var from: Station
        var to: Station
        var destination: String?
    }

    /// What started it, so the same thing isn't followed twice: "alert:…", "line:…", "leg:…".
    var key: String
    /// As the line's pill says it: "Central", "Elizabeth", "Mildmay".
    var line: String
    /// SF Symbol for the mode.
    var symbol: String
    /// Hex, so the extension needn't know the app's line colours.
    var color: String?
    /// Where you board: "Redbridge".
    var stop: String
    /// Where you're going, or where the trains are heading: "Liverpool Street".
    var towards: String?
    /// For the server to keep it up to date; nil when only the timetable has it (outside TfL).
    var follow: Follow?
    /// When it goes, seconds since 1970.
    var ends: Double
    /// The server's reference for one it started and keeps up to date on a broadcast channel, so the
    /// app can tell it when it's been dismissed. Nil for one started on the phone.
    var ref: String?

    /// Beeline's board for this station and line (`beeline://trains?…`), which a tap opens. Nil
    /// without TfL's ids for it.
    var boardURL: URL? { boardLink?.url }

    var boardLink: TrainBoardLink? { follow.map {
        TrainBoardLink(follow: $0, line: line, color: color, alertID: key.hasPrefix("alert:") ? String(key.dropFirst(6)) : nil)
    } }
}

/// What the Live Activity's tap asks Beeline to open: one station's trains on one TfL line, and
/// which of them go where you get off. Anything can open a `beeline://` link, so what one says is
/// checked before it's used.
struct TrainBoardLink: Hashable, Sendable, Identifiable {
    var follow: NextTrainAttributes.Follow
    /// As the line's pill says it: "Central".
    var line: String
    /// Hex.
    var color: String?

    var alertID: String?

    var id: String { "\(follow.line.id)|\(follow.from.id)|\(follow.to.id)" }

    static let modes: Set<String> = ["tube", "dlr", "elizabeth-line", "overground", "tram"]

    var url: URL? {
        var components = URLComponents()
        components.scheme = "beeline"
        components.host = "trains"
        components.queryItems = [
            URLQueryItem(name: "line", value: follow.line.id), URLQueryItem(name: "lineName", value: follow.line.name),
            URLQueryItem(name: "pill", value: line), URLQueryItem(name: "mode", value: follow.mode),
            URLQueryItem(name: "from", value: follow.from.id), URLQueryItem(name: "fromName", value: follow.from.name),
            URLQueryItem(name: "to", value: follow.to.id), URLQueryItem(name: "toName", value: follow.to.name),
        ] + (color.map { [URLQueryItem(name: "color", value: $0)] } ?? [])
        if let destination = follow.destination { components.queryItems?.append(.init(name: "destination", value: destination)) }
        if let alertID { components.queryItems?.append(.init(name: "alert", value: alertID)) }
        return components.url
    }

    init(follow: NextTrainAttributes.Follow, line: String, color: String?, alertID: String? = nil) {
        self.alertID = alertID
        (self.follow, self.line, self.color) = (follow, line, color)
    }

    /// A link this app made, or nil.
    init?(url: URL) {
        guard url.scheme == "beeline", url.host == "trains",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let id = /^[A-Za-z0-9-]{1,40}$/, stop = /^[A-Za-z0-9|]{3,80}$/
        func name(_ key: String) -> String? {
            guard let text = value(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 60,
                  !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return text
        }
        guard let line = value("line"), line.wholeMatch(of: id) != nil, let mode = value("mode"), Self.modes.contains(mode),
              let from = value("from"), from.wholeMatch(of: stop) != nil, let to = value("to"), to.wholeMatch(of: stop) != nil,
              let lineName = name("lineName"), let fromName = name("fromName"), let toName = name("toName") else { return nil }
        let color = value("color").flatMap { $0.wholeMatch(of: /^[0-9A-Fa-f]{6}$/) != nil ? $0 : nil }
        self.init(follow: .init(line: .init(id: line, name: lineName), mode: mode, from: .init(id: from, name: fromName), to: .init(id: to, name: toName), destination: name("destination")),
                  line: name("pill") ?? lineName, color: color, alertID: name("alert"))
    }
}
