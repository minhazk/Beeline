import Foundation
import Testing
@testable import Beeline

/// Saved lines that show their next trains when you get to the station: which stations are
/// watched, and what getting to one starts.
@MainActor
struct StationWatchTests {
    /// Stratford ⇄ Paddington on the Elizabeth line: out in the morning, back in the evening.
    static func commute(startsAtStation: Bool? = true) -> RouteAlert {
        var alert = RouteAlert(segments: [RouteAlert.Segment(line: .init(id: "elizabeth", name: "Elizabeth line"), mode: "elizabeth-line",
                                                             from: .init(id: "910GSTFD|910GSTFDLL", name: "Stratford"),
                                                             to: .init(id: "910GPADTLL", name: "Paddington"))])
        alert.id = "commute"
        alert.windows = [RouteAlert.TimeWindow(start: 8 * 60 + 55, end: 10 * 60, direction: .out),
                         RouteAlert.TimeWindow(start: 17 * 60 + 30, end: 19 * 60, direction: .back)]
        alert.liveActivity = true
        alert.startsAtStation = startsAtStation
        return alert
    }

    static var london: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }

    /// Monday 30 November 2026 at `hour`:`minute`, London time.
    static func monday(_ hour: Int, _ minute: Int) -> Date {
        london.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: hour, minute: minute))!
    }

    @Test func watchesWhereEachTimeBoards() {
        let alert = Self.commute()
        #expect(alert.boardingStation(for: alert.windows[0])?.name == "Stratford")
        #expect(alert.boardingStation(for: alert.windows[1])?.name == "Paddington", "coming back boards at the other end")
        #expect(StationWatch.stations(for: [alert]) == ["910GSTFD", "910GPADTLL"], "by TfL's first id")
        #expect(StationWatch.stations(for: [Self.commute(startsAtStation: nil)]).isEmpty, "one that comes on at its times watches nothing")
        var off = alert
        off.liveActivity = nil
        #expect(StationWatch.stations(for: [off]).isEmpty, "nor one with the Lock Screen off")
    }

    @Test func overnightTimesCountFromTheDayTheyBegan() {
        var alert = Self.commute()
        alert.windows = [RouteAlert.TimeWindow(start: 23 * 60, end: 60)]
        alert.days = [5]
        let friday = Self.london.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 23, minute: 30))!
        let saturday = Self.london.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 0, minute: 30))!
        #expect(alert.activeWindows(at: friday, calendar: Self.london).count == 1)
        #expect(alert.activeWindows(at: saturday, calendar: Self.london).count == 1)
        #expect(alert.activeWindows(at: saturday.addingTimeInterval(3600), calendar: Self.london).isEmpty)
    }

    /// Mornings at the time, evenings at the station: each time says its own.
    @Test func eachTimeChoosesHowItComesOn() throws {
        var alert = Self.commute(startsAtStation: nil)
        #expect(alert.windows.map(alert.lockScreen(of:)) == [.time, .time], "an older alert's line-wide setting")
        alert.setLockScreen(.station, at: 1)
        #expect(alert.windows.map(alert.lockScreen(of:)) == [.time, .station])
        #expect(alert.windows.map(\.lockScreen) == [.time, .station], "every time says its own once one does")
        #expect(alert.startsAtStation == nil && alert.liveActivity == true)
        #expect(StationWatch.stations(for: [alert]) == ["910GPADTLL"], "only the evening's station is watched")
        alert.setLockScreen(.off, at: 0)
        alert.setLockScreen(.off, at: 1)
        #expect(alert.liveActivity == nil, "all off is off")
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RouteAlert.Wire(alert: Self.commute(startsAtStation: nil)))) as? NSDictionary
        #expect((sent?["windows"] as? [NSDictionary])?.first?["lockScreen"] == nil, "a time without its own says nothing")
        let later = try JSONDecoder().decode(RouteAlert.TimeWindow.self, from: Data(#"{"start":60,"end":120,"lockScreen":"sometimes"}"#.utf8))
        #expect(later.lockScreen == .off, "a newer build's word is off")
    }

    @Test func theServerHearsHowItStarts() throws {
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RouteAlert.Wire(alert: Self.commute()))) as? NSDictionary
        #expect(sent?["startsAtStation"] as? Bool == true)
        let atTimes = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RouteAlert.Wire(alert: Self.commute(startsAtStation: nil)))) as? NSDictionary
        #expect(atTimes?["startsAtStation"] == nil, "alerts without it go as before")
    }

    @Test func aStationIsWhereTfLPutsIt() {
        let place = StationWatch.parsePlace(Data(#"{"naptanId":"HUBPAD","commonName":"Paddington","lat":51.516981,"lon":-0.17616}"#.utf8))
        #expect(place == Coordinate(latitude: 51.516981, longitude: -0.17616))
        #expect(StationWatch.parsePlace(Data(#"{"lat":951,"lon":0}"#.utf8)) == nil)
    }
}
