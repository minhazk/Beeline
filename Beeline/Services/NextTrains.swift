import ActivityKit
import Foundation
import Observation
import os

/// Next-train Live Activities: the next few trains from one station on the Lock Screen, started
/// from a line near you, a departure board or a journey, or by the alerts server at a saved line's
/// travel times. One started here at a time (a new one takes the place of the last); each saved
/// line's own beside it, so a commute's two lines can both show.
///
/// The server keeps a saved line's up to date on a broadcast channel of its own while Beeline is
/// closed (worker/src/activities.ts), and one started here, on a TfL line, once it has its push
/// token. Otherwise it shows what Beeline last had, asked again each minute while Beeline is open.
@MainActor @Observable
final class NextTrains {
    static let shared = NextTrains()
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Beeline", category: "next-train")

    /// What's on the Lock Screen now: their keys ("line:…", "leg:…", "alert:…").
    private(set) var showing: Set<String> = []
    /// Why the last start didn't happen, for the button that asked.
    private(set) var problem: String?

    @ObservationIgnored private var watched = Set<String>()
    /// Activities the server has taken on and can push to: the phone leaves those to it.
    @ObservationIgnored private var serverFollows = Set<String>()
    /// Each activity's push token as the server last heard it, so a new one replaces it there.
    @ObservationIgnored private var registeredTokens: [String: String] = [:]
    /// Each activity's minute-by-minute refresh while Beeline is open, by its id.
    @ObservationIgnored private var refreshing: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var resumed = false

    func isShowing(_ key: String) -> Bool { showing.contains(key) }

    /// What to show, and where it came from.
    struct Request: Sendable {
        var key: String
        var line: String
        var mode: LegMode
        var color: RGB?
        var stop: String
        var towards: String?
        /// For the alerts server, when TfL has the line.
        var follow: NextTrainAttributes.Follow?
        /// The departures Beeline has now, soonest first.
        var departures: [Departure]
        /// What to show at first, when Beeline has it already drawn up (TfL's board); else `departures`.
        var state: NextTrainAttributes.ContentState? = nil
        /// Fresh departures, for following without the server.
        var refresh: (@Sendable () async throws -> [Departure])?
        var ends: Date = .now.addingTimeInterval(90 * 60)

        var attributes: NextTrainAttributes {
            NextTrainAttributes(key: key, line: LinePill.shortName(line), symbol: mode.symbol, color: color?.hex, stop: stop,
                                towards: towards, follow: follow, ends: ends.timeIntervalSince1970)
        }
    }

    /// Fresh trains for one, kept with the trouble it showed.
    typealias Refresh = @Sendable (NextTrainAttributes.ContentState?) async throws -> NextTrainAttributes.ContentState

    /// A saved line's, started by the server.
    nonisolated static func isSavedLine(_ key: String) -> Bool { key.hasPrefix("alert:") }

    // MARK: Starting and stopping

