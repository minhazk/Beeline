import Foundation
import Testing
@testable import Beeline

/// The next-train Live Activity: the JSON the alerts server pushes (the same contract file its
/// tests read), which trains it shows, and how a departure board becomes one.
@MainActor
struct NextTrainTests {
    struct Contract: Decodable {
        var attributes: NextTrainAttributes
        var state: NextTrainAttributes.ContentState

        enum CodingKeys: String, CodingKey { case attributes, state = "content-state" }
    }

    static func contract() throws -> Contract {
        try JSONDecoder().decode(Contract.self, from: ProviderParsingTests.fixture("next-train-contract"))
    }

    @Test func destinationChoiceRoundTripsAndMatchesBeforeLimiting() throws {
        var follow = try #require(Self.contract().attributes.follow)
        follow.destination = "Hainault via Newbury Park"
        let link = TrainBoardLink(follow: follow, line: "Central", color: nil, alertID: "my-commute")
        #expect(TrainBoardLink(url: try #require(link.url)) == link)
        let names = ["Woodford via Hainault", "Hainault", "Hainault via Newbury Park"]
        let board = TrainBoard(trains: names.map {
            .init(id: $0, expected: .now, cancelled: false, destination: $0, platformName: "3", callsThere: true)
        }, updated: .now, hasRoute: true)
        #expect(board.matching("Hainault").map(\.destination) == Array(names.suffix(2)))
        #expect(TrainBoardProvider.state(board, keeping: nil, destination: follow.destination).trains.map(\.to) == [names[2]])
        #expect(board.matching(nil).count == 3)
    }

    @Test func theServersJSONDecodes() throws {
        let contract = try Self.contract()
        #expect(contract.attributes.key.hasPrefix("alert:"))
        #expect(contract.attributes.line == "Central")
        #expect(contract.attributes.follow?.from.id == "940GZZLURBG")
        #expect(contract.attributes.follow?.mode == "tube")
        #expect(contract.state.trains.count == 3)
        #expect(contract.state.trains[1].late == 2)
        #expect(contract.state.trains[2].cancelled)
        #expect(contract.state.notice == "Severe delays")
        let trouble = try #require(contract.state.trouble)
        #expect(trouble.severity == "delays")
        #expect(trouble.from == "Leytonstone" && trouble.to == "Liverpool Street")
        #expect(trouble.cause == "Signal failure at Leytonstone")
        #expect(trouble.stretch == 0.29...1)
        #expect(contract.state.trains[0].date == Date(timeIntervalSince1970: 1795634274))
        #expect(contract.state.trains.map(\.to) == ["West Ruislip", "Ealing Broadway", "White City"])
        #expect(contract.state.trains[0].platform == "1")
        #expect(contract.attributes.ref?.count == 64, "one on the server's channel says which, for when it's dismissed")
        #expect(contract.state.troubleLine == "Severe delays · Leytonstone – Liverpool Street · Signal failure at Leytonstone")
    }

