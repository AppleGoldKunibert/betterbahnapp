import Foundation
import Testing
@testable import BetterBahnKit

/// Finding a leg's stop in a trip, where neighbouring bus stops can lie within `isSamePlace`'s 400 m.
@Suite struct TripStopoverIndexTests {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func stop(_ station: Station, at minutes: Double) -> Stopover {
        let time = TimeInfo(planned: start.addingTimeInterval(minutes * 60), actual: nil)
        return Stopover(station: station, arrival: time, departure: time, arrivalPlatform: nil,
                        departurePlatform: nil, cancelled: false)
    }

    private func trip(_ stops: [Stopover]) -> Trip {
        Trip(id: "trip", line: Line(name: "Bus 200", number: "200", product: .bus, operatorName: nil),
             direction: nil, stopovers: stops, cancelled: false, remarks: [], source: .transitous)
    }

    // Alexanderplatz/Memhardstr. and the next stop, about 300 m away.
    private let alex = station("1", "Berlin-Alexanderplatz Bhf/Memhardstr.", 52.5235, 13.4110, source: .transitous)
    private let marienkirche = station("2", "Spandauer Str./Marienkirche (Berlin)", 52.5215, 13.4080, source: .transitous)

    @Test func exitIsTheStopItselfNotTheNextOneNearby() throws {
        let ride = trip([stop(station("0", "Conrad-Blenkle-Str. (Berlin)", 52.53, 13.45), at: 0),
                         stop(alex, at: 11), stop(marienkirche, at: 14)])
        #expect(alex.isSamePlace(as: marienkirche))
        #expect(ride.stopoverIndex(of: alex, last: true) == 1)
        #expect(ride.stopoverIndex(of: marienkirche) == 2)
    }

    @Test func otherSourceMatchesTheClosestStop() throws {
        // Same stop from another feed: different ID and spelling, a few metres off.
        let other = Station(id: "x", name: "S+U Alexanderplatz/Memhardstraße", coordinate: Coordinate(latitude: 52.5236, longitude: 13.4111),
                            evaNumber: nil, source: .transitous)
        let ride = trip([stop(marienkirche, at: 0), stop(alex, at: 3)])
        #expect(ride.stopoverIndex(of: other) == 1)
    }

    @Test func ringLineTakesFirstOrLastVisit() throws {
        let ride = trip([stop(alex, at: 0), stop(marienkirche, at: 3), stop(alex, at: 60)])
        #expect(ride.stopoverIndex(of: alex) == 0)
        #expect(ride.stopoverIndex(of: alex, last: true) == 2)
    }
}