    func start(_ request: Request) {
        problem = nil
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            problem = "Live Activities are off for Beeline. Turn them on in Settings."
            Self.log.notice("Next-train Live Activity not started: Live Activities are off")
            return
        }
        // The last one started here makes way; a saved line's stays.
        end { !Self.isSavedLine($0.attributes.key) || $0.attributes.key == request.key }
        let state = request.state ?? Self.state(request.departures, live: false)
        let pushes = request.follow != nil && AlertStore.shared.isConfigured
        do {
            let activity = try Activity.request(attributes: request.attributes,
                                                content: ActivityContent(state: state, staleDate: state.staleDate(after: .now)),
                                                pushType: pushes ? .token : nil)
            showing.insert(request.key)
            watch(activity)
            // Until the server says it has taken it on (or when it can't), the phone keeps it fresh.
            let refresh: Refresh?
            if let fetch = request.refresh {
                refresh = { before in
                    var state = Self.state(try await fetch(), live: false)
                    (state.notice, state.trouble) = (before?.notice, before?.trouble)
                    return state
                }
            } else {
                refresh = Self.refresh(for: request.attributes)
            }
            keepFresh(activity, with: refresh)
            Self.log.notice("Started next-train Live Activity \(activity.id, privacy: .public)")
        } catch {
            problem = "Couldn't show it on the Lock Screen."
            Self.log.error("Next-train Live Activity refused: \(String(describing: error), privacy: .public)")
        }
    }

    /// Takes one off the Lock Screen; the server hears it's gone.
    func stop(_ key: String) {
        end { $0.attributes.key == key }
    }

    private func end(where shouldEnd: (Activity<NextTrainAttributes>) -> Bool) {
        for activity in Activity<NextTrainAttributes>.activities where shouldEnd(activity) {
            refreshing.removeValue(forKey: activity.id)?.cancel()
            showing.remove(activity.attributes.key)
            nonisolated(unsafe) let activity = activity
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: Launch

    /// At launch, in the background too (iOS wakes Beeline when the server starts one): pick up
    /// what's showing, register each new one's push token, and pass the push-to-start token on.
    func resume() {
        guard !resumed else { return }
        resumed = true
        for activity in Activity<NextTrainAttributes>.activities where [.active, .stale].contains(activity.activityState) {
            // Past its time, and nobody ended it (the server couldn't, or never followed it).
            if activity.attributes.ends <= Date.now.timeIntervalSince1970 {
                nonisolated(unsafe) let activity = activity
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
                continue
            }
            showing.insert(activity.attributes.key)
            watch(activity)
            keepFresh(activity, with: Self.refresh(for: activity.attributes), firstLook: .seconds(2))
        }
        Task {
            for await activity in Activity<NextTrainAttributes>.activityUpdates {
                // Started by the server at a saved line's time: an older one for the same line makes way.
                let key = activity.attributes.key
                end { $0.id != activity.id && $0.attributes.key == key }
                showing.insert(key)
                watch(activity)
                keepFresh(activity, with: Self.refresh(for: activity.attributes), firstLook: .seconds(2))
            }
        }
        Task {
            for await token in Activity<NextTrainAttributes>.pushToStartTokenUpdates {
                AlertStore.shared.didGetStartToken(token.hex)
            }
        }
    }

    // MARK: Following one

    private func watch(_ activity: Activity<NextTrainAttributes>) {
        guard watched.insert(activity.id).inserted else { return }
        nonisolated(unsafe) let activity = activity
        let id = activity.id, key = activity.attributes.key, ref = activity.attributes.ref
        // One on the server's channel is the server's to keep up to date from the start.
        if ref != nil { serverFollows.insert(id) }
        Task {
            for await token in activity.pushTokenUpdates {
                await register(activity, token: token.hex)
            }
        }
        Task {
            for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
                watched.remove(id)
                serverFollows.remove(id)
                registeredTokens[id] = nil
                refreshing.removeValue(forKey: id)?.cancel()
                if !Activity<NextTrainAttributes>.activities.contains(where: { $0.id != id && $0.attributes.key == key && $0.activityState == .active }) {
                    showing.remove(key)
                }
                // Dismissed on the phone: the server stops, and takes its channel away.
                if let token = activity.pushToken?.hex ?? ref {
                    _ = try? await AlertStore.shared.sendToServer("DELETE", path: "activities/\(token)")
                }
                break
            }
        }
    }

    /// Hands the server the activity's push token and what it follows; shows its answer at once.
    /// A token that replaces an earlier one has the earlier one forgotten there.
    private func register(_ activity: Activity<NextTrainAttributes>, token: String) async {
        guard let original = activity.attributes.follow else { return }
        let follow = AlertStore.shared.currentFollow(original, for: activity.attributes.key)
        struct Body: Encodable { var environment: String; var follow: NextTrainAttributes.Follow; var ends: Double; var alert: String? }
        struct Reply: Decodable { var state: NextTrainAttributes.ContentState?; var pushes: Bool? }
        let id = activity.id
        do {
            let body = try JSONEncoder().encode(Body(environment: AlertStore.environment, follow: follow, ends: activity.attributes.ends,
                alert: activity.attributes.key.hasPrefix("alert:") ? String(activity.attributes.key.dropFirst(6)) : nil))
            guard let data = try await AlertStore.shared.sendToServer("PUT", path: "activities/\(token)", body: body) else { return }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let old = registeredTokens[id], old != token {
                _ = try? await AlertStore.shared.sendToServer("DELETE", path: "activities/\(old)")
            }
            registeredTokens[id] = token
            // A server without its push key takes the activity but can't show anything on it.
            if reply.pushes != false { serverFollows.insert(id) } else { serverFollows.remove(id) }
            guard let state = reply.state else { return }
            await publish(state, to: activity)
        } catch {
            serverFollows.remove(id)
            Self.log.error("Next-train registration failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Each minute while Beeline is open: ends it once its time is up, and, unless the server has
    /// taken it on, shows fresh trains (`refresh`, when there's a way to ask). One found at launch
    /// is looked at straight away, so opening Beeline puts right one that has been showing old times.
    private func keepFresh(_ activity: Activity<NextTrainAttributes>, with refresh: Refresh?, firstLook: Duration = .seconds(60)) {
        nonisolated(unsafe) let activity = activity
        let id = activity.id, ends = Date(timeIntervalSince1970: activity.attributes.ends)
        refreshing[id]?.cancel()
        refreshing[id] = Task {
            var wait = firstLook
            while !Task.isCancelled {
                do { try await Task.sleep(for: min(wait, .seconds(max(1, ends.timeIntervalSinceNow)))) } catch { return }
                wait = .seconds(60)
                if Date.now >= ends {
                    await activity.end(nil, dismissalPolicy: .immediate)
                    return
                }
                let before = activity.content.state
                // The server's own up to date; the phone steps in when it has heard nothing for two minutes.
                let quiet = Date.now.timeIntervalSince1970 - before.updated >= NextTrainAttributes.ContentState.predictionLifetime
                guard let refresh, !serverFollows.contains(id) || quiet, let state = try? await refresh(before), !Task.isCancelled else { continue }
                await publish(state, to: activity)
            }
        }
    }

    /// Reuse the station board's fetch for an activity following the same ride and destination.
    func updateFromBoard(_ board: TrainBoard, link: TrainBoardLink, destination: String?) async {
        guard board.hasRoute else { return }
        for activity in Activity<NextTrainAttributes>.activities {
            let attributes = activity.attributes
            guard let current = attributes.boardLink,
                  current.id == link.id, current.follow.mode == link.follow.mode, current.alertID == link.alertID,
                  AlertStore.shared.currentFollow(current.follow, for: attributes.key).destination == destination else { continue }
            let state = TrainBoardProvider.state(board, keeping: activity.content.state, destination: destination)
            await publish(state, to: activity)
        }
    }

    private func publish(_ state: NextTrainAttributes.ContentState, to activity: Activity<NextTrainAttributes>) async {
        guard state.updated > activity.content.state.updated else { return }
        nonisolated(unsafe) let activity = activity
        await activity.update(ActivityContent(state: state, staleDate: state.staleDate(after: .now)),
                              timestamp: Date(timeIntervalSince1970: state.updated))
    }

    /// Fresh trains from TfL for one it can follow, for when nothing else keeps it up to date.
    nonisolated static func refresh(for attributes: NextTrainAttributes) -> Refresh? {
        guard let follow = attributes.follow else { return nil }
        return { before in
            let key = await AppSettings.sharedTfLKey
            let board = try await TrainBoardProvider.load(follow, appKey: key, needsRoute: true)
            let destination = await AlertStore.shared.currentFollow(follow, for: attributes.key).destination
            return TrainBoardProvider.state(board, keeping: before, destination: destination)
        }
    }

    nonisolated static func state(_ departures: [Departure], live: Bool, now: Date = .now) -> NextTrainAttributes.ContentState {
        let trains = departures
            .filter { $0.expected > now.addingTimeInterval(-15) }
            .sorted { $0.expected < $1.expected }
            .prefix(4)
            .map { departure in
                NextTrainAttributes.ContentState.Train(
                    at: (departure.isCancelled ? departure.scheduled : departure.expected).timeIntervalSince1970,
                    cancelled: departure.isCancelled,
                    late: departure.isLate && !departure.isCancelled ? Int((departure.delay / 60).rounded()) : nil,
                    to: departure.headsign.isEmpty ? nil : TrainBoardProvider.place(departure.headsign),
                    platform: departure.platform.flatMap { TrainBoardProvider.platform($0) ?? ($0.count <= 3 ? $0.uppercased() : nil) })
            }
        return .init(trains: Array(trains), updated: now.timeIntervalSince1970, live: live || departures.contains { $0.isRealtime })
    }
}

// MARK: What to follow

extension NextTrains {
    /// Trains, the DLR and trams: what TfL and the timetables give next departures for by station.
    nonisolated static func follows(_ mode: LegMode) -> Bool {
        [.tube, .rail, .overground, .elizabeth, .dlr, .tram].contains(mode)
    }

    nonisolated static func key(for line: NearbyLine) -> String { "line:\(line.id)@\(line.stopName)" }
    nonisolated static func key(for leg: Leg) -> String { "leg:\(leg.line ?? leg.mode.rawValue)|\(leg.fromName)|\(leg.toName)" }

    /// A line near you: the trains with its headsign, from its nearest stop.
    static func request(for line: NearbyLine) async -> Request {
        let leg = Leg(mode: line.mode, line: line.line, lineColor: line.lineColor, headsign: line.headsign, fromName: line.stopName,
                      toName: line.headsign, departure: line.departures.first?.expected ?? .now, arrival: .now, path: [line.stopCoordinate])
        let id = line.id, at = line.stopCoordinate
        return Request(
            key: key(for: line), line: line.line, mode: line.mode, color: line.lineColor, stop: line.stopName,
            towards: line.headsign.isEmpty ? nil : line.headsign,
            follow: await follow(leg),
            departures: line.departures,
            refresh: { try await DepartureProvider().nearby(at).first { $0.id == id }?.departures ?? [] })
    }

    /// A ride on a journey or its board: the trains from where it boards that stop where it gets off.
    static func request(for leg: Leg, board: DepartureBoard?) async -> Request {
        let line = leg.line ?? leg.mode.label
        let sameLine: @Sendable (Departure) -> Bool = { leg.line == nil || Journey.normalise($0.line) == Journey.normalise(line) }
        let departures = board?.departures.filter(sameLine) ?? []
        return Request(
            key: key(for: leg), line: line, mode: leg.mode, color: leg.lineColor,
            stop: board?.stopName ?? leg.fromName, towards: leg.toName.isEmpty ? nil : leg.toName,
            follow: await follow(leg),
            departures: departures,
            refresh: { try await DepartureProvider().board(for: leg).departures.filter(sameLine) },
            ends: max(.now.addingTimeInterval(90 * 60), leg.departure.addingTimeInterval(30 * 60)))
    }

    /// A saved line from where it boards at `window` (going out unless the time comes back), with
    /// TfL's trains there now; nil for a line TfL has no live times for. For Shortcuts without the
    /// alerts server.
    static func request(for alert: RouteAlert, window: RouteAlert.TimeWindow, ends: Date) async -> Request? {
        let back = alert.way(of: window) == .back
        guard let segment = back ? alert.segments.last : alert.segments.first, let follow = segment.trainFollow(back: back) else { return nil }
        let state = try? await TrainBoardProvider.state(TrainBoardProvider.load(follow, appKey: AppSettings.sharedTfLKey, needsRoute: true), keeping: nil, destination: follow.destination)
        return Request(key: "alert:\(alert.id)", line: segment.line.name, mode: segment.legMode, color: segment.color, stop: follow.from.name,
                       towards: follow.to.name, follow: follow, departures: [], state: state, refresh: nil, ends: ends)
    }

    /// TfL's line and stations for a ride, so the server can follow it; nil for lines TfL has no
    /// live times for (National Rail, buses) or stations it can't place.
    static func follow(_ leg: Leg) async -> NextTrainAttributes.Follow? {
        guard let lines = try? await TfLLines.lines(), let line = TfLLines.line(for: leg, in: lines),
              ["tube", "dlr", "elizabeth-line", "overground", "tram"].contains(line.mode),
              let route = try? await TfLLines.route(line.id),
              let from = route.station(named: leg.fromName), let to = route.station(named: leg.toName), from != to else { return nil }
        return .init(line: .init(id: line.id, name: line.name), mode: line.mode,
                     from: .init(id: from.id, name: from.name), to: .init(id: to.id, name: to.name))
    }
}

extension Data {
    /// A push token as APNs and the server spell it.
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