    /// Older servers send neither where a train goes nor a reference.
    @Test func newFieldsAreOptional() throws {
        let train = try JSONDecoder().decode(NextTrainAttributes.ContentState.Train.self, from: Data(#"{"at":1,"cancelled":false}"#.utf8))
        #expect(train.to == nil && train.platform == nil)
        let now = Date(timeIntervalSince1970: 1000)
        #expect(NextTrainAttributes.ContentState.Train(at: 1020, cancelled: false).minutes(at: now) == "Due")
        #expect(NextTrainAttributes.ContentState.Train(at: 1000 + 6 * 60 + 50, cancelled: false).minutes(at: now) == "6 min")
    }

    /// A tap on the Live Activity opens its station's board; a link from anywhere else is checked first.
    @Test func theTapOpensTheBoard() throws {
        let attributes = try Self.contract().attributes
        let url = try #require(attributes.boardURL)
        #expect(url.scheme == "beeline" && url.host == "trains")
        let link = try #require(TrainBoardLink(url: url))
        #expect(link.follow == attributes.follow)
        #expect(link.line == "Central" && link.color == "E32017")
        func parsed(_ query: String) -> TrainBoardLink? { URL(string: "beeline://trains?\(query)").flatMap(TrainBoardLink.init(url:)) }
        let good = "line=central&lineName=Central%20line&mode=tube&from=940GZZLUSTD&fromName=Stratford&to=940GZZLUGTH&toName=Gants%20Hill"
        #expect(parsed(good)?.line == "Central line", "the line's name when there's no pill")
        #expect(parsed(good.replacingOccurrences(of: "mode=tube", with: "mode=bus")) == nil)
        #expect(parsed(good.replacingOccurrences(of: "from=940GZZLUSTD", with: "from=..%2F..%2Fx")) == nil)
        #expect(parsed(good.replacingOccurrences(of: "toName=Gants%20Hill", with: "toName=")) == nil)
        #expect(parsed(good + "&color=zzzzzz")?.color == nil)
        #expect(URL(string: "beeline://elsewhere?\(good)").flatMap(TrainBoardLink.init(url:)) == nil)
        var local = attributes
        local.follow = nil
        #expect(local.boardURL == nil, "nothing to open for a line TfL has no times for")
    }

    /// The board, as the station's says it: the trains that go where you get off, and every platform.
    @Test func stratfordsBoardKnowsWhichTrainsGoToGantsHill() throws {
        let route = try TfLLines.parseRoute(ProviderParsingTests.fixture("tfl-sequence-central"))
        let trains = try TrainBoardProvider.parseArrivals(ProviderParsingTests.fixture("tfl-arrivals-central"))
        #expect(trains.first?.destination == "West Ruislip")
        #expect(trains.first?.platform == "1" && trains.first?.direction == "Outer Rail")
        #expect(trains.first?.location == "Approaching Gants Hill")
        let now = Date(timeIntervalSince1970: 1_795_634_146)
        let west = NextTrainAttributes.Follow(line: .init(id: "central", name: "Central line"), mode: "tube",
                                              from: .init(id: "940GZZLURBG", name: "Redbridge"), to: .init(id: "940GZZLULVT", name: "Liverpool Street"))
        let board = TrainBoardProvider.board(trains, follow: west, sequences: route.sequences, stations: route.stations.map(\.ids), now: now)
        #expect(board.hasRoute)
        #expect(board.yours.map(\.destination) == ["West Ruislip", "Ealing Broadway"], "not the ones round the Hainault loop")
        #expect(board.trains.contains { $0.destination == "Hainault via Newbury Park" && $0.callsThere == false })
        #expect(board.platforms.first?.name == "Outer Rail - Platform 1", "your platform first")
        let state = TrainBoardProvider.state(board, keeping: .init(trains: [], notice: "Severe delays", updated: 0, live: true))
        #expect(state.trains.map(\.to) == ["West Ruislip", "Ealing Broadway"])
        #expect(state.notice == "Severe delays", "the server's trouble stays")
        #expect(!TrainBoardProvider.board(trains, follow: west, sequences: [], stations: [], now: now).hasRoute)
    }

    @Test func elizabethLineBoardsHaveTheTimetable() throws {
        let trains = try TrainBoardProvider.parseDepartures(ProviderParsingTests.fixture("tfl-departures-elizabeth"))
        #expect(!trains.isEmpty)
        #expect(trains.allSatisfy { $0.scheduled != nil && !$0.destination.hasSuffix("Station") })
        #expect(trains.contains { $0.late != nil })
        #expect(TrainBoardProvider.place("Abbey Wood (London) Rail Station") == "Abbey Wood")
        #expect(TrainBoardProvider.place("Check Front of Train") == nil)
        #expect(TrainBoardProvider.platform("Westbound - Platform Unknown") == nil)
        #expect(TrainBoardProvider.platform("Platform B") == "B")
        #expect(TrainBoardProvider.date("2026-11-25T19:24:00") == Date(timeIntervalSince1970: 1_795_634_640), "TfL's times are UTC when they don't say")
        let status = TrainBoardProvider.parseStatus(Data(#"[{"lineStatuses":[{"statusSeverity":6,"statusSeverityDescription":"Severe Delays","reason":"Central Line: Severe delays due to train cancellations."}]}]"#.utf8))
        #expect(status?.summary == "Severe Delays" && status?.severity == 6)
        #expect(TrainBoardProvider.parseStatus(Data(#"[{"lineStatuses":[{"statusSeverity":10,"statusSeverityDescription":"Good Service"}]}]"#.utf8)) == nil)
    }

    /// An older server says the notice alone; a stretch that isn't one is the whole ride.
    @Test func troubleIsOptionalAndBounded() throws {
        let plain = try JSONDecoder().decode(NextTrainAttributes.ContentState.self, from: Data(#"{"trains":[],"notice":"Severe delays","updated":1,"live":true}"#.utf8))
        #expect(plain.trouble == nil && plain.notice == "Severe delays")
        typealias Trouble = NextTrainAttributes.ContentState.Trouble
        #expect(Trouble(severity: "delays").stretch == 0...1)
        #expect(Trouble(severity: "delays", span: [0.8, 0.2]).stretch == 0.2...0.8)
        #expect(Trouble(severity: "delays", span: [-3, 7]).stretch == 0...1)
        #expect(Trouble(severity: "delays", span: [0.5]).stretch == 0...1)
        #expect(Trouble(severity: "delays", span: [.nan, 1]).stretch == 0...1)
        #expect(Trouble(severity: "delays").word(for: "Severe delays") == "Severe")
        #expect(Trouble(severity: "minor").word(for: "Minor delays") == "Minor")
        #expect(Trouble(severity: "closed").word(for: "Part suspended") == "Closed")
        #expect(Trouble(severity: "delays").word(for: "Reduced service") == "Delays")
    }

    /// What the app sends the server to follow is the follow it decodes.
    @Test func theFollowGoesBackAsItCame() throws {
        let follow = try #require(try Self.contract().attributes.follow)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(follow)) as? NSDictionary
        #expect(sent?["mode"] as? String == "tube")
        #expect((sent?["to"] as? NSDictionary)?["name"] as? String == "Liverpool Street")
    }

    @Test func showsTheTrainsStillToLeave() throws {
        let state = try Self.contract().state
        let first = state.trains[0].date
        #expect(state.upcoming(at: first.addingTimeInterval(-60)).count == 3)
        #expect(state.upcoming(at: first.addingTimeInterval(10)).count == 3, "one leaving this moment still counts")
        #expect(state.upcoming(at: first.addingTimeInterval(60)).map(\.at) == Array(state.trains.dropFirst().map(\.at)))
    }

    @Test func predictionsGoStaleWhenTheFirstVisibleTrainLeavesOrTheSnapshotAgesOut() {
        let now = Date(timeIntervalSince1970: 1000)
        var state = NextTrainAttributes.ContentState(
            trains: [.init(at: 990, cancelled: false), .init(at: 1240, cancelled: false)],
            updated: 1000, live: true)
        #expect(state.staleDate(after: now) == now.addingTimeInterval(20), "the train still showing as Due counts")
        state.trains.removeFirst()
        #expect(state.staleDate(after: now) == now.addingTimeInterval(120))
        #expect(!state.hasOutdatedPredictions(at: now.addingTimeInterval(119)))
        #expect(state.hasOutdatedPredictions(at: now.addingTimeInterval(120)))
        state.live = false
        #expect(state.staleDate(after: now) == now.addingTimeInterval(270), "a timetable can still be valid")
    }

    @Test func aBoardBecomesTheNextTrains() {
        let now = Date(timeIntervalSince1970: 1_795_634_000)
        func departure(_ minutes: Double, late: Double = 0, cancelled: Bool = false, live: Bool = false) -> Departure {
            let scheduled = now.addingTimeInterval(minutes * 60)
            return Departure(id: "\(minutes)", line: "Central", mode: .tube, lineColor: nil, headsign: "Ealing Broadway", stopName: "Redbridge",
                             stopCoordinate: Coordinate(latitude: 51.576, longitude: 0.045), scheduled: scheduled,
                             expected: scheduled.addingTimeInterval(late * 60), isRealtime: live, isCancelled: cancelled)
        }
        let state = NextTrains.state([departure(9, late: 3, live: true), departure(-2), departure(4), departure(6, cancelled: true),
                                      departure(15), departure(20)], live: false, now: now)
        #expect(state.trains.map { ($0.at - now.timeIntervalSince1970) / 60 } == [4, 6, 12, 15])
        #expect(state.trains[1].cancelled)
        #expect(state.trains[2].late == 3)
        #expect(state.trains[0].to == "Ealing Broadway", "where each goes, from the board's headsign")
        #expect(state.live, "a live time among them")
        #expect(state.updated == now.timeIntervalSince1970)
    }

    @Test func savedLinesSayWhetherTheyCanStartOne() throws {
        var alert = RouteAlert(segments: [RouteAlert.Segment(line: .init(id: "central", name: "Central line"), mode: "tube",
                                                             from: .init(id: "940GZZLURBG", name: "Redbridge"),
                                                             to: .init(id: "940GZZLULVT", name: "Liverpool Street"))])
        #expect(alert.canStartLiveActivity)
        alert.segments[0].mode = "national-rail"
        #expect(!alert.canStartLiveActivity)
        alert.segments[0] = RouteAlert.Segment(line: .init(id: "central", name: "Central line"), mode: "tube")
        #expect(!alert.canStartLiveActivity, "a whole line has nowhere to board")

        // The server boards the first stretch going out and the last coming back: a National Rail
        // leg first only counts at a time going back.
        let tube = RouteAlert.Segment(line: .init(id: "central", name: "Central line"), mode: "tube",
                                      from: .init(id: "940GZZLURBG", name: "Redbridge"), to: .init(id: "940GZZLULVT", name: "Liverpool Street"))
        let rail = RouteAlert.Segment(line: .init(id: "c2c", name: "c2c"), mode: "national-rail",
                                      from: .init(id: "910GFENCHRS", name: "Fenchurch Street"), to: .init(id: "910GUPMNSTR", name: "Upminster"))
        var mixed = RouteAlert(segments: [rail, tube])
        mixed.windows = [RouteAlert.TimeWindow(start: 7 * 60, end: 9 * 60)]
        #expect(!mixed.canStartLiveActivity)
        mixed.windows[0].direction = .back
        #expect(mixed.canStartLiveActivity)

        // Sent only when on, so alerts without it go to the server as before.
        alert.liveActivity = true
        let on = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RouteAlert.Wire(alert: alert))) as? NSDictionary
        #expect(on?["liveActivity"] as? Bool == true)
        alert.liveActivity = nil
        let off = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RouteAlert.Wire(alert: alert))) as? NSDictionary
        #expect(off?["liveActivity"] == nil)
    }
}
