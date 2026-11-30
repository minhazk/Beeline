import CoreLocation
import Foundation
import Observation
import os
import UIKit

/// Saved lines set to show their next trains when you get to the station (`startsAtStation`):
/// Beeline watches the stations you board at with iOS's region monitoring, which works with
/// Beeline closed, and on getting to one during one of that line's times asks the alerts server to
/// start the Live Activity (one woken in the background can't start it itself). Only those
/// stations are watched, and only "you're at the station" goes to the server, never where you are.
/// Needs Location set to Always.
@MainActor @Observable
final class StationWatch: NSObject, CLLocationManagerDelegate {
    static let shared = StationWatch()
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Beeline", category: "station-watch")

    /// How near a station's middle counts as there: big stations sprawl over a few hundred metres,
    /// and a fix by the entrance is rough.
    nonisolated static let radius: CLLocationDistance = 200
    /// iOS watches at most 20 places for an app.
    nonisolated static let most = 20

    private(set) var authorization: CLAuthorizationStatus
    /// Whether "Always" has been asked for once: iOS asks only once, then it's Settings.
    private(set) var askedAlways: Bool
    var canWatch: Bool { authorization == .authorizedAlways }

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var monitor: CLMonitor?
    @ObservationIgnored private var listening = false
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private let defaults = UserDefaults.standard

    private static let coordinatesKey = "stationWatch.coordinates", askedKey = "stationWatch.askedAlways", onKey = "stationWatch.on"

    override init() {
        authorization = manager.authorizationStatus
        askedAlways = UserDefaults.standard.bool(forKey: Self.askedKey)
        super.init()
        manager.delegate = self
    }

    // MARK: Permission

    /// Asks for Location "Always", or opens Settings when iOS won't ask again.
    func requestAlways() {
        if askedAlways || authorization == .denied || authorization == .restricted {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            return
        }
        askedAlways = true
        defaults.set(true, forKey: Self.askedKey)
        manager.requestAlwaysAuthorization()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            guard status != self.authorization else { return }
            self.authorization = status
            self.update()
        }
    }

    // MARK: Watching

    /// At launch, in the background too: iOS wakes Beeline for a watched station, and the monitor
    /// has to be opened again, under the same name, to hear why.
    func resume() {
        guard defaults.bool(forKey: Self.onKey) || AlertStore.shared.alerts.contains(where: \.startsWhenThere) else { return }
        update()
    }

    /// The watched stations follow the saved lines: called whenever they change.
    func update() {
        updating?.cancel()
        updating = Task {
            let wanted = Self.stations(for: AlertStore.shared.alerts)
            if wanted.isEmpty && !defaults.bool(forKey: Self.onKey) && monitor == nil { return }
            let monitor = await openMonitor()
            var places: [String: Coordinate] = [:]
            for id in wanted {
                if let coordinate = await coordinate(of: id) { places[id] = coordinate }
            }
            guard !Task.isCancelled else { return }
            for id in await monitor.identifiers where places[id] == nil {
                await monitor.remove(id)
            }
            let watched = Set(await monitor.identifiers)
            for (id, place) in places where !watched.contains(id) {
                let condition = CLMonitor.CircularGeographicCondition(center: place.clLocation, radius: Self.radius)
                await monitor.add(condition, identifier: id, assuming: .unsatisfied)
            }
            defaults.set(!places.isEmpty, forKey: Self.onKey)
            Self.log.notice("Watching \(places.count, privacy: .public) stations")
        }
    }

    private func openMonitor() async -> CLMonitor {
        if let monitor { return monitor }
        let opened = await CLMonitor("BeelineStations")
        monitor = opened
        if !listening {
            listening = true
            Task {
                do {
                    for try await event in await opened.events where event.state == .satisfied {
                        await arrived(at: event.identifier)
                    }
                } catch {
                    Self.log.error("Station watch stopped: \(String(describing: error), privacy: .public)")
                }
                listening = false
            }
        }
        return opened
    }

    /// Got to a watched station: each saved line boarding there during one of its times now shows
    /// its trains (the server makes sure it's once a time).
    private func arrived(at station: String) async {
        let due = Self.due(AlertStore.shared.alerts, at: station, now: .now)
        guard !due.isEmpty else { return }
        let background = UIApplication.shared.beginBackgroundTask(withName: "Next trains at the station")
        defer { UIApplication.shared.endBackgroundTask(background) }
        for (alert, way) in due {
            let answer = await AlertStore.shared.startNextTrains(for: alert.id, way: way, anyTime: false)
            Self.log.notice("At \(station, privacy: .public): \(String(describing: answer), privacy: .public)")
        }
    }

    // MARK: Which stations

    /// The stations to watch: where each saved line set to start there boards at each of its times,
    /// by TfL's first id for it, at most 20.
    nonisolated static func stations(for alerts: [RouteAlert]) -> [String] {
        var ids: [String] = []
        for alert in alerts where alert.startsWhenThere {
            for window in alert.windows {
                if let id = alert.boardingStation(for: window).map(key), !ids.contains(id) { ids.append(id) }
            }
        }
        return Array(ids.prefix(most))
    }

    /// The saved lines to show on getting to `station` at `now`, and which way each is going then.
    nonisolated static func due(_ alerts: [RouteAlert], at station: String, now: Date, calendar: Calendar = .current) -> [(RouteAlert, RouteAlert.Direction)] {
        alerts.filter(\.startsWhenThere).compactMap { alert in
            alert.activeWindows(at: now, calendar: calendar)
                .first { alert.boardingStation(for: $0).map(key) == station }
                .map { (alert, alert.way(of: $0)) }
        }
    }

    /// TfL's first id for a station: "910GLIVSTLL|910GLIVST" → "910GLIVSTLL".
    nonisolated static func key(_ station: RouteAlert.Station) -> String {
        station.id.split(separator: "|").first.map(String.init) ?? station.id
    }

    /// Where a station is, from TfL once and kept.
    private func coordinate(of id: String) async -> Coordinate? {
        var known = defaults.dictionary(forKey: Self.coordinatesKey) as? [String: [Double]] ?? [:]
        if let pair = known[id], pair.count == 2 { return Coordinate(latitude: pair[0], longitude: pair[1]) }
        guard var components = URLComponents(string: "https://api.tfl.gov.uk/StopPoint/\(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")") else { return nil }
        if let key = AppSettings.sharedTfLKey { components.queryItems = [URLQueryItem(name: "app_key", value: key)] }
        guard let url = components.url, let data = try? await HTTP.data(for: URLRequest(url: url)),
              let place = Self.parsePlace(data) else { return nil }
        known[id] = [place.latitude, place.longitude]
        defaults.set(known, forKey: Self.coordinatesKey)
        return place
    }

    nonisolated static func parsePlace(_ data: Data) -> Coordinate? {
        struct StopPoint: Decodable { var lat: Double?; var lon: Double? }
        guard let stop = try? JSONDecoder().decode(StopPoint.self, from: data), let lat = stop.lat, let lon = stop.lon else { return nil }
        return Coordinate.checked(latitude: lat, longitude: lon)
    }
}
