import Foundation
import Synchronization
import Testing
@testable import BetterBahnKit

func fixture<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try JSONDecoding.decoder.decode(T.self, from: Data(contentsOf: url))
}

func station(_ id: String, _ name: String, _ lat: Double? = nil, _ lon: Double? = nil, source: DataSource = .bahnDe) -> Station {
    Station(id: id, name: name, coordinate: lat.flatMap { lat in lon.map { Coordinate(latitude: lat, longitude: $0) } },
            evaNumber: source == .bahnDe ? id : nil, source: source)
}

// MARK: - Transitous mapping

@Suite struct TransitousMappingTests {
    @Test func stopTimes() throws {
        let response = try fixture("transitous-stoptimes", as: MStopTimesResponse.self)
        let entries = response.stopTimes.compactMap { $0.toEntry(kind: .departures) }
        #expect(entries.count == 3)
        let first = try #require(entries.first)
        #expect(first.line.name == "RB25 (10574)" || first.line.product == .regional)
        #expect(first.source == .transitous)
    }

    /// Real-world Transitous rows at Berlin Hbf: DELFI names the RE 3 "RE3 (3309)", VBB's own feed
    /// only "RE3" with the run number as trip short name, so trains only VBB had showed no number.
    /// Both are named the DELFI way, and the same run from both feeds is one board row.
    @Test func regionalRunNumberFromVBB() throws {
        func row(_ minute: Int, _ name: String, _ short: String, _ trip: String, live: Bool, to: String) -> String {
            """
            {"place": {"name": "Berlin Hbf", "lat": 52.52, "lon": 13.37,
                       "departure": "2026-10-06T12:\(minute):00Z", "scheduledDeparture": "2026-10-06T12:\(minute):00Z"},
             "mode": "REGIONAL_RAIL", "realTime": \(live), "tripId": "\(trip)", "headsign": "\(to)",
             "routeShortName": "\(name.prefix { $0 != " " })", "displayName": "\(name)", "tripShortName": "\(short)"}
            """
        }
        let json = """
        {"stopTimes": [
            \(row(41, "RE3 (3309)", "003309", "delfi-3309", live: true, to: "Lutherstadt Wittenberg Hbf")),
            \(row(41, "RE3", "03309", "vbb-3309", live: false, to: "Lutherstadt Wittenberg, Hauptbahnhof")),
            \(row(46, "RE8", "62018", "vbb-62018", live: true, to: "Elsterwerda, Bahnhof")),
            \(row(46, "RE8 (62018)", "062018", "delfi-62018", live: true, to: "Elsterwerda, Bahnhof")),
            \(row(52, "RE3", "03351", "vbb-3351", live: true, to: "Lutherstadt Wittenberg Hbf")),
            \(row(53, "RE3", "03353", "vbb-3353", live: false, to: "Lutherstadt Wittenberg Hbf")),
            \(row(54, "MEX18", "", "mex", live: false, to: "Sonstwo"))
        ]}
        """
        let stopTimes = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8)).stopTimes
        let entries = stopTimes.compactMap { $0.toEntry(kind: .departures) }
        #expect(entries[1].line.name == "RE3 (3309)")
        #expect(entries[1].line.number == "3309" && entries[1].line.tripNumber == "3309")
        #expect(entries[4].line.name == "RE3 (3351)")
        #expect(entries[6].line.name == "MEX18")

        let board = TransitousProvider.deduplicated(entries)
        #expect(board.map(\.tripId) == ["delfi-3309", "vbb-62018", "vbb-3351", "vbb-3353", "mex"])
        #expect(board.map(\.line.name) == ["RE3 (3309)", "RE8 (62018)", "RE3 (3351)", "RE3 (3353)", "MEX18"])
    }

    /// Real-world response shape for the S-Bahn at Berlin Gesundbrunnen: VBB's feed leaves `track`
    /// and `scheduledTrack` both null and only encodes the platform as free text in `description`
    /// ("S-Bahnsteig Gleis 4"), unlike its U-Bahn feed which populates `track` directly - this is why
    /// U8 departures showed a platform there but every S-Bahn one showed none at all.
    @Test func stopTimesFallsBackToPlatformFromDescriptionWhenTrackIsMissing() throws {
        let json = """
        {"stopTimes": [{
            "place": {
                "name": "S+U Gesundbrunnen Bhf (Berlin)", "lat": 52.549034, "lon": 13.389919,
                "arrival": "2026-09-18T23:31:00Z", "departure": "2026-09-18T23:31:00Z",
                "scheduledArrival": "2026-09-18T23:31:00Z", "scheduledDeparture": "2026-09-18T23:31:00Z",
                "description": "S-Bahnsteig Gleis 4"
            },
            "mode": "METRO", "realTime": false, "tripId": "s1-trip", "routeShortName": "S1", "displayName": "S1"
        }]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let entry = try #require(response.stopTimes.first?.toEntry(kind: .departures))

        #expect(entry.platform.planned == "4")
    }

    /// Real-world Transitous data for Berlin Hbf (#105): ICEs going on to Gesundbrunnen may not be
    /// boarded there, so MOTIS leaves them out of the departures and only lists them as arrivals. They
    /// show as departures marked "Nur Ausstieg"; trains ending here and ones already departing don't.
    @Test func continuingArrivalsWithoutBoardingBecomeDepartures() throws {
        let arrivalsJSON = """
        {"stopTimes": [
          {"place": {"name": "S+U Berlin Hauptbahnhof", "lat": 52.525, "lon": 13.369,
             "scheduledArrival": "2026-10-05T20:33:00Z", "scheduledDeparture": "2026-10-05T20:37:00Z",
             "arrival": "2026-10-05T20:33:00Z", "departure": "2026-10-05T20:37:00Z",
             "pickupType": "NOT_ALLOWED", "dropoffType": "NORMAL"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice594", "displayName": "ICE 594", "tripShortName": "594",
           "headsign": "S+U Gesundbrunnen Bhf (Berlin)",
           "tripTo": {"name": "S+U Gesundbrunnen Bhf (Berlin)", "lat": 52.548, "lon": 13.388}},
          {"place": {"name": "S+U Berlin Hauptbahnhof", "lat": 52.525, "lon": 13.369,
             "scheduledArrival": "2026-10-05T21:29:00Z", "arrival": "2026-10-05T21:29:00Z"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice500", "displayName": "ICE 500", "tripShortName": "500",
           "tripTo": {"name": "S+U Berlin Hauptbahnhof", "lat": 52.525, "lon": 13.369}},
          {"place": {"name": "S+U Berlin Hauptbahnhof", "lat": 52.525, "lon": 13.369,
             "scheduledArrival": "2026-10-05T21:25:00Z", "scheduledDeparture": "2026-10-05T21:28:00Z"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice870", "displayName": "ICE 870", "tripShortName": "870",
           "tripTo": {"name": "Hamburg-Altona", "lat": 53.55, "lon": 9.93}}
        ]}
        """
        let departuresJSON = """
        {"stopTimes": [
          {"place": {"name": "S+U Berlin Hauptbahnhof", "lat": 52.525, "lon": 13.369,
             "scheduledArrival": "2026-10-05T21:25:00Z", "scheduledDeparture": "2026-10-05T21:28:00Z"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice870", "displayName": "ICE 870", "tripShortName": "870",
           "tripTo": {"name": "Hamburg-Altona", "lat": 53.55, "lon": 9.93}}
        ]}
        """
        let arrivals = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(arrivalsJSON.utf8)).stopTimes
        let departures = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(departuresJSON.utf8)).stopTimes

        let added = TransitousProvider.continuingWithoutBoarding(arrivals, missingFrom: departures)
        #expect(added.map(\.tripId) == ["ice594"])
        let entry = try #require(added.first?.toEntry(kind: .departures))
        #expect(entry.kind == .departures)
        #expect(entry.access == .exitOnly)
        #expect(entry.time.planned == ISO8601DateFormatter().date(from: "2026-10-05T20:37:00Z"))
        #expect(entry.otherEnd == Station.displayName(for: "S+U Gesundbrunnen Bhf (Berlin)"))
        #expect(BoardFilter().includes(entry))
    }

    /// ICE 204 arrives at Hamburg-Harburg at 13:02 and leaves at 13:04, only to let people off. A
    /// search from 13:04 must still see it (its arrival lies before the start), one from 13:05 not.
    @Test func noBoardingTrainArrivingBeforeStartStillLeaves() throws {
        let arrivalsJSON = """
        {"stopTimes": [
          {"place": {"name": "Hamburg-Harburg", "lat": 53.456, "lon": 9.992,
             "scheduledArrival": "2026-10-06T11:02:00Z", "arrival": "2026-10-06T11:01:00Z",
             "scheduledDeparture": "2026-10-06T11:04:00Z", "departure": "2026-10-06T11:04:00Z",
             "pickupType": "NOT_ALLOWED", "dropoffType": "NORMAL"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice204", "displayName": "ICE 204", "tripShortName": "204",
           "tripTo": {"name": "Hamburg-Altona", "lat": 53.552, "lon": 9.935}}
        ]}
        """
        let arrivals = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(arrivalsJSON.utf8)).stopTimes
        let start = try #require(ISO8601DateFormatter().date(from: "2026-10-06T11:04:00Z"))
        #expect(TransitousProvider.continuingWithoutBoarding(arrivals, missingFrom: [], departingFrom: start)
            .map(\.tripId) == ["ice204"])
        #expect(TransitousProvider.continuingWithoutBoarding(arrivals, missingFrom: [], departingFrom: start.addingTimeInterval(60))
            .isEmpty)
    }

    /// Real-world Transitous response for Hanau Hbf: DELFI puts some trains (ICE 12, RE50, …) at the
    /// station's bus bay "Steig F" instead of their track, so the app showed "Gleis F" rather than
    /// Gleis 6. A train must not take a bus bay's letter as its platform; a bus still does.
    @Test func trainIgnoresBusBayAsPlatform() throws {
        let json = """
        {"stopTimes": [{
            "place": {
                "name": "Hanau Hauptbahnhof", "stopId": "de-DELFI_de:06435:4503:4:6", "lat": 50.12, "lon": 8.93,
                "departure": "2026-09-22T21:35:00Z", "scheduledDeparture": "2026-09-22T21:35:00Z",
                "track": "F", "scheduledTrack": "F", "description": "Steig F/G | Steig F"
            },
            "mode": "HIGHSPEED_RAIL", "realTime": true, "tripId": "ice-trip", "routeShortName": "12", "displayName": "ICE 12"
        }, {
            "place": {
                "name": "Hanau Hauptbahnhof", "stopId": "de-DELFI_de:06435:4503:4:6", "lat": 50.12, "lon": 8.93,
                "departure": "2026-09-22T21:40:00Z", "scheduledDeparture": "2026-09-22T21:40:00Z",
                "track": "F", "scheduledTrack": "F", "description": "Steig F/G | Steig F"
            },
            "mode": "BUS", "realTime": true, "tripId": "bus-trip", "routeShortName": "563", "displayName": "563"
        }]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let entries = response.stopTimes.compactMap { $0.toEntry(kind: .departures) }

        #expect(entries[0].platform.best == nil)
        #expect(entries[1].platform.best == "F")
    }

    /// Real-world Transitous data for Koblenz Hbf (#460): DELFI puts RE2 and RE17 at the bus bay "A" ("Hausbussteig"),
    /// which showed as "Gleis A" instead of Gleis 1, and ICE 23 at "D" ("Mittelinsel") with DB's live "4" over
    /// it. A German stop's track without a number is a bay; DB's live track stays, not as a change. Abroad a
    /// letter can be a track (Paris Gare de Lyon).
    @Test func trainIgnoresLetterAsPlatformInGermany() throws {
        func stop(_ id: String, _ track: String, scheduled: String, _ description: String, _ mode: String) -> String {
            """
            {"place": {"name": "Koblenz Hauptbahnhof", "stopId": "\(id)", "lat": 50.35, "lon": 7.59,
                       "departure": "2026-10-29T09:03:00Z", "scheduledDeparture": "2026-10-29T09:03:00Z",
                       "track": "\(track)", "scheduledTrack": "\(scheduled)", "description": "\(description)"},
             "mode": "\(mode)", "realTime": true, "tripId": "\(id)\(track)", "displayName": "RE17 (29653)"}
            """
        }
        let json = """
        {"stopTimes": [
          \(stop("de-DELFI_de:07111:010001:02:01", "A", scheduled: "A", "Hausbussteig", "REGIONAL_RAIL")),
          \(stop("de-DELFI_de:07111:010001:03:04", "4", scheduled: "D", "Mittelinsel", "HIGHSPEED_RAIL")),
          \(stop("de-DELFI_de:07111:010001:03:08", "H", scheduled: "H", "Mittelinsel", "BUS")),
          \(stop("fr-sncf_StopPoint:OCETGV-87686006", "K", scheduled: "K", "", "HIGHSPEED_RAIL"))
        ]}
        """
        let platforms = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
            .stopTimes.compactMap { $0.toEntry(kind: .departures)?.platform }

        #expect(platforms.map(\.planned) == [nil, nil, "H", "K"])
        #expect(platforms.map(\.best) == [nil, "4", "H", "K"])
        #expect(platforms.allSatisfy { !$0.hasChanged })
    }

    /// Real-world Transitous data around Köln (#445): VRS's stops carry their own number as the track
    /// ("85" for the RE8 at Köln Hbf, which bahn.de has at Gleis 3), the real platform only in
    /// `description`. Such a number is no platform; DB's live track over it (Siegburg/Bonn) still is,
    /// and a track the description names stays as it is.
    @Test func trainIgnoresStopNumberAsPlatform() throws {
        func place(_ track: String, scheduled: String, _ description: String) -> String {
            """
            {"name": "Köln Hbf", "stopId": "de-DELFI_de:05315:11201:7:73", "lat": 50.94, "lon": 6.96,
             "arrival": "2026-10-27T12:05:00Z", "scheduledArrival": "2026-10-27T12:00:00Z",
             "track": "\(track)", "scheduledTrack": "\(scheduled)", "description": "\(description)"}
            """
        }
        let json = """
        {"stopTimes": [
          {"place": \(place("85", scheduled: "85", "Bahnsteig Gleis 2+3")), "mode": "REGIONAL_RAIL", "realTime": true,
           "tripId": "re8", "displayName": "RE8 (10819)"},
          {"place": \(place("3", scheduled: "80", "Bahnsteig Gleis 2")), "mode": "HIGHSPEED_RAIL", "realTime": true,
           "tripId": "ice", "displayName": "ICE 513"},
          {"place": \(place("6 A-C", scheduled: "4", "Bahnsteig Gleis 4+5")), "mode": "HIGHSPEED_RAIL", "realTime": true,
           "tripId": "ice-changed", "displayName": "ICE 123"},
          {"place": \(place("9", scheduled: "9/10", "Gleis 7-10 (DB)")), "mode": "REGIONAL_RAIL", "realTime": true,
           "tripId": "re-range", "displayName": "RE4 (10422)"},
          {"place": \(place("3", scheduled: "3", "Gleis 2, Gleis 3")), "mode": "SUBURBAN", "realTime": true,
           "tripId": "s-list", "displayName": "S1"},
          {"place": \(place("85", scheduled: "85", "Bahnsteig Gleis 2+3")), "mode": "BUS", "realTime": true,
           "tripId": "bus", "displayName": "132"}
        ]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let platforms = response.stopTimes.compactMap { $0.toEntry(kind: .arrivals)?.platform }

        #expect(platforms.map(\.planned) == [nil, nil, "4", "9/10", "3", "85"])
        #expect(platforms.map(\.actual) == [nil, "3", "6 A-C", "9", "3", "85"])
        #expect(MPlace(name: "x", lat: 0, lon: 0, description: "Gleise 5+6, Gleis1/11, Gleis 2b").descriptionTracks == [1, 2, 5, 6, 11])
    }

    /// Real-world Transitous data around Bielefeld (#458): OWL's stops carry "91" to "98" as the track. IC 2044 showed a
    /// platform change at every stop from Minden ("93", DB's live "11") to Gütersloh; a regional train without DB's
    /// live track would show "Gleis 94". Paderborn writes "G4". Real tracks stay: Solingen's "Gl. 3" at "Bahnsteig
    /// 02", Koblenz' "3" at a cut-off "Gleis 2+" and its Gleis 109.
    @Test func trainIgnoresOWLStopNumberAsPlatform() throws {
        func stop(_ name: String, _ track: String, scheduled: String, _ description: String, _ mode: String = "LONG_DISTANCE") -> String {
            """
            {"place": {"name": "\(name)", "lat": 52.0, "lon": 8.5, "departure": "2026-10-29T09:12:00Z",
                       "scheduledDeparture": "2026-10-29T09:12:00Z", "track": "\(track)", "scheduledTrack": "\(scheduled)",
                       "description": "\(description)"},
             "mode": "\(mode)", "realTime": true, "tripId": "\(name)", "displayName": "IC 2044"}
            """
        }
        let json = """
        {"stopTimes": [
          \(stop("Minden", "11", scheduled: "93", "Bahnsteig 2")),
          \(stop("Herford", "6", scheduled: "96", "Bahn6+7")),
          \(stop("Altenbeken", "22", scheduled: "94", "B22+23")),
          \(stop("Bielefeld Hbf", "94", scheduled: "94", "Bahnsteig 2", "REGIONAL_RAIL")),
          \(stop("Paderborn Hbf", "G4", scheduled: "G4", "Bahnsteig 4+5", "REGIONAL_RAIL")),
          \(stop("Solingen Hbf", "Gl. 3", scheduled: "Gl. 3", "Bahnsteig 02", "REGIONAL_RAIL")),
          \(stop("Koblenz Hbf", "3", scheduled: "3", "Bahnsteig 2 Gleis 2+")),
          \(stop("Koblenz Hbf", "109", scheduled: "109", "Bahnsteig 4 Gleis 8+", "REGIONAL_RAIL"))
        ]}
        """
        let platforms = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
            .stopTimes.compactMap { $0.toEntry(kind: .departures)?.platform }

        #expect(platforms.map(\.planned) == [nil, nil, nil, nil, "4", "3", "3", "109"])
        #expect(platforms.map(\.best) == ["11", "6", "22", nil, "4", "3", "3", "109"])
        #expect(platforms.allSatisfy { !$0.hasChanged })
        #expect(MPlace.trainTrack("G") == "G")
    }

    /// Real-world Transitous tracks around Dresden (#451): DELFI writes "Gl. 6" and "Gl.12", which showed
    /// as "Gl. 6" in the badge, and with DB's live "6" over the planned "Gl. 6" as a platform change.
    @Test func platformDropsGlPrefix() throws {
        let json = """
        {"stopTimes": [
          {"place": {"name": "Dresden-Neustadt", "lat": 51.07, "lon": 13.74, "departure": "2026-10-28T08:00:00Z",
                     "scheduledDeparture": "2026-10-28T08:00:00Z", "track": "6", "scheduledTrack": "Gl. 6"},
           "mode": "HIGHSPEED_RAIL", "realTime": true, "tripId": "ice", "displayName": "ICE 1655"},
          {"place": {"name": "Dresden-Neustadt", "lat": 51.07, "lon": 13.74, "departure": "2026-10-28T08:05:00Z",
                     "scheduledDeparture": "2026-10-28T08:05:00Z", "track": "6", "scheduledTrack": "Gl. 5"},
           "mode": "HIGHSPEED_RAIL", "realTime": true, "tripId": "ic", "displayName": "IC 2048"},
          {"place": {"name": "Dresden Hbf", "lat": 51.04, "lon": 13.73, "departure": "2026-10-28T08:10:00Z",
                     "scheduledDeparture": "2026-10-28T08:10:00Z", "track": "Gl.12", "scheduledTrack": "Gl.12"},
           "mode": "REGIONAL_RAIL", "realTime": true, "tripId": "re", "displayName": "RE50 (16510)"}
        ]}
        """
        let platforms = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
            .stopTimes.compactMap { $0.toEntry(kind: .departures)?.platform }
        #expect(platforms.map(\.planned) == ["6", "5", "12"])
        #expect(platforms.map(\.hasChanged) == [false, true, false])

        #expect(PlatformInfo(planned: "Gleis 3a", actual: "Gl 4 A-C") == PlatformInfo(planned: "3a", actual: "4 A-C"))
        #expect(PlatformInfo(planned: "F", actual: "Bstg. 1") == PlatformInfo(planned: "F", actual: "Bstg. 1"))
        #expect(PlatformInfo(planned: "Gl.", actual: " ") == PlatformInfo(planned: "Gl.", actual: nil))
        let saved = try JSONDecoder().decode(PlatformInfo.self, from: Data(#"{"planned": "Gl. 5"}"#.utf8))
        #expect(saved.planned == "5")
    }

    /// Real-world Transitous names for Stuttgart Hbf: DELFI splits it into "Hauptbahnhof (oben)"
    /// and "Hauptbahnhof (tief)" without the city, which showed up as "oben Hbf" and "tief Hbf".
    @Test func stuttgartHbfLevelsShowAsStuttgartHbf() throws {
        let json = """
        {"stopTimes": [{
            "place": {
                "name": "Hauptbahnhof (oben)", "stopId": "de-DELFI_de:08111:6115:6:12", "parentId": "de-DELFI_de:08111:6115",
                "lat": 48.78, "lon": 9.18, "departure": "2026-09-22T21:35:00Z", "scheduledDeparture": "2026-09-22T21:35:00Z"
            },
            "mode": "REGIONAL_RAIL", "realTime": false, "tripId": "re-trip", "routeShortName": "MEX18", "displayName": "MEX18"
        }, {
            "place": {
                "name": "Hauptbahnhof (tief)", "stopId": "de-DELFI_de:08111:6118:1:101", "parentId": "de-DELFI_de:08111:6118",
                "lat": 48.78, "lon": 9.18, "departure": "2026-09-22T21:40:00Z", "scheduledDeparture": "2026-09-22T21:40:00Z"
            },
            "mode": "SUBURBAN", "realTime": false, "tripId": "s-trip", "routeShortName": "S1", "displayName": "S1"
        }]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let entries = response.stopTimes.compactMap { $0.toEntry(kind: .departures) }

        #expect(entries.map(\.station.displayName) == ["Stuttgart Hbf", "Stuttgart Hbf"])
        #expect(Station.displayName(for: "Hauptbahnhof (tief)") == "Hbf")
    }

    /// Real-world ICE 573 Hamburg–Stuttgart: its `headsign` is the bare "Hauptbahnhof (oben)", which
    /// showed up as the destination "Hbf" on boards and as the leg's direction.
    @Test func stuttgartHbfAsDestinationShowsAsStuttgartHbf() throws {
        let tripTo = """
        {"name": "Hauptbahnhof (oben)", "stopId": "de-DELFI_de:08111:6115:3:5", "parentId": "de-DELFI_de:08111:6115", "lat": 48.78, "lon": 9.18}
        """
        let board = """
        {"stopTimes": [{
            "place": {"name": "Hamburg Hbf", "stopId": "hh", "lat": 53.55, "lon": 10.0,
                      "departure": "2026-09-30T03:29:00Z", "scheduledDeparture": "2026-09-30T03:29:00Z"},
            "mode": "HIGHSPEED_RAIL", "realTime": false, "tripId": "ice-573", "displayName": "ICE 573",
            "headsign": "Hauptbahnhof (oben)", "tripTo": \(tripTo)
        }]}
        """
        let entries = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(board.utf8))
            .stopTimes.compactMap { $0.toEntry(kind: .departures) }
        #expect(entries.map(\.otherEnd) == ["Stuttgart Hbf"])

        let leg = """
        {"mode": "HIGHSPEED_RAIL", "headsign": "Hauptbahnhof (oben)", "tripTo": \(tripTo),
         "from": {"name": "Hamburg Hbf", "lat": 53.55, "lon": 10.0},
         "to": {"name": "Frankfurt (Main) Hauptbahnhof", "lat": 50.1, "lon": 8.66},
         "startTime": "2026-09-30T03:29:00Z", "endTime": "2026-09-30T06:50:00Z"}
        """
        let decoded = try JSONDecoding.decoder.decode(MLeg.self, from: Data(leg.utf8))
        #expect(decoded.direction == "Stuttgart Hbf")
    }

    /// DELFI's "<town>, Bahnhof" names are shown as just the town, like DB does (#45).
    @Test func bahnhofSuffixIsDropped() {
        #expect(Station.displayName(for: "Rheine, Bahnhof") == "Rheine")
        #expect(Station.displayName(for: "Friesack (Mark), Bahnhof") == "Friesack (Mark)")
        #expect(Station.displayName(for: "Bahnhofstraße") == "Bahnhofstraße")
    }

    /// DELFI leaves out the river/region some towns need ("Schwedt, Bahnhof"); the direction showed
    /// "Schwedt" instead of DB's "Schwedt (Oder)" (#85). Other stops in the town keep their name.
    @Test func delfiTownsGetTheirQualifierBack() {
        #expect(Station.displayName(for: "Schwedt, Bahnhof") == "Schwedt (Oder)")
        #expect(Station.displayName(for: "Lübbenau, Bahnhof") == "Lübbenau (Spreewald)")
        #expect(Station.displayName(for: "Falkenberg/E., Bahnhof") == "Falkenberg (Elster)")
        #expect(Station.displayName(for: "Schwedt (Oder)") == "Schwedt (Oder)")
        #expect(Station.displayName(for: "Schwedt, ZOB") == "Schwedt, ZOB")
    }

    /// Real-world Transitous names where the part in brackets is a river or region telling apart
    /// same-named towns, not a city - these showed up as "N-Wendlingen" or "Oder-Frankfurt".
    @Test func riverAndRegionQualifiersAreNotTreatedAsCities() {
        #expect(Station.displayName(for: "Wendlingen (N)") == "Wendlingen (Neckar)")
        #expect(Station.displayName(for: "Esslingen (N)") == "Esslingen (Neckar)")
        #expect(Station.displayName(for: "Ebersbach (F)") == "Ebersbach (Fils)")
        #expect(Station.displayName(for: "Frankfurt (Oder)") == "Frankfurt (Oder)")
        #expect(Station.displayName(for: "Rheinfelden (Baden)") == "Rheinfelden (Baden)")
        #expect(Station.displayName(for: "Neustadt (Weinstr.)") == "Neustadt (Weinstr.)")
        // A real "<stop> (<city>)" name is still rewritten.
        #expect(Station.displayName(for: "S Spandau Bhf (Berlin)") == "Berlin-Spandau")
    }

    /// Real-world Transitous names that came out garbled because the Berlin-style "<stop> (<city>)"
    /// rewrite ran on every name, plus other leftovers from the feeds' own naming.
    @Test func displayNameCleansUpFeedNames() {
        // Brackets outside VBB tell apart same-named towns and stay where they are.
        #expect(Station.displayName(for: "Borna (Leipzig)") == "Borna (Leipzig)")
        #expect(Station.displayName(for: "Böhlen (b. Leipzig)") == "Böhlen (bei Leipzig)")
        #expect(Station.displayName(for: "Friedberg (b Augsburg)") == "Friedberg (bei Augsburg)")
        #expect(Station.displayName(for: "Weiler (R)") == "Weiler (Rems)")
        // Notes that say nothing about the place are dropped.
        #expect(Station.displayName(for: "Rosenheim (DE)") == "Rosenheim")
        #expect(Station.displayName(for: "Fulda (FlixTrain)") == "Fulda")
        #expect(Station.displayName(for: "Frankfurt Flugh (DE)") == "Frankfurt Flughafen")
        // No comma before Hbf.
        #expect(Station.displayName(for: "Aachen, Hauptbahnhof") == "Aachen Hbf")
        // VBB stations outside Berlin go by their town.
        #expect(Station.displayName(for: "S Oranienburg Bhf") == "Oranienburg")
        #expect(Station.displayName(for: "S Bernau Bhf") == "Bernau (bei Berlin)")
        #expect(Station.displayName(for: "S Ostkreuz Bhf (Berlin)") == "Berlin Ostkreuz")
        #expect(Station.displayName(for: "S Tegel (Berlin)") == "Berlin-Tegel")
    }

    /// Real-world Transitous geocode hits for "hbf": Stuttgart's and München's main stations come
    /// without their city ("Hauptbahnhof (tief)", "Hauptbahnhof Süd") and showed up as just "Hbf"
    /// and "Hbf Süd" - the town from the hit's areas is put in front.
    @Test func searchPutsTheTownInFrontOfABareHauptbahnhof() {
        func match(_ name: String, town: String) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: name, lat: 48.78, lon: 9.18, country: "DE",
                          modes: ["REGIONAL_RAIL"], areas: [.init(name: town, adminLevel: 6, isDefault: true)])
        }
        #expect(match("Hauptbahnhof (tief)", town: "Stuttgart").toStation().displayName == "Stuttgart Hbf")
        #expect(match("Hauptbahnhof Süd", town: "München").toStation().displayName == "München Hbf Süd")
        #expect(match("Ulm Hauptbahnhof", town: "Ulm").toStation().displayName == "Ulm Hbf")
    }

    /// DB's own names leave out the space before the bracket, which the bracket rules missed.
    @Test func displayNameHandlesDBsBracketsWithoutSpace() {
        #expect(Station.displayName(for: "Bernau(b Berlin)") == "Bernau (bei Berlin)")
        #expect(Station.displayName(for: "Frankfurt(Oder)") == "Frankfurt (Oder)")
        #expect(Station.displayName(for: "Frankfurt(Main)Hbf") == "Frankfurt (Main) Hbf")
        #expect(Station.displayName(for: "Mülheim(Ruhr)Styrum") == "Mülheim (Ruhr) Styrum")
    }

    /// With the user's location, train stations are grouped into distance bands (50–100 km before
    /// 200–300 km and so on), ahead of the usual Germany-first/main-station order, so searching
    /// "Bernau" from Munich finds Bernau am Chiemsee (~80 km) before Bernau bei Berlin (~500 km).
    @Test func searchSortsTrainStationsByDistanceBand() {
        let munich = Coordinate(latitude: 48.14, longitude: 11.56)
        let farMain = MGeocodeMatch(type: "STOP", name: "Berlin Hauptbahnhof", id: "far", lat: 52.52, lon: 13.37,
                                    country: "DE", modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL"])
        let far = MGeocodeMatch(type: "STOP", name: "S Bernau Bhf", id: "bernau-berlin", lat: 52.68, lon: 13.59,
                                country: "DE", modes: ["REGIONAL_RAIL", "SUBURBAN"])
        let near = MGeocodeMatch(type: "STOP", name: "Bernau am Chiemsee", id: "bernau-chiemsee", lat: 47.82, lon: 12.38,
                                 country: "DE", modes: ["REGIONAL_RAIL"])
        let austria = MGeocodeMatch(type: "STOP", name: "Salzburg Hbf", id: "salzburg", lat: 47.81, lon: 13.05,
                                    country: "AT", modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL"])
        let bus = MGeocodeMatch(type: "STOP", name: "Bernau Bus", id: "bus", lat: 48.14, lon: 11.56,
                                country: "DE", modes: ["BUS"])

        func ranked(near location: Coordinate?) -> [String] {
            [bus, farMain, far, austria, near].enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: "x", offset: $0.offset, near: location)
                        > TransitousProvider.searchRank($1.element, query: "x", offset: $1.offset, near: location) }
                .map(\.element.id)
        }

        // Bernau bei Berlin is preferred and stays first; then ~80 km, Berlin Hbf (~500 km) after,
        // the nearby bus stop, and Salzburg (~120 km, abroad, not typed) last.
        #expect(ranked(near: munich) == ["bernau-berlin", "bernau-chiemsee", "far", "bus", "salzburg"])
        // Without a location: Bernau bei Berlin, then German trains (main stations first), then Austria.
        #expect(ranked(near: nil) == ["bernau-berlin", "far", "bernau-chiemsee", "salzburg", "bus"])

        // Typing "Bernau": Bernau bei Berlin matches exactly too (without its bracket) and comes first.
        // A bus stop named exactly "Bernau" 150 km away doesn't count as exact (only nearby ones do),
        // so the train station at the Chiemsee comes before it.
        let exactBus = MGeocodeMatch(type: "STOP", name: "Bernau", id: "exact-bus", lat: 49.17, lon: 10.33,
                                     country: "DE", modes: ["BUS"])
        let typed = [exactBus, near, far].enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "Bernau", offset: $0.offset, near: munich)
                    > TransitousProvider.searchRank($1.element, query: "Bernau", offset: $1.offset, near: munich) }
            .map(\.element.id)
        #expect(typed == ["bernau-berlin", "bernau-chiemsee", "exact-bus"])
        #expect(TransitousProvider.distanceBand(forMeters: 75_000) == 1)
        #expect(TransitousProvider.distanceBand(forMeters: 1_200_000) == 7)
    }

    /// Real-world Transitous geocode response for "Berlin Gesundbrunnen": the DELFI feed's entry
    /// covers every product including the U8 subway, while a second, OpenOV-fed entry ~70m away
    /// covers almost the same products but misses the subway – and its `/v5/stoptimes` happens to
    /// return only a single bus line for that ID. Left undeduplicated, both show up as separate,
    /// near-identically-named suggestions in the station picker, and picking the second one leaves
    /// the board looking almost empty. Only the more complete one should survive.
    @Test func searchStationsMergesSameStationAcrossFeeds() {
        let complete = MGeocodeMatch(type: "STOP", name: "S+U Gesundbrunnen Bhf (Berlin)",
                                     id: "de-DELFI_de:11000:900007102", lat: 52.548637, lon: 13.388372,
                                     country: "DE", modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "REGIONAL_RAIL", "SUBURBAN", "SUBWAY", "BUS"])
        let partial = MGeocodeMatch(type: "STOP", name: "Berlin Gesundbrunnen",
                                    id: "nl-OpenOV_stoparea:489941", lat: 52.548610, lon: 13.389444,
                                    country: "DE", modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "NIGHT_RAIL", "REGIONAL_RAIL", "BUS"])
        let farAway = MGeocodeMatch(type: "STOP", name: "Rügener Str. (Berlin)",
                                    id: "de-VBB_de:11000:900007157::1", lat: 52.545128, lon: 13.390834,
                                    country: "DE", modes: ["BUS"])

        let merged = TransitousProvider.mergingNearbyDuplicates([complete, partial, farAway])

        #expect(merged.map(\.id) == [complete.id, farAway.id])
    }

    /// Real-world geocode hits for "Berlin-Gesundbrunnen": "gesund" typed far from Berlin only finds
    /// SNCF's entry, whose board has nothing but the bus 247. Boards and journeys use DELFI's far busier
    /// station there instead; the U-Bahn stop and a station elsewhere don't count.
    @Test func busierStopReplacesForeignFeedsGermanStation() {
        let sncf = MGeocodeMatch(type: "STOP", name: "Berlin-Gesundbrunnen",
                                 id: "fr-horaires-sncf_FR::LMO:71a3fb60-3a69-11e9-8417-bb1d8a705241:",
                                 lat: 52.5488, lon: 13.391, country: "DE",
                                 modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "NIGHT_RAIL", "REGIONAL_RAIL", "BUS"],
                                 importance: 0.000174)
        let delfi = MGeocodeMatch(type: "STOP", name: "S+U Gesundbrunnen Bhf (Berlin)", id: "de-DELFI_de:11000:900007102",
                                  lat: 52.548637, lon: 13.388372, country: "DE",
                                  modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "REGIONAL_RAIL", "SUBURBAN", "SUBWAY", "BUS"],
                                  importance: 0.00865)
        let subway = MGeocodeMatch(type: "STOP", name: "U Gesundbrunnen (Berlin)", id: "de-VBB_u8",
                                   lat: 52.5487, lon: 13.3895, country: "DE", modes: ["SUBWAY"], importance: 0.02)
        let elsewhere = MGeocodeMatch(type: "STOP", name: "Northeim Gesundbrunnen", id: "de-DELFI_de:03155:68739::1",
                                      lat: 51.7067, lon: 10.0286, country: "DE", modes: ["REGIONAL_RAIL"], importance: 0.01)
        let station = sncf.toStation()

        #expect(TransitousProvider.busierStop(for: station, among: [sncf, subway, elsewhere, delfi])?.id == delfi.id)
        // Not busier by far: the stop stays.
        var quiet = delfi
        quiet.importance = 0.0005
        #expect(TransitousProvider.busierStop(for: station, among: [sncf, quiet]) == nil)
    }

    /// Real-world board at Berlin Gesundbrunnen: an extra S1 to Frohnau DB added at short notice came
    /// without a line ("?", mode OTHER). It takes the line of the other trains to Frohnau; one to a
    /// destination two lines go to stays unknown.
    @Test func boardNamesUnknownLinesAfterTrainsToTheSameDestination() {
        let gesundbrunnen = Station(id: "g", name: "Berlin Gesundbrunnen", coordinate: nil, evaNumber: nil, source: .transitous)
        func entry(_ name: String, _ product: Product, to otherEnd: String, platform: String?) -> BoardEntry {
            BoardEntry(kind: .departures, tripId: UUID().uuidString, station: gesundbrunnen,
                       line: Line(name: name, number: nil, product: product, operatorName: nil), otherEnd: otherEnd,
                       time: TimeInfo(planned: .now, actual: nil), platform: PlatformInfo(planned: platform, actual: nil),
                       cancelled: false, terminatesOrOriginatesHere: false, remarks: [], source: .transitous)
        }
        let entries = [
            entry("S1", .suburban, to: "Berlin-Frohnau", platform: "4"),
            entry("S26", .suburban, to: "Berlin-Blankenburg", platform: "4"),
            entry("? ", .other, to: "Berlin-Frohnau", platform: "4"),
            entry("S25", .suburban, to: "Berlin-Hennigsdorf", platform: "4"),
            entry("RE5", .regionalExpress, to: "Berlin-Hennigsdorf", platform: "6"),
            entry("?", .other, to: "Berlin-Hennigsdorf", platform: nil),
        ]

        let named = TransitousProvider.namingUnknownLines(entries)

        #expect(named[2].line.name == "S1")
        #expect(named[2].line.product == .suburban)
        #expect(named[5].line.name == "?")
    }

    /// The row two lines could be: bahn.de's board has the train at that time to that destination.
    @Test func bahnDeNamesUnknownLines() throws {
        let gesundbrunnen = Station(id: "g", name: "Berlin Gesundbrunnen", coordinate: nil, evaNumber: nil, source: .transitous)
        let planned = try #require(JSONDecoding.parseISODate("2026-10-05T09:51:00Z"))
        let unknown = BoardEntry(kind: .departures, tripId: "extra", station: gesundbrunnen,
                                 line: Line(name: "? ", number: "", product: .other, operatorName: nil),
                                 otherEnd: "Berlin-Frohnau", time: TimeInfo(planned: planned, actual: nil),
                                 platform: PlatformInfo(planned: "4", actual: nil), cancelled: false,
                                 terminatesOrOriginatesHere: false, remarks: [], source: .transitous)
        let json = #"""
        {"entries": [
            {"journeyId": "s26", "zeit": "2026-10-05T11:51:00", "terminus": "Berlin-Blankenburg",
             "verkehrmittel": {"name": "S 26", "produktGattung": "SBAHN"}},
            {"journeyId": "s1", "zeit": "2026-10-05T11:51:00", "terminus": "Berlin-Frohnau",
             "verkehrmittel": {"name": "S 1", "produktGattung": "SBAHN"}}
        ]}
        """#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8)).entries

        let named = BahnDeClient.namingUnknownLines([unknown], using: board)

        #expect(named[0].line.name == "S1")
        #expect(named[0].line.product == .suburban)
        #expect(BahnDeClient.namingUnknownLines([unknown], using: [board[0]])[0].line.name == "? ")
    }

    /// German train stations first, then the listed neighbours' train stations (AT, CH, NL, PL, CZ,
    /// in that order), then German buses, then German U-Bahn, then everything else.
    @Test func searchRankOrdersByCountryAndMode() {
        func match(_ id: String, country: String, modes: [String]) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: id, id: id, lat: 0, lon: 0, country: country, modes: modes)
        }
        let deTrain = match("deTrain", country: "DE", modes: ["REGIONAL_RAIL"])
        let atTrain = match("atTrain", country: "AT", modes: ["REGIONAL_RAIL"])
        let chTrain = match("chTrain", country: "CH", modes: ["REGIONAL_RAIL"])
        let nlTrain = match("nlTrain", country: "NL", modes: ["REGIONAL_RAIL"])
        let plTrain = match("plTrain", country: "PL", modes: ["REGIONAL_RAIL"])
        let czTrain = match("czTrain", country: "CZ", modes: ["REGIONAL_RAIL"])
        let deBus = match("deBus", country: "DE", modes: ["BUS"])
        let deSubway = match("deSubway", country: "DE", modes: ["SUBWAY"])
        let frTram = match("frTram", country: "FR", modes: ["TRAM"])

        let shuffled = [frTram, deSubway, czTrain, deBus, nlTrain, atTrain, deTrain, plTrain, chTrain]
        let ranked = shuffled.enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "x", offset: $0.offset)
                    > TransitousProvider.searchRank($1.element, query: "x", offset: $1.offset) }
            .map(\.element.id)

        #expect(ranked == ["deTrain", "atTrain", "chTrain", "nlTrain", "plTrain", "czTrain", "deBus", "deSubway", "frTram"])
    }

    /// An exact name match jumps to the very top, but only for Germany or a listed neighbour, with
    /// Germany still winning over the neighbour when both match exactly – a German bus stop named
    /// exactly like the query should still outrank a same-named Austrian train station.
    @Test func searchRankPrefersExactMatchFromPriorityCountries() {
        func match(_ id: String, name: String, country: String, modes: [String]) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: id, lat: 0, lon: 0, country: country, modes: modes)
        }
        let exactDeBus = match("exactDeBus", name: "Berlin Hbf", country: "DE", modes: ["BUS"])
        let exactAtTrain = match("exactAtTrain", name: "Berlin Hbf", country: "AT", modes: ["REGIONAL_RAIL"])
        let exactFrTrain = match("exactFrTrain", name: "Berlin Hbf", country: "FR", modes: ["REGIONAL_RAIL"])
        // Matches every typed word too, just not the whole name.
        let plainDeTrain = match("plainDeTrain", name: "Berlin Hbf Europaplatz", country: "DE", modes: ["REGIONAL_RAIL"])

        let shuffled = [exactFrTrain, plainDeTrain, exactAtTrain, exactDeBus]
        let ranked = shuffled.enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "Berlin Hbf", offset: $0.offset)
                    > TransitousProvider.searchRank($1.element, query: "Berlin Hbf", offset: $1.offset) }
            .map(\.element.id)

        // Exact matches from Germany/neighbours beat everything else, Germany first among them;
        // the exact match from France (not a listed country) doesn't get the boost.
        #expect(ranked == ["exactDeBus", "exactAtTrain", "plainDeTrain", "exactFrTrain"])
    }

    /// Regression: the exact-match bonus must key off the cleaned display name, not each feed's raw
    /// spelling – otherwise, for the very cluster `mergingNearbyDuplicates` exists to collapse, whichever
    /// feed's raw formatting happens to read like plain "<City> <Stop>" wins the exact-match tier over
    /// a more complete sibling just because its raw name still carries "S+U "/" Bhf (…)" formatting,
    /// undoing the completeness-based pick for real stations like Berlin Gesundbrunnen.
    @Test func searchRankExactMatchUsesDisplayNameNotRawFeedName() {
        let complete = MGeocodeMatch(type: "STOP", name: "S+U Gesundbrunnen Bhf (Berlin)", id: "de-DELFI",
                                     lat: 52.548637, lon: 13.388372, country: "DE",
                                     modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "REGIONAL_RAIL", "SUBURBAN", "SUBWAY", "BUS"])
        let partial = MGeocodeMatch(type: "STOP", name: "Berlin Gesundbrunnen", id: "nl-OpenOV",
                                    lat: 52.548610, lon: 13.389444, country: "DE",
                                    modes: ["HIGHSPEED_RAIL", "LONG_DISTANCE", "NIGHT_RAIL", "REGIONAL_RAIL", "BUS"])

        let ranked = [partial, complete].enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "Berlin Gesundbrunnen", offset: $0.offset)
                    > TransitousProvider.searchRank($1.element, query: "Berlin Gesundbrunnen", offset: $1.offset) }
            .map(\.element.id)

        #expect(ranked == [complete.id, partial.id])
    }

    /// Real-world hits (issue #57): what was typed – the town included – counts before the kind of
    /// station, so a tram or bus stop matching every word beats a train station matching only one,
    /// and the stop in the town that was typed beats same-named stops elsewhere.
    @Test func searchRankPrefersHitsMatchingEveryTypedWord() {
        func area(_ name: String, _ level: Double, town: Bool = false) -> MGeocodeMatch.Area {
            .init(name: name, adminLevel: level, isDefault: town)
        }
        func match(_ id: String, _ name: String, modes: [String], areas: [MGeocodeMatch.Area]) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: id, lat: 0, lon: 0, country: "DE", modes: modes, areas: areas)
        }
        func ranked(_ query: String, _ matches: [MGeocodeMatch]) -> [String] {
            matches.enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: query, offset: $0.offset)
                        > TransitousProvider.searchRank($1.element, query: query, offset: $1.offset) }
                .map(\.element.id)
        }

        let leipzig = [area("Deutschland", 2), area("Sachsen", 4), area("Leipzig", 6, town: true)]
        let leipzigHbf = match("leipzigHbf", "Leipzig Hbf", modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL", "TRAM"], areas: leipzig)
        let augustusplatz = match("augustusplatz", "Leipzig, Augustusplatz", modes: ["TRAM", "BUS"], areas: leipzig)
        #expect(ranked("Leipzig Augustusplatz", [leipzigHbf, augustusplatz]) == ["augustusplatz", "leipzigHbf"])
        #expect(ranked("Leipzig Augustusp", [leipzigHbf, augustusplatz]) == ["augustusplatz", "leipzigHbf"])

        let spandau = [area("Deutschland", 2), area("Berlin", 4, town: true), area("Spandau", 9), area("Spandau", 10)]
        let rathausSpandau = match("rathausSpandau", "S+U Rathaus Spandau (Berlin)", modes: ["SUBWAY", "BUS"], areas: spandau)
        let berlinSpandau = match("berlinSpandau", "S Spandau Bhf (Berlin)", modes: ["LONG_DISTANCE", "SUBURBAN"], areas: spandau)
        let kasselRathaus = match("kasselRathaus", "Kassel Rathaus", modes: ["SUBURBAN", "TRAM"],
                                  areas: [area("Hessen", 4), area("Kassel", 6, town: true)])
        #expect(ranked("Rathaus Spandau", [berlinSpandau, kasselRathaus, rathausSpandau]).first == "rathausSpandau")

        // The town is only in the stop's areas, not its name.
        let bernau = [area("Deutschland", 2), area("Brandenburg", 4), area("Barnim", 6), area("Bernau", 8, town: true)]
        let bernauStop = match("bernauStop", "Bahnhofstraße", modes: ["BUS"], areas: bernau)
        let orlamuende = match("orlamuende", "Orlamünde, Bahnhofstraße", modes: ["REGIONAL_RAIL", "BUS"],
                               areas: [area("Thüringen", 4), area("Orlamünde", 8, town: true)])
        let bernauTrain = match("bernauTrain", "S Bernau Bhf", modes: ["REGIONAL_RAIL", "SUBURBAN"], areas: bernau)
        #expect(ranked("Bahnhofstraße Bernau", [orlamuende, bernauTrain, bernauStop]).first == "bernauStop")
        #expect(ranked("Bernau Bahnhofstr.", [orlamuende, bernauTrain, bernauStop]).first == "bernauStop")
        // Areas above the town don't count: not every stop in Brandenburg is "Brandenburg".
        #expect(TransitousProvider.textMatchScore(bernauStop, query: "Brandenburg") == 0)
        #expect(TransitousProvider.textMatchScore(bernauStop, query: "Barnim") == 0)
    }

    /// Real-world hits for "München": the village station "München (Bad Berka)" (in Thuringia) came
    /// before Munich's own stations, being a train station with exactly that name, and nearer from Berlin.
    @Test func searchRankPutsTheTypedTownBeforeSameNamedPlaces() {
        func area(_ name: String, _ level: Double, town: Bool = false) -> MGeocodeMatch.Area {
            .init(name: name, adminLevel: level, isDefault: town)
        }
        let munich = [area("Bayern", 4), area("München", 6, town: true)]
        let hbf = MGeocodeMatch(type: "STOP", name: "München Hbf", id: "hbf", lat: 48.140, lon: 11.558, country: "DE",
                                modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL"], areas: munich, importance: 0.0259)
        let pasing = MGeocodeMatch(type: "STOP", name: "München Pasing", id: "pasing", lat: 48.150, lon: 11.462, country: "DE",
                                   modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL"], areas: munich, importance: 0.00005)
        let marienplatz = MGeocodeMatch(type: "STOP", name: "Marienplatz", id: "marienplatz", lat: 48.137, lon: 11.575,
                                        country: "DE", modes: ["SUBWAY", "BUS"], areas: munich, importance: 0.003)
        let berka = MGeocodeMatch(type: "STOP", name: "München (Bad Berka)", id: "berka", lat: 50.870, lon: 11.255, country: "DE",
                                  modes: ["REGIONAL_RAIL"],
                                  areas: [area("Thüringen", 4), area("Bad Berka", 8, town: true), area("München", 11)],
                                  importance: 0.00026)
        let hits = [berka, marienplatz, pasing, hbf]
        let typedTown = hits.contains { TransitousProvider.isInTown(named: "München", $0) }
        #expect(typedTown)
        for location in [nil, Coordinate(latitude: 52.52, longitude: 13.40)] {
            let ranked = hits.enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: "München", offset: $0.offset, near: location, typedTown: typedTown)
                        > TransitousProvider.searchRank($1.element, query: "München", offset: $1.offset, near: location, typedTown: typedTown) }
                .map(\.element.id)
            #expect(ranked.last == "berka")
            #expect(ranked.first == "hbf")
        }
        #expect(TransitousProvider.isInTown(named: "Muench", pasing))
        #expect(!TransitousProvider.isInTown(named: "Pasing", pasing))
    }

    @Test func textMatchScoreHandlesSpellingsAndAbbreviations() {
        func match(_ name: String) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: name, lat: 0, lon: 0, country: "DE", modes: ["REGIONAL_RAIL"])
        }
        #expect(TransitousProvider.textMatchScore(match("Köln Hbf"), query: "Koeln Hauptbahnhof") == 4)
        #expect(TransitousProvider.textMatchScore(match("MUENCHEN HBF"), query: "München") == 2)
        #expect(TransitousProvider.textMatchScore(match("Berlin, Hauptstr."), query: "Hauptstraße") == 2)
        // A whole word beats a word that only starts with what was typed.
        #expect(TransitousProvider.textMatchScore(match("Bonn Hbf"), query: "Bonn") == 2)
        #expect(TransitousProvider.textMatchScore(match("Bönningstedt"), query: "Bonn") == 1)
        #expect(TransitousProvider.textMatchScore(match("Bernhausen Hauptstraße"), query: "Bernau") == 0)
    }

    /// From Berlin, "Frankfurt" used to list the small stations around Frankfurt (Oder) before
    /// Frankfurt (M) Hbf, being in a nearer distance band. Busy stations count as nearer now.
    @Test func searchRankLetsBusyStationsCountAsNearer() {
        let berlin = Coordinate(latitude: 52.52, longitude: 13.40)
        func town(_ name: String) -> [MGeocodeMatch.Area] { [.init(name: name, adminLevel: 6, isDefault: true)] }
        let mainHbf = MGeocodeMatch(type: "STOP", name: "Frankfurt (M) Hbf", id: "main", lat: 50.107, lon: 8.663,
                                    country: "DE", modes: ["HIGHSPEED_RAIL", "REGIONAL_RAIL"],
                                    areas: town("Frankfurt am Main"), importance: 0.0215)
        let oder = MGeocodeMatch(type: "STOP", name: "Frankfurt (Oder)", id: "oder", lat: 52.336, lon: 14.546,
                                 country: "DE", modes: ["LONG_DISTANCE", "REGIONAL_RAIL"],
                                 areas: town("Frankfurt (Oder)"), importance: 0.0028)
        let border = MGeocodeMatch(type: "STOP", name: "Frankfurt(Oder), Grenze", id: "border", lat: 52.34, lon: 14.56,
                                   country: "PL", modes: ["REGIONAL_RAIL"], importance: 0.00043)
        let small = MGeocodeMatch(type: "STOP", name: "Frankfurt(Oder)-Rosengarten", id: "small", lat: 52.31, lon: 14.46,
                                  country: "DE", modes: ["REGIONAL_RAIL"], importance: 0.0001)
        let ranked = [small, border, oder, mainHbf].enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "Frankfurt", offset: $0.offset, near: berlin)
                    > TransitousProvider.searchRank($1.element, query: "Frankfurt", offset: $1.offset, near: berlin) }
            .map(\.element.id)
        #expect(ranked == ["main", "oder", "border", "small"])

        // A coach stop named just "Bonn" in Bonn doesn't count as an exact match for "Bonn".
        let bonnArea = [MGeocodeMatch.Area(name: "Bonn", adminLevel: 6, isDefault: true)]
        let bonnCoach = MGeocodeMatch(type: "STOP", name: "Bonn", id: "coach", lat: 50.73, lon: 7.10,
                                      country: "DE", modes: ["COACH"], areas: bonnArea)
        let bonnHbf = MGeocodeMatch(type: "STOP", name: "Bonn Hbf", id: "bonnHbf", lat: 50.732, lon: 7.097,
                                    country: "DE", modes: ["LONG_DISTANCE", "REGIONAL_RAIL"], areas: bonnArea, importance: 0.0026)
        let bonn = [bonnCoach, bonnHbf].enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "Bonn", offset: $0.offset, near: berlin)
                    > TransitousProvider.searchRank($1.element, query: "Bonn", offset: $1.offset, near: berlin) }
            .map(\.element.id)
        #expect(bonn == ["bonnHbf", "coach"])
        #expect(TransitousProvider.bandShift(forImportance: nil) == 0)
        #expect(TransitousProvider.bandShift(forImportance: 0.0005) == 0)
        #expect(TransitousProvider.bandShift(forImportance: 0.5) == 4)
    }

    @Test func mainStationQueryOnlyForATownName() {
        #expect(TransitousProvider.mainStationQuery(for: "Potsdam ") == "Potsdam Hbf")
        #expect(TransitousProvider.mainStationQuery(for: "Potsdam Hbf") == nil)
        #expect(TransitousProvider.mainStationQuery(for: "Hauptbahnhof") == nil)
        #expect(TransitousProvider.mainStationQuery(for: "Leipzig Augustusplatz") == nil)
        #expect(TransitousProvider.mainStationQuery(for: "Ber") == nil)
    }

    /// For "Potsdam", none of the geocoder's hits is Potsdam Hbf; it's asked for "Potsdam Hbf" too,
    /// and of those hits only the ones in Potsdam are kept.
    @Test func searchStationsAddsTheTownsMainStation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MainStationGeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session), extraQueryDeadline: .seconds(60))

        let stations = try await provider.searchStations("Potsdam")

        #expect(stations.map(\.id) == ["potsdamHbf", "golm"])
    }

    /// Real-world hits (issue #91): from Berlin, "ber" lists Flughafen BER before Bern and "ost" Berlin's
    /// stations before Ulm Ost, while from Munich Bern (nearer there) stays first and typing "bern"
    /// in full keeps Bern on top. Without a location the order stays as before.
    @Test func searchRankWeighsNearbyStationsAgainstTheText() {
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)
        let munich = Coordinate(latitude: 48.14, longitude: 11.56)
        func match(_ id: String, _ name: String, _ lat: Double, _ lon: Double, _ country: String,
                   _ modes: [String], _ importance: Double) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: id, lat: lat, lon: lon, country: country, modes: modes,
                          importance: importance)
        }
        func ranked(_ query: String, _ matches: [MGeocodeMatch], near location: Coordinate?) -> [String] {
            matches.enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: query, offset: $0.offset, near: location)
                        > TransitousProvider.searchRank($1.element, query: query, offset: $1.offset, near: location) }
                .map(\.element.id)
        }

        let bern = match("bern", "Bern", 46.949, 7.439, "CH", ["HIGHSPEED_RAIL", "LONG_DISTANCE", "REGIONAL_RAIL"], 0.0518)
        let beroun = match("beroun", "Beroun", 49.958, 14.078, "CZ", ["REGIONAL_RAIL", "BUS"], 0.0031)
        let dilBer = match("dilBer", "Dil Ber", 9.071, 38.738, "ET", ["BUS"], 0.0002)
        let ber = match("ber", "Flughafen BER", 52.365, 13.510, "DE", ["LONG_DISTANCE", "REGIONAL_RAIL", "SUBURBAN"], 0.0033)
        let berHits = [bern, beroun, dilBer, ber]
        #expect(ranked("ber", berHits, near: berlin) == ["ber", "bern", "beroun", "dilBer"])
        // Stations abroad only count in full ("bern") or nearby: from Munich too, BER comes first.
        #expect(ranked("ber", berHits, near: munich) == ["ber", "bern", "beroun", "dilBer"])
        #expect(ranked("ber", berHits, near: nil).first == "ber")
        // Near the border, stations abroad count from the first letters: Basel from Freiburg.
        let basel = match("basel", "Basel SBB", 47.547, 7.590, "CH", ["LONG_DISTANCE", "REGIONAL_RAIL"], 0.03)
        let freiburg = Coordinate(latitude: 47.997, longitude: 7.842)
        #expect(!TransitousProvider.isFarForeign(basel, query: "bas", isTrain: true, near: freiburg))
        #expect(TransitousProvider.isFarForeign(basel, query: "bas", isTrain: true, near: berlin))
        // A train station in the place that was typed counts from anywhere, a far bus stop doesn't.
        #expect(!TransitousProvider.isFarForeign(basel, query: "basel", isTrain: true, near: berlin))
        #expect(!TransitousProvider.isFarForeign(basel, query: "Basel SBB", isTrain: true, near: berlin))
        #expect(TransitousProvider.isFarForeign(dilBer, query: "ber", isTrain: false, near: berlin))
        // "flughafen" or "ost" isn't a place: Zürich Flughafen and Interlaken Ost stay behind.
        let zurichAirport = match("zurichAirport", "Zürich Flughafen", 47.450, 8.562, "CH", ["LONG_DISTANCE"], 0.03)
        let stuttgart = Coordinate(latitude: 48.78, longitude: 9.18)
        #expect(TransitousProvider.isFarForeign(zurichAirport, query: "flughafen", isTrain: true, near: stuttgart))
        #expect(!TransitousProvider.isFarForeign(zurichAirport, query: "zürich", isTrain: true, near: stuttgart))

        let ostbf = match("ostbf", "Berlin Ostbf", 52.510, 13.435, "DE", ["HIGHSPEED_RAIL", "REGIONAL_RAIL", "SUBURBAN"], 0.0057)
        let ostkreuz = match("ostkreuz", "S Ostkreuz Bhf (Berlin)", 52.503, 13.469, "DE", ["REGIONAL_RAIL", "SUBURBAN"], 0.0089)
        let ulmOst = match("ulmOst", "Ulm Ost", 48.407, 9.995, "DE", ["REGIONAL_RAIL"], 0.00025)
        let ostra = match("ostra", "Ostrá", 50.188, 14.891, "CZ", ["REGIONAL_RAIL"], 0.0012)
        let ostHits = [ulmOst, ostra, ostbf, ostkreuz]
        // "Ostbf" is the station "Ost", like "Nordbahnhof" is "Nord".
        #expect(ranked("ost", ostHits, near: berlin) == ["ostbf", "ostkreuz", "ulmOst", "ostra"])
        #expect(ranked("ost", ostHits, near: nil).first == "ostbf")

        let bernau = match("bernau-berlin", "S Bernau Bhf", 52.68, 13.59, "DE", ["REGIONAL_RAIL", "SUBURBAN"], 0.0012)
        #expect(ranked("bern", [bernau, beroun, bern], near: berlin).first == "bern")

        // A bus stop's exact name only counts nearby: not "Zoo" in Bavaria or Wrocław for Berlin's zoo.
        let zoo = match("zoo", "S+U Zoologischer Garten Bhf (Berlin)", 52.507, 13.332, "DE",
                        ["LONG_DISTANCE", "REGIONAL_RAIL"], 0.006)
        let bavarianZoo = match("bavarianZoo", "Zoo", 49.95, 11.57, "DE", ["BUS"], 0.0001)
        let wroclawZoo = match("wroclawZoo", "ZOO", 51.10, 17.07, "PL", ["TRAM", "BUS"], 0.0003)
        let berlinZooBus = match("berlinZooBus", "Zoo", 52.506, 13.335, "DE", ["BUS"], 0.0002)
        #expect(ranked("zoo", [bavarianZoo, wroclawZoo, zoo], near: berlin) == ["zoo", "bavarianZoo", "wroclawZoo"])
        #expect(ranked("zoo", [bavarianZoo, zoo, berlinZooBus], near: berlin).first == "berlinZooBus")
        #expect(ranked("zoo", [zoo, bavarianZoo], near: nil).first == "bavarianZoo")

        // "ber" is Flughafen BER's short name, so it comes first from Munich too.
        let bergAmLaim = match("bergAmLaim", "München-Berg am Laim", 48.123, 11.633, "DE", ["SUBURBAN"], 0.002)
        #expect(ranked("ber", [bergAmLaim, ber], near: munich) == ["ber", "bergAmLaim"])

        // German names of towns abroad find their stations: "stettin" is Szczecin.
        let szczecin = match("szczecin", "Szczecin Główny", 53.418, 14.551, "PL",
                             ["LONG_DISTANCE", "REGIONAL_RAIL"], 0.0014)
        let stettinBus = match("stettinBus", "Stettin", 59.0, 16.2, "SE", ["BUS"], 0.00001)
        let stettinerStr = match("stettinerStr", "Gartz, Stettiner Str.", 53.21, 14.39, "DE", ["BUS"], 0.0001)
        #expect(ranked("stettin", [stettinBus, stettinerStr, szczecin], near: berlin).first == "szczecin")
        #expect(ranked("stettin", [stettinBus, stettinerStr, szczecin], near: nil).first == "szczecin")
    }

    /// German names of towns abroad: matched by `searchWords`, asked for in the local spelling.
    @Test func germanNamesOfTownsAbroad() {
        let szczecin = MGeocodeMatch(type: "STOP", name: "Szczecin Główny", id: "s", lat: 53.418, lon: 14.551,
                                     country: "PL")
        #expect(TransitousProvider.textMatch(szczecin, query: "Stettin") == (matched: 1, whole: 1))
        #expect(TransitousProvider.localNameQuery(for: "stettin") == "Szczecin")
        #expect(TransitousProvider.localNameQuery(for: "Brüssel Midi") == "Bruxelles Midi")
        #expect(TransitousProvider.localNameQuery(for: "Bruessel") == "Bruxelles")
        #expect(TransitousProvider.localNameQuery(for: "berlin") == nil)
        // Only the whole word: "Prager Str." isn't Praha.
        let pragerStr = MGeocodeMatch(type: "STOP", name: "Praha hl.n.", id: "p", lat: 50.08, lon: 14.43, country: "CZ")
        #expect(TransitousProvider.textMatch(pragerStr, query: "prager").matched == 0)
    }

    /// "Hbf" next to a place only counts for that place's stations, abroad too ("hl.n."), and the
    /// local query leaves it out: for "Szczecin hbf" the geocoder only lists German Hbfs. A part of
    /// town alone isn't a match either, while "Nordbahnhof" is the station "Nord".
    @Test func stationWordsAndPartsOfTownOnlyCountNextToAPlace() {
        func stop(_ name: String, country: String = "DE", town: String, district: String? = nil) -> MGeocodeMatch {
            var areas = [MGeocodeMatch.Area(name: town, adminLevel: 6, isDefault: true)]
            if let district { areas.append(.init(name: district, adminLevel: 9, isDefault: false)) }
            return MGeocodeMatch(type: "STOP", name: name, id: name, lat: 0, lon: 0, country: country, areas: areas)
        }
        let berlinHbf = stop("Berlin Hbf", town: "Berlin")
        let praha = stop("Praha hl.n.", country: "CZ", town: "Prag")
        #expect(TransitousProvider.textMatch(berlinHbf, query: "prag hbf") == (matched: 0, whole: 0))
        #expect(TransitousProvider.textMatch(praha, query: "prag hbf") == (matched: 2, whole: 2))
        #expect(TransitousProvider.textMatch(berlinHbf, query: "hbf") == (matched: 1, whole: 1))
        #expect(TransitousProvider.textMatch(berlinHbf, query: "berlin hbf") == (matched: 2, whole: 2))
        #expect(TransitousProvider.localNameQuery(for: "stettin hbf") == "Szczecin")

        let dortmund = stop("Dortmund Hbf", town: "Dortmund", district: "Innenstadt West")
        #expect(TransitousProvider.textMatch(dortmund, query: "west") == (matched: 0, whole: 0))
        #expect(TransitousProvider.textMatch(dortmund, query: "dortmund west") == (matched: 2, whole: 1))
        let nordbahnhof = stop("Berlin-Nordbahnhof", town: "Berlin")
        #expect(TransitousProvider.textMatch(nordbahnhof, query: "nord") == (matched: 1, whole: 1))
        // "an" is the town's word for every stop in Brandenburg an der Havel, not just Am Anger's.
        let brandenburgHbf = stop("Brandenburg, Hauptbahnhof", town: "Brandenburg an der Havel")
        let amAnger = stop("Brandenburg, Am Anger", town: "Brandenburg an der Havel")
        #expect(TransitousProvider.textMatch(brandenburgHbf, query: "brandenburg an der havel")
            == TransitousProvider.textMatch(amAnger, query: "brandenburg an der havel"))
        let halleHbf = stop("Halle (Saale) Hbf", town: "Halle (Saale)")
        let feuerwache = stop("Halle (Saale), An der Feuerwache", town: "Halle (Saale)")
        #expect(TransitousProvider.textMatch(halleHbf, query: "halle an der saale") == (matched: 2, whole: 2))
        #expect(TransitousProvider.textMatch(feuerwache, query: "halle an der saale") == (matched: 2, whole: 2))
        // Typed last, "an" is still the start of a word: Anhalter Bahnhof.
        #expect(TransitousProvider.typedWords("berlin an").count == 2)
    }

    /// ø, æ and ł aren't accented letters in Unicode, but typed as o, ae and l they still match, and
    /// the start of a German name already asks for the local one.
    @Test func lettersAbroadAndStartsOfGermanNames() {
        #expect(TransitousProvider.searchWords("København H").first?.contains("kobenhavn") == true)
        #expect(TransitousProvider.searchWords("Wrocław").first?.contains("wroclaw") == true)
        #expect(TransitousProvider.isExactMatch("Tønder", query: "tonder"))
        #expect(TransitousProvider.localNameQuery(for: "sonderburg") == "Sønderborg")
        #expect(TransitousProvider.localNameQuery(for: "kopenh") == "København")
        #expect(TransitousProvider.localNameQuery(for: "trie") == nil) // Triest or Trient
        #expect(TransitousProvider.localNameQuery(for: "kop") == nil)
        let copenhagen = MGeocodeMatch(type: "STOP", name: "København H", id: "k", lat: 55.67, lon: 12.56, country: "DK")
        #expect(TransitousProvider.textMatch(copenhagen, query: "kopenh") == (matched: 1, whole: 0))
        #expect(TransitousProvider.namesPlace("kopenh", copenhagen))

        // The start of a big station's name names its place from 4 letters on: "wroc" from Görlitz.
        let wroclaw = MGeocodeMatch(type: "STOP", name: "Wrocław Główny", id: "w", lat: 51.098, lon: 17.037, country: "PL",
                                    modes: ["LONG_DISTANCE"], importance: 0.0035)
        #expect(TransitousProvider.namesPlace("wroc", wroclaw))
        #expect(!TransitousProvider.namesPlace("wro", wroclaw))
        // A stop without trips named like its town (in German "Stettin") isn't an exact match, and the
        // main station abroad comes first among equals.
        let szczecinArea = [MGeocodeMatch.Area(name: "Stettin", adminLevel: 8, isDefault: true)]
        let phantom = MGeocodeMatch(type: "STOP", name: "Szczecin", id: "phantom", lat: 53.43, lon: 14.55, country: "PL",
                                    modes: [], areas: szczecinArea)
        let glowny = MGeocodeMatch(type: "STOP", name: "Szczecin Główny", id: "glowny", lat: 53.418, lon: 14.551,
                                   country: "PL", modes: ["LONG_DISTANCE"], areas: szczecinArea, importance: 0.003)
        let dabie = MGeocodeMatch(type: "STOP", name: "Szczecin Dąbie", id: "dabie", lat: 53.40, lon: 14.62,
                                  country: "PL", modes: ["REGIONAL_RAIL"], areas: szczecinArea, importance: 0.003)
        #expect(TransitousProvider.isNamed("Szczecin", like: "Stettin"))
        let prenzlau = Coordinate(latitude: 53.316, longitude: 13.862)
        let ranked = [phantom, dabie, glowny].enumerated()
            .sorted { TransitousProvider.searchRank($0.element, query: "szczecin", offset: $0.offset, near: prenzlau)
                    > TransitousProvider.searchRank($1.element, query: "szczecin", offset: $1.offset, near: prenzlau) }
            .map(\.element.id)
        #expect(ranked.first == "glowny")
        // DELFI's border points aren't stations.
        let border = MGeocodeMatch(type: "STOP", name: "Toender [Grenze]", id: "b", lat: 54.9, lon: 8.9, country: "DE")
        #expect(TransitousProvider.isBorderPoint(border))
        #expect(!TransitousProvider.isBorderPoint(MGeocodeMatch(type: "STOP", name: "Ahlbeck Grenze", id: "a", lat: 0,
                                                                lon: 0, country: "DE")))
    }

    /// In the user's town its stations go by their short name ("süd" in Essen, "ost" in Frankfurt),
    /// U-Bahn stations nearby count their nearness, and train stations just across the border count
    /// like a neighbour's (Sopron from Vienna).
    @Test func searchRankKnowsTheUsersTownAndTheBorder() {
        func match(_ id: String, _ name: String, _ lat: Double, _ lon: Double, _ country: String, _ modes: [String],
                   _ importance: Double, town: String) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: id, lat: lat, lon: lon, country: country, modes: modes,
                          areas: [.init(name: town, adminLevel: 6, isDefault: true)], importance: importance)
        }
        func ranked(_ query: String, _ matches: [MGeocodeMatch], near location: Coordinate, town: String?) -> [String] {
            matches.enumerated()
                .sorted {
                    TransitousProvider.searchRank($0.element, query: query, offset: $0.offset, near: location, userTown: town)
                        > TransitousProvider.searchRank($1.element, query: query, offset: $1.offset, near: location,
                                                        userTown: town)
                }
                .map(\.element.id)
        }

        let essen = Coordinate(latitude: 51.456, longitude: 7.012)
        let essenSued = match("essenSued", "Essen Süd S", 51.44, 7.02, "DE", ["SUBURBAN"], 0.00057, town: "Essen")
        let kraySued = match("kraySued", "Essen-Kray Süd", 51.47, 7.08, "DE", ["REGIONAL_RAIL"], 0.00025, town: "Essen")
        let reSued = match("reSued", "RE Süd Bf", 51.6, 7.2, "DE", ["REGIONAL_RAIL"], 0.0012, town: "Recklinghausen")
        let ffmSued = match("ffmSued", "Frankfurt (Main) Süd", 50.10, 8.69, "DE", ["LONG_DISTANCE", "REGIONAL_RAIL"],
                            0.008, town: "Frankfurt am Main")
        #expect(ranked("süd", [ffmSued, reSued, kraySued, essenSued], near: essen, town: "Essen").first == "essenSued")

        let frankfurt = Coordinate(latitude: 50.111, longitude: 8.682)
        let ffmOst = match("ffmOst", "Frankfurt (Main) Ostbahnhof", 50.112, 8.708, "DE", ["REGIONAL_RAIL", "SUBWAY"],
                           0.00203, town: "Frankfurt am Main")
        let ofOst = match("ofOst", "Offenbach Ost", 50.10, 8.78, "DE", ["SUBURBAN"], 0.00223, town: "Offenbach am Main")
        #expect(ranked("ost", [ofOst, ffmOst], near: frankfurt, town: "Frankfurt").first == "ffmOst")

        // The geocoder names Berlin's "Berlin (Ostbahnhof)", München's just "Ostbahnhof" (#306).
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)
        let muenchenOst = match("muenchenOst", "Ostbahnhof", 48.127, 11.605, "DE", ["HIGHSPEED_RAIL", "REGIONAL_RAIL"],
                                0.0074, town: "München")
        let berlinOst = match("berlinOst", "Berlin (Ostbahnhof)", 52.510, 13.435, "DE", ["HIGHSPEED_RAIL", "REGIONAL_RAIL"],
                              0.0050, town: "Berlin")
        #expect(ranked("ostbahnhof", [muenchenOst, berlinOst], near: berlin, town: "Berlin").first == "berlinOst")
        #expect(ranked("ostbahnhof", [berlinOst, muenchenOst], near: Coordinate(latitude: 48.137, longitude: 11.576),
                       town: "München").first == "muenchenOst")

        // Trams too: "neumarkt" in Köln.
        let cologne = Coordinate(latitude: 50.938, longitude: 6.960)
        let neumarkt = match("neumarkt", "Köln Neumarkt", 50.936, 6.947, "DE", ["TRAM", "BUS"], 0.00037, town: "Köln")
        let oberpfalz = match("oberpfalz", "Neumarkt (Oberpf)", 49.28, 11.46, "DE", ["REGIONAL_RAIL"], 0.0015,
                              town: "Neumarkt in der Oberpfalz")
        #expect(ranked("neumarkt", [oberpfalz, neumarkt], near: cologne, town: "Köln").first == "neumarkt")
        // VRS names Köln-Mülheim "Köln Mülheim Bf Mülheim".
        let koelnMuelheim = match("koelnMuelheim", "Köln Mülheim Bf Mülheim", 50.958, 7.013, "DE",
                                  ["REGIONAL_RAIL", "SUBURBAN", "TRAM", "BUS"], 0.00226, town: "Köln")
        let ruhr = match("ruhr", "Mülheim Hbf", 51.431, 6.887, "DE", ["LONG_DISTANCE", "REGIONAL_RAIL"], 0.0023,
                         town: "Mülheim an der Ruhr")
        #expect(ranked("mülheim", [ruhr, koelnMuelheim], near: cologne, town: "Köln").first == "koelnMuelheim")

        // Just "hbf" is the station nearby: Stralsund Hbf, not Berlin Hbf.
        let stralsund = Coordinate(latitude: 54.309, longitude: 13.077)
        let stralsundHbf = match("stralsundHbf", "Stralsund Hbf", 54.309, 13.077, "DE", ["LONG_DISTANCE"], 0.0015,
                                 town: "Stralsund")
        let berlinHbf = match("berlinHbf", "Berlin Hbf", 52.525, 13.369, "DE", ["LONG_DISTANCE"], 0.015, town: "Berlin")
        #expect(ranked("hbf", [berlinHbf, stralsundHbf], near: stralsund, town: nil).first == "stralsundHbf")

        let nuremberg = Coordinate(latitude: 49.452, longitude: 11.077)
        let nueAirport = match("nueAirport", "Nürnberg Flughafen", 49.4945, 11.0779, "DE", ["BUS", "SUBWAY"], 0.00133,
                               town: "Nürnberg")
        let mucAirport = match("mucAirport", "Flughafen München", 48.353, 11.785, "DE", ["SUBURBAN", "REGIONAL_RAIL"],
                               0.003, town: "Freising")
        #expect(ranked("flughafen", [mucAirport, nueAirport], near: nuremberg, town: "Nürnberg").first == "nueAirport")
        #expect(ranked("flughafen", [mucAirport, nueAirport], near: nuremberg, town: nil).first == "nueAirport")

        let vienna = Coordinate(latitude: 48.208, longitude: 16.373)
        let sopron = match("sopron", "Sopron", 47.68, 16.58, "HU", ["REGIONAL_RAIL"], 0.0011, town: "Sopron")
        let sopronBus = match("sopronBus", "Sopron, autóbusz-állomás", 47.685, 16.59, "HU", ["BUS"], 0.0031, town: "Sopron")
        #expect(ranked("sopron", [sopronBus, sopron], near: vienna, town: "Wien").first == "sopron")

        // Neuchâtel's stops (in "Neuenburg", in German) match "neuenburg" only by its German name, so
        // they don't push Neuenburg (Baden) down.
        let freiburg = Coordinate(latitude: 47.997, longitude: 7.842)
        let neuchatel = match("neuchatel", "Neuchâtel", 46.996, 6.936, "CH", ["LONG_DISTANCE", "REGIONAL_RAIL"], 0.0094,
                              town: "Neuenburg")
        let evole = match("evole", "Neuchâtel, Evole", 46.99, 6.92, "CH", ["REGIONAL_RAIL"], 0.0032, town: "Neuenburg")
        let neuenburg = match("neuenburg", "Neuenburg (Baden)", 47.815, 7.556, "DE", ["REGIONAL_RAIL"], 0.0004,
                              town: "Neuenburg am Rhein")
        #expect(ranked("neuenburg", [evole, neuchatel, neuenburg], near: freiburg, town: "Freiburg").last == "evole")
    }

    /// A town only counts as typed from its first word: "neustadt" isn't Wiener Neustadt.
    @Test func typedTownStartsWithItsFirstWord() {
        func stop(_ town: String) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: "Bahnhof", id: town, lat: 0, lon: 0, country: "DE",
                          areas: [MGeocodeMatch.Area(name: town, adminLevel: 8, isDefault: true)])
        }
        #expect(!TransitousProvider.isInTown(named: "neustadt", stop("Wiener Neustadt"), wholeWords: true))
        #expect(TransitousProvider.isInTown(named: "neustadt", stop("Neustadt an der Weinstraße"), wholeWords: true))
        #expect(TransitousProvider.isInTown(named: "frankfurt oder", stop("Frankfurt (Oder)"), wholeWords: true))
        #expect(TransitousProvider.isInTown(named: "neust", stop("Wiener Neustadt")))
    }

    /// A small town's station a bit farther away comes before a village station nearby, and a busy
    /// one far away after both; the village is still found, and first once its name is typed in full.
    @Test func searchRankPrefersBusierStationsButKeepsVillages() {
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)
        func match(_ id: String, _ name: String, _ lat: Double, _ lon: Double, _ importance: Double) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: id, lat: lat, lon: lon, country: "DE", modes: ["REGIONAL_RAIL"],
                          importance: importance)
        }
        let village = match("village", "Neudorf", 52.65, 13.80, 0.0002)
        let smallTown = match("smallTown", "Neustadt (Dosse)", 52.85, 12.45, 0.0015)
        let far = match("far", "Neustadt (Weinstr) Hbf", 49.0, 8.4, 0.004)
        func ranked(_ query: String) -> [String] {
            [far, village, smallTown].enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: query, offset: $0.offset, near: berlin)
                        > TransitousProvider.searchRank($1.element, query: query, offset: $1.offset, near: berlin) }
                .map(\.element.id)
        }
        #expect(ranked("neu") == ["smallTown", "village", "far"])

        // An S-Bahn-only halt counts a quarter of its departures: behind a regional station with fewer,
        // but still ahead of a village station.
        func rankedHits(_ query: String, _ matches: [MGeocodeMatch]) -> [String] {
            matches.enumerated()
                .sorted { TransitousProvider.searchRank($0.element, query: query, offset: $0.offset, near: berlin)
                        > TransitousProvider.searchRank($1.element, query: query, offset: $1.offset, near: berlin) }
                .map(\.element.id)
        }
        let sBahn = MGeocodeMatch(type: "STOP", name: "Neue Mühle", id: "sBahn", lat: 52.40, lon: 13.55, country: "DE",
                                  modes: ["SUBURBAN", "SUBWAY", "BUS"], importance: 0.008)
        let regional = MGeocodeMatch(type: "STOP", name: "Neuenhagen", id: "regional", lat: 52.529, lon: 13.69, country: "DE",
                                     modes: ["REGIONAL_RAIL", "SUBURBAN"], importance: 0.004)
        #expect(rankedHits("neu", [village, sBahn, regional]) == ["regional", "sBahn", "village"])
        #expect(TransitousProvider.isSuburbanOnly(["SUBURBAN", "BUS"]))
        #expect(!TransitousProvider.isSuburbanOnly(["SUBURBAN", "REGIONAL_RAIL"]))
        #expect(ranked("Neudorf").first == "village")
        #expect(TransitousProvider.sizeScore(forImportance: nil) == 0)
        #expect(TransitousProvider.sizeScore(forImportance: 0.0015) == 3)
        #expect(TransitousProvider.sizeScore(forImportance: 1) == 8)
    }

    /// A slow extra query ("Po Bahnhof") is dropped after `defaultExtraQueryDeadline` instead of holding up
    /// the whole search until `CombinedProvider` gives up on it and falls back to bahn.de's noise.
    @Test func slowExtraQueriesDontHoldUpTheSearch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowExtraGeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))

        let stations = try await provider.searchStations("Po")
        #expect(stations.map(\.id) == ["potsdamHbf"])
        // Checked against the slow answer itself, not a stopwatch, so a busy test runner can't fail it.
        #expect(!SlowExtraGeocodeProtocol.answeredSlowly.withLock { $0 })
        #expect(CombinedProvider.isShortQuery("Po "))
        #expect(!CombinedProvider.isShortQuery("Pot"))
    }

    /// "Be" in Berlin: at most three Berlin stations first, then Bern, the rest of Berlin after.
    /// The Swiss canton in "Brügg BE" isn't a whole-word match for "Be".
    @Test func shortSearchesSpreadOverTowns() {
        func match(_ id: String, town: String) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: id, id: id, lat: 0, lon: 0, country: "DE", modes: ["REGIONAL_RAIL"],
                          areas: [.init(name: town, adminLevel: 4, isDefault: true)])
        }
        let berlin = ["hbf", "suedkreuz", "ostbf", "spandau", "gesundbrunnen"].map { match($0, town: "Berlin") }
        let bern = match("bern", town: "Bern")
        let spread = TransitousProvider.spreadingTowns(berlin + [bern], query: "Be")
        #expect(spread.map(\.id) == ["hbf", "suedkreuz", "ostbf", "bern", "spandau", "gesundbrunnen"])
        // Typing the town keeps its stations together.
        #expect(TransitousProvider.spreadingTowns(berlin + [bern], query: "Berlin").map(\.id).last == "bern")

        let bruegg = MGeocodeMatch(type: "STOP", name: "Brügg BE, Bahnhof", id: "bruegg", lat: 47.12, lon: 7.28,
                                   country: "CH", modes: ["REGIONAL_RAIL"])
        #expect(TransitousProvider.textMatch(bruegg, query: "Be").whole == 0)
        #expect(TransitousProvider.textMatch(bruegg, query: "Be").matched == 1)
    }

    /// "be" near Berlin asks for Berlin Hbf and Bernau (one station per place); Bern and Bebra are
    /// too far away to be hinted.
    @Test func stationHintsFindNearbyStationsByTheirFirstLetters() throws {
        let json = #"[["Berlin Hbf",52.525,13.369,0.02],["Berlin Südkreuz",52.475,13.365,0.0097],"#
            + #"["S Bernau Bhf",52.676,13.592,0.0012],["Bern",46.949,7.439,0.05],["Bebra",50.97,9.79,0.002],"#
            + #"["S+U Potsdamer Platz Bhf (Berlin)",52.509,13.376,0.0063],["S Potsdam Hauptbahnhof",52.391,13.067,0.0038]]"#
        let hints = try JSONDecoder().decode([StationHints.Hint].self, from: Data(json.utf8))
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)
        // Bern is far, but big enough (`hubSize`) to count from anywhere; Bebra isn't.
        #expect(StationHints.names(matching: "be", near: berlin, in: hints) == ["Berlin Hbf", "S Bernau Bhf", "Bern"])
        #expect(StationHints.names(matching: "bern", near: berlin, in: hints) == ["S Bernau Bhf", "Bern"])
        #expect(StationHints.names(matching: "x", near: berlin, in: hints).isEmpty)
        #expect(StationHints.names(matching: "be", near: berlin, excluding: "Berlin", in: hints)
            == ["S Bernau Bhf", "Bern"])
        // Stations in the user's town still count when what was typed matches more than the town.
        #expect(StationHints.names(matching: "po", near: berlin, excluding: "Berlin", in: hints)
            == ["S+U Potsdamer Platz Bhf (Berlin)", "S Potsdam Hauptbahnhof"])
        // The bundled list loads.
        #expect(StationHints.all.count > 1000)

        // Big stations count from anywhere: "ham" in Berlin finds Hamburg Hbf before Hammelspring.
        let more = try JSONDecoder().decode([StationHints.Hint].self, from: Data(#"""
            [["Hamburg Hbf",53.553,10.007,0.03],["Hammelspring",52.99,13.62,0.0002],
             ["Neustadt (Dosse), Bahnhof",52.853,12.45,0.0006],["Dresden-Neustadt",51.065,13.741,0.004],
             ["Neustadt (Weinstr) Hbf",49.35,8.14,0.0022]]
            """#.utf8))
        #expect(StationHints.names(matching: "ham", near: berlin, in: more) == ["Hamburg Hbf", "Hammelspring"])
        // For longer names only nearby ones whose name starts with it: Neustadt (Dosse), not Dresden-Neustadt.
        #expect(StationHints.names(matching: "neustadt", near: berlin, nearbyOnly: true, in: more)
            == ["Neustadt (Dosse), Bahnhof"])
        #expect(TransitousProvider.nearbyStationQueries(for: "neustadt", near: berlin).count
            <= TransitousProvider.longQueryHints)
    }

    /// A typed umlaut stays one at the start of a word ("kö" for Köln, not Konstanz), a resort's title
    /// doesn't count as its place ("rathen" for Kurort Rathen), and longer names also find a station
    /// by its second word ("travem" for Lübeck-Travemünde).
    @Test func stationHintsKeepUmlautsAndLookPastTitles() throws {
        let hints = try JSONDecoder().decode([StationHints.Hint].self, from: Data(#"""
            [["Köln Hbf",50.943,6.959,0.011],["Konstanz",47.659,9.177,0.004],["Kurort Rathen Bahnhof",50.958,14.081,0.0004],
             ["Lübeck-Travemünde Strand",53.962,10.874,0.0003],["Rathenow",52.6,12.33,0.001]]
            """#.utf8))
        let freiburg = Coordinate(latitude: 47.997, longitude: 7.842)
        #expect(StationHints.names(matching: "kö", near: freiburg, in: hints) == ["Köln Hbf"])
        #expect(StationHints.names(matching: "ko", near: freiburg, in: hints).first == "Konstanz")
        let dresden = Coordinate(latitude: 51.05, longitude: 13.74)
        #expect(StationHints.names(matching: "rathen", near: dresden, nearbyOnly: true, in: hints)
            == ["Kurort Rathen Bahnhof"])
        let kiel = Coordinate(latitude: 54.32, longitude: 10.13)
        #expect(StationHints.names(matching: "travem", near: kiel, nearbyOnly: true, in: hints)
            == ["Lübeck-Travemünde Strand"])
        #expect(TransitousProvider.typedWords("kö").first?.starts == ["koe"])
        #expect(TransitousProvider.typedWords("lü").first?.isWord == false)
    }

    /// Main stations go by their own name, not the stop in front of them ("…/Münchener Straße"
    /// would match "mü") or a short one ("KA Hbf (Vorplatz)").
    @Test func mainStationsKeepTheirOwnName() throws {
        let hints = try JSONDecoder().decode([StationHints.Hint].self, from: Data(#"""
            [["Karlsruhe Hbf",48.993,8.4,0.012],["Frankfurt (M) Hbf",50.107,8.664,0.022]]
            """#.utf8))
        func station(_ name: String, _ lat: Double, _ lon: Double) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: name, lat: lat, lon: lon, country: "DE",
                          modes: ["LONG_DISTANCE", "REGIONAL_RAIL"])
        }
        let frankfurt = station("Frankfurt (Main) Hauptbahnhof/Münchener Straße", 50.1072, 8.6638)
        #expect(TransitousProvider.withMainStationName(frankfurt, hints: hints).name == "Frankfurt (M) Hbf")
        let karlsruhe = station("KA Hbf (Vorplatz)", 48.9935, 8.4005)
        #expect(TransitousProvider.withMainStationName(karlsruhe, hints: hints).name == "Karlsruhe Hbf")
        let brandenburg = station("Brandenburg, ZOB", 52.4006, 12.5636)
        let brandenburgHints = try JSONDecoder().decode([StationHints.Hint].self,
                                                        from: Data(#"[["Brandenburg, Hauptbahnhof",52.401,12.563,0.002]]"#.utf8))
        #expect(TransitousProvider.withMainStationName(brandenburg, hints: brandenburgHints).name == "Brandenburg, Hauptbahnhof")
        // Without a main station nearby in the list, the name up to "Hbf".
        let hamburg = station("Hamburg Hbf/ZOB", 53.553, 10.007)
        #expect(TransitousProvider.withMainStationName(hamburg, hints: []).name == "Hamburg Hbf")
        let leipzig = station("Leipzig Hbf", 51.345, 12.382)
        #expect(TransitousProvider.withMainStationName(leipzig, hints: hints).name == "Leipzig Hbf")
        #expect(TransitousProvider.isBetterName("Karlsruhe Hbf", than: "KA Hbf (Vorplatz)"))
    }

    /// Short words don't name a place ("st" isn't St. Gallen), typed words follow the town's order
    /// ("bad harz" is Bad Harzburg, not Bad Lauterberg im Harz), and the big town nearby counts next
    /// to a station's name ("stuttgart flughafen" for Flughafen/Messe in Leinfelden-Echterdingen).
    @Test func placesAreNamedInFullAndInOrder() {
        func stop(_ name: String, town: String, _ lat: Double = 0, _ lon: Double = 0, country: String = "DE",
                  modes: [String] = ["REGIONAL_RAIL"]) -> MGeocodeMatch {
            MGeocodeMatch(type: "STOP", name: name, id: name, lat: lat, lon: lon, country: country, modes: modes,
                          areas: [.init(name: town, adminLevel: 8, isDefault: true)])
        }
        let stGallen = stop("St. Gallen", town: "St. Gallen", country: "CH")
        #expect(!TransitousProvider.isInTown(named: "st", stGallen, wholeWords: true))
        #expect(!TransitousProvider.namesPlace("st", stGallen))
        #expect(TransitousProvider.namesPlace("st gallen", stGallen))
        #expect(TransitousProvider.isInTown(named: "bad harz", stop("Bad Harzburg", town: "Bad Harzburg"), wholeWords: true))
        #expect(!TransitousProvider.isInTown(named: "bad harz", stop("Barbis", town: "Bad Lauterberg im Harz"),
                                             wholeWords: true))
        #expect(TransitousProvider.isInTown(named: "rathen", stop("Kurort Rathen", town: "Kurort Rathen"), wholeWords: true))

        let airport = stop("Flughafen/Messe", town: "Leinfelden-Echterdingen", 48.690, 9.193, modes: ["SUBURBAN"])
        #expect(TransitousProvider.textMatch(airport, query: "stuttgart flughafen") == (matched: 2, whole: 2))
        #expect(TransitousProvider.textMatch(airport, query: "stuttgart") == (matched: 0, whole: 0))
        #expect(TransitousProvider.isInTypedPlace("stuttgart flughafen", airport))

        #expect(TransitousProvider.withoutStationWords("bahnhof zoo") == "zoo")
        #expect(TransitousProvider.withoutStationWords("hbf") == "hbf")
        #expect(TransitousProvider.placeStationQuery(for: "rathen") == "rathen Bahnhof")

        // "Airport" in Vantaa isn't a place called "airport"; "Sankt" is "St.".
        let vantaa = stop("Airport", town: "Vantaa", country: "FI", modes: ["REGIONAL_RAIL"])
        #expect(!TransitousProvider.namesPlace("airport", vantaa))
        #expect(TransitousProvider.textMatch(stop("St.Pauli", town: "Hamburg", modes: ["SUBWAY"]), query: "sankt pauli")
            == (matched: 2, whole: 2))
        #expect(TransitousProvider.typedWords("st").first?.starts == ["st"])

        // Without a location, a bus stop abroad called "Han" doesn't beat Hannover Hbf.
        let han = stop("Han", town: "Konya", country: "TR", modes: ["BUS"])
        let hannover = stop("Hannover Hbf", town: "Hannover", modes: ["LONG_DISTANCE"])
        #expect(TransitousProvider.searchRank(hannover, query: "han", offset: 1)
            > TransitousProvider.searchRank(han, query: "han", offset: 0))
    }

    @Test func extraQueriesForAliasesAndTheNearbyTown() {
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)
        #expect(TransitousProvider.aliasQuery(for: "BER ") == "Flughafen BER")
        #expect(TransitousProvider.aliasQuery(for: "bern") == nil)

        #expect(TransitousProvider.nearbyTownQuery(for: "ost ", near: berlin) == "Berlin ost")
        #expect(TransitousProvider.nearbyTownQuery(for: "ost", near: Coordinate(latitude: 48.10, longitude: 11.50)) == "München ost")
        // What was typed could be (the start of) the town itself.
        #expect(TransitousProvider.nearbyTownQuery(for: "ber", near: berlin) == nil)
        // One or two letters ask for the town itself: the geocoder finds nothing for them.
        #expect(TransitousProvider.nearbyTownQuery(for: "Be", near: berlin) == "Berlin")
        #expect(TransitousProvider.nearbyTownQuery(for: "Berlin Hbf", near: berlin) == nil)
        // No location, or no larger town nearby (Perleberg in the Prignitz).
        #expect(TransitousProvider.nearbyTownQuery(for: "ost", near: nil) == nil)
        #expect(TransitousProvider.nearbyTownQuery(for: "ost", near: Coordinate(latitude: 53.07, longitude: 11.86)) == nil)
    }

    /// The geocoder has neither Berlin's stations for "ost" nor Flughafen BER for "ber" among its hits;
    /// "Berlin ost" and "Flughafen BER" are asked for too, and only hits matching what was typed kept.
    @Test func searchStationsAsksForStationsInTheNearbyTownAndAliases() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NearbyGeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session), extraQueryDeadline: .seconds(60))
        let berlin = Coordinate(latitude: 52.52, longitude: 13.405)

        let ost = try await provider.searchStations("ost", near: berlin)
        #expect(ost.map(\.id) == ["ostbf", "ulmOst"])

        let ber = try await provider.searchStations("ber", near: berlin)
        #expect(ber.map(\.id) == ["ber", "bern"])
        #expect(!NearbyGeocodeProtocol.requestedTexts.withLock { $0 }.contains("Berlin ber"))

        // Two letters: the geocoder finds nothing, but main stations starting with them, and nearby
        // stations from the bundled list (Flughafen BER).
        let be = try await provider.searchStations("Be", near: berlin)
        #expect(be.map(\.id) == ["berlinHbf", "ber"])
        #expect(TransitousProvider.shortQueries(for: "bre") == ["bre Hbf", "bre Bahnhof"])
        #expect(TransitousProvider.shortQueries(for: "brem").isEmpty)
        #expect(TransitousProvider.shortQueries(for: "Be ") == ["Be Hbf", "Be Bahnhof"])
    }

    /// Some feeds (e.g. European rail interoperability reference data) carry an all-caps, umlaut-free
    /// alias for a station alongside its properly written local name, and the geocoder can echo back
    /// either one depending on which alias matched the query text – confirmed live for "München Hbf"
    /// (typed as ASCII "Muenchen Hbf", the API answers "MUENCHEN HBF") and "Berlin Südkreuz" (typed as
    /// "Suedkreuz", it answers "Berlin Suedkreuz"). Prefer the properly written variant either way.
    @Test func isBetterNamePrefersProperlyWrittenVariant() {
        #expect(TransitousProvider.isBetterName("München Hbf", than: "MUENCHEN HBF"))
        #expect(!TransitousProvider.isBetterName("MUENCHEN HBF", than: "München Hbf"))
        #expect(TransitousProvider.isBetterName("Berlin Südkreuz", than: "Berlin Suedkreuz"))
        #expect(!TransitousProvider.isBetterName("Berlin Suedkreuz", than: "Berlin Südkreuz"))
        // Unrelated names never get swapped just because one happens to be prettier.
        #expect(!TransitousProvider.isBetterName("Frankfurt Hbf", than: "Berlin Hbf"))
        #expect(!TransitousProvider.isBetterName("Berlin Hbf", than: "Berlin Hbf"))
        // The main station's name wins over the bus station in front of it.
        #expect(TransitousProvider.isBetterName("Brandenburg, Hauptbahnhof", than: "Brandenburg, ZOB"))
        #expect(!TransitousProvider.isBetterName("Brandenburg, ZOB", than: "Brandenburg, Hauptbahnhof"))
    }

    /// A cross-border ICE/Railjet (Munich–Bologna) is listed twice: Deutsche Bahn's own feed only
    /// models it up to the border and calls it "Kufstein" (matching its own last stop), while ÖBB's
    /// feed for the identical physical train correctly keeps "Bologna" as the headsign. The merge
    /// should keep the row that names the real destination, not the one stuck at the border.
    @Test func stopTimesMergeBorderSplitDuplicate() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "München Hbf", "stopId": "at:1", "lat": 48.14, "lon": 11.56,
                       "scheduledDeparture": "2026-09-18T11:22:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Bologna, Stazione di Bologna Centrale",
             "tripFrom": {"name": "München Hbf", "lat": 48.14, "lon": 11.56},
             "tripTo": {"name": "Kufstein Bahnhof", "lat": 47.58, "lon": 12.16},
             "tripId": "at-trip", "displayName": "RJ 87", "agencyName": "Deutsche Bahn AG"},
            {"place": {"name": "München Hbf", "stopId": "de:1", "lat": 48.14, "lon": 11.56,
                       "scheduledDeparture": "2026-09-18T11:22:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Kufstein",
             "tripFrom": {"name": "München Hbf", "lat": 48.14, "lon": 11.56},
             "tripTo": {"name": "Kufstein", "lat": 47.58, "lon": 12.16},
             "tripId": "de-trip", "displayName": "ICE 87", "agencyName": "DB Fernverkehr AG"}
        ]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let merged = TransitousProvider.mergeBorderSplitDuplicates(response.stopTimes, kind: .departures)
        #expect(merged.count == 1)
        #expect(merged.first?.tripId == "at-trip")
        let entries = merged.compactMap { $0.toEntry(kind: .departures) }
        #expect(entries.first?.otherEnd == "Bologna, Stazione di Bologna Centrale")
    }

    /// Two genuinely different trains sharing a number by coincidence (or two rows that both/neither
    /// know a continuation) must not be merged away.
    @Test func stopTimesKeepsAmbiguousOrDistinctRows() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "München Hbf", "stopId": "a:1", "lat": 48.14, "lon": 11.56,
                       "scheduledDeparture": "2026-09-18T11:22:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Kufstein",
             "tripTo": {"name": "Kufstein", "lat": 47.58, "lon": 12.16},
             "tripId": "a", "displayName": "ICE 87", "agencyName": "DB Fernverkehr AG"},
            {"place": {"name": "München Hbf", "stopId": "b:1", "lat": 48.14, "lon": 11.56,
                       "scheduledDeparture": "2026-09-18T12:22:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Kufstein",
             "tripTo": {"name": "Kufstein", "lat": 47.58, "lon": 12.16},
             "tripId": "b", "displayName": "ICE 87", "agencyName": "DB Fernverkehr AG"}
        ]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let merged = TransitousProvider.mergeBorderSplitDuplicates(response.stopTimes, kind: .departures)
        #expect(merged.count == 2)
    }

    /// ICE 171 Hamburg-Altona → Praha (2026-10-17): DB's trip ends at Děčín at 9:53, the Czech "RJ 171" leaves
    /// there at 9:57 for Praha. The train's page shows one run, named as the Railjet.
    @Test func joinsTheTripThatCarriesOnAtTheBorder() throws {
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
        func stop(_ id: String, _ name: String, arrival: String?, departure: String?, platform: String? = nil) -> Stopover {
            Stopover(station: Station(id: id, name: name, coordinate: nil, evaNumber: nil, source: .transitous),
                     arrival: arrival.map { TimeInfo(planned: date($0), actual: nil) },
                     departure: departure.map { TimeInfo(planned: date($0), actual: nil) },
                     arrivalPlatform: nil, departurePlatform: platform.map { PlatformInfo(planned: $0, actual: nil) }, cancelled: false)
        }
        let ice = Line(name: "ICE 171", number: "171", product: .highSpeed, operatorName: "DB Fernverkehr AG")
        let rj = Line(name: "RJ 171", number: "171", product: .highSpeed, operatorName: "Ceske Drahy")
        let first = Trip(id: "20261017_05:17_de-DELFI_3440687806", line: ice, direction: "Decin hl.n.", stopovers: [
            stop("de-DELFI_de:02000:8002553", "Hamburg-Altona", arrival: nil, departure: "2026-10-17T03:17:00Z"),
            stop("de-DELFI_de:11000:8011160", "Berlin Hbf", arrival: "2026-10-17T05:56:00Z", departure: "2026-10-17T05:59:00Z"),
            stop("de-DELFI_000005400003", "Decin hl.n.", arrival: "2026-10-17T07:53:00Z", departure: nil),
        ], cancelled: false, remarks: [], source: .transitous)
        let next = Trip(id: "20261017_09:57_de-DELFI_3440674823", line: rj, direction: "Praha hl.n.", stopovers: [
            stop("de-DELFI_000005400003", "Decin hl.n.", arrival: nil, departure: "2026-10-17T07:57:00Z", platform: "1"),
            stop("de-DELFI_000005400007", "Usti nad Labem hl.n.", arrival: "2026-10-17T08:18:00Z", departure: "2026-10-17T08:20:00Z"),
            stop("de-DELFI_000005400014", "Praha hl.n.", arrival: "2026-10-17T09:25:00Z", departure: nil),
        ], cancelled: false, remarks: [], source: .transitous)

        #expect(TransitousProvider.mayEndAtBorder(first))
        // One ending at a German stop is whole already.
        var german = first
        german.stopovers = Array(first.stopovers.dropLast())
        #expect(!TransitousProvider.mayEndAtBorder(german))

        let joined = try #require(TransitousProvider.joining(first, with: next))
        #expect(joined.id == first.id)
        #expect(joined.stopovers.map(\.station.name) == ["Hamburg-Altona", "Berlin Hbf", "Decin hl.n.", "Usti nad Labem hl.n.", "Praha hl.n."])
        // Děčín arrives with DB's trip and leaves with the Czech one.
        let border = joined.stopovers[2]
        #expect(border.arrival?.planned == date("2026-10-17T07:53:00Z"))
        #expect(border.departure?.planned == date("2026-10-17T07:57:00Z"))
        #expect(border.departurePlatform?.planned == "1")
        #expect(joined.destination?.name == "Praha hl.n.")
        #expect(joined.direction == "Praha hl.n.")
        #expect(joined.line?.name == "RJ 171")
        #expect(joined.line?.alternateName == "ICE 171")

        // A trip that starts elsewhere is not the continuation.
        let elsewhere = Trip(id: "x", line: rj, direction: nil, stopovers: Array(next.stopovers.dropFirst()), cancelled: false,
                             remarks: [], source: .transitous)
        #expect(TransitousProvider.joining(first, with: elsewhere) == nil)
    }

    /// EC 47 Berlin → Warszawa (2026-10-26): DB's trip ends at Rzepin, PKP's "EIC 47" runs from Frankfurt (Oder).
    /// It is joined from Rzepin on, and the train keeps DB's name.
    @Test func joinsAContinuationThatStartsBeforeTheBorder() throws {
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
        func stop(_ id: String, _ name: String, arrival: String?, departure: String?, at coordinate: Coordinate? = nil) -> Stopover {
            Stopover(station: Station(id: id, name: name, coordinate: coordinate, evaNumber: nil, source: .transitous),
                     arrival: arrival.map { TimeInfo(planned: date($0), actual: nil) },
                     departure: departure.map { TimeInfo(planned: date($0), actual: nil) },
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let frankfurt = Coordinate(latitude: 52.336, longitude: 14.546), rzepin = Coordinate(latitude: 52.350, longitude: 14.815)
        let warszawa = Coordinate(latitude: 52.251, longitude: 21.052)
        let first = Trip(id: "20261026_11:44_de-DELFI_1", line: Line(name: "EC 47", number: "47", product: .longDistance, operatorName: "DB Fernverkehr AG"),
                         direction: "Rzepin", stopovers: [
            stop("de-DELFI_de:11000:8011102", "Berlin Gesundbrunnen", arrival: nil, departure: "2026-10-26T10:44:00Z"),
            stop("de-DELFI_de:12053:8010113", "Frankfurt (Oder)", arrival: "2026-10-26T11:47:00Z", departure: "2026-10-26T11:50:00Z"),
            stop("de-DELFI_pl:unknown:EVANR-5100082", "Rzepin", arrival: "2026-10-26T12:07:00Z", departure: nil, at: rzepin),
        ], cancelled: false, remarks: [], source: .transitous)
        var next = Trip(id: "pkp-eic47", line: Line(name: "EIC 47 Berlin-Warszawa-Express", number: "47", product: .longDistance, operatorName: "PKP Intercity"),
                        direction: "Warszawa Wschodnia", stopovers: [
            stop("pl-PKP-Intercity_1", "Frankfurt (Oder)", arrival: nil, departure: "2026-10-26T11:50:00Z", at: frankfurt),
            stop("pl-PKP-Intercity_2", "Rzepin", arrival: "2026-10-26T12:07:00Z", departure: "2026-10-26T12:11:00Z", at: rzepin),
            stop("pl-PKP-Intercity_3", "Warszawa Wschodnia", arrival: "2026-10-26T16:30:00Z", departure: nil, at: warszawa),
        ], cancelled: false, remarks: [], source: .transitous)
        next.geometry = [frankfurt, rzepin, warszawa]

        let joined = try #require(TransitousProvider.joining(first, with: next))
        #expect(joined.stopovers.map(\.station.name) == ["Berlin Gesundbrunnen", "Frankfurt (Oder)", "Rzepin", "Warszawa Wschodnia"])
        #expect(joined.stopovers[2].departure?.planned == date("2026-10-26T12:11:00Z"))
        #expect(joined.line?.name == "EC 47")
        #expect(joined.direction == "Warszawa Wschodnia")
        // The map line goes on from Rzepin, not back to Frankfurt (Oder).
        #expect(joined.geometry == [rzepin, warszawa])
        // One ending at the border carries nothing on.
        var ending = next
        ending.stopovers = Array(next.stopovers.prefix(2))
        #expect(TransitousProvider.joining(first, with: ending) == nil)
    }

    /// EC 47 in a search Berlin Gesundbrunnen → Frankfurt (Oder): DB's feed says "Rzepin", where its trip ends.
    /// The leg goes where the trip carrying on there goes, looked up once per train.
    @Test func searchLegsGoBeyondTheBorder() async throws {
        let json = """
        [{"mode": "LONG_DISTANCE", "startTime": "2026-10-27T10:44:00Z", "endTime": "2026-10-27T11:47:00Z",
          "from": {"name": "Berlin Gesundbrunnen", "stopId": "de-DELFI_de:11000:900007102", "lat": 52.55, "lon": 13.39},
          "to": {"name": "Frankfurt (Oder)", "stopId": "de-DELFI_de:12053:900360000", "lat": 52.34, "lon": 14.55},
          "tripTo": {"name": "Rzepin", "stopId": "de-DELFI_pl:unknown:EVANR-5100082", "lat": 52.35, "lon": 14.815,
                     "scheduledArrival": "2026-10-27T12:07:00Z"},
          "headsign": "Rzepin", "tripId": "20261027_11:44_de-DELFI_3448697619", "displayName": "IC 47", "tripShortName": "IC 47"},
         {"mode": "LONG_DISTANCE", "startTime": "2026-10-27T10:44:00Z", "endTime": "2026-10-27T11:47:00Z",
          "from": {"name": "Berlin Gesundbrunnen", "stopId": "de-DELFI_de:11000:900007102", "lat": 52.55, "lon": 13.39},
          "to": {"name": "Frankfurt (Oder)", "stopId": "de-DELFI_de:12053:900360000", "lat": 52.34, "lon": 14.55},
          "tripTo": {"name": "Rzepin", "stopId": "de-DELFI_pl:unknown:EVANR-5100082", "lat": 52.35, "lon": 14.815,
                     "scheduledArrival": "2026-10-27T12:07:00Z"},
          "headsign": "Rzepin", "tripId": "20261027_11:44_de-DELFI_3448697619", "displayName": "IC 47", "tripShortName": "IC 47"},
         {"mode": "LONG_DISTANCE", "startTime": "2026-10-27T09:00:00Z", "endTime": "2026-10-27T10:00:00Z",
          "from": {"name": "Berlin Hbf", "stopId": "de-DELFI_de:11000:900003201", "lat": 52.52, "lon": 13.37},
          "to": {"name": "Hamburg Hbf", "stopId": "de-DELFI_de:02000:8002549", "lat": 53.55, "lon": 10.0},
          "tripTo": {"name": "Hamburg-Altona", "stopId": "de-DELFI_de:02000:8002553", "lat": 53.55, "lon": 9.93,
                     "scheduledArrival": "2026-10-27T10:10:00Z"},
          "headsign": "Hamburg-Altona", "tripId": "20261027_10:00_de-DELFI_1", "displayName": "ICE 802", "tripShortName": "ICE 802"}]
        """
        let legs = try JSONDecoding.decoder.decode([MLeg].self, from: Data(json.utf8))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RzepinStopTimesProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))
        // A deadline the busy CI runner can't miss: the mock answers at once, the usual 2 s only time the runner.
        let directions = await provider.directionsBeyondBorder(of: legs, deadline: .seconds(120))
        #expect(directions == ["20261027_11:44_de-DELFI_3448697619": "Warszawa Wschodnia"])
        // One request for the train; a German one is left alone, and the answer is remembered.
        #expect(RzepinStopTimesProtocol.requests.withLock { $0 } == 1)
        _ = await provider.directionsBeyondBorder(of: legs)
        #expect(RzepinStopTimesProtocol.requests.withLock { $0 } == 1)
    }

    /// RJ 171 (2026-10-17): DB's data has the delay in Czechia (Děčín +11, Praha +10), Transitous' trip of the Czech
    /// railways has no live time at all. bahn.expert's fills the Czech stops, and only those.
    @Test func fillsCzechLiveTimesFromBahnExpert() {
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
        func time(_ value: String, actual: String? = nil) -> TimeInfo { TimeInfo(planned: date(value), actual: actual.map(date)) }
        func stop(_ id: String, arrival: TimeInfo?, departure: TimeInfo?) -> Stopover {
            Stopover(station: Station(id: id, name: id, coordinate: nil, evaNumber: nil, source: .transitous),
                     arrival: arrival, departure: departure, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let stops = [
            stop("de-DELFI_de:14612:8010022", arrival: time("2026-10-17T07:35:00Z"), departure: time("2026-10-17T07:37:00Z")),
            stop("de-DELFI_000005400003", arrival: time("2026-10-17T07:53:00Z"), departure: time("2026-10-17T07:57:00Z")),
            stop("de-DELFI_000005400019", arrival: time("2026-10-17T08:11:00Z"), departure: time("2026-10-17T08:13:00Z")),
            stop("de-DELFI_000005400014", arrival: time("2026-10-17T09:25:00Z", actual: "2026-10-17T09:31:00Z"), departure: nil),
        ]
        func entry(_ eva: String, _ planned: String, _ actual: String, _ side: ExpertTimes.Side) -> ExpertTimes.Entry {
            .init(eva: eva, planned: date(planned), actual: date(actual), side: side)
        }
        let times = ExpertTimes(entries: [
            entry("8010022", "2026-10-17T07:35:00Z", "2026-10-17T07:47:00Z", .arrival),
            entry("5400003", "2026-10-17T07:53:00Z", "2026-10-17T08:04:00Z", .arrival),
            entry("5400003", "2026-10-17T07:57:00Z", "2026-10-17T08:07:00Z", .departure),
            entry("5400019", "2026-10-17T08:11:00Z", "2026-10-17T08:21:00Z", .arrival),
            entry("5400019", "2026-10-17T08:13:00Z", "2026-10-17T08:23:00Z", .departure),
            entry("5400014", "2026-10-17T09:25:00Z", "2026-10-17T09:35:00Z", .arrival),
        ])

        let filled = BahnExpertClient.fillingCzechLiveTimes(in: stops, from: times)
        // Czechia gets DB's times; a German stop is left to the sources that know it.
        #expect(filled[0].arrival?.actual == nil)
        #expect(filled[1].arrival?.actual == date("2026-10-17T08:04:00Z"))
        #expect(filled[1].departure?.actual == date("2026-10-17T08:07:00Z"))
        #expect(filled[2].departure?.actual == date("2026-10-17T08:23:00Z"))
        // A live time the stop has stays.
        #expect(filled[3].arrival?.actual == date("2026-10-17T09:31:00Z"))
        // Two stops at one time on a side can't be told apart by time alone.
        let twice = ExpertTimes(entries: [
            entry("1", "2026-10-17T07:53:00Z", "2026-10-17T08:04:00Z", .arrival), entry("2", "2026-10-17T07:53:00Z", "2026-10-17T08:09:00Z", .arrival),
        ])
        #expect(BahnExpertClient.fillingCzechLiveTimes(in: stops, from: twice)[1].arrival?.actual == nil)
    }

    /// Where the train carries on: the row of the same number leaving the border stop within ten minutes.
    @Test func findsTheTripThatCarriesOnAtTheBorder() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "Decin hl.n.", "stopId": "de-DELFI_000005400003", "lat": 50.77, "lon": 14.2,
                       "scheduledDeparture": "2026-10-17T07:57:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Praha hl.n.", "tripId": "rj171", "displayName": "RJ 171", "agencyName": "Ceske Drahy"},
            {"place": {"name": "Decin hl.n.", "stopId": "de-DELFI_000005400003", "lat": 50.77, "lon": 14.2,
                       "scheduledDeparture": "2026-10-17T09:57:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Praha hl.n.", "tripId": "rj171-later", "displayName": "RJ 171", "agencyName": "Ceske Drahy"},
            {"place": {"name": "Decin hl.n.", "stopId": "de-DELFI_000005400003", "lat": 50.77, "lon": 14.2,
                       "scheduledDeparture": "2026-10-17T07:58:00Z"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Wien Hbf", "tripId": "rj173", "displayName": "RJ 173", "agencyName": "Ceske Drahy"}
        ]}
        """
        let stopTimes = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8)).stopTimes
        let arrival = ISO8601DateFormatter().date(from: "2026-10-17T07:53:00Z")!
        let found = TransitousProvider.continuationCandidate(of: "ice171", number: "171", product: .highSpeed, arrivingAt: arrival, in: stopTimes)
        #expect(found?.tripId == "rj171")
        // Nothing carries on when the only RJ 171 leaves hours later.
        #expect(TransitousProvider.continuationCandidate(of: "ice171", number: "171", product: .highSpeed, arrivingAt: arrival,
                                                         in: Array(stopTimes[1...])) == nil)
    }

    /// EC 55 Berlin → Kraków (2026-10-24): DELFI's trip ends at Rzepin and carries on as "96", trip "000055".
    /// PKP's "IC 55 Odra" leaves Rzepin at the same time but comes from Frankfurt (Oder), so it can't be joined.
    @Test func findsTheContinuationByTripNumberStartingAtTheBorder() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "Rzepin", "stopId": "pl-PKP-Intercity_25809_5_32", "lat": 52.35, "lon": 14.815,
                       "scheduledArrival": "2026-10-24T16:09:00Z", "scheduledDeparture": "2026-10-24T16:11:00Z"},
             "mode": "LONG_DISTANCE", "headsign": "Kraków Główny", "tripId": "pkp55", "displayName": "IC 55 Odra",
             "tripShortName": "55", "agencyName": "PKP Intercity"},
            {"place": {"name": "Rzepin", "stopId": "de-DELFI_pl:unknown:EVANR-5100082", "lat": 52.35, "lon": 14.815,
                       "scheduledDeparture": "2026-10-24T16:11:00Z"},
             "mode": "LONG_DISTANCE", "headsign": "Krakow Glowny", "tripId": "delfi96", "displayName": "96",
             "tripShortName": "000055", "agencyName": "PKP Intercity"}
        ]}
        """
        let stopTimes = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8)).stopTimes
        let arrival = ISO8601DateFormatter().date(from: "2026-10-24T16:09:00Z")!
        let found = TransitousProvider.continuationCandidate(of: "ec55", number: "55", product: .longDistance, arrivingAt: arrival, in: stopTimes)
        #expect(found?.tripId == "delfi96")
        // Without it, the train under its number alone is still found.
        #expect(TransitousProvider.continuationCandidate(of: "ec55", number: "55", product: .longDistance, arrivingAt: arrival,
                                                         in: Array(stopTimes.prefix(1)))?.tripId == "pkp55")
    }

    /// ICE 146 Berlin–Amsterdam at Berlin Hbf: DB's feed has it ending in Hengelo (with realtime),
    /// NS's feed starting in Berlin and ending in Amsterdam (without). Neither headsign goes beyond
    /// its own trip, but same number, time and track are the same train: one row, the live one.
    @Test func stopTimesMergeSameTrainFromTwoFeeds() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "Berlin Hbf", "stopId": "nl:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:09:00Z", "departure": "2026-10-06T07:09:00Z",
                       "scheduledTrack": "6"},
             "mode": "HIGHSPEED_RAIL", "realTime": false, "headsign": "Amsterdam Centraal",
             "tripFrom": {"name": "Berlin Hbf", "lat": 52.52, "lon": 13.37},
             "tripTo": {"name": "Amsterdam Centraal", "lat": 52.38, "lon": 4.9},
             "tripId": "nl-trip", "routeShortName": "ICE", "tripShortName": "146", "displayName": "ICE 146",
             "agencyName": "NS International"},
            {"place": {"name": "S+U Berlin Hauptbahnhof", "stopId": "de:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:09:00Z", "departure": "2026-10-06T07:12:00Z",
                       "scheduledTrack": "6", "track": "6"},
             "mode": "HIGHSPEED_RAIL", "realTime": true, "headsign": "Hengelo",
             "tripFrom": {"name": "S Südkreuz Bhf (Berlin)", "lat": 52.48, "lon": 13.37},
             "tripTo": {"name": "Hengelo", "lat": 52.26, "lon": 6.79},
             "tripId": "de-trip", "routeShortName": "77", "tripShortName": "ICE 146", "displayName": "ICE 146",
             "agencyName": "DB Fernverkehr AG"},
            {"place": {"name": "Berlin Hbf", "stopId": "nl:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T09:09:00Z", "scheduledTrack": "6"},
             "mode": "HIGHSPEED_RAIL", "headsign": "Amsterdam Centraal",
             "tripTo": {"name": "Amsterdam Centraal", "lat": 52.38, "lon": 4.9},
             "tripId": "nl-144", "displayName": "ICE 144", "agencyName": "NS International"}
        ]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let merged = TransitousProvider.mergeBorderSplitDuplicates(response.stopTimes, kind: .departures)
        #expect(merged.map(\.tripId) == ["de-trip", "nl-144"])
        let entry = try #require(merged.first?.toEntry(kind: .departures))
        #expect(entry.time.actual != nil)
    }

    /// Local lines share their "number" between both directions; two S5 at the same minute stay apart.
    @Test func stopTimesKeepsLocalTrainsWithSameLineAndTime() throws {
        let json = """
        {"stopTimes": [
            {"place": {"name": "Berlin Hbf", "stopId": "a:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:11:00Z"},
             "mode": "SUBURBAN", "realTime": true, "headsign": "Berlin-Mahlsdorf",
             "tripTo": {"name": "Berlin-Mahlsdorf", "lat": 52.5, "lon": 13.6},
             "tripId": "s5-east", "displayName": "S5", "agencyName": "S-Bahn Berlin"},
            {"place": {"name": "Berlin Hbf", "stopId": "a:2", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:11:00Z"},
             "mode": "SUBURBAN", "headsign": "Westkreuz",
             "tripTo": {"name": "Westkreuz", "lat": 52.5, "lon": 13.28},
             "tripId": "s5-west", "displayName": "S5", "agencyName": "S-Bahn Berlin"}
        ]}
        """
        let response = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8))
        let merged = TransitousProvider.mergeBorderSplitDuplicates(response.stopTimes, kind: .departures)
        #expect(merged.count == 2)
    }

    /// A single stitched itinerary leg (München–Innsbruck) riding the German feed's border-truncated
    /// trip still reaches the real destination as its `to`, but the trip's own `headsign` only names
    /// the border stop, which then shows up as one of this same leg's intermediate stops. The leg's
    /// direction should read the true destination, not the stop it already passes through.
    @Test func legDirectionIgnoresHeadsignThatIsJustAnIntermediateStop() throws {
        let json = """
        {"mode": "HIGHSPEED_RAIL",
         "from": {"name": "München Ostbahnhof", "lat": 48.13, "lon": 11.6},
         "to": {"name": "Innsbruck Hauptbahnhof", "lat": 47.26, "lon": 11.4},
         "startTime": "2026-09-17T11:55:00Z", "endTime": "2026-09-17T13:31:00Z",
         "headsign": "Kufstein", "tripId": "de-trip", "displayName": "ICE 87",
         "intermediateStops": [
            {"name": "Rosenheim", "lat": 47.85, "lon": 12.13},
            {"name": "Kufstein", "lat": 47.58, "lon": 12.16},
            {"name": "Wörgl Hbf", "lat": 47.48, "lon": 12.06}
         ]}
        """
        let leg = try JSONDecoding.decoder.decode(MLeg.self, from: Data(json.utf8)).toLeg()
        #expect(leg.destination.name == "Innsbruck Hauptbahnhof")
        #expect(leg.direction == "Innsbruck Hbf")
    }

    /// A leg that genuinely terminates where its headsign says must keep that headsign as-is.
    @Test func legDirectionKeepsHeadsignMatchingRealDestination() throws {
        let json = """
        {"mode": "HIGHSPEED_RAIL",
         "from": {"name": "München Hbf", "lat": 48.14, "lon": 11.56},
         "to": {"name": "Kufstein", "lat": 47.58, "lon": 12.16},
         "startTime": "2026-09-17T11:22:00Z", "endTime": "2026-09-17T13:07:00Z",
         "headsign": "Kufstein", "tripId": "de-trip", "displayName": "ICE 87",
         "intermediateStops": [{"name": "Rosenheim", "lat": 47.85, "lon": 12.13}]}
        """
        let leg = try JSONDecoding.decoder.decode(MLeg.self, from: Data(json.utf8)).toLeg()
        #expect(leg.direction == "Kufstein")
    }

    @Test func plan() throws {
        let response = try fixture("transitous-plan", as: MPlanResponse.self)
        let journey = Journey(legs: try #require(response.itineraries.first).legs.map { $0.toLeg() }, source: .transitous)
        let transit = journey.transitLegs
        #expect(transit.count == 2)
        #expect(transit[0].line?.name == "ICE 224")
        #expect(transit[0].line?.number == "224")
        #expect(transit[0].line?.product == .highSpeed)
        #expect(transit[0].departure.delayMinutes == 40)
        #expect(transit[0].stopovers.count >= 3)
        #expect(response.nextPageCursor != nil)
    }

    @Test func trip() throws {
        let itinerary = try fixture("transitous-trip", as: MItinerary.self)
        let leg = try #require(itinerary.legs.first).toLeg()
        #expect(leg.origin.name == "München Hbf")
        #expect(leg.stopovers.count == 14)
    }

    private func mergeTestLeg(_ line: String?, number: String? = nil, from: (String, Double, Double),
                              to: (String, Double, Double), departure: String, arrival: String,
                              isWalking: Bool = false, product: Product = .highSpeed) -> Leg {
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
        func station(_ place: (String, Double, Double)) -> Station {
            Station(id: place.0, name: place.0, coordinate: Coordinate(latitude: place.1, longitude: place.2),
                    evaNumber: nil, source: .transitous)
        }
        return Leg(origin: station(from), destination: station(to),
                   departure: TimeInfo(planned: date(departure), actual: nil),
                   arrival: TimeInfo(planned: date(arrival), actual: nil),
                   departurePlatform: nil, arrivalPlatform: nil, tripId: nil,
                   line: line.map { Line(name: $0, number: number, product: product, operatorName: nil) },
                   direction: nil, isWalking: isWalking, cancelled: false, stopovers: [], remarks: [],
                   source: .transitous)
    }

    /// Real-world case: an Amsterdam–Hannover ICE 243 crossing the border at Rheine, where the Dutch
    /// feed's trip ends at "Rheine" (52.2763, 7.4342) and the German feed's own trip for the very same
    /// physical train picks up at "Rheine, Bahnhof" (52.2760, 7.4348) ~50 m away – modelled as a short
    /// walk leg between the two train legs rather than a direct hand-off. Left unmerged, the planner
    /// shows ICE 243 twice with a spurious "change at Rheine" in between.
    @Test func mergeThroughTrainLegsFoldsShortWalkBetweenSameTrainAcrossABorder() {
        let firstHalf = mergeTestLeg("ICE 243", number: "243", from: ("Amsterdam Centraal", 52.379, 4.899),
                                     to: ("Rheine", 52.2763, 7.4342), departure: "2026-09-21T16:00:00Z", arrival: "2026-09-21T18:24:00Z")
        let walk = mergeTestLeg(nil, from: ("Rheine", 52.2763, 7.4342), to: ("Rheine, Bahnhof", 52.2760, 7.4348),
                                departure: "2026-09-21T18:24:00Z", arrival: "2026-09-21T18:26:00Z", isWalking: true)
        let secondHalf = mergeTestLeg("ICE 243", number: "243", from: ("Rheine, Bahnhof", 52.2760, 7.4348),
                                      to: ("Hannover Hbf", 52.377, 9.742), departure: "2026-09-21T18:26:00Z", arrival: "2026-09-21T20:01:00Z")

        let merged = TransitousProvider.mergeThroughTrainLegs([firstHalf, walk, secondHalf])

        #expect(merged.count == 1)
        let ride = merged.first
        #expect(ride?.origin.name == "Amsterdam Centraal")
        #expect(ride?.destination.name == "Hannover Hbf")
        #expect(ride?.arrival.planned == secondHalf.arrival.planned)
    }

    /// bahn.de's connections name all operators in one "BEF" attribute (RJ 385, ECE 393, 2026-10-07).
    @Test func splitsCommaSeparatedOperators() throws {
        #expect(BahnDeClient.operatorNames(in: "Dänische Staatsbahnen, DB Fernverkehr AG, Ceske Drahy")
                == ["Dänische Staatsbahnen", "DB Fernverkehr AG", "Ceske Drahy"])
        #expect(BahnDeClient.operatorNames(in: "České dráhy, a.s.") == ["České dráhy, a.s."])
        #expect(BahnDeClient.operatorNames(in: "DB Regio AG Südost, Ceske Drahy") == ["DB Regio AG Südost", "Ceske Drahy"])
        let attributes = [BahnDeClient.JourneyDetails.Attribute(key: "BEF", value: "Dänische Staatsbahnen, DB Fernverkehr AG, Ceske Drahy",
                                                                teilstreckenHinweis: nil)]
        let operators = BahnDeClient.operators(in: attributes)
        #expect(operators.map { OperatorBrand(operatorName: $0.name) } == [.dsb, .db, .cd])

        // With the stops naming the same three, their sections win.
        var details = try fixture("bahnde-fahrt-rj383", as: BahnDeClient.JourneyDetails.self)
        details.zugattribute = attributes
        #expect(BahnDeClient.operators(of: details).map(\.section?.from) == ["Koebenhavn H", "Schleswig", "Decin hl.n."])
    }

    /// RJ 175 Berlin → Praha-Holešovice +31, then walk, metro C and walk on their planned times
    /// (2026-10-07): the bar keeps the legs in order, the ones the train runs into pushed back.
    @Test func barSpansNeverOverlap() {
        let train = mergeTestLeg("RJ 175", number: "175", from: ("Berlin Hbf", 52.525, 13.369), to: ("Praha-Holesovice", 50.110, 14.440),
                                 departure: "2026-10-07T09:28:00Z", arrival: "2026-10-07T13:15:00Z")
        var late = train
        late.departure.actual = late.departure.planned.addingTimeInterval(31 * 60)
        late.arrival.actual = late.arrival.planned.addingTimeInterval(31 * 60)
        let walk = mergeTestLeg(nil, from: ("Praha-Holesovice", 50.110, 14.440), to: ("Nádraží Holešovice", 50.109, 14.439),
                                departure: "2026-10-07T13:15:00Z", arrival: "2026-10-07T13:20:00Z", isWalking: true)
        let metro = mergeTestLeg("C", from: ("Nádraží Holešovice", 50.109, 14.439), to: ("Hlavní nádraží", 50.083, 14.435),
                                 departure: "2026-10-07T13:20:00Z", arrival: "2026-10-07T13:25:00Z", product: .subway)

        let onTime = Journey(legs: [train, walk, metro], source: .transitous).barSpans
        #expect(onTime.map(\.start) == [train.departure.planned, walk.departure.planned, metro.departure.planned])

        let spans = Journey(legs: [late, walk, metro], source: .transitous).barSpans
        #expect(spans[0].end == late.arrival.best)
        #expect(spans[1].start == late.arrival.best && spans[1].duration == 5 * 60)
        #expect(spans[2].start == spans[1].end && spans[2].duration == 5 * 60)
    }

    /// Real-world RJ 383 København → Praha (2026-10-07): Transitous changed at Děčín from DB's or DSB's
    /// copy of the train to the Czech feed's "Ex5 (rj 383)", which is long-distance there while DB's
    /// is high-speed. It's one train, not a change.
    @Test func mergeThroughTrainLegsJoinsHighSpeedAndLongDistanceCopiesOfOneTrain() {
        let german = mergeTestLeg("RJ 383", number: "383", from: ("Berlin Hbf", 52.525, 13.369),
                                  to: ("Decin hl.n.", 50.77341, 14.20125), departure: "2026-10-07T11:28:00Z", arrival: "2026-10-07T13:53:00Z")
        let czech = mergeTestLeg("RJ 383", number: "383", from: ("Děčín hlavní nádraží", 50.77346, 14.20110),
                                 to: ("Praha hlavní nádraží", 50.08309, 14.43598), departure: "2026-10-07T13:57:00Z",
                                 arrival: "2026-10-07T15:25:00Z", product: .longDistance)

        let merged = TransitousProvider.mergeThroughTrainLegs([german, czech])

        #expect(merged.count == 1)
        #expect(merged.first?.origin.name == "Berlin Hbf")
        #expect(merged.first?.destination.name == "Praha hlavní nádraží")
        #expect(merged.first?.line?.product == .highSpeed)
    }

    /// The same number as a regional train is still another train.
    @Test func mergeThroughTrainLegsKeepsRegionalTrainWithSameNumber() {
        let train = mergeTestLeg("RJ 383", number: "383", from: ("Berlin Hbf", 52.525, 13.369),
                                 to: ("Decin hl.n.", 50.77341, 14.20125), departure: "2026-10-07T11:28:00Z", arrival: "2026-10-07T13:53:00Z")
        let regional = mergeTestLeg("Os 383", number: "383", from: ("Decin hl.n.", 50.77341, 14.20125),
                                    to: ("Usti nad Labem hl.n.", 50.6596, 14.0446), departure: "2026-10-07T13:57:00Z",
                                    arrival: "2026-10-07T14:20:00Z", product: .regional)

        #expect(TransitousProvider.mergeThroughTrainLegs([train, regional]).count == 2)
    }

    /// The Railjet København → Praha as two feeds in Transitous name it: DSB's (Rejseplanen) a regional
    /// "RJ" with the number only in the trip code, the Czech one (CZPTT) after its line, "Ex5 (rj 383)".
    /// Both are the high-speed/long-distance "RJ 383"; Czech lines with other trains keep their name.
    @Test func lineNamesOfTheRailjetFromKobenhavn() {
        let dsb = MLineInfo(mode: "REGIONAL_RAIL", displayName: "RJ", routeShortName: "RJ", tripShortName: "000383", agencyName: "DSB").toLine()
        #expect(dsb.name == "RJ 383")
        #expect(dsb.number == "383")
        #expect(dsb.product == .highSpeed)

        let czech = MLineInfo(mode: "LONG_DISTANCE", displayName: "Ex5 (rj 383)", routeShortName: "Ex5", tripShortName: "rj 383",
                              agencyName: "České dráhy, a.s.").toLine()
        #expect(czech.name == "RJ 383")
        #expect(czech.number == "383")
        #expect(czech.product == .longDistance)

        let euroCity = MLineInfo(mode: "LONG_DISTANCE", displayName: "Ex2 (EC 223)", routeShortName: "Ex2", tripShortName: "EC 223",
                                 agencyName: "České dráhy, a.s.").toLine()
        #expect(euroCity.name == "EC 223")

        let fastTrain = MLineInfo(mode: "REGIONAL_RAIL", displayName: "R10 (R 951)", routeShortName: "R10", tripShortName: "R 951",
                                  agencyName: "České dráhy, a.s.").toLine()
        #expect(fastTrain.name == "R10 (R 951)")
        #expect(fastTrain.product == .regional)

        let regional = MLineInfo(mode: "REGIONAL_RAIL", displayName: "RE3 (3349)", routeShortName: "RE3", tripShortName: "003349",
                                 agencyName: "DB Regio AG Nordost").toLine()
        #expect(regional.name == "RE3 (3349)")
        #expect(regional.product == .regionalExpress)
    }

    /// The Slovak feed (ZSSK) names the Railjet Praha → Hamburg "rj 174": shown as bahn.de writes it.
    @Test func lowercaseRailjetFromSlovakFeed() {
        let zssk = MLineInfo(mode: "LONG_DISTANCE", displayName: "rj 174", routeShortName: "rj 174", tripShortName: "174",
                             agencyName: "Železničná spoločnosť Slovensko, a.s.").toLine()
        #expect(zssk.name == "RJ 174")
        #expect(zssk.number == "174")
        #expect(MLineInfo.uppercasingTrainCategory("bus 7") == "bus 7")
        #expect(MLineInfo.uppercasingTrainCategory("S1") == "S1")
    }

    /// DELFI has every German RE and RB as "REGIONAL_RAIL", named "RE3 (…)"/"RB10 (…)" without a space:
    /// the "Nur RB" filter must not show the REs.
    @Test func regionalExpressWithoutSpaceAfterCategory() {
        let re = MLineInfo(mode: "REGIONAL_RAIL", displayName: "RE70 (21312)", routeShortName: "RE70", tripShortName: "21312",
                           agencyName: "DB Regio AG Nord").toLine()
        #expect(re.product == .regionalExpress)
        let rb = MLineInfo(mode: "REGIONAL_RAIL", displayName: "RB31 (81607)", routeShortName: "RB31", tripShortName: "81607",
                           agencyName: "erixx").toLine()
        #expect(rb.product == .regional)
        // Berlin's Flughafen-Express only stops at a few stations: an RE, not an RB.
        let fex = MLineInfo(mode: "REGIONAL_RAIL", displayName: "FEX (21803)", routeShortName: "FEX", tripShortName: "21803",
                            agencyName: "DB Regio AG Nordost").toLine()
        #expect(fex.product == .regionalExpress)
    }

    /// A short walk between two nearby stops is only folded away when the numbered train actually
    /// continues – a genuine transfer to a different train stays a transfer even if it happens to
    /// depart moments later from a stop just as close by.
    @Test func mergeThroughTrainLegsKeepsWalkWhenTheNextTrainDiffers() {
        let firstHalf = mergeTestLeg("ICE 243", number: "243", from: ("Amsterdam Centraal", 52.379, 4.899),
                                     to: ("Rheine", 52.2763, 7.4342), departure: "2026-09-21T16:00:00Z", arrival: "2026-09-21T18:24:00Z")
        let walk = mergeTestLeg(nil, from: ("Rheine", 52.2763, 7.4342), to: ("Rheine, Bahnhof", 52.2760, 7.4348),
                                departure: "2026-09-21T18:24:00Z", arrival: "2026-09-21T18:26:00Z", isWalking: true)
        let otherTrain = mergeTestLeg("IC 118", number: "118", from: ("Rheine, Bahnhof", 52.2760, 7.4348),
                                      to: ("Hannover Hbf", 52.377, 9.742), departure: "2026-09-21T18:26:00Z", arrival: "2026-09-21T20:01:00Z")

        let merged = TransitousProvider.mergeThroughTrainLegs([firstHalf, walk, otherTrain])

        #expect(merged.count == 3)
    }

    /// At a busy multimodal hub (Amsterdam Centraal: buses, trams, metro, ferry and regional trains
    /// all sharing the stop cluster), the unfiltered `/v5/stoptimes` request's fixed-size `n` page can
    /// fill up with local traffic long before a later, rarer long-distance train like "ICE 147" is
    /// ever reached – it's not just pushed down the board, it's entirely absent from the response.
    /// With the default "all products" filter selected, `board(_:at:date:duration:products:)` must
    /// still fetch that slice in its own mode-scoped request so it's never starved this way.
    @Test func boardFetchesLongDistanceSeparatelySoItIsNotCrowdedOutByLocalTraffic() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CrowdedHubStopTimesProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))
        let amsterdam = station("ams", "Amsterdam Centraal", source: .transitous)
        let queryDate = try #require(JSONDecoding.parseISODate("2026-09-19T08:00:00Z"))

        let entries = try await provider.board(.departures, at: amsterdam, date: queryDate, duration: 90, products: Set(Product.allCases))

        #expect(entries.contains { $0.line.name.contains("147") })
        // The regional entry that both the long-distance and the "rest" request happen to echo back
        // (same tripId) must not show up twice.
        #expect(entries.filter { $0.tripId == "shared-trip" }.count == 1)
    }

    /// MOTIS picks stop times by their live time: at 9:08:30 DB's live row of ICE 146 (left early,
    /// 9:08) is gone while NS's planned row (9:09) is still there, so the board showed the train
    /// without its live time. The board asks earlier, merges both and then drops the departed train.
    @Test func boardAsksEarlierSoAnEarlyTrainMergesWithItsPlannedTwin() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EarlyTwinStopTimesProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))
        let berlin = station("bln", "Berlin Hbf", source: .transitous)

        let queryDate = try #require(JSONDecoding.parseISODate("2026-10-06T07:08:30Z"))
        let entries = try await provider.board(.departures, at: berlin, date: queryDate, duration: 90, products: [.highSpeed])
        #expect(entries.isEmpty)
        let asked = try #require(EarlyTwinStopTimesProtocol.lastTime.withLock { $0 })
        #expect(JSONDecoding.parseISODate(asked) == queryDate.addingTimeInterval(-10 * 60))

        let earlier = try #require(JSONDecoding.parseISODate("2026-10-06T07:05:00Z"))
        let shown = try await provider.board(.departures, at: berlin, date: earlier, duration: 90, products: [.highSpeed])
        #expect(shown.map(\.tripId) == ["de-trip"])
        #expect(shown.first?.time.actual != nil)
    }

    /// Real-world Dresden Hbf: `arriveBy=true` alone makes Transitous search backwards from `time`,
    /// so the arrivals board showed days of past arrivals instead of the next 90 minutes.
    @Test func arrivalsBoardAsksForLaterArrivals() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingStopTimesProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))
        let dresden = station("dd", "Dresden Hbf", source: .transitous)

        _ = try await provider.board(.arrivals, at: dresden, date: .now, duration: 90, products: [.highSpeed])

        let items = try #require(RecordingStopTimesProtocol.lastQuery.withLock { $0 })
        #expect(items.first { $0.name == "arriveBy" }?.value == "true")
        #expect(items.first { $0.name == "direction" }?.value == "LATER")
    }
}

private final class RecordingStopTimesProtocol: URLProtocol, @unchecked Sendable {
    static let lastQuery = Mutex<[URLQueryItem]?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        Self.lastQuery.withLock { $0 = items }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"stopTimes": []}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Rzepin's departures for the EC 47 (2026-10-27): PKP's "EIC 47" from Frankfurt (Oder) on to Warszawa. Counts the requests.
private final class RzepinStopTimesProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        let body = """
        {"stopTimes": [
            {"place": {"name": "Rzepin", "stopId": "pl-PKP-Intercity_25809_1_2", "lat": 52.35, "lon": 14.815,
                       "scheduledArrival": "2026-10-27T12:07:00Z", "scheduledDeparture": "2026-10-27T12:11:00Z"},
             "mode": "LONG_DISTANCE", "headsign": "Warszawa Wschodnia", "tripId": "pkp-eic47",
             "displayName": "EIC 47 Berlin-Warszawa-Express", "tripShortName": "47 Berlin-Warszawa-Express"}
        ]}
        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// ICE 146 at Berlin Hbf from DB's feed (live, leaving a minute early) and NS's feed (planned only).
private final class EarlyTwinStopTimesProtocol: URLProtocol, @unchecked Sendable {
    static let lastTime = Mutex<String?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        if request.url!.path.hasSuffix("v5/stoptimes"), items?.first(where: { $0.name == "arriveBy" })?.value == "false" {
            Self.lastTime.withLock { $0 = items?.first { $0.name == "time" }?.value }
        }
        let body = request.url!.path.hasSuffix("v5/stoptimes") ? """
        {"stopTimes": [
            {"place": {"name": "S+U Berlin Hauptbahnhof", "stopId": "de:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:09:00Z", "departure": "2026-10-06T07:08:00Z",
                       "scheduledTrack": "6", "track": "6"},
             "mode": "HIGHSPEED_RAIL", "realTime": true, "headsign": "Hengelo",
             "tripTo": {"name": "Hengelo", "lat": 52.26, "lon": 6.79},
             "tripId": "de-trip", "tripShortName": "ICE 146", "displayName": "ICE 146"},
            {"place": {"name": "Berlin Hbf", "stopId": "nl:1", "lat": 52.52, "lon": 13.37,
                       "scheduledDeparture": "2026-10-06T07:09:00Z", "departure": "2026-10-06T07:09:00Z",
                       "scheduledTrack": "6"},
             "mode": "HIGHSPEED_RAIL", "realTime": false, "headsign": "Amsterdam Centraal",
             "tripTo": {"name": "Amsterdam Centraal", "lat": 52.38, "lon": 4.9},
             "tripId": "nl-trip", "tripShortName": "146", "displayName": "ICE 146"}
        ]}
        """ : "{}"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Serves two different `/v5/stoptimes` fixtures depending on whether a `mode` query parameter
/// scoped to long-distance/high-speed rail is present, simulating a hub whose unfiltered response
/// never reaches a later long-distance departure.
private final class CrowdedHubStopTimesProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "mode" }?.value
        let body: Data
        // Query window is 2026-09-19T08:00Z through 09:30Z (date=08:00, duration=90 minutes).
        if mode == "HIGHSPEED_RAIL,LONG_DISTANCE,NIGHT_RAIL" {
            body = Data("""
            {"stopTimes": [
                {"place": {"name": "Amsterdam Centraal", "stopId": "ams", "lat": 52.379, "lon": 4.899,
                           "scheduledDeparture": "2026-09-19T09:00:00Z", "pickupType": "NORMAL"},
                 "mode": "HIGHSPEED_RAIL", "tripId": "ice-147", "tripShortName": "ICE 147",
                 "displayName": "ICE 147", "headsign": "Berlin Hbf",
                 "tripTo": {"name": "Berlin Hbf", "lat": 52.5, "lon": 13.4}},
                {"place": {"name": "Amsterdam Centraal", "stopId": "ams", "lat": 52.379, "lon": 4.899,
                           "scheduledDeparture": "2026-09-19T08:50:00Z", "pickupType": "NORMAL"},
                 "mode": "LONG_DISTANCE", "tripId": "shared-trip", "tripShortName": "IC 118",
                 "displayName": "IC 118", "headsign": "Rotterdam Centraal",
                 "tripTo": {"name": "Rotterdam Centraal", "lat": 51.9, "lon": 4.5}}
            ]}
            """.utf8)
        } else {
            // The unfiltered ("rest") request is drowned out by local traffic before it ever reaches
            // 09:00 – exactly like the real Amsterdam Centraal board – so "ICE 147" never appears here.
            body = Data("""
            {"stopTimes": [
                {"place": {"name": "Amsterdam Centraal", "stopId": "ams", "lat": 52.379, "lon": 4.899,
                           "scheduledDeparture": "2026-09-19T08:01:00Z", "pickupType": "NORMAL"},
                 "mode": "BUS", "tripId": "bus-1", "tripShortName": "N84",
                 "displayName": "N84", "headsign": "Nieuwe Meer",
                 "tripTo": {"name": "Nieuwe Meer", "lat": 52.34, "lon": 4.83}},
                {"place": {"name": "Amsterdam Centraal", "stopId": "ams", "lat": 52.379, "lon": 4.899,
                           "scheduledDeparture": "2026-09-19T08:02:00Z", "pickupType": "NORMAL"},
                 "mode": "REGIONAL_RAIL", "tripId": "regional-1", "tripShortName": "Sprinter",
                 "displayName": "Sprinter", "headsign": "Hoorn",
                 "tripTo": {"name": "Hoorn", "lat": 52.64, "lon": 5.06}},
                {"place": {"name": "Amsterdam Centraal", "stopId": "ams", "lat": 52.379, "lon": 4.899,
                           "scheduledDeparture": "2026-09-19T08:50:00Z", "pickupType": "NORMAL"},
                 "mode": "LONG_DISTANCE", "tripId": "shared-trip", "tripShortName": "IC 118",
                 "displayName": "IC 118", "headsign": "Rotterdam Centraal",
                 "tripTo": {"name": "Rotterdam Centraal", "lat": 51.9, "lon": 4.5}}
            ]}
            """.utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Platforms in Czechia

/// Serialized: `lookupIsCachedPerTrain` counts the requests `CzechTimetableProtocol` sees.
@Suite(.serialized) struct CzechPlatformTests {
    /// Real-world ICE 171 Hamburg-Altona → Praha hl.n. on 8 Oct 2026 from DB's feed (DELFI), which has
    /// no platform past the border, and the same train as CZPTT's "rj 171" from Bad Schandau on.
    func ice171() throws -> Leg {
        let itinerary = try fixture("transitous-trip-ice171-delfi", as: MItinerary.self)
        return try #require(itinerary.legs.first { !$0.isWalking }).toLeg()
    }

    func provider() -> (TransitousProvider, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CzechTimetableProtocol.self]
        let session = URLSession(configuration: config)
        return (TransitousProvider(http: HTTPClient(session: session)), session)
    }

    @Test func czechStopsByStationNumber() {
        func isCzech(_ id: String) -> Bool { TransitousProvider.isCzechStop(station(id, "x", source: .transitous)) }
        #expect(isCzech("de-DELFI_000005400003"))
        #expect(isCzech("sk-zsr_5455659"))
        #expect(isCzech("eu-european-sleeper_5455659"))
        #expect(isCzech("at-Railway-Current-Reference-Data-2026_cz:0:5455659:1:1"))
        #expect(isCzech("cz-CZPTT_czptt:stop:CZ:57076"))
        #expect(!isCzech("cz-CZPTT_czptt:stop:DE:10533"))
        #expect(!isCzech("de-DELFI_de:14612:28"))
        #expect(!isCzech("de-DELFI_de:11000:900003201"))
        #expect(!isCzech("sk-zsr_8010085"))
    }

    @Test func dbTrainGetsCzechTimetablePlatforms() async throws {
        let (provider, session) = provider()
        defer { session.invalidateAndCancel() }
        let leg = try ice171()
        #expect(TransitousProvider.lacksCzechPlatforms(leg))

        let filled = await provider.fillingCzechPlatforms(in: leg)

        let czech = PlatformInfo.Source.czechTimetable
        #expect(filled.arrivalPlatform == PlatformInfo(planned: "24b", actual: nil, source: czech))
        let decin = try #require(filled.stopovers.first { $0.station.name == "Decin hl.n." })
        #expect(decin.arrivalPlatform == PlatformInfo(planned: "1", actual: nil, source: czech))
        #expect(decin.departurePlatform == PlatformInfo(planned: "1", actual: nil, source: czech))
        // CZPTT leaves Praha-Holešovice two minutes later than DELFI says; still the same stop.
        let holesovice = try #require(filled.stopovers.first { $0.station.name == "Praha-Holesovice" })
        #expect(holesovice.departurePlatform?.best == "1")
        // DB's own platforms stay as they are (the feed's "Gl. 1" without its "Gl.", #451).
        let dresden = try #require(filled.stopovers.first { $0.station.name == "Dresden Hauptbahnhof" })
        #expect(dresden.departurePlatform?.best == "1")
        #expect(dresden.departurePlatform?.source == nil)
        #expect(!TransitousProvider.lacksCzechPlatforms(filled))
    }

    @Test func lookupIsCachedPerTrain() async throws {
        let (provider, session) = provider()
        defer { session.invalidateAndCancel() }
        let leg = try ice171()
        CzechTimetableProtocol.requests.withLock { $0 = [] }
        _ = await provider.fillingCzechPlatforms(in: leg)
        let first = CzechTimetableProtocol.requests.withLock { $0 }
        #expect(first == ["map/stops", "stoptimes", "trip"])
        _ = await provider.czechTimetableStops(for: [leg])
        #expect(CzechTimetableProtocol.requests.withLock { $0 } == first)
    }

    /// Only CZPTT's run with the same number, within a few minutes: rj 178 leaves Děčín five minutes after rj 171.
    @Test func sameTrainByNumberAndTime() throws {
        let stopTimes = try fixture("transitous-czech-stoptimes-decin", as: MStopTimesResponse.self).stopTimes
        let planned = try #require(ISO8601DateFormatter().date(from: "2026-10-08T07:57:00Z"))
        let match = TransitousProvider.sameTrain(number: "171", kind: .departures, planned: planned, in: stopTimes)
        #expect(match?.tripShortName == "rj 171")
        #expect(TransitousProvider.sameTrain(number: "171", kind: .departures, planned: planned.addingTimeInterval(-20 * 60), in: stopTimes) == nil)
        #expect(TransitousProvider.sameTrain(number: "999", kind: .departures, planned: planned, in: stopTimes) == nil)
    }

    @Test func czechTimetableStationFromMapStops() throws {
        let stops = try fixture("transitous-czech-mapstops-decin", as: [MPlace].self)
        let decin = Coordinate(latitude: 50.773415, longitude: 14.201247)
        #expect(TransitousProvider.czechTimetableStation(near: decin, among: stops) == "cz-CZPTT_czptt:stop:CZ:55659")
    }

    @Test func czechTimetableTrainIsLeftAlone() throws {
        let itinerary = try fixture("transitous-trip-rj171-czptt", as: MItinerary.self)
        let leg = try #require(itinerary.legs.first { !$0.isWalking }).toLeg()
        #expect(!TransitousProvider.lacksCzechPlatforms(leg))
    }

    @Test func tripGetsCzechTimetablePlatforms() async throws {
        let (provider, session) = provider()
        defer { session.invalidateAndCancel() }
        let leg = try ice171()
        let trip = Trip(id: try #require(leg.tripId), line: leg.line, direction: leg.direction, stopovers: leg.stopovers,
                        cancelled: false, remarks: [], source: .transitous)
        let filled = await provider.fillingCzechPlatforms(in: trip)
        #expect(filled.stopovers.last?.arrivalPlatform == PlatformInfo(planned: "24b", actual: nil, source: .czechTimetable))
    }

    /// Journeys saved before the source existed still load, and the source survives saving.
    @Test func platformSourceIsSaved() throws {
        let old = try JSONDecoder().decode(PlatformInfo.self, from: Data(#"{"planned": "5"}"#.utf8))
        #expect(old == PlatformInfo(planned: "5", actual: nil))
        let czech = PlatformInfo(planned: "24b", actual: nil, source: .czechTimetable)
        #expect(try JSONDecoder().decode(PlatformInfo.self, from: JSONEncoder().encode(czech)) == czech)
    }
}

/// Transitous around Děčín hl.n.: the stops there, CZPTT's departures and both runs of ICE/rj 171.
private final class CzechTimetableProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let name: String
        if url.path.hasSuffix("map/stops") {
            name = "transitous-czech-mapstops-decin"
            Self.requests.withLock { $0.append("map/stops") }
        } else if url.path.hasSuffix("stoptimes") {
            name = "transitous-czech-stoptimes-decin"
            Self.requests.withLock { $0.append("stoptimes") }
        } else {
            let tripId = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "tripId" }?.value ?? ""
            name = tripId.contains("cz-CZPTT") ? "transitous-trip-rj171-czptt" : "transitous-trip-ice171-delfi"
            Self.requests.withLock { $0.append("trip") }
        }
        let data = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures").flatMap { try? Data(contentsOf: $0) } ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Stops from another feed

/// Serialized: `TwinTrainProtocol` counts requests.
@Suite(.serialized) struct TwinTrainStopTests {
    /// Real-world RJ 177 Hamburg-Altona → Wien Hbf on 7 Oct 2026 from ÖBB's feed, with only nine stops,
    /// and the same train from DB's feed (DELFI's "ICE 177") with all seventeen.
    func trips() throws -> (oebb: Leg, delfi: Leg) {
        let oebb = try fixture("transitous-trip-rj177-oebb", as: MItinerary.self)
        let delfi = try fixture("transitous-trip-ice177-delfi", as: MItinerary.self)
        return (try #require(oebb.legs.first { !$0.isWalking }).toLeg(), try #require(delfi.legs.first { !$0.isWalking }).toLeg())
    }

    /// The part Berlin Hbf → Praha-Holešovice of ÖBB's RJ 177, as a journey has it.
    func berlinPraha() throws -> Leg {
        let run = try trips().oebb
        let stops = Array(run.stopovers[2...5])
        return Leg(origin: stops[0].station, destination: stops[3].station,
                   departure: try #require(stops[0].departure), arrival: try #require(stops[3].arrival),
                   departurePlatform: nil, arrivalPlatform: nil, tripId: run.tripId, line: run.line, direction: run.direction,
                   isWalking: false, cancelled: false, stopovers: stops, remarks: [], source: .transitous)
    }

    @Test func insertsStopsOnlyTheTwinHas() throws {
        let (oebb, delfi) = try trips()
        let stops = try #require(TransitousProvider.insertingMissingStops(into: oebb.stopovers, from: delfi.stopovers))
        // All under DB's names, also the stops ÖBB has too ("Děčín hl.n." is DB's "Decin hl.n.").
        #expect(stops.map(\.station.name) == delfi.stopovers.map(\.station.name))
        // ÖBB's own stops stay, with DB's platform where ÖBB has none (planned 2, live 3).
        let berlin = try #require(stops.first { $0.station.name == "S+U Berlin Hauptbahnhof" })
        #expect(berlin.departurePlatform == PlatformInfo(planned: "2", actual: "3"))
        #expect(berlin.station.id == oebb.stopovers[2].station.id)
    }

    @Test func legGetsStopsBetweenItsEnds() throws {
        let leg = try berlinPraha()
        let filled = TransitousProvider.fillingMissingStops(in: leg, from: try trips().delfi.stopovers)
        #expect(filled.stopovers.map(\.station.name) == [
            "S+U Berlin Hauptbahnhof", "S Südkreuz Bhf (Berlin)", "Dresden Bahnhof Neustadt", "Dresden Hauptbahnhof",
            "Bad Schandau Nationalparkbahnhof", "Decin hl.n.", "Usti nad Labem hl.n.", "Praha-Holesovice",
        ])
        // Shown under DB's names (#205).
        #expect(filled.stopovers.map(\.station.displayName) == [
            "Berlin Hbf", "Berlin Südkreuz", "Dresden-Neustadt", "Dresden Hbf",
            "Bad Schandau", "Děčín hl.n.", "Ústí nad Labem hl.n.", "Praha-Holešovice",
        ])
        #expect(filled.origin.displayName == "Berlin Hbf")
        #expect(filled.destination.displayName == "Praha-Holešovice")
        #expect(filled.origin.id == leg.origin.id)
        #expect(filled.departurePlatform?.best == "3")
        #expect(filled.arrivalPlatform == nil)
    }

    /// The same stations two hours later aren't this train's stops.
    @Test func otherRunAddsNothing() throws {
        let leg = try berlinPraha()
        func later(_ time: TimeInfo?) -> TimeInfo? { time.map { TimeInfo(planned: $0.planned.addingTimeInterval(7200), actual: nil) } }
        let elsewhere = try trips().delfi.stopovers.map { stop in
            Stopover(station: stop.station, arrival: later(stop.arrival), departure: later(stop.departure),
                     arrivalPlatform: stop.arrivalPlatform, departurePlatform: stop.departurePlatform, cancelled: false)
        }
        #expect(TransitousProvider.insertingMissingStops(into: leg.stopovers, from: elsewhere) == nil)
        #expect(TransitousProvider.fillingMissingStops(in: leg, from: elsewhere) == leg)
    }

    /// A copy with the same stops still brings the platforms its own feed lacks.
    @Test func sameStopsGetTwinsPlatforms() throws {
        let (_, delfi) = try trips()
        let leg = try berlinPraha()
        let sameStops = delfi.stopovers.filter { stop in leg.stopovers.contains { $0.station.isSamePlace(as: stop.station) } }
        let filled = try #require(TransitousProvider.insertingMissingStops(into: leg.stopovers, from: sameStops))
        #expect(filled.count == leg.stopovers.count)
        #expect(filled.map { $0.departurePlatform?.best } == ["3", "3", nil, nil])
        #expect(TransitousProvider.insertingMissingStops(into: filled, from: sameStops) == nil)
    }

    /// RJ 177 Berlin Hbf → Praha-Holešovice from ÖBB's and from DB's feed is one connection: DB's copy,
    /// with live times, stays in the place of the first.
    @Test func sameTrainFromTwoFeedsShowsOnce() throws {
        let oebb = try berlinPraha()
        let run = try trips().delfi
        let stops = Array(run.stopovers[3...10])
        let delfi = Leg(origin: stops[0].station, destination: stops[7].station,
                        departure: try #require(stops[0].departure), arrival: try #require(stops[7].arrival),
                        departurePlatform: stops[0].departurePlatform, arrivalPlatform: nil, tripId: run.tripId, line: run.line,
                        direction: run.direction, isWalking: false, cancelled: false, stopovers: stops, remarks: [], source: .transitous)
        let later = Leg(origin: delfi.origin, destination: delfi.destination,
                        departure: TimeInfo(planned: delfi.departure.planned.addingTimeInterval(7200), actual: nil),
                        arrival: TimeInfo(planned: delfi.arrival.planned.addingTimeInterval(7200), actual: nil),
                        departurePlatform: nil, arrivalPlatform: nil, tripId: "later", line: run.line, direction: nil,
                        isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        let journeys = [Journey(legs: [oebb], source: .transitous), Journey(legs: [later], source: .transitous),
                        Journey(legs: [delfi], source: .transitous)]
        let shown = journeys.removingSameTrainDuplicates()
        #expect(shown.map { $0.legs[0].tripId } == [delfi.tripId, "later"])
    }

    @Test func onlyTrainsFromFeedsThatLeaveOutStops() throws {
        let (oebb, delfi) = try trips()
        #expect(TransitousProvider.mayLackStops(oebb))
        #expect(!TransitousProvider.mayLackStops(delfi))
        let czech = try #require(try fixture("transitous-trip-rj171-czptt", as: MItinerary.self).legs.first { !$0.isWalking }).toLeg()
        #expect(!TransitousProvider.mayLackStops(czech))
    }

    @Test func findsTwinOnTheDeparturesAndCachesIt() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TwinTrainProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))
        TwinTrainProtocol.requests.withLock { $0 = [] }
        let leg = try berlinPraha()

        let filled = await provider.fillingMissingStops(in: leg)
        #expect(filled.stopovers.count == 8)
        #expect(TwinTrainProtocol.requests.withLock { $0 } == ["stoptimes", "trip"])

        let run = try trips().oebb
        let fullerTrip = await provider.fillingMissingStops(
            in: Trip(id: try #require(run.tripId), line: run.line, direction: run.direction, stopovers: run.stopovers,
                     cancelled: false, remarks: [], source: .transitous), of: leg)
        #expect(fullerTrip.stopovers.count == 17)
        #expect(TwinTrainProtocol.requests.withLock { $0 } == ["stoptimes", "trip"])
    }
}

/// Transitous at Berlin Hbf: the departures with ÖBB's RJ 177 and DB's ICE 177, and both runs.
private final class TwinTrainProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let name: String
        if url.path.hasSuffix("stoptimes") {
            name = "transitous-stoptimes-berlin-rj177"
            Self.requests.withLock { $0.append("stoptimes") }
        } else {
            let tripId = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "tripId" }?.value ?? ""
            name = tripId.contains("de-DELFI") ? "transitous-trip-ice177-delfi" : "transitous-trip-rj177-oebb"
            Self.requests.withLock { $0.append("trip") }
        }
        let data = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures").flatMap { try? Data(contentsOf: $0) } ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Named stations

@Suite struct NamedStationTests {
    /// "prag" lists "Prag" (Praha hlavní nádraží) first, instead of the other hits at the same station.
    @Test func pragIsPrahaMainStation() {
        let hits = [
            station("cz-JDF-merged_JDFS-638", "Praha,Hlavní nádraží", 50.0825, 14.4341, source: .transitous),
            station("cz-CZPTT_czptt:stop:CZ:57066", "Praha-Libeň", 50.1012, 14.4922, source: .transitous),
        ]
        for text in ["prag", "Prag", "prag hbf", "Prag Hauptbahnhof"] {
            let placed = TransitousProvider.placingNamedStation(for: StationSearch(text: text), in: hits)
            #expect(placed.map(\.name) == ["Prag", "Praha-Libeň"], "\(text)")
            #expect(placed.first?.id == "cz-CZPTT_czptt:stop:CZ:57076")
        }
        #expect(TransitousProvider.placingNamedStation(for: StationSearch(text: "praha"), in: hits) == hits)
        #expect(TransitousProvider.placingNamedStation(for: StationSearch(text: "prag", modes: [.bus]), in: hits) == hits)
    }
}

// MARK: - Station display names

@Suite struct StationDisplayNameTests {
    /// The same physical station reaches `Station.name` in several raw forms depending on which
    /// feed/provider produced it – they should all read the same to the user.
    @Test func sameStationReadsIdenticallyAcrossRawNameForms() {
        let forms = ["S+U Gesundbrunnen Bhf (Berlin)", "Berlin Gesundbrunnen", "S Gesundbrunnen Bhf (Berlin)"]
        let displayNames = Set(forms.map(Station.displayName(for:)))
        #expect(displayNames == ["Berlin Gesundbrunnen"])
    }

    @Test func stripsProductPrefixAndReordersCityStop() {
        #expect(Station.displayName(for: "S+U Berlin Hauptbahnhof") == "Berlin Hbf")
        #expect(Station.displayName(for: "S Spandau Bhf (Berlin)") == "Berlin-Spandau")
    }

    /// Main stations in Czechia and Slovakia read the way bahn.de writes them.
    @Test func shortensCzechAndSlovakMainStations() {
        #expect(Station.displayName(for: "Děčín hlavní nádraží") == "Děčín hl.n.")
        #expect(Station.displayName(for: "Bratislava hlavná stanica") == "Bratislava hl.st.")
        #expect(Station.displayName(for: "Praha,Hlavní nádraží") == "Praha,Hlavní nádraží")
    }
}

// MARK: - Station names

@Suite struct StationNamesTests {
    func stop(_ id: String, _ name: String, _ lat: Double, _ lon: Double) -> Station {
        Station(id: id, name: name, coordinate: Coordinate(latitude: lat, longitude: lon), evaNumber: nil, source: .transitous)
    }

    /// Berlin Hbf → Praha with RJ 177 / ICE 385 (#205): every stop shows DB's name, the ones in Czechia
    /// with their accents, whichever feed it comes from.
    @Test func journeyToPragueShowsDBsNames() {
        let stops: [(Station, String)] = [
            (stop("de-DELFI_de:11000:900003201", "S+U Berlin Hauptbahnhof", 52.5251, 13.3694), "Berlin Hbf"),
            (stop("de-VBB_de:11000:900058101", "S Südkreuz Bhf (Berlin)", 52.4757, 13.3652), "Berlin Südkreuz"),
            (stop("de-DELFI_de:14612:16", "Dresden Bahnhof Neustadt", 51.0661, 13.7402), "Dresden-Neustadt"),
            (stop("de-DELFI_de:14628:3620:1:Gleis2", "Bad Schandau Nationalparkbahnhof", 50.9193, 14.1377), "Bad Schandau"),
            (stop("de-DELFI_000005400003", "Decin hl.n.", 50.7734, 14.2012), "Děčín hl.n."),
            (stop("dk-rejseplanen_000005455659", "Decín hl.n.", 50.7742, 14.2014), "Děčín hl.n."),
            (stop("cz-CZPTT_czptt:stop:CZ:55659", "Děčín hlavní nádraží", 50.7735, 14.2011), "Děčín hl.n."),
            (stop("de-DELFI_000005400019", "Usti nad Labem hl.n.", 50.6596, 14.0447), "Ústí nad Labem hl.n."),
            (stop("cz-CZPTT_czptt:stop:CZ:53179", "Ústí nad Labem hlavní nádraží", 50.6592, 14.0441), "Ústí nad Labem hl.n."),
            (stop("de-DELFI_000005400201", "Praha-Holesovice", 50.1102, 14.44), "Praha-Holešovice"),
            (stop("de-DELFI_000005400022", "Kolin(CZ)", 50.0265, 15.2135), "Kolín"),
        ]
        for (station, shown) in stops {
            #expect(station.displayName == shown, "\(station.name)")
        }
    }

    /// The name DB shows passengers, where DB InfraGO's own list has another ("Barmbek", "Celle Pbf").
    @Test func passengerNamesAsOnBahnDe() {
        #expect(stop("de-DELFI_de:02000:70950", "Barmbek", 53.5872, 10.0458).displayName == "Hamburg-Barmbek")
        #expect(stop("de-DELFI_de:03351:50", "Celle Bahnhof", 52.6211, 10.0626).displayName == "Celle")
    }

    /// A German station's EVA number comes from the offline list, not bahn.de's search; one with several
    /// levels (Berlin Hbf, Südkreuz) has none there, as the stop may be on either.
    @Test func evaNumbersFromTheOfflineList() {
        #expect(StationNames.evaNumber(for: stop("de-DELFI_de:14612:16:1:Gleis3", "Dresden Bahnhof Neustadt", 51.0661, 13.7402)) == "8010089")
        #expect(StationNames.evaNumber(for: stop("de-DELFI_de:03351:50", "Celle Bahnhof", 52.6211, 10.0626)) == "8000064")
        #expect(StationNames.evaNumber(for: stop("de-DELFI_de:11000:900003201", "S+U Berlin Hauptbahnhof", 52.5251, 13.3694)) == nil)
        #expect(StationNames.evaNumber(for: stop("de-VBB_de:11000:900058101", "S Südkreuz Bhf (Berlin)", 52.4757, 13.3652)) == nil)
        #expect(StationNames.evaNumber(for: stop("cz-CZPTT_czptt:stop:CZ:55659", "Děčín hlavní nádraží", 50.7735, 14.2011)) == nil)
    }

    /// The statistics take the main station's number even of a station with several levels: the server files
    /// the lower levels under it.
    @Test func mainEvaNumberAlsoForStationsWithSeveralLevels() {
        #expect(StationNames.mainEvaNumber(for: stop("de-DELFI_de:11000:900003201", "S+U Berlin Hauptbahnhof", 52.5251, 13.3694)) == "8011160")
        #expect(StationNames.mainEvaNumber(for: stop("de-DELFI_de:14612:16", "Dresden Bahnhof Neustadt", 51.0661, 13.7402)) == "8010089")
        #expect(StationNames.mainEvaNumber(for: stop("cz-CZPTT_czptt:stop:CZ:55659", "Děčín hlavní nádraží", 50.7735, 14.2011)) == nil)
    }

    /// Statistics, Timetables and the Wagenreihung look a stop's EVA number up through `BahnDeClient`:
    /// a station in the offline list never asks bahn.de, so a screen full of stops sends no burst.
    @Test func bahnDeIsNotAskedForAStationInTheOfflineList() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetworkProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let bahnDe = BahnDeClient(http: HTTPClient(session: session))
        let eva = try await bahnDe.evaNumber(for: stop("de-DELFI_de:14612:16", "Dresden Bahnhof Neustadt", 51.0661, 13.7402))
        #expect(eva == "8010089")
    }

    /// A stop's ID and name stay the feed's, so everything matched by them works as before.
    @Test func onlyTheShownNameChanges() {
        let neustadt = stop("de-DELFI_de:14612:16", "Dresden Bahnhof Neustadt", 51.0661, 13.7402)
        #expect(neustadt.name == "Dresden Bahnhof Neustadt")
        #expect(neustadt.id == "de-DELFI_de:14612:16")
        #expect(Station.displayName(for: neustadt.name) == "Dresden Bahnhof Neustadt")
    }

    /// Transitous' grouped stop areas end in "_G"; DELFI names Mönchengladbach Hbf's after its forecourt.
    @Test func groupedStopAreaIsDBsStation() {
        #expect(stop("de-DELFI_de:05116:23007_G", "MG Hbf /Europaplatz", 51.19716, 6.445286).displayName
            == "Mönchengladbach Hbf")
    }

    /// DELFI writes some stop numbers with leading zeros, OpenStation without.
    @Test func readsTheStopAreaFromTheStopID() {
        #expect(StationNames.dhid(in: "de-DELFI_de:14612:16") == "de:14612:16")
        #expect(StationNames.dhid(in: "de-DELFI_de:14628:3620:5:Gleis3") == "de:14628:3620")
        #expect(StationNames.dhid(in: "at-Railway-Current-Reference-Data-2026_de:11000:900003200:1:51") == "de:11000:900003200")
        #expect(StationNames.dhid(in: "de-DELFI_de:08135:0620") == "de:08135:620")
        #expect(StationNames.dhid(in: "de-DELFI_de:05116:23007_G") == "de:05116:23007")
        #expect(StationNames.dhid(in: "de-DELFI_000005400003") == nil)
        #expect(StationNames.dhid(in: "cz-CZPTT_czptt:stop:DE:10533") == nil)
    }

    /// Stops of feeds without stop areas are matched by position and name; one named more than the
    /// station isn't it.
    @Test func feedsWithoutStopAreasByPositionAndName() {
        #expect(stop("eu-flixbus_38c4c04e", "Hamburg Central Station (FlixTrain)", 53.553, 10.0066).displayName == "Hamburg Hbf")
        #expect(stop("eu-european-sleeper_8003004", "Berlin Ostbf", 52.5104, 13.4349).displayName == "Berlin Ostbahnhof")
        #expect(stop("fr-horaires-sncf_FR::LMO:7195ca90", "Woerth (Rhein)", 49.0457, 8.2732).displayName == "Wörth (Rhein)")
        #expect(stop("cz-CZPTT_czptt:stop:DE:10533", "Bad Schandau", 50.9193, 14.1377).displayName == "Bad Schandau")
        #expect(stop("de-KVV_de:08121:1114", "Heilbronn Hbf/Willy-Brandt-Platz", 49.1427, 9.2089).displayName
            == "Heilbronn Hbf/Willy-Brandt-Platz")
        #expect(stop("de-DELFI_de:09162:6", "Hauptbahnhof (U, Tram)", 48.1412, 11.5605).displayName == "Hbf (U, Tram)")
        #expect(stop("de-DELFI_000010975601", "Nordhausen Nord", 51.4941, 10.7876).displayName == "Nordhausen Nord")
    }

    /// Other railways' names for German stations, from their feeds: another language, Danish "St.", a
    /// short "…bf" (#205, "Berlin Ostbf").
    @Test func otherRailwaysNamesOfGermanStations() {
        #expect(stop("fr-horaires-sncf_FR::LMO:719d92c0", "Munich", 48.1401, 11.5587).displayName == "München Hbf")
        #expect(stop("fr-horaires-sncf_FR::LMU:71d62ef0", "Sarrebruck", 49.241, 6.991).displayName == "Saarbrücken Hbf")
        #expect(stop("be-sncb_8015199", "Aix-la-Chapelle Ouest", 50.7808, 6.0705).displayName == "Aachen West")
        #expect(stop("dk-rejseplanen_000008024643", "Neumünster St.", 54.0756, 9.9797).displayName == "Neumünster")
        // Only where that feed has it: Munich elsewhere is another place.
        #expect(stop("fr-horaires-sncf_1", "Munich", 48.2, 11.6).displayName == "Munich")
    }

    /// German feeds' spellings: "…bahnhof" for DB's "… Ost", a town or river in brackets DB leaves out.
    /// A tram stop or another railway's station next to a DB station keeps its name.
    @Test func germanFeedsSpellings() {
        #expect(stop("de-VBN_490800283002", "Hildesheim Ostbahnhof", 52.1466, 9.9622).displayName == "Hildesheim Ost")
        #expect(stop("de-VBN_000004990089", "Stade(Niederelbe)", 53.5963, 9.4764).displayName == "Stade")
        #expect(stop("de-VBN_490800022600", "Lehrte(b Hannover)", 52.3767, 9.9746).displayName == "Lehrte")
        #expect(stop("de-KVV_de:08212:51", "Karlsruhe Entenfang", 49.0106, 8.3584).displayName == "Karlsruhe Entenfang")
        // Across the Rhine from Laufenburg (Baden); the border point next to Kehl.
        #expect(stop("ch-opentransportdataswiss27_ch:1:sloid:322:0:1", "Laufenburg", 47.5598, 8.0615).displayName == "Laufenburg")
        #expect(stop("de-DELFI_000008000008", "Kehl(Gr)", 48.5756, 7.8011).displayName == "Kehl (Gr)")
        #expect(stop("de-DELFI_000000000001_G", "Benndorf (Mansfelder Land), Bahnhof", 51.5755, 11.492).displayName
            == "Benndorf (Mansfelder Land)")
    }

    /// bahn.de's stations by their EVA number.
    @Test func bahnDeStationsByEVANumber() {
        #expect(station("8010089", "Dresden-Neustadt").displayName == "Dresden-Neustadt")
        #expect(station("8000105", "Frankfurt(Main)Hbf").displayName == "Frankfurt (Main) Hbf")
    }

    /// A stop abroad only gets another railway's accents nearby: Polish Kolin isn't Kolín.
    @Test func accentsAbroadOnlyNearby() {
        #expect(stop("pl-Polish-Trains_1", "Kolin", 53.246, 15.123).displayName == "Kolin")
        #expect(StationNames.displayName(forName: "Praha-Holesovice") == "Praha-Holešovice")
        #expect(StationNames.displayName(forName: "Kolin") == "Kolin")
        #expect(StationNames.displayName(forName: "Frankfurt(Main)Hbf", evaNumber: "8000105") == "Frankfurt (Main) Hbf")
    }

    /// A train's direction reads like the stop it names.
    @Test func headsignsLikeTheirStop() throws {
        let json = """
        {"stopTimes": [
          {"place": {"name": "S+U Berlin Hauptbahnhof", "stopId": "de-DELFI_de:11000:900003200:2:52",
             "parentId": "de-DELFI_de:11000:900003201", "lat": 52.525, "lon": 13.369,
             "scheduledDeparture": "2026-10-14T07:16:00Z"},
           "mode": "HIGHSPEED_RAIL", "tripId": "ice175", "displayName": "ICE 175", "tripShortName": "175",
           "headsign": "Dresden Bahnhof Neustadt",
           "tripTo": {"name": "Dresden Bahnhof Neustadt", "stopId": "de-DELFI_de:14612:16:13:Gleis7",
             "parentId": "de-DELFI_de:14612:16", "lat": 51.0661, "lon": 13.7402}},
          {"place": {"name": "S+U Berlin Hauptbahnhof", "stopId": "de-DELFI_de:11000:900003200:2:52",
             "parentId": "de-DELFI_de:11000:900003201", "lat": 52.525, "lon": 13.369,
             "scheduledDeparture": "2026-10-14T07:20:00Z"},
           "mode": "HIGHSPEED_RAIL", "tripId": "rj177", "displayName": "RJ 177", "tripShortName": "177",
           "headsign": "Praha-Holesovice"}
        ]}
        """
        let stopTimes = try JSONDecoding.decoder.decode(MStopTimesResponse.self, from: Data(json.utf8)).stopTimes
        let entries = stopTimes.compactMap { $0.toEntry(kind: .departures) }
        #expect(entries.map(\.otherEnd) == ["Dresden-Neustadt", "Praha-Holešovice"])
        #expect(entries.first?.station.displayName == "Berlin Hbf")
    }
}

// MARK: - RIL100 codes

@Suite struct Ril100Tests {
    func station(_ id: String, _ name: String, _ lat: Double, _ lon: Double) -> Station {
        Station(id: id, name: name, coordinate: Coordinate(latitude: lat, longitude: lon), evaNumber: nil, source: .transitous)
    }

    /// A code finds its station in any case, also with the double spaces DB writes some with (#165).
    @Test func findsStationsByCodeInAnyCase() {
        #expect(Ril100.entry(forCode: "ff")?.name == "Frankfurt (Main) Hbf")
        #expect(Ril100.entry(forCode: "FfT")?.name == "Frankfurt (Main) Hbf (tief)")
        #expect(Ril100.entry(forCode: " ah ")?.name == "Hamburg Hbf")
        #expect(Ril100.entry(forCode: "ll t")?.name == "Leipzig Hbf (Tiefgleise)")
        #expect(Ril100.entry(forCode: "f") == nil)
        #expect(Ril100.entry(forCode: "Frankfurt") == nil)
    }

    /// Stops are matched by position and name, also on another level of the station (which shows the
    /// station's shortest code), but not a different station nearby.
    @Test func matchesStopsToStationsByPositionAndName() {
        #expect(Ril100.code(for: station("a", "Frankfurt (Main) Hauptbahnhof", 50.1069, 8.6625)) == "FF")
        #expect(Ril100.code(for: station("b", "Frankfurt (Main) Hbf tief", 50.1072, 8.6650)) == "FF")
        #expect(Ril100.code(for: station("c", "S+U Alexanderplatz Bhf (Berlin)", 52.5215, 13.4115)) == "BALE")
        #expect(Ril100.code(for: station("d", "Berlin Hbf (tief)", 52.5250, 13.3690)) == "BL")
        #expect(Ril100.code(for: station("e", "Hamburg Hbf (S-Bahn)", 53.5530, 10.0070)) == "AH")
        // A tram stop named otherwise 300 m away isn't the station.
        #expect(Ril100.code(for: station("f", "Frankfurt, Platz der Republik", 50.1095, 8.6660)) == nil)
        // Far from DB's positions the same name isn't enough.
        #expect(Ril100.code(for: station("g", "Frankfurt (Main) Hbf", 50.12, 8.70)) == nil)
        let bls = Ril100.entry(forCode: "bls")!
        #expect(Ril100.matches(station("h", "Berlin Hbf", 52.5251, 13.3692), bls))
    }

    /// The picker looks up its rows' codes together, off the main thread (#301): by station ID, and
    /// none for a stop that isn't a station.
    @Test func looksUpCodesOfSeveralStations() async {
        let codes = await Ril100.codes(for: [
            station("a", "Frankfurt (Main) Hauptbahnhof", 50.1069, 8.6625),
            station("b", "Zürich HB", 47.3779, 8.5403),
            station("c", "Frankfurt, Platz der Republik", 50.1095, 8.6660),
        ])
        #expect(codes == ["a": "FF", "b": "XSZH"])
    }

    /// Codes of stations abroad start with X (west) or Z (east) and the country: XA Austria, XS Switzerland.
    /// They can be typed like the German ones.
    @Test func findsStationsAbroadByCode() {
        #expect(Ril100.entry(forCode: "xszh")?.name == "Zürich HB")
        #expect(Ril100.entry(forCode: "XASB")?.name == "Salzburg Hbf")
        #expect(Ril100.entry(forCode: "xai")?.name == "Innsbruck Hbf")
        #expect(Ril100.entry(forCode: "XNAC")?.name == "Amsterdam C")
        #expect(Ril100.entry(forCode: "XSZH")?.points.isEmpty == true)
    }

    /// DB's list has no positions abroad: a stop counts when its name is the same, whatever the case or
    /// spelling of "Hauptbahnhof", wherever it lies; a different name or a different bracket isn't.
    @Test func matchesStationsAbroadByName() throws {
        #expect(Ril100.code(for: station("a", "Zürich HB", 47.3779, 8.5403)) == "XSZH")
        #expect(Ril100.code(for: station("b", "Salzburg Hauptbahnhof", 47.8130, 13.0453)) == "XASB")
        #expect(Ril100.code(for: station("c", "Innsbruck Hbf", 47.2634, 11.4008)) == "XAI")
        #expect(Ril100.code(for: station("d", "Zürich Flughafen", 47.4503, 8.5624)) == "XSZF")
        // A stop with no position is matched by its name as well.
        let unplaced = Station(id: "e", name: "Zürich HB", coordinate: nil, evaNumber: nil, source: .transitous)
        #expect(Ril100.code(for: unplaced) == "XSZH")
        // Only the whole name: not "Zürich" alone, and a German station keeps its German code (Hof
        // (Saale) isn't taken for an Austrian "Hof" or "Hof bei Salzburg").
        #expect(Ril100.code(for: station("f", "Zürich", 47.3779, 8.5403)) == nil)
        #expect(Ril100.code(for: station("g", "Hof (Saale)", 50.3126, 11.9183)) == "NHO")
        #expect(Ril100.code(for: station("i", "Basel SBB (CH)", 47.5476, 7.5896)) == "XSB")
        #expect(Ril100.code(for: station("j", "Poznań Główny", 52.4017, 16.9111)) == "XPPG")
        #expect(Ril100.code(for: station("k", "Brussel-Zuid", 50.8353, 4.3364)) == "XBB")
        #expect(Ril100.matches(station("h", "Zürich HB", 47.3779, 8.5403), try #require(Ril100.entry(forCode: "xszh"))))
    }

    /// Feeds name stations abroad differently than DB: "Utrecht C" is "Utrecht Centraal", "Aalborg" is
    /// "Aalborg St.", "Broenderslev" is "Brønderslev".
    @Test func looseNamesOfStationsAbroad() {
        func same(_ a: String, _ b: String) -> Bool { Ril100.looseNameKey(a) == Ril100.looseNameKey(b) }
        #expect(same("Utrecht C", "Utrecht Centraal"))
        #expect(same("Malmö Central", "Malmö Centralstation"))
        #expect(same("Friesach", "Friesach Bahnhof"))
        #expect(same("Aalborg", "Aalborg St."))
        #expect(same("Voss", "Voss stasjon"))
        #expect(same("Broenderslev", "Brønderslev St."))
        #expect(same("Basel SBB", "Basel SBB (CH)"))
        // Brackets are kept, and a lone word is a name, not a trailing station word.
        #expect(!same("Hof (Saale)", "Hof"))
        #expect(Ril100.looseNameKey("Station") == "station")
        #expect(!same("Friesach", "Friesach Busbahnhof"))
    }

    @Test func matchesLooselyNamedStationsAbroadInTheirCountry() {
        #expect(Ril100.code(for: station("a", "Utrecht Centraal", 52.0894, 5.1103)) == "XNU")
        #expect(Ril100.code(for: station("b", "Amsterdam Centraal", 52.3789, 4.9003)) == "XNAC")
        #expect(Ril100.code(for: station("c", "Aalborg St.", 57.0434, 9.9166)) == "XDA")
        #expect(Ril100.code(for: station("d", "Friesach Bahnhof", 46.9565, 14.4003)) == "XAF")
        #expect(Ril100.code(for: station("e", "Malmö Centralstation", 55.6094, 13.0006)) == "XVM")
        #expect(Ril100.code(for: station("f", "Brønderslev St.", 57.2706, 9.9411)) == "XDB")
        // The same name in another country, or without a position, isn't it.
        #expect(Ril100.code(for: station("g", "Friesach Bahnhof", 49.0, 8.0)) == nil)
        let unplaced = Station(id: "h", name: "Aalborg St.", coordinate: nil, evaNumber: nil, source: .transitous)
        #expect(Ril100.code(for: unplaced) == nil)
    }

    /// The same name beats a similar one even if the other code is shorter.
    @Test func sameNameBeatsSimilarNameAbroad() {
        let loose = Ril100.Entry(code: "XN", name: "Utrecht C", points: [])
        let exact = Ril100.Entry(code: "XNUCX", name: "Utrecht Centraal", points: [])
        let stop = station("a", "Utrecht Centraal", 52.0894, 5.1103)
        #expect(Ril100.entry(for: stop, in: [loose, exact])?.code == "XNUCX")
        #expect(Ril100.entry(for: stop, in: [exact, loose])?.code == "XNUCX")
    }

    /// A match by position beats one by name: a German station keeps its German code even if a station
    /// abroad is called alike.
    @Test func positionBeatsNameAbroad() {
        let german = Ril100.Entry(code: "ZZ", name: "Zürich HB", points: [Coordinate(latitude: 50, longitude: 8)])
        let abroad = Ril100.Entry(code: "A", name: "Zürich HB", points: [])
        let stop = station("a", "Zürich HB", 50.0001, 8.0001)
        #expect(Ril100.entry(for: stop, in: [abroad, german])?.code == "ZZ")
        #expect(Ril100.entry(for: stop, in: [german, abroad])?.code == "ZZ")
    }

    /// The station the code belongs to comes first and only once; behind a first hit whose name starts
    /// with the typed word.
    @Test func placesTheCodesStationFirstAndOnce() throws {
        let ff = try #require(Ril100.entry(forCode: "ff"))
        let hbf = station("hbf", "Frankfurt (Main) Hauptbahnhof", 50.1069, 8.6625)
        let tief = station("tief", "Frankfurt (Main) Hbf tief", 50.1072, 8.6650)
        let other = station("other", "Fulda", 50.554, 9.684)
        #expect(Ril100.placing(hbf, for: ff, typed: "ff", in: [other, tief, hbf]).map(\.id) == ["hbf", "other"])
        // Without the looked-up stop, the first hit that is the station moves up.
        #expect(Ril100.placing(nil, for: ff, typed: "ff", in: [other, tief, hbf]).map(\.id) == ["tief", "other"])
        #expect(Ril100.placing(nil, for: ff, typed: "ff", in: [other]).map(\.id) == ["other"])

        let harblek = try #require(Ril100.entry(forCode: "aha"))
        let aha = station("aha", "Aha", 47.8331, 8.1347)
        let harblekStop = station("harblek", "Harblek", 54.3619, 8.9625)
        #expect(Ril100.placing(harblekStop, for: harblek, typed: "Aha", in: [aha]).map(\.id) == ["aha", "harblek"])
        let altdoebern = try #require(Ril100.entry(forCode: "bad"))
        let altdoebernStop = station("altdoebern", "Altdöbern", 51.6528, 14.0092)
        let ragaz = station("ragaz", "Bad Ragaz", 47.0, 9.5)
        let toelz = station("toelz", "Bad Tölz", 47.76, 11.56)
        #expect(Ril100.placing(altdoebernStop, for: altdoebern, typed: "bad", in: [ragaz, toelz]).map(\.id)
            == ["ragaz", "altdoebern", "toelz"])
        let canyon = station("canyon", "Canyon MHP", 40.0, -100.0)
        let heimeranplatz = station("heimeranplatz", "München Heimeranplatz", 48.1330, 11.5315)
        #expect(Ril100.placing(heimeranplatz, for: try #require(Ril100.entry(forCode: "mhp")), typed: "mhp", in: [canyon])
            .map(\.id) == ["heimeranplatz", "canyon"])
    }

    /// The geocoder misses many of DB's full names, so the station is also looked up by their first
    /// part and the town.
    @Test func searchTextsForDBsNames() {
        #expect(Ril100.searchTexts(for: "Hof Hbf") == ["Hof Hbf", "Hof"])
        #expect(Ril100.searchTexts(for: "Frankfurt (Main) Hbf") == ["Frankfurt (Main) Hbf", "Frankfurt"])
        #expect(Ril100.searchTexts(for: "Berlin Hauptbahnhof - Lehrter Bahnhof")
            == ["Berlin Hauptbahnhof - Lehrter Bahnhof", "Berlin Hauptbahnhof", "Berlin"])
        #expect(Ril100.searchTexts(for: "Alexanderplatz") == ["Alexanderplatz"])
    }

    /// "ff" in the picker: Frankfurt (Main) Hbf, looked up by DB's name, first; its lower level, which
    /// the geocoder found for "ff" itself, left out.
    @Test func searchFindsTheStationForATypedCode() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Ril100GeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session), extraQueryDeadline: .seconds(60))

        let stations = try await provider.searchStations(StationSearch(parsing: "ff"), near: nil)

        #expect(stations.map(\.id) == ["frankfurtHbf", "fulda"])
    }

    /// A slow plain search for the letters of a code mustn't lose the code's station: `CombinedProvider`
    /// drops the whole search after 2.5 s, which left "xszh" with nothing.
    @Test func slowPlainSearchDoesntLoseTheCodesStation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowCodeGeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))

        let stations = try await provider.searchStations(StationSearch(parsing: "xszh"), near: nil)

        #expect(stations.map(\.id) == ["zurichHb"])
        // Checked against the slow answer itself, not a stopwatch, so a busy test runner can't fail it.
        #expect(!SlowCodeGeocodeProtocol.answeredSlowly.withLock { $0 })
    }

    /// "xnac" is DB's "Amsterdam C", which the feed calls "Amsterdam Centraal": found, with the bus stop
    /// of the same station left out.
    @Test func searchFindsAStationAbroadUnderAnotherName() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AbroadGeocodeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session), extraQueryDeadline: .seconds(60))

        let stations = try await provider.searchStations(StationSearch(parsing: "xnac"), near: nil)

        #expect(stations.first?.id == "amsterdamCentraal")
        #expect(!stations.contains { $0.id == "amsterdamBus" })
    }
}

/// Every query finds Amsterdam's station and a bus stop of it.
private final class AbroadGeocodeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"[{"type":"STOP","id":"amsterdamBus","name":"Amsterdam, Centraal Station","lat":52.3786,"lon":4.9005,"country":"NL","modes":["BUS"],"importance":0.001},"#
            + #"{"type":"STOP","id":"amsterdamCentraal","name":"Amsterdam Centraal","lat":52.3789,"lon":4.9003,"country":"NL","modes":["HIGHSPEED_RAIL","REGIONAL_RAIL"],"importance":0.02}]"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// "Zürich HB" gives the station at once; the plain search for the typed letters "xszh" answers only after 5 s.
private final class SlowCodeGeocodeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private let stopped = Mutex(false)
    /// Set once the slow answer is due, whether or not the request was still waiting for it.
    static let answeredSlowly = Mutex(false)
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        let url = request.url!
        let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "text" }?.value ?? ""
        let body = text == "Zürich HB"
            ? #"[{"type":"STOP","id":"zurichHb","name":"Zürich HB","lat":47.3779,"lon":8.5403,"country":"CH","modes":["HIGHSPEED_RAIL","REGIONAL_RAIL"],"importance":0.01}]"#
            : "[]"
        nonisolated(unsafe) let loader = self
        let finish: @Sendable () -> Void = {
            guard !loader.stopped.withLock({ $0 }) else { return }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
            loader.client?.urlProtocol(loader, didLoad: Data(body.utf8))
            loader.client?.urlProtocolDidFinishLoading(loader)
        }
        if text == "xszh" {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                Self.answeredSlowly.withLock { $0 = true }
                finish()
            }
        } else {
            finish()
        }
    }
}

/// "Frankfurt (Main) Hbf" gives the station, anything else ("ff" and its extras) its lower level and Fulda.
private final class Ril100GeocodeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let text = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "text" }?.value
        let body = text == "Frankfurt (Main) Hbf"
            ? #"[{"type":"STOP","id":"frankfurtHbf","name":"Frankfurt (Main) Hauptbahnhof","lat":50.1069,"lon":8.6625,"country":"DE","modes":["HIGHSPEED_RAIL","REGIONAL_RAIL"],"importance":0.02}]"#
            : #"[{"type":"STOP","id":"fulda","name":"Fulda","lat":50.554,"lon":9.684,"country":"DE","modes":["HIGHSPEED_RAIL"],"importance":0.004},"#
                + #"{"type":"STOP","id":"tief","name":"Frankfurt (Main) Hbf tief","lat":50.1072,"lon":8.665,"country":"DE","modes":["SUBURBAN"],"importance":0.01}]"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Rules & filters

@Suite struct RulesTests {
    let ice = Line(name: "ICE 423", number: "423", product: .highSpeed, operatorName: "DB Fernverkehr AG")
    let flix = Line(name: "FLX 1245", number: "1245", product: .longDistance, operatorName: "FlixTrain")
    let flixNoOperator = Line(name: "FLX 30", number: "30", product: .longDistance, operatorName: nil)
    let regio = Line(name: "RE 6", number: nil, product: .regionalExpress, operatorName: "National Express")
    let coach = Line(name: "FlixBus N123", number: nil, product: .coach, operatorName: "FlixBus")
    let sleeper = Line(name: "ES 453", number: "453", product: .longDistance, operatorName: "European Sleeper")

    @Test func bc100() {
        let rules = BC100Rules.default
        #expect(rules.isValid(ice))
        #expect(rules.isValid(regio))
        #expect(!rules.isValid(flix))
        #expect(!rules.isValid(flixNoOperator))
        #expect(!rules.isValid(coach))
        #expect(!rules.isValid(sleeper))
    }

    @Test func deutschlandticket() {
        let filter = TicketFilter.deutschlandticket
        #expect(filter.isValid(regio))
        #expect(filter.isValid(Line(name: "S 1", number: nil, product: .suburban, operatorName: "DB Regio")))
        #expect(filter.isValid(Line(name: "Bus EN", number: nil, product: .bus, operatorName: nil)))
        #expect(!filter.isValid(ice))
        #expect(!filter.isValid(flix))
        #expect(!filter.isValid(coach))
        #expect(!filter.isValid(Line(name: "IC 2013", number: "2013", product: .regional, operatorName: nil)))
    }

    func leg(_ line: Line, from: Station, to: Station) -> Leg {
        Leg(origin: from, destination: to, departure: TimeInfo(planned: .now, actual: nil),
            arrival: TimeInfo(planned: .now.addingTimeInterval(3600), actual: nil), departurePlatform: nil,
            arrivalPlatform: nil, tripId: "t", line: line, direction: nil, isWalking: false, cancelled: false,
            stopovers: [], remarks: [], source: .transitous)
    }

    @Test func ticketsStopAtTheBorder() {
        let dresden = station("8010085", "Dresden Hbf")
        let praha = Station(id: "cz-CZPTT_czptt:stop:CZ:57076", name: "Praha hl.n.", coordinate: nil, evaNumber: nil, source: .transitous)
        let decin = Station(id: "000005400003", name: "Děčín hl.n.", coordinate: nil, evaNumber: nil, source: .transitous)
        let wien = Station(id: "at:43:1", name: "Wien Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        let salzburg = station("8100002", "Salzburg Hbf")
        let kufstein = Station(id: "8100108", name: "Kufstein", coordinate: nil, evaNumber: nil, source: .transitous)
        let rosenheim = station("8000314", "Rosenheim")
        let czechR = Line(name: "R 20", number: "20", product: .regional, operatorName: "České dráhy")
        let rex = Line(name: "REX 1", number: "1", product: .regionalExpress, operatorName: "ÖBB")
        let dTicket = TicketFilter.deutschlandticket
        let bc100 = TicketFilter.bahnCard100(.default)
        for filter in [dTicket, bc100] {
            #expect(!filter.isValid(leg(czechR, from: dresden, to: praha)))
            #expect(!filter.isValid(leg(czechR, from: decin, to: dresden)))
            #expect(!filter.isValid(leg(rex, from: rosenheim, to: wien)))
            #expect(filter.isValid(leg(rex, from: rosenheim, to: salzburg)))
            #expect(filter.isValid(leg(rex, from: kufstein, to: rosenheim)))
            #expect(filter.isValid(leg(regio, from: dresden, to: rosenheim)))
        }
        // Official D-Ticket stops abroad, but not Basel SBB or Strasbourg.
        let venlo = Station(id: "8400597", name: "Venlo", coordinate: nil, evaNumber: nil, source: .transitous)
        let baselSBB = Station(id: "8500010", name: "Basel SBB", coordinate: nil, evaNumber: nil, source: .transitous)
        let strasbourg = Station(id: "8700011", name: "Strasbourg-Ville", coordinate: nil, evaNumber: nil, source: .transitous)
        let duesseldorf = station("8000085", "Düsseldorf Hbf")
        #expect(dTicket.isValid(leg(regio, from: duesseldorf, to: venlo)))
        #expect(!dTicket.isValid(leg(regio, from: duesseldorf, to: baselSBB)))
        #expect(!dTicket.isValid(leg(regio, from: rosenheim, to: strasbourg)))
        #expect(bc100.isValid(leg(regio, from: duesseldorf, to: venlo)))
        #expect(!bc100.isValid(leg(regio, from: duesseldorf, to: baselSBB)))
    }

    @Test func journeyAbroadOnlyFallsShortAtTheBorder() {
        let berlin = station("8011160", "Berlin Hbf")
        let hamburg = station("8002549", "Hamburg Hbf")
        let kopenhagen = Station(id: "8600626", name: "København H", coordinate: nil, evaNumber: nil, source: .transitous)
        let ec = Line(name: "EC 391", number: "391", product: .longDistance, operatorName: "DSB")
        let flix = Line(name: "FLX 30", number: "30", product: .longDistance, operatorName: "FlixTrain")
        func journey(_ legs: [Leg]) -> Journey {
            Journey(legs: legs, source: .transitous)
        }
        let abroad = journey([leg(ice, from: berlin, to: hamburg), leg(ec, from: hamburg, to: kopenhagen)])
        let bc100 = TicketFilter.bahnCard100(.default)
        #expect(!bc100.isValid(abroad))
        #expect(bc100.crossesBorder(abroad))
        // Wrong train as well as abroad: the border is not the only problem.
        #expect(!bc100.crossesBorder(journey([leg(flix, from: berlin, to: kopenhagen)])))
        // Inside Germany nothing crosses a border.
        #expect(!bc100.crossesBorder(journey([leg(ice, from: berlin, to: hamburg)])))
    }

    @Test func operatorListAppliesOnlyInGermany() {
        let berlin = station("8011160", "Berlin Hbf")
        // IDs as Transitous gives them for the Eurostar: no country in them.
        let brussels = Station(id: "fr-eurostar-gtfs-plan-de-transport-et-temps-reel_bruxelles_midi_1", name: "Bruxelles-Midi", coordinate: nil, evaNumber: nil, source: .transitous)
        let london = Station(id: "gb-great-britain_910GSTPX", name: "St-Pancras-International", coordinate: nil, evaNumber: nil, source: .transitous)
        let wien = Station(id: "at:43:1", name: "Wien Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        // Named as Transitous gives it: the "EST" prefix is on the BC100 list for the European Sleeper.
        let eurostar = Line(name: "EST 9157", number: "9157", product: .highSpeed, operatorName: "Eurostar")
        let flixAbroad = Line(name: "FLX 1298", number: "1298", product: .longDistance, operatorName: "FlixTrain")
        let bc100 = TicketFilter.bahnCard100(.default)
        // The ICE to Brussels is only valid up to the border; the Eurostar after it isn't blacklisted abroad.
        let toLondon = Journey(legs: [leg(ice, from: berlin, to: brussels), leg(eurostar, from: brussels, to: london)],
                               source: .transitous)
        #expect(!bc100.isValid(toLondon))
        #expect(bc100.crossesBorder(toLondon))
        // Inside Germany the operator list still applies, so a FlixTrain from Berlin to Vienna is out.
        #expect(!bc100.isValid(leg(flixAbroad, from: berlin, to: wien)))
        #expect(!bc100.isValid(leg(eurostar, from: berlin, to: brussels)))
        #expect(!bc100.crossesBorder(Journey(legs: [leg(flixAbroad, from: berlin, to: wien)], source: .transitous)))
        // Vienna to Budapest is entirely abroad; Berlin to Brussels touches Germany.
        let budapest = Station(id: "5500001", name: "Budapest Keleti", coordinate: nil, evaNumber: nil, source: .transitous)
        #expect(bc100.isEntirelyAbroad(Journey(legs: [leg(flixAbroad, from: wien, to: budapest)], source: .transitous)))
        #expect(!bc100.isEntirelyAbroad(toLondon))
        // Transitous names feeds after their country: Vienna is abroad, Köln Hbf via the Eurostar feed is not.
        let wienHbf = Station(id: "at-Railway-Current-Reference-Data-2026_Pat:49:1349", name: "Wien Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        let koeln = Station(id: "fr-eurostar-gtfs-plan-de-transport-et-temps-reel_koln_hbf", name: "Köln Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        #expect(CrossBorder.isAbroad(wienHbf, covered: []))
        // The Nightjet's stop in Vienna comes from DELFI, but its ID says "at:".
        let wienNightjet = Station(id: "de-DELFI_at:49:1349", name: "Wien Hauptbahnhof", coordinate: nil, evaNumber: nil, source: .transitous)
        #expect(CrossBorder.isAbroad(wienNightjet, covered: []))
        #expect(!CrossBorder.isAbroad(koeln, covered: []))
    }

    @Test func boardAbroadIsNotCovered() {
        let praha = Station(id: "cz-CZPTT_czptt:stop:CZ:57076", name: "Praha hl.n.", coordinate: nil, evaNumber: nil, source: .transitous)
        let czechR = Line(name: "R 20", number: "20", product: .regional, operatorName: nil)
        var abroad = entry(czechR)
        abroad.station = praha
        #expect(!TicketFilter.deutschlandticket.isValid(abroad))
        #expect(!TicketFilter.bahnCard100(.default).isValid(abroad))
        #expect(TicketFilter.deutschlandticket.isValid(entry(regio)))
    }

    func entry(_ line: Line, kind: BoardKind = .departures, otherEnd: String = "Berlin Hbf", terminal: Bool? = false) -> BoardEntry {
        BoardEntry(kind: kind, tripId: UUID().uuidString, station: station("8000207", "Köln Hbf"), line: line,
                   otherEnd: otherEnd, time: TimeInfo(planned: .now, actual: nil),
                   platform: PlatformInfo(planned: "1", actual: nil), cancelled: false,
                   terminatesOrOriginatesHere: terminal, remarks: [], source: .bahnDe)
    }

    @Test func boardKeepsPassingTrainsAndDropsTerminating() {
        let filter = BoardFilter()
        #expect(filter.includes(entry(ice)))
        #expect(filter.includes(entry(ice, terminal: nil)))
        #expect(!filter.includes(entry(ice, otherEnd: "Köln Hbf", terminal: true)))
        #expect(!filter.includes(entry(ice, kind: .arrivals, otherEnd: "Köln Hbf", terminal: true)))
    }

    @Test func boardProductsAndBC100() {
        let filter = BoardFilter(products: [.highSpeed, .longDistance], ticketFilter: .bahnCard100(.default))
        #expect(filter.includes(entry(ice)))
        #expect(!filter.includes(entry(flix)))
        #expect(!filter.includes(entry(regio)))
    }

    @Test func boardLongDistanceAndRegionalFilters() {
        let sBahn = Line(name: "S 1", number: nil, product: .suburban, operatorName: "S-Bahn Berlin GmbH")
        let longDistance = BoardFilter(products: Product.longDistanceProducts)
        #expect(longDistance.includes(entry(ice)))
        #expect(longDistance.includes(entry(flix)))
        #expect(!longDistance.includes(entry(regio)))
        #expect(!longDistance.includes(entry(sBahn)))
        let regional = BoardFilter(products: Product.regionalProducts)
        #expect(regional.includes(entry(regio)))
        #expect(!regional.includes(entry(ice)))
        #expect(!regional.includes(entry(sBahn)))
    }

    @Test func sBahnBerlinLineColors() {
        func line(_ name: String, _ op: String?, _ product: Product = .suburban) -> Line {
            Line(name: name, number: nil, product: product, operatorName: op)
        }
        #expect(line("S 41", "S-Bahn Berlin GmbH").lineColorHex == 0xAD5937)
        #expect(line("S5", "S-Bahn Berlin").lineColorHex == 0xEB7405)
        #expect(line("S 1", "S-Bahn Berlin GmbH").lineColorHex == 0xDA6BA2)
        // Same names elsewhere keep the S-Bahn green.
        #expect(line("S 1", "DB Regio AG S-Bahn München").lineColorHex == nil)
        #expect(line("S1", nil).lineColorHex == nil)
        #expect(line("S 99", "S-Bahn Berlin GmbH").lineColorHex == nil)
        #expect(line("S5", "S-Bahn Berlin", .bus).lineColorHex == nil)
    }

    #if canImport(SwiftUI)
    @Test func sBahnAndUBahnShowTheirLogos() {
        #expect(Line(name: "S9", number: nil, product: .suburban, operatorName: nil).symbolName == "s.circle.fill")
        #expect(Line(name: "U2", number: nil, product: .subway, operatorName: nil).symbolName == "u.square.fill")
        #expect(Line(name: "RE1", number: nil, product: .regional, operatorName: nil).symbolName == "tram.fill")
    }
    #endif

    @Test func uBahnAndFeedLineColors() {
        func line(_ name: String, _ op: String?, _ product: Product, feed: String? = nil) -> Line {
            Line(name: name, number: nil, product: product, operatorName: op, feedColorHex: Line.hex(fromFeedColor: feed))
        }
        // Berlin's U-Bahn from the table, only with BVG as operator.
        #expect(line("U 2", "Berliner Verkehrsbetriebe", .subway).lineColorHex == 0xDA421E)
        #expect(line("U9", "BVG", .subway).lineColorHex == 0xF3791D)
        #expect(line("U2", "Hamburger Hochbahn AG", .subway).lineColorHex == nil)
        // Other cities take the feed's route color, S-Bahn and U-Bahn only.
        #expect(line("S19", "DB Regio AG NRW", .suburban, feed: "00658e").lineColorHex == 0x00658E)
        #expect(line("S6", "DB Regio AG NRW", .suburban, feed: "#E21D3C").lineColorHex == 0xE21D3C)
        #expect(line("U3", "Hamburger Hochbahn AG", .subway, feed: "ff6600").lineColorHex == 0xFF6600)
        #expect(line("RE1", "DB Regio", .regional, feed: "00658e").lineColorHex == nil)
        #expect(line("S1", nil, .suburban, feed: "nonsense").lineColorHex == nil)
        // White text must stay readable: a near-white feed color falls back to the product's.
        #expect(line("S1", nil, .suburban, feed: "ffffcc").lineColorHex == nil)
        // The tables win over the feed.
        #expect(line("S1", "S-Bahn Berlin GmbH", .suburban, feed: "123456").lineColorHex == 0xDA6BA2)
    }

    @Test func transitousLineTakesRouteColor() throws {
        let json = #"{"mode":"SUBURBAN","displayName":"S19","routeShortName":"S19","agencyName":"DB","routeColor":"00658e","routeTextColor":"ffffff"}"#
        struct Probe: Decodable { var mode: String; var displayName: String?; var routeShortName: String?; var agencyName: String?; var routeColor: String? }
        let probe = try JSONDecoder().decode(Probe.self, from: Data(json.utf8))
        let info = MLineInfo(mode: probe.mode, displayName: probe.displayName, routeShortName: probe.routeShortName,
                             tripShortName: nil, agencyName: probe.agencyName, routeColor: probe.routeColor)
        #expect(info.toLine().feedColorHex == 0x00658E)
        #expect(info.toLine().lineColorHex == 0x00658E)
    }

    @Test func pkceMatchesRFC7636() {
        #expect(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(PKCE().verifier.count == 64)
    }

    @Test func lineNormalize() {
        #expect(Line.normalize("ICE  423") == Line.normalize("ice423"))
    }

    @Test func sBahnNameWithTripNumber() {
        #expect(Line(name: "S 8", number: "8", product: .suburban, operatorName: nil, tripNumber: "37856").nameWithTripNumber == "S 8 (37856)")
        #expect(Line(name: "S 8", number: "8", product: .suburban, operatorName: nil).nameWithTripNumber == "S 8")
        #expect(Line(name: "S 8 (37856)", number: "8", product: .suburban, operatorName: nil, tripNumber: "37856").nameWithTripNumber == "S 8 (37856)")
        #expect(Line(name: "RE 14a", number: "14", product: .regionalExpress, operatorName: nil, tripNumber: "17677").nameWithTripNumber == "RE 14a")
        #expect(Line(name: "U 2", number: "2", product: .subway, operatorName: nil, tripNumber: "12").nameWithTripNumber == "U 2")
    }
}

// MARK: - Providers with mocks

final class MockProvider: TransitProvider, @unchecked Sendable {
    let source: DataSource
    var failing = false
    var boards: [BoardEntry] = []
    /// Arrival boards, when they should differ from `boards`.
    var arrivalBoards: [BoardEntry]?
    var trips: [String: Trip] = [:]
    var journeyPages: [JourneyPage] = []
    var calls: [String] = []
    var receivedCursors: [String?] = []
    private let lock = NSLock()

    init(source: DataSource) { self.source = source }

    private func record(_ call: String) throws {
        lock.withLock { calls.append(call) }
        if failing { throw TransitError.http(status: 503, body: nil) }
    }

    func searchStations(_ query: String) async throws -> [Station] {
        try record("search")
        return [station("1", query, source: source)]
    }

    func journeys(_ query: JourneyQuery) async throws -> JourneyPage {
        try record("journeys")
        lock.withLock { receivedCursors.append(query.cursor) }
        return journeyPages.first ?? JourneyPage(journeys: [], earlierCursor: nil, laterCursor: nil, source: source)
    }

    func board(_ kind: BoardKind, at station: Station, date: Date, duration: Int, products: Set<Product>) async throws -> [BoardEntry] {
        try record("board")
        return kind == .arrivals ? arrivalBoards ?? boards : boards
    }

    func trip(id: String) async throws -> Trip {
        try record("trip")
        guard let trip = trips[id] else { throw TransitError.notFound(id) }
        return trip
    }
}

@Suite struct NightTrainTests {
    private func line(_ name: String, _ product: Product, operator op: String? = nil, nightRail: Bool? = nil) -> Line {
        Line(name: name, number: nil, product: product, operatorName: op, nightRail: nightRail)
    }

    /// Names, products and operators as Transitous gives them (#241).
    @Test func recognizesNightTrains() {
        #expect(line("NJ 402", .longDistance, operator: "NS International", nightRail: true).isNightTrain)
        // SNCB's feed has the Nightjet as a plain high-speed "NJ", MÁV's and PKP's the EuroNight as long-distance.
        #expect(line("NJ", .highSpeed, operator: "NMBS/SNCB").isNightTrain)
        #expect(line("EN", .longDistance, operator: "PKP Intercity").isNightTrain)
        #expect(line("EN 40406", .longDistance).isNightTrain)
        #expect(line("ES 401", .longDistance, operator: "European Sleeper", nightRail: true).isNightTrain)
        #expect(line("300", .longDistance, operator: "Snälltåget").isNightTrain)
        #expect(line("NT", .longDistance, operator: "Snälltåget", nightRail: true).isNightTrain)
        #expect(line("D 13", .longDistance, operator: "Alpen-Sylt Nachtexpress").isNightTrain)
    }

    @Test func leavesOtherTrainsAndBusesAlone() {
        #expect(!line("ICE 645", .highSpeed, operator: "DB Fernverkehr AG").isNightTrain)
        #expect(!line("EC 177", .longDistance, operator: "České dráhy").isNightTrain)
        #expect(!line("RE 5", .regionalExpress).isNightTrain)
        #expect(!line("EN1", .bus).isNightTrain)
        #expect(!line("FLX 30", .longDistance, operator: "FlixTrain").isNightTrain)
    }

    /// The filter groups ICE/RJX/TGV, IC/EC, night trains and IR/FLX; `product` itself stays as it was.
    @Test func sortsLongDistanceTrainsIntoFilterGroups() {
        #expect(line("ICE 645", .highSpeed).filterProduct == .highSpeed)
        #expect(line("RJX 765", .highSpeed).filterProduct == .highSpeed)
        #expect(line("IC 2013", .longDistance).filterProduct == .longDistance)
        #expect(line("EC 177", .longDistance).filterProduct == .longDistance)
        #expect(line("NJ 402", .longDistance, nightRail: true).filterProduct == .nightTrain)
        #expect(line("NJ", .highSpeed, operator: "NMBS/SNCB").filterProduct == .nightTrain)
        #expect(line("IR 2432", .longDistance).filterProduct == .interregio)
        #expect(line("FLX 30", .longDistance, operator: "FlixTrain").filterProduct == .interregio)
        #expect(line("FLX 30", .longDistance, operator: "FlixTrain").product == .longDistance)
        #expect(line("RE 5", .regionalExpress).filterProduct == .regionalExpress)
        // A bus or tram line with the letters "IR" or "EN" is no train.
        #expect(line("IR1", .bus).filterProduct == .bus)
    }

    @Test func boardFilterUsesTheFilterGroups() {
        let night = line("NJ 402", .longDistance, nightRail: true)
        let ic = line("IC 2013", .longDistance)
        let withoutNight = BoardFilter(products: Product.longDistanceProducts.subtracting([.nightTrain]))
        #expect(!withoutNight.products.contains(night.filterProduct))
        #expect(withoutNight.products.contains(ic.filterProduct))
        #expect(Product.allCases.filter(\.isLongDistance) == [.highSpeed, .longDistance, .nightTrain, .interregio])
        #expect(Product.nightTrain.isTrain && Product.interregio.isTrain)
    }

    /// Searches saved before the two groups existed meant all of IC/EC's trains.
    @Test func upgradesSavedProductSelections() throws {
        #expect(Product.upgradingLegacySelection([.highSpeed, .longDistance]) == [.highSpeed, .longDistance, .nightTrain, .interregio])
        #expect(Product.upgradingLegacySelection([.highSpeed, .regional]) == [.highSpeed, .regional])
        let station = Station(id: "1", name: "Hamburg Hbf", coordinate: Coordinate(latitude: 53.55, longitude: 10.0),
                              evaNumber: nil, source: .transitous)
        let legacy = #"{"station":\#(String(decoding: try JSONEncoder().encode(station), as: UTF8.self)),"minStayMinutes":0,"products":["longDistance"]}"#
        #expect(try JSONDecoder().decode(ViaWaypoint.self, from: Data(legacy.utf8)).products == [.longDistance, .nightTrain, .interregio])
        // Saved by this version, a deliberate IC/EC-only choice stays that way.
        let current = ViaWaypoint(station: station, products: [.longDistance])
        let roundTrip = try JSONDecoder().decode(ViaWaypoint.self, from: JSONEncoder().encode(current))
        #expect(roundTrip.products == [.longDistance])
    }

    @Test func transitousNightRailModeMarksTheLine() {
        let night = MLineInfo(mode: "NIGHT_RAIL", displayName: "NT", routeShortName: nil, tripShortName: nil,
                              agencyName: "SJ").toLine()
        #expect(night.nightRail == true)
        #expect(night.isNightTrain)
        let day = MLineInfo(mode: "LONG_DISTANCE", displayName: "IC 2013", routeShortName: nil, tripShortName: nil,
                            agencyName: "DB Fernverkehr AG").toLine()
        #expect(day.nightRail == nil)
        #expect(!day.isNightTrain)
    }

    /// Saved journeys from before the flag existed still decode.
    @Test func decodesLinesWithoutTheFlag() throws {
        let json = #"{"name":"NJ 40490","product":"longDistance"}"#
        let line = try JSONDecoder().decode(Line.self, from: Data(json.utf8))
        #expect(line.nightRail == nil)
        #expect(line.isNightTrain)
    }
}

@Suite struct CombinedProviderTests {
    @Test func fallsBackAndCoolsDown() async throws {
        let primary = MockProvider(source: .bahnDe)
        primary.failing = true
        let fallback = MockProvider(source: .transitous)
        let combined = CombinedProvider(primary: primary, fallback: fallback, bahnDe: nil, cooldown: 60)

        let first = try await combined.searchStations("Köln")
        #expect(first.first?.source == .transitous)
        _ = try await combined.searchStations("Köln")
        // Second call skips the failing primary during cooldown.
        #expect(primary.calls.count == 1)
        #expect(fallback.calls.count == 2)
    }

    @Test func usesPrimaryWhenHealthy() async throws {
        let primary = MockProvider(source: .bahnDe)
        let fallback = MockProvider(source: .transitous)
        let combined = CombinedProvider(primary: primary, fallback: fallback, bahnDe: nil)
        let result = try await combined.searchStations("Köln")
        #expect(result.first?.source == .bahnDe)
        #expect(fallback.calls.isEmpty)
    }

    @Test func cursorPrefix() {
        #expect(CombinedProvider.cursorSource("transitous:abc") == .transitous)
        #expect(CombinedProvider.stripCursor("dbRest:laterThan=x", source: .dbRest) == "laterThan=x")
        #expect(CombinedProvider.stripCursor("dbRest:laterThan=x", source: .transitous) == nil)
    }
}

@Suite struct TrainPickerTests {
    let koeln = station("8000207", "Köln Hbf", 50.943, 6.958)
    let duesseldorf = station("8000085", "Düsseldorf Hbf", 51.219, 6.794)
    let berlin = station("8011160", "Berlin Hbf", 52.525, 13.369)
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    func stop(_ s: Station, arr: Double?, dep: Double?, access: StopAccess = .normal) -> Stopover {
        Stopover(station: s, arrival: arr.map { TimeInfo(planned: base.addingTimeInterval($0 * 60), actual: nil) },
                 departure: dep.map { TimeInfo(planned: base.addingTimeInterval($0 * 60), actual: nil) },
                 arrivalPlatform: nil, departurePlatform: nil, cancelled: false, access: access)
    }

    func trip(_ id: String, _ name: String, _ stops: [Stopover]) -> Trip {
        Trip(id: id, line: Line(name: name, number: String(name.split(separator: " ").last!), product: .highSpeed, operatorName: "DB Fernverkehr AG"),
             direction: "Berlin Hbf", stopovers: stops, cancelled: false, remarks: [], source: .bahnDe)
    }

    func boardEntry(_ trip: Trip, minutes: Double) -> BoardEntry {
        BoardEntry(kind: .departures, tripId: trip.id, station: koeln, line: trip.line!, otherEnd: "Berlin Hbf",
                   time: TimeInfo(planned: base.addingTimeInterval(minutes * 60), actual: nil),
                   platform: PlatformInfo(planned: nil, actual: nil), cancelled: false,
                   terminatesOrOriginatesHere: false, remarks: [], source: .bahnDe)
    }

    func makePicker() -> (TrainPicker, Trip, Trip) {
        let fast = trip("ice1", "ICE 1", [stop(koeln, arr: nil, dep: 0), stop(berlin, arr: 240, dep: nil)])
        let slow = trip("ice423", "ICE 423", [stop(koeln, arr: nil, dep: 10), stop(duesseldorf, arr: 30, dep: 32), stop(berlin, arr: 290, dep: nil)])
        let other = trip("ice999", "ICE 999", [stop(koeln, arr: nil, dep: 20), stop(duesseldorf, arr: 40, dep: nil)])
        let primary = MockProvider(source: .bahnDe)
        primary.boards = [boardEntry(fast, minutes: 0), boardEntry(slow, minutes: 10), boardEntry(other, minutes: 20)]
        primary.trips = ["ice1": fast, "ice423": slow, "ice999": other]
        let provider = CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil)
        return (TrainPicker(provider: provider), fast, slow)
    }

    @Test func alternativesOnlyIncludeTrainsReachingDestination() async throws {
        let (picker, fast, _) = makePicker()
        let leg = try #require(fast.leg(from: koeln, to: berlin))
        let alternatives = try await picker.alternatives(for: leg)
        #expect(alternatives.map { $0.line?.name } == ["ICE 423"])
    }

    /// Ring lines (S41) run one trip for many laps: the alternatives are the laps around the leg's time,
    /// boarded at that lap's visit, not the trip's first call hours earlier.
    @Test func ringLineAlternativesBoardTheLapOnTheBoard() async throws {
        // Köln → Düsseldorf → Berlin → Köln … every 60 minutes, first lap at 03:00 (-480 min).
        var stops: [Stopover] = []
        for lap in 0..<12 {
            let t = Double(-480 + lap * 60)
            stops += [stop(koeln, arr: lap == 0 ? nil : t, dep: t), stop(duesseldorf, arr: t + 10, dep: t + 11),
                      stop(berlin, arr: t + 30, dep: t + 31)]
        }
        let ring = trip("s41", "S 41", stops)
        let primary = MockProvider(source: .bahnDe)
        primary.boards = [-60.0, 0, 60, 120].map { boardEntry(ring, minutes: $0) }
        primary.trips = ["s41": ring]
        let picker = TrainPicker(provider: CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil))
        let leg = try #require(ring.leg(from: koeln, to: duesseldorf, departingAround: base))
        #expect(leg.departure.planned == base)
        let alternatives = try await picker.alternatives(for: leg)
        #expect(alternatives.map { $0.departure.planned.timeIntervalSince(base) / 60 } == [-60, 60, 120])
        #expect(alternatives.allSatisfy { $0.arrival.planned.timeIntervalSince($0.departure.planned) == 10 * 60 })
    }

    /// Boarding and exit on a ring trip are the visits at the leg's own times, not the first ones.
    @Test func ringLineBoardingAndExitVisits() throws {
        let ring = trip("s41", "S 41", [stop(koeln, arr: nil, dep: 0), stop(berlin, arr: 30, dep: 31),
                                        stop(koeln, arr: 60, dep: 61), stop(berlin, arr: 90, dep: nil)])
        let board = try #require(ring.boardingIndex(at: koeln, departingAround: base.addingTimeInterval(61 * 60)))
        #expect(board == 2)
        #expect(ring.exitIndex(at: berlin, after: board, arrivingAround: base.addingTimeInterval(90 * 60)) == 3)
        #expect(ring.exitIndex(at: berlin, after: 0, arrivingAround: base.addingTimeInterval(30 * 60)) == 1)
        #expect(ring.boardingIndex(at: koeln, departingAround: nil) == 0)
    }

    @Test func forceTrainByName() async throws {
        let (picker, _, _) = makePicker()
        let match = try await picker.journey(withTrain: "ice423", from: koeln, to: berlin, date: base)
        #expect(match.journey.legs.count == 1)
        #expect(match.journey.legs[0].line?.name == "ICE 423")
        #expect(match.breaksBoardingRules == false)
        #expect(match.alternative == nil)
        let byNumber = try await picker.journey(withTrain: "423", from: koeln, to: berlin, date: base)
        #expect(byNumber.journey.legs[0].tripId == "ice423")
        await #expect(throws: TransitError.self) {
            try await picker.journey(withTrain: "ICE 999", from: koeln, to: berlin, date: base)
        }
    }

    @Test func forceTrainIgnoresBoardingRestrictionAndOffersAlternative() async throws {
        let restricted = trip("ice777", "ICE 777", [
            stop(koeln, arr: nil, dep: 0, access: .exitOnly),
            stop(berlin, arr: 240, dep: nil),
        ])
        let primary = MockProvider(source: .bahnDe)
        primary.boards = [BoardEntry(kind: .departures, tripId: restricted.id, station: koeln, line: restricted.line!,
                                     otherEnd: "Berlin Hbf", time: TimeInfo(planned: base, actual: nil),
                                     platform: PlatformInfo(planned: nil, actual: nil), cancelled: false,
                                     terminatesOrOriginatesHere: false, remarks: [], access: .exitOnly, source: .bahnDe)]
        primary.trips = ["ice777": restricted]
        let legalTrip = trip("re1", "RE 1", [stop(koeln, arr: nil, dep: 5), stop(berlin, arr: 260, dep: nil)])
        primary.journeyPages = [JourneyPage(journeys: [Journey(legs: [try #require(legalTrip.leg(from: koeln, to: berlin))], source: .bahnDe)],
                                            earlierCursor: nil, laterCursor: nil, source: .bahnDe)]
        let provider = CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil)
        let picker = TrainPicker(provider: provider)

        let match = try await picker.journey(withTrain: "ICE 777", from: koeln, to: berlin, date: base)
        #expect(match.journey.legs[0].tripId == "ice777")
        #expect(match.breaksBoardingRules == true)
        #expect(match.alternative?.legs.first?.line?.name == "RE 1")
    }

    @Test func replaceLastLeg() async throws {
        let (picker, fast, slow) = makePicker()
        let journey = Journey(legs: [try #require(fast.leg(from: koeln, to: berlin))], source: .bahnDe)
        let newLeg = try #require(slow.leg(from: koeln, to: berlin))
        let replaced = try await picker.replacing(legAt: 0, in: journey, with: newLeg, finalDestination: berlin)
        #expect(replaced.journey.legs.map(\.tripId) == ["ice423"])
        #expect(replaced.missedConnection == nil)
    }

    func transferPicker() throws -> (TrainPicker, Leg, Journey) {
        let fast = trip("ice1", "ICE 1", [stop(koeln, arr: nil, dep: 0), stop(berlin, arr: 240, dep: nil)])
        let toDuesseldorf = trip("re5", "RE 5", [stop(koeln, arr: nil, dep: 15), stop(duesseldorf, arr: 40, dep: nil)])
        let onwards = trip("ice10", "ICE 10", [stop(duesseldorf, arr: nil, dep: 50), stop(berlin, arr: 300, dep: nil)])
        let late = trip("ice12", "ICE 12", [stop(duesseldorf, arr: nil, dep: 400), stop(berlin, arr: 640, dep: nil)])
        let lateFeeder = trip("re7", "RE 7", [stop(koeln, arr: nil, dep: 360), stop(duesseldorf, arr: 385, dep: nil)])
        let withTransfer = Journey(legs: [try #require(toDuesseldorf.leg(from: koeln, to: duesseldorf)),
                                          try #require(onwards.leg(from: duesseldorf, to: berlin))], source: .bahnDe)
        let tooLate = Journey(legs: [try #require(lateFeeder.leg(from: koeln, to: duesseldorf)),
                                     try #require(late.leg(from: duesseldorf, to: berlin))], source: .bahnDe)
        let direct = Journey(legs: [try #require(fast.leg(from: koeln, to: berlin))], source: .bahnDe)
        let primary = MockProvider(source: .bahnDe)
        primary.journeyPages = [JourneyPage(journeys: [direct, withTransfer, tooLate], earlierCursor: nil, laterCursor: nil, source: .bahnDe)]
        let provider = CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil)
        return (TrainPicker(provider: provider), try #require(fast.leg(from: koeln, to: berlin)), withTransfer)
    }

    @Test func connectionsWithTransfersSkipDirectAndOutOfWindow() async throws {
        let (picker, leg, withTransfer) = try transferPicker()
        let connections = try await picker.connections(for: leg)
        #expect(connections.map(\.id) == [withTransfer.id])
    }

    @Test func replaceLegWithConnection() async throws {
        let (picker, leg, withTransfer) = try transferPicker()
        let journey = Journey(legs: [leg], source: .bahnDe)
        let replaced = try await picker.replacing(legAt: 0, in: journey, with: withTransfer.legs, finalDestination: berlin)
        #expect(replaced.journey.legs.map(\.tripId) == ["re5", "ice10"])
    }

    /// Köln → Düsseldorf in ICE 999 (arrives :40), then on to Berlin in ICE 10 (leaves :50).
    func journeyWithOnwardTrain() throws -> (TrainPicker, Journey) {
        let (picker, _, _) = makePicker()
        let feeder = trip("ice999", "ICE 999", [stop(koeln, arr: nil, dep: 20), stop(duesseldorf, arr: 40, dep: nil)])
        let onwards = trip("ice10", "ICE 10", [stop(duesseldorf, arr: nil, dep: 50), stop(berlin, arr: 300, dep: nil)])
        let journey = Journey(legs: [try #require(feeder.leg(from: koeln, to: duesseldorf)),
                                     try #require(onwards.leg(from: duesseldorf, to: berlin))], source: .bahnDe)
        return (picker, journey)
    }

    @Test func otherTrainKeepsConnectionThatStillWorks() async throws {
        let (picker, journey) = try journeyWithOnwardTrain()
        let earlier = trip("ice423", "ICE 423", [stop(koeln, arr: nil, dep: 10), stop(duesseldorf, arr: 30, dep: nil)])
        let replaced = try await picker.replacing(legAt: 0, in: journey, with: try #require(earlier.leg(from: koeln, to: duesseldorf)),
                                                  finalDestination: berlin)
        #expect(replaced.journey.legs.map(\.tripId) == ["ice423", "ice10"])
        #expect(replaced.missedConnection == nil)
    }

    @Test func otherTrainReportsMissedConnection() async throws {
        let (picker, journey) = try journeyWithOnwardTrain()
        let later = trip("re7", "RE 7", [stop(koeln, arr: nil, dep: 30), stop(duesseldorf, arr: 55, dep: nil)])
        let replaced = try await picker.replacing(legAt: 0, in: journey, with: try #require(later.leg(from: koeln, to: duesseldorf)),
                                                  finalDestination: berlin)
        // The old onward train stays (the user may ignore it); the result names it as missed.
        #expect(replaced.journey.legs.map(\.tripId) == ["re7", "ice10"])
        let missed = try #require(replaced.missedConnection)
        #expect(missed.legIndex == 1)
        #expect(missed.leg.tripId == "ice10")
        #expect(missed.arriving.tripId == "re7")
        #expect(missed.earliestDeparture == base.addingTimeInterval(56 * 60))
    }

    @Test func missedConnectionLooksPastWalkAndNeedsAMinute() throws {
        let (_, journey) = try journeyWithOnwardTrain()
        let walk = Leg(origin: duesseldorf, destination: duesseldorf,
                       departure: TimeInfo(planned: base.addingTimeInterval(40 * 60), actual: nil),
                       arrival: TimeInfo(planned: base.addingTimeInterval(45 * 60), actual: nil),
                       departurePlatform: nil, arrivalPlatform: nil, tripId: nil, line: nil, direction: nil,
                       isWalking: true, cancelled: false, stopovers: [], remarks: [], source: .bahnDe)
        var withWalk = Journey(legs: [journey.legs[0], walk, journey.legs[1]], source: .bahnDe)
        #expect(withWalk.missedConnection(after: 0) == nil)
        // Arriving :49:30 leaves only half a minute: missed, as `connectionIssues` counts it.
        withWalk.legs[0].arrival.actual = base.addingTimeInterval(49.5 * 60)
        #expect(withWalk.missedConnection(after: 0)?.legIndex == 2)
        #expect(withWalk.missedConnection(after: 2) == nil)
    }

    @Test func reroutesSkipTheTransferPoint() async throws {
        let (picker, _, withTransfer) = try transferPicker()
        // Köln → Düsseldorf → Berlin: the direct ICE 1 to Berlin counts, the change in Düsseldorf doesn't.
        let reroutes = try await picker.reroutes(for: withTransfer.legs[0], to: berlin)
        #expect(reroutes.map { $0.legs.map(\.tripId) } == [["ice1"]])
    }

    @Test func rerouteTargetIsNextViaOrDestination() throws {
        let (_, _, withTransfer) = try transferPicker()
        #expect(withTransfer.rerouteTargetIndex(from: 0, vias: [], finalDestination: berlin) == 1)
        // Düsseldorf is a via: the leg already ends at a point the route has to pass.
        #expect(withTransfer.rerouteTargetIndex(from: 0, vias: [duesseldorf], finalDestination: berlin) == nil)
        #expect(withTransfer.rerouteTargetIndex(from: 1, vias: [], finalDestination: berlin) == nil)
    }

    @Test func rerouteReplacesLegsUpToTarget() async throws {
        let (picker, direct, withTransfer) = try transferPicker()
        let replaced = try await picker.replacing(legsIn: 0...1, in: withTransfer, with: [direct], finalDestination: berlin)
        #expect(replaced.journey.legs.map(\.tripId) == ["ice1"])
        #expect(replaced.missedConnection == nil)
    }

    @Test func alternativesForMissedConnectionLeaveAfterArrival() async throws {
        let (picker, _, _) = makePicker()
        let other = trip("ice999", "ICE 999", [stop(koeln, arr: nil, dep: 20), stop(duesseldorf, arr: 40, dep: nil)])
        let leg = try #require(other.leg(from: koeln, to: duesseldorf))
        #expect(try await picker.alternatives(for: leg).map(\.tripId) == ["ice423"])
        // ICE 423 leaves at :10, before the train before it gets in.
        #expect(try await picker.alternatives(for: leg, notBefore: base.addingTimeInterval(15 * 60)).isEmpty)
    }
}

/// "Anderer Zug" in the middle of a journey A → B → C → D (#226): Köln → Düsseldorf → Hamm → Berlin.
@Suite struct MidJourneyReplaceTests {
    let a = station("8000207", "Köln Hbf", 50.943, 6.958)
    let b = station("8000085", "Düsseldorf Hbf", 51.219, 6.794)
    let c = station("8000149", "Hamm (Westf)", 51.678, 7.808)
    let d = station("8011160", "Berlin Hbf", 52.525, 13.369)
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    func time(_ minutes: Double?) -> TimeInfo? { minutes.map { TimeInfo(planned: base.addingTimeInterval($0 * 60), actual: nil) } }

    func trip(_ id: String, _ name: String, _ stops: [(Station, Double?, Double?)]) -> Trip {
        Trip(id: id, line: Line(name: name, number: String(name.split(separator: " ").last!), product: .highSpeed, operatorName: nil),
             direction: "Berlin Hbf",
             stopovers: stops.map { Stopover(station: $0.0, arrival: time($0.1), departure: time($0.2),
                                             arrivalPlatform: nil, departurePlatform: nil, cancelled: false) },
             cancelled: false, remarks: [], source: .bahnDe)
    }

    func entry(_ trip: Trip, at station: Station, planned: Double, actual: Double? = nil) -> BoardEntry {
        BoardEntry(kind: .departures, tripId: trip.id, station: station, line: trip.line!, otherEnd: "Berlin Hbf",
                   time: TimeInfo(planned: base.addingTimeInterval(planned * 60), actual: actual.map { base.addingTimeInterval($0 * 60) }),
                   platform: PlatformInfo(planned: nil, actual: nil), cancelled: false,
                   terminatesOrOriginatesHere: false, remarks: [], source: .bahnDe)
    }

    var re1: Trip { trip("re1", "RE 1", [(a, nil, 0), (b, 20, nil)]) }
    var ice2: Trip { trip("ice2", "ICE 2", [(b, nil, 30), (c, 60, nil)]) }
    var ice3: Trip { trip("ice3", "ICE 3", [(c, nil, 70), (d, 200, nil)]) }
    /// Later train B → C: gets in at :75, after ICE 3 has left.
    var ice4: Trip { trip("ice4", "ICE 4", [(b, nil, 50), (c, 75, nil)]) }
    var ice5: Trip { trip("ice5", "ICE 5", [(c, nil, 90), (d, 210, nil)]) }
    /// Through train B → C → D: an "Andere Routenführung" without the change in C.
    var ice6: Trip { trip("ice6", "ICE 6", [(b, nil, 55), (c, 79, 80), (d, 190, nil)]) }
    /// Planned before ICE 4 gets in, but running 10 min late.
    var ice7: Trip { trip("ice7", "ICE 7", [(c, nil, 72), (d, 205, nil)]) }

    func plan() throws -> Journey {
        Journey(legs: [try #require(re1.leg(from: a, to: b)), try #require(ice2.leg(from: b, to: c)),
                       try #require(ice3.leg(from: c, to: d))], source: .bahnDe)
    }

    func picker(boards: [BoardEntry] = [], journeys: [Journey] = []) -> TrainPicker {
        let primary = MockProvider(source: .bahnDe)
        primary.boards = boards
        primary.trips = Dictionary(uniqueKeysWithValues: [re1, ice2, ice3, ice4, ice5, ice6, ice7].map { ($0.id, $0) })
        primary.journeyPages = [JourneyPage(journeys: journeys, earlierCursor: nil, laterCursor: nil, source: .bahnDe)]
        return TrainPicker(provider: CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil))
    }

    @Test func laterTrainMissesConnectionThenPickTrainForIt() async throws {
        let picker = picker(boards: [entry(ice3, at: c, planned: 70), entry(ice5, at: c, planned: 90),
                                     entry(ice6, at: c, planned: 80), entry(ice7, at: c, planned: 72, actual: 82)])
        let journey = try plan()
        // Step 1: ICE 4 instead of ICE 2. RE 1 and ICE 3 stay, ICE 3 is reported as missed.
        let first = try await picker.replacing(legAt: 1, in: journey, with: try #require(ice4.leg(from: b, to: c)), finalDestination: d)
        #expect(first.journey.legs.map(\.tripId) == ["re1", "ice4", "ice3"])
        let missed = try #require(first.missedConnection)
        #expect(missed.legIndex == 2)
        #expect(missed.earliestDeparture == base.addingTimeInterval(76 * 60))
        // "Ignorieren" keeps that plan: the existing warning shows the transfer as missed.
        #expect(first.journey.connectionIssues().contains { if case .transferMissed = $0 { true } else { false } })
        // Step 2: "Alternativen zeigen" lists trains C → D leaving from :76 on, the late ICE 7 included.
        let others = try await picker.alternatives(for: missed.leg, notBefore: missed.earliestDeparture)
        #expect(others.map(\.tripId) == ["ice7", "ice6", "ice5"])
        // Step 3: picking ICE 5 fixes the plan.
        let second = try await picker.replacing(legAt: missed.legIndex, in: first.journey,
                                                with: try #require(ice5.leg(from: c, to: d)), finalDestination: d)
        #expect(second.journey.legs.map(\.tripId) == ["re1", "ice4", "ice5"])
        #expect(second.missedConnection == nil)
        #expect(second.journey.connectionIssues().isEmpty)
    }

    @Test func alternativesAtBusyStationPreferTrainsReachingDestination() async throws {
        // Like S2 Gesundbrunnen → Bernau: plenty of trains of the same kind leave around the same time
        // for elsewhere; the next one to C comes later and only made the list via C's arrivals.
        let elsewhere = (1...30).map { trip("s\($0)", "ICE \($0 + 100)", [(b, nil, 30 + Double($0) * 0.5), (a, 60, nil)]) }
        let toC = trip("ice9", "ICE 9", [(b, nil, 70), (c, 100, nil)])
        let primary = MockProvider(source: .bahnDe)
        primary.boards = elsewhere.map { entry($0, at: b, planned: $0.stopovers[0].departure!.planned.timeIntervalSince(base) / 60) }
            + [entry(toC, at: b, planned: 70)]
        primary.arrivalBoards = [entry(toC, at: c, planned: 100)]
        primary.trips = Dictionary(uniqueKeysWithValues: (elsewhere + [toC, ice2]).map { ($0.id, $0) })
        let picker = TrainPicker(provider: CombinedProvider(primary: primary, fallback: MockProvider(source: .transitous), bahnDe: nil),
                                 maxCandidates: 5)
        let others = try await picker.alternatives(for: try #require(ice2.leg(from: b, to: c)))
        #expect(others.map(\.tripId) == ["ice9"])
    }

    @Test func earlierTrainKeepsConnection() async throws {
        let earlier = trip("ice8", "ICE 8", [(b, nil, 25), (c, 55, nil)])
        let replaced = try await picker().replacing(legAt: 1, in: try plan(), with: try #require(earlier.leg(from: b, to: c)), finalDestination: d)
        #expect(replaced.journey.legs.map(\.tripId) == ["re1", "ice8", "ice3"])
        #expect(replaced.missedConnection == nil)
    }

    @Test func rerouteStraightToDestination() async throws {
        let journey = try plan()
        let sameRouting = Journey(legs: [try #require(ice2.leg(from: b, to: c)), try #require(ice3.leg(from: c, to: d))], source: .bahnDe)
        let through = Journey(legs: [try #require(ice6.leg(from: b, to: d))], source: .bahnDe)
        let picker = picker(journeys: [sameRouting, through])
        // ICE 2 ends in Hamm, a mere transfer point: Berlin is the next goal.
        let target = try #require(journey.rerouteTargetIndex(from: 1, vias: [], finalDestination: d))
        #expect(target == 2)
        let reroutes = try await picker.reroutes(for: journey.legs[1], to: journey.legs[target].destination)
        #expect(reroutes.map(\.id) == [through.id])
        let replaced = try await picker.replacing(legsIn: 1...target, in: journey, with: through.legs, finalDestination: d)
        #expect(replaced.journey.legs.map(\.tripId) == ["re1", "ice6"])
        #expect(replaced.missedConnection == nil)
        // RE 1 isn't touched; ICE 6 leaves Düsseldorf after it gets in.
        #expect(replaced.journey.connectionIssues().isEmpty)
    }

    @Test func noRerouteWhenLegEndsAtVia() throws {
        #expect(try plan().rerouteTargetIndex(from: 1, vias: [c], finalDestination: d) == nil)
        // From Köln, the via Hamm is the next goal: a reroute may skip Düsseldorf, not Hamm.
        #expect(try plan().rerouteTargetIndex(from: 0, vias: [c], finalDestination: d) == 1)
    }

    @Test func rerouteDoesNotSkipViaInsideThroughTrain() throws {
        // Köln → Düsseldorf, then ICE 6 through Hamm (a via without stay) to Berlin.
        let journey = Journey(legs: [try #require(re1.leg(from: a, to: b)), try #require(ice6.leg(from: b, to: d))], source: .bahnDe)
        #expect(journey.rerouteTargetIndex(from: 0, vias: [c], finalDestination: d) == nil)
        #expect(journey.rerouteTargetIndex(from: 0, vias: [], finalDestination: d) == 1)
    }
}

@Suite struct AccessAndDeadlineTests {
    @Test func stopAccessFilter() {
        func entry(_ access: StopAccess) -> BoardEntry {
            BoardEntry(kind: .departures, tripId: UUID().uuidString, station: station("1", "Köln Hbf"),
                       line: Line(name: "ICE 1", number: "1", product: .highSpeed, operatorName: nil), otherEnd: "Berlin Hbf",
                       time: TimeInfo(planned: .now, actual: nil), platform: PlatformInfo(planned: nil, actual: nil),
                       cancelled: false, terminatesOrOriginatesHere: false, remarks: [], access: access, source: .transitous)
        }
        let filter = BoardFilter()
        #expect(!filter.includes(entry(.passThrough)))
        #expect(filter.includes(entry(.exitOnly)))
        #expect(filter.includes(entry(.normal)))
        #expect(StopAccess(pickupAllowed: false, dropoffAllowed: true) == .exitOnly)
    }

    /// Alfred's example: Berlin Hbf → Halle → back to Gesundbrunnen on an ICE that also stops at Hbf
    /// (no boarding there) is a detour and gets hidden; so is leaving a train that goes on to the
    /// destination. A change onto a train that doesn't call at either station stays.
    @Test func detoursOntoATrainCallingAtTheOriginOrDestination() {
        let hbf = station("8011160", "Berlin Hbf"), halle = station("8010159", "Halle (Saale) Hbf")
        let gesundbrunnen = station("8011102", "Berlin Gesundbrunnen"), leipzig = station("8010205", "Leipzig Hbf")
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        func t(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }
        func leg(_ trip: String, _ from: Station, _ to: Station, _ dep: Double, _ arr: Double) -> Leg {
            Leg(origin: from, destination: to, departure: TimeInfo(planned: t(dep), actual: nil),
                arrival: TimeInfo(planned: t(arr), actual: nil), departurePlatform: nil, arrivalPlatform: nil,
                tripId: trip, line: Line(name: "ICE \(trip)", number: trip, product: .highSpeed, operatorName: nil),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        func entry(_ trip: String, _ kind: BoardKind, _ minutes: Double, _ access: StopAccess = .normal) -> BoardEntry {
            BoardEntry(kind: kind, tripId: trip, station: hbf,
                       line: Line(name: "ICE \(trip)", number: trip, product: .highSpeed, operatorName: nil), otherEnd: nil,
                       time: TimeInfo(planned: t(minutes), actual: nil), platform: PlatformInfo(planned: nil, actual: nil),
                       cancelled: false, terminatesOrOriginatesHere: false, remarks: [], access: access, source: .transitous)
        }
        // ICE 594 runs Halle → Berlin Hbf (no boarding, minute 150) → Gesundbrunnen (minute 158).
        let calls = StationCalls(departuresAtOrigin: [entry("594", .departures, 150, .exitOnly), entry("10", .departures, 0)],
                                 departuresAtDestination: [entry("700", .departures, 50)],
                                 arrivalsAtDestination: [entry("594", .arrivals, 158), entry("700", .arrivals, 48)])

        let viaHalle = Journey(legs: [leg("10", hbf, halle, 0, 70), leg("594", halle, gesundbrunnen, 80, 158)], source: .transitous)
        #expect(calls.isDetour(viaHalle))

        // ICE 700 reaches Gesundbrunnen at minute 48, but the route leaves it earlier and goes on by another train.
        let offEarly = Journey(legs: [leg("700", hbf, leipzig, 0, 20), leg("11", leipzig, gesundbrunnen, 30, 60)], source: .transitous)
        #expect(calls.isDetour(offEarly))

        let normal = Journey(legs: [leg("10", hbf, halle, 0, 70), leg("12", halle, leipzig, 80, 110)], source: .transitous)
        #expect(!calls.isDetour(normal))
        #expect(!calls.isDetour(Journey(legs: [leg("594", hbf, gesundbrunnen, 150, 158)], source: .transitous)))

        // Bad feed data: the last leg arrives before the first one leaves. Must not trap (`start...end`).
        let backwards = Journey(legs: [leg("10", hbf, halle, 100, 170), leg("12", halle, leipzig, 180, 60)], source: .transitous)
        #expect(!calls.isDetour(backwards))

        // Transitous' routing offers ICE 594 from Hbf as a normal ride; the stop times mark it "Nur Ausstieg".
        var direct = leg("594", hbf, gesundbrunnen, 150, 158)
        direct.stopovers = [Stopover(station: hbf, arrival: nil, departure: direct.departure, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                            Stopover(station: gesundbrunnen, arrival: direct.arrival, departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)]
        let marked = calls.marking(Journey(legs: [direct], source: .transitous))
        #expect(marked.legs[0].stopovers.first?.access == .exitOnly)
        #expect(marked.legs[0].stopovers.last?.access == .normal)
        #expect(StationCalls.directTripIds([marked, viaHalle]) == ["594"])
    }

    /// Berlin Hbf → Gesundbrunnen with the expert option: the ICEs without boarding at Hbf go between
    /// the S-Bahns by departure, only as far as the loaded results reach, never as a block below them.
    @Test func restrictedExtrasMergeWithinTheLoadedResults() {
        let hbf = station("8011160", "Berlin Hbf"), gesundbrunnen = station("8011102", "Berlin Gesundbrunnen")
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        func journey(_ trip: String, _ dep: Double, _ arr: Double) -> Journey {
            let leg = Leg(origin: hbf, destination: gesundbrunnen,
                          departure: TimeInfo(planned: base.addingTimeInterval(dep * 60), actual: nil),
                          arrival: TimeInfo(planned: base.addingTimeInterval(arr * 60), actual: nil),
                          departurePlatform: nil, arrivalPlatform: nil, tripId: trip,
                          line: Line(name: trip, number: trip, product: .highSpeed, operatorName: nil),
                          direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
            return Journey(legs: [leg], source: .transitous)
        }
        func trips(_ journeys: [Journey]) -> [String] { journeys.compactMap { $0.transitLegs.first?.tripId } }
        let page1 = [journey("S1", 0, 10), journey("S2", 10, 20), journey("S3", 20, 30)]
        let extras = [journey("ICE 9", 600, 607), journey("ICE 1", 5, 12), journey("ICE 2", 15, 22),
                      // Beaten by S3, which leaves later and arrives no later.
                      journey("ICE 3", 18, 30),
                      // Already among the results as a direct ride.
                      journey("S2", 10, 20)]
        #expect(trips(StationCalls.merging(extras, into: page1)) == ["S1", "ICE 1", "S2", "ICE 2", "S3"])

        // A later page reaches the evening ICE; the earlier ones stay where they were.
        let page2 = page1 + [journey("S4", 590, 600), journey("S5", 610, 620)]
        #expect(trips(StationCalls.merging(extras, into: page2)) == ["S1", "ICE 1", "S2", "ICE 2", "S3", "S4", "ICE 9", "S5"])

        #expect(StationCalls.merging(extras, into: []).isEmpty)
    }

    /// Expert option "Nur Ein-/Ausstieg ignorieren": only trains you may not board at the origin, or
    /// not leave at the destination, are looked up; normal ones the search already has.
    @Test func restrictedCandidatesAreTrainsWithoutBoardingOrAlighting() {
        func entry(_ tripId: String, _ access: StopAccess, product: Product = .highSpeed, cancelled: Bool = false) -> BoardEntry {
            BoardEntry(kind: .departures, tripId: tripId, station: station("1", "Berlin Hbf"),
                       line: Line(name: "ICE \(tripId)", number: tripId, product: product, operatorName: nil), otherEnd: nil,
                       time: TimeInfo(planned: .now, actual: nil), platform: PlatformInfo(planned: nil, actual: nil),
                       cancelled: cancelled, terminatesOrOriginatesHere: false, remarks: [], access: access, source: .transitous)
        }
        let atOrigin = [entry("1", .exitOnly), entry("2", .normal), entry("3", .normal), entry("4", .exitOnly, cancelled: true),
                        entry("5", .exitOnly, product: .bus), entry("1", .exitOnly)]
        let atDestination = [entry("3", .entryOnly), entry("2", .normal)]
        let candidates = TrainPicker.restrictedCandidates(departures: atOrigin, atDestination: atDestination)
        #expect(candidates.map(\.tripId) == ["1", "3"])
    }

    final class SlowProvider: TransitProvider, @unchecked Sendable {
        let source = DataSource.bahnDe
        let finished = Mutex(false)
        func searchStations(_ query: String) async throws -> [Station] {
            try await Task.sleep(for: .seconds(30))
            finished.withLock { $0 = true }
            return []
        }
        func journeys(_ query: JourneyQuery) async throws -> JourneyPage { throw TransitError.timeout }
        func board(_ kind: BoardKind, at station: Station, date: Date, duration: Int, products: Set<Product>) async throws -> [BoardEntry] { [] }
        func trip(id: String) async throws -> Trip { throw TransitError.timeout }
    }

    @Test func slowPrimaryFallsBackQuickly() async throws {
        let slow = SlowProvider()
        let combined = CombinedProvider(primary: slow, fallback: MockProvider(source: .transitous), bahnDe: nil)
        let result = try await combined.searchStations("Köln")
        #expect(result.first?.source == .transitous)
        // Fell back without waiting for the slow provider (checked against it, not a stopwatch).
        #expect(!slow.finished.withLock { $0 })
    }

    /// The deadline holds even when the work is slow to stop once cancelled (a URL request winding
    /// down), so a hanging extra query can't hold up the station search.
    @Test func deadlineDoesntWaitForWorkSlowToStop() async {
        let stopped = Mutex(false)
        let result = try? await CombinedProvider.withDeadline(.milliseconds(100)) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    stopped.withLock { $0 = true }
                    continuation.resume()
                }
            }
            return 1
        }
        #expect(result == nil)
        #expect(!stopped.withLock { $0 })
    }
}

@Suite struct BahnDeFormationTests {
    /// A saved journey keeps the Tz once seen; formations without one, or unchanged ones, don't replace it.
    @Test func remembersFormationsNamingATz() {
        let tz = TrainFormation(units: [TrainFormation.Unit(model: "ICE 4", number: "9457", name: "Bundesrepublik Deutschland")])
        let modelOnly = TrainFormation(units: [TrainFormation.Unit(model: "ICE 4", number: nil)])
        let stored = TrainFormation.remembering(tz, for: "a", in: nil)
        #expect(stored == ["a": tz])
        #expect(TrainFormation.remembering(tz, for: "a", in: stored) == nil)
        #expect(TrainFormation.remembering(modelOnly, for: "a", in: stored) == nil)
        let swapped = TrainFormation(units: [TrainFormation.Unit(model: "ICE 4", number: "9018")])
        #expect(TrainFormation.remembering(swapped, for: "a", in: stored) == ["a": swapped])
        #expect(TrainFormation.remembering(swapped, for: "b", in: stored) == ["a": tz, "b": swapped])
    }

    /// The planned series is kept for the collection while no Tz is known, and a Tz seen later replaces it.
    @Test func remembersPlannedSeriesUntilATzIsSeen() {
        let planned = TrainFormation(units: [TrainFormation.Unit(model: "ICE 3neo", number: nil)])
        let other = TrainFormation(units: [TrainFormation.Unit(model: "ICE 3 Velaro", number: nil)])
        let tz = TrainFormation(units: [TrainFormation.Unit(model: "ICE 3neo", number: "8005")])
        let stored = TrainFormation.remembering(planned, for: "a", in: nil)
        #expect(stored == ["a": planned])
        #expect(TrainFormation.remembering(other, for: "a", in: stored) == nil)
        #expect(TrainFormation.remembering(tz, for: "a", in: stored) == ["a": tz])
        #expect(TrainFormation.remembering(TrainFormation(units: [TrainFormation.Unit(model: nil, number: nil)]),
                                           for: "a", in: nil) == nil)
    }

    /// IC 1189 kept showing "Tz 450007" remembered by an older version once bahn.de named it an IC 1.
    @Test func ic1DropsRememberedTz() {
        let bogus = TrainFormation(units: [TrainFormation.Unit(model: "ICE L", number: "450007")])
        let ic1 = TrainFormation(units: [TrainFormation.Unit(model: "IC 1", number: nil)])
        #expect(ic1.isIC1)
        #expect(!bogus.isIC1)
        #expect(TrainFormation.remembering(ic1, for: "a", in: ["a": bogus, "b": bogus]) == ["b": bogus])
        #expect(TrainFormation.remembering(ic1, for: "a", in: ["b": bogus]) == nil)
        #expect(TrainFormation.remembering(ic1, for: "a", in: nil) == nil)
    }

    /// The key survives a refresh renaming the train or changing its trip.
    @Test func formationKeyIgnoresTrainNameAndTrip() {
        let at = { (minutes: Double) in TimeInfo(planned: Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60), actual: nil) }
        func leg(_ name: String, tripId: String, departure: Double) -> Leg {
            Leg(origin: station("8002549", "Hamburg Hbf"), destination: station("8010085", "Dresden Hbf"),
                departure: at(departure), arrival: at(150), departurePlatform: nil, arrivalPlatform: nil, tripId: tripId,
                line: Line(name: name, number: "171", product: .highSpeed, operatorName: nil), direction: nil,
                isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        #expect(leg("ICE 171", tripId: "x", departure: 0).formationKey == leg("RJ 171", tripId: "y", departure: 0).formationKey)
        #expect(leg("ICE 171", tripId: "x", departure: 0).formationKey != leg("ICE 171", tripId: "x", departure: 60).formationKey)
    }

    @Test func carriageReadsCountryAndSeriesFromUICNumber() {
        let car = Carriage(vehicleID: "93805401002-1", constructionType: "Apmzf")
        #expect(car.uic == "938054010021")
        #expect(car.country == 80)
        #expect(car.model == 401)
        #expect(Carriage(vehicleID: nil, constructionType: nil).model == nil)
    }

    @Test func detectsSeriesFromUICNumbers() {
        let cars = { (ids: [String]) in ids.map { Carriage(vehicleID: $0, constructionType: nil) } }
        #expect(TrainModel.detect(cars(["938054010021", "938058010034"]), category: "ICE")?.name == "ICE 1")
        #expect(TrainModel.detect(cars(["938054030151", "938054030169"]), category: "ICE")?.series == "BR 403, 1. Serie")
        #expect(TrainModel.detect(cars(["938054030501", "938054030519"]), category: "ICE")?.series == "BR 403, 2. Serie")
        #expect(TrainModel.detect(cars(["938054080011", "938054080029"]), category: "ICE")?.name == "ICE 3neo")
        #expect(TrainModel.detect(cars(["938054120011", "938058120029"]), category: "ICE")?.name == "ICE 4")
        #expect(TrainModel.detect(cars(["938140110011", "938140110029"]), category: "ICE")?.name == "ICE T")
        // A single matching vehicle is inconclusive.
        #expect(TrainModel.detect(cars(["938054080011"]), category: "ICE") == nil)
    }

    @Test func tellsFlirt1430FromSBahn430() {
        let cars = { (ids: [String]) in ids.map { Carriage(vehicleID: $0, constructionType: nil) } }
        // FLIRT 3 (BR 1430/1830): its model digits are "430" like the S-Bahn's.
        #expect(TrainModel.detect(cars(["948014300011", "948018300015", "948014300029"]), category: "RE")?.series == "BR 1430")
        #expect(TrainModel.detect(cars(["948004300011", "948008300015", "948004310019"]), category: "S")?.series == "BR 430")
        #expect(TrainModel.detect(cars(["948014400011", "948014410019"]), category: "RE")?.series == "BR 1440")
        #expect(TrainModel.detect(cars(["948004400011", "948004410019"]), category: "RE")?.series == "BR 440")
    }

    @Test func detectsIntercity2FromDoubleDeckCoaches() {
        let cars = ["508026810011", "508026810029"].map { Carriage(vehicleID: $0, constructionType: "DApza") }
        #expect(TrainModel.detect(cars, category: "IC")?.name == "IC 2 Twindexx")
    }

    @Test func classicICCoachesAreNotICEL() {
        // "61 80 20-91 …" coaches of an IC 1 have the same "091" digits as the ICE L's Talgo coaches.
        let ic = ["618020911234", "618080910123"].map { Carriage(vehicleID: $0, constructionType: "B2091") }
        #expect(TrainModel.detect(ic, category: "IC") == nil)
        #expect(BahnDeClient.model(constructionTypes: ["B2091", "A1091"], groupName: "IC450007", category: "IC") == "IC 1")
        let talgo = ["618020911234", "618080910123"].map { Carriage(vehicleID: $0, constructionType: "R8911") }
        #expect(TrainModel.detect(talgo, category: "IC")?.name == "ICE L")
        let unknown = ["618020911234", "618080910123"].map { Carriage(vehicleID: $0, constructionType: nil) }
        #expect(TrainModel.detect(unknown, category: "ICE")?.name == "ICE L")
        #expect(TrainModel.detect(unknown, category: "IC") == nil)
    }

    @Test func constructionTypeFallback() {
        #expect(BahnDeClient.model(constructionTypes: ["I4080", "I4081"], groupName: "ICE8033", category: "ICE") == "ICE 3neo")
        #expect(BahnDeClient.model(constructionTypes: ["I0812", "I1412", "I1812"], groupName: "ICE9465", category: "ICE") == "ICE 4")
        #expect(BahnDeClient.model(constructionTypes: ["I4010", "I8010"], groupName: "ICE0160", category: "ICE") == "ICE 1")
        #expect(BahnDeClient.model(constructionTypes: ["I4110", "I4115"], groupName: "ICE1162", category: "ICE") == "ICE T")
        #expect(BahnDeClient.model(constructionTypes: ["R8911", "R8921"], groupName: "ICE1811", category: "ICE") == "ICE L")
        #expect(BahnDeClient.model(constructionTypes: ["E1465", "R6682"], groupName: "ICD2854", category: "IC") == "IC 2 Twindexx")
    }

    @Test func marksRedesignedICE3neo() {
        #expect(TrainModel.name("ICE 3neo", unit: "8016") == "ICE 3neo")
        #expect(TrainModel.name("ICE 3neo", unit: "8017") == "ICE 3neo Redesign")
        #expect(TrainModel.name("ICE 3neo", unit: "8045") == "ICE 3neo Redesign")
        #expect(TrainModel.name("ICE 3neo", unit: nil) == "ICE 3neo")
        #expect(TrainModel.name("ICE 4", unit: "9465") == "ICE 4")
        #expect(TrainModel.name(nil, unit: "8030") == nil)
    }

    @Test func unitNumbersAndTrainsetNames() {
        #expect(BahnDeClient.unitNumber(from: "ICE9457") == "9457")
        #expect(BahnDeClient.unitNumber(from: "ICE0169") == "169")
        #expect(BahnDeClient.unitNumber(from: "373-planned") == nil)
        #expect(BahnDeClient.trainsetName(from: "ICE9457") == "Bundesrepublik Deutschland")
        #expect(BahnDeClient.trainsetName(from: "ICE0169") == "Worms")
        #expect(BahnDeClient.trainsetName(from: "IC 2054") == nil)
    }

    @Test func specialLiveryOfTrainset() {
        #expect(TrainFormation.Unit(model: "ICE 3", number: "304").livery == "Regenbogen")
        #expect(TrainFormation.Unit(model: "ICE 4", number: "9457").livery == "Schwarz-Rot-Gold")
        #expect(TrainFormation.Unit(model: "ICE 3", number: "169").livery == nil)
        #expect(TrainFormation.Unit(model: nil, number: nil).livery == nil)
    }

    /// Double traction of ICE 4 coupled with a second half running as another train: only the
    /// requested train's groups count, each with its own Tz and Taufname.
    @Test func decodesSequenceAndKeepsOwnTrainsGroups() throws {
        let json = #"""
        {"groups": [
            {"name": "ICE9457", "transport": {"category": "ICE", "number": 950},
             "vehicles": [
                {"vehicleID": "938054120011", "wagonIdentificationNumber": 1, "type": {"category": "POWERCAR", "constructionType": "I1412"}, "platformPosition": {"sector": "A"}},
                {"vehicleID": "938058120029", "wagonIdentificationNumber": 2, "type": {"category": "PASSENGERCARRIAGE_FIRST_CLASS", "constructionType": "I1812"}}]},
            {"name": "ICE9018", "transport": {"category": "ICE", "number": 950},
             "vehicles": [
                {"vehicleID": "938054120037", "type": {"category": "POWERCAR", "constructionType": "I1412"}},
                {"vehicleID": "938058120045", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS", "constructionType": "I1812"}}]},
            {"name": "ICE8033", "transport": {"category": "ICE", "number": 940},
             "vehicles": [
                {"vehicleID": "938054080011", "type": {"category": "POWERCAR", "constructionType": "I4080"}},
                {"vehicleID": "938054080029", "type": {"category": "POWERCAR", "constructionType": "I4081"}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let formation = BahnDeClient.formation(from: response, category: "ICE", number: 950)
        #expect(formation.units == [
            .init(model: "ICE 4", number: "9457", name: "Bundesrepublik Deutschland"),
            .init(model: "ICE 4", number: "9018", name: "Freistaat Bayern"),
        ])
        #expect(formation.modelSummary == "2× ICE 4")
        #expect(formation.unitDescription == "Tz 9457 „Bundesrepublik Deutschland“ + 9018 „Freistaat Bayern“")
    }

    /// IC 1189 (IC 1 farewell run) showed "Tz 450007": loco-hauled IC 1 coaches have no Tz.
    @Test func ic1HasNoTrainsetNumber() throws {
        let json = #"""
        {"groups": [
            {"name": "IC450007", "transport": {"category": "IC", "number": 1189},
             "vehicles": [
                {"vehicleID": "618020911234", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS", "constructionType": "B2091"}},
                {"vehicleID": "618010910123", "type": {"category": "PASSENGERCARRIAGE_FIRST_CLASS", "constructionType": "A1091"}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let formation = BahnDeClient.formation(from: response, category: "IC", number: 1189)
        #expect(formation.units == [.init(model: "IC 1", number: nil, name: nil)])
        let sequence = BahnDeClient.coachSequence(from: response, category: "IC", number: 1189)
        #expect(sequence.groups.map(\.unit) == [nil])
    }

    /// EC 47 Berlin → Warszawa (2026-10-26) showed "3× IC 1": its PKP coaches come in three groups with UIC
    /// classes and no numbers. They are no DB series; DB's own IC 1 coaches still are.
    @Test func foreignCoachesAreNoIC1() throws {
        let json = #"""
        {"groups": [
            {"name": "Zug_47_EC_Lok_1", "transport": {"category": "EC", "number": 47},
             "vehicles": [{"vehicleID": "PP_PKP 193-00012", "type": {"category": "LOCOMOTIVE", "constructionType": "193"}}]},
            {"name": "Zug_47_EC_265_267", "transport": {"category": "EC", "number": 47},
             "vehicles": [{"vehicleID": "", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS", "constructionType": "Bvmz"}},
                          {"vehicleID": "", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS", "constructionType": "Bvmz"}}]},
            {"name": "Zug_47_EC_268_270", "transport": {"category": "EC", "number": 47},
             "vehicles": [{"vehicleID": "", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS", "constructionType": "Bvmz"}}]},
            {"name": "Zug_47_EC_271_272", "transport": {"category": "EC", "number": 47},
             "vehicles": [{"vehicleID": "", "type": {"category": "DININGCAR", "constructionType": "WRm"}},
                          {"vehicleID": "", "type": {"category": "PASSENGERCARRIAGE_FIRST_CLASS", "constructionType": "Avmz"}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let formation = BahnDeClient.formation(from: response, category: "EC", number: 47)
        #expect(formation.modelSummary == nil)
        #expect(BahnDeClient.model(constructionTypes: ["B2091", "A1091"], groupName: "IC450007", category: "EC") == "IC 1")
    }

    /// #312: a reserved coach is looked up within the part that runs as the reserved train, and
    /// reported with the platform sectors it stands in.
    @Test func findsTheSectorsOfAReservedCoach() throws {
        let json = #"""
        {"platform": {"name": "7", "start": 0, "end": 400, "sectors": [
            {"name": "A", "start": 0, "end": 100}, {"name": "B", "start": 100, "end": 200},
            {"name": "C", "start": 200, "end": 300}, {"name": "D", "start": 300, "end": 400}]},
         "groups": [
            {"name": "ICE0101", "transport": {"category": "ICE", "number": 940},
             "vehicles": [
                {"wagonIdentificationNumber": 11, "type": {"category": "PASSENGERCARRIAGE_FIRST_CLASS"}, "platformPosition": {"start": 10, "end": 36}},
                {"wagonIdentificationNumber": 12, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 90, "end": 116}}]},
            {"name": "ICE0102", "transport": {"category": "ICE", "number": 942},
             "vehicles": [
                {"wagonIdentificationNumber": 12, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 250, "end": 276}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let sequence = BahnDeClient.coachSequence(from: response, category: "ICE", number: 940, coupledNumbers: [942])
        // Coach 12 exists in both parts; the reserved train decides.
        #expect(sequence.position(ofCoach: "12", train: "ICE 940") == .sectors(["A", "B"], coachID: 1))
        #expect(sequence.position(ofCoach: "12", train: "ICE 942") == .sectors(["C"], coachID: 2))
        #expect(sequence.position(ofCoach: "11", train: "ICE 940") == .sectors(["A"], coachID: 0))
        #expect(sequence.position(ofCoach: "13", train: "ICE 940") == .coachMissing)
        // A coach of the other part isn't the reserved one.
        #expect(sequence.position(ofCoach: "11", train: "ICE 942") == .coachMissing)
    }

    /// A group without vehicles (or other missing fields) must not lose the whole formation.
    @Test func toleratesMissingFields() throws {
        let json = #"""
        {"groups": [
            {"name": "ICE9457", "transport": {"category": "ICE", "number": 950}},
            {"vehicles": [{"vehicleID": "938054120011"}, {"vehicleID": "938058120029"}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let formation = BahnDeClient.formation(from: response, category: "ICE", number: 950)
        #expect(formation.units.first?.number == "9457")
        #expect(formation.units.first?.name == "Bundesrepublik Deutschland")
        // Asked for another train, only the group without a number is left.
        let other = BahnDeClient.formation(from: response, category: "ICE", number: 1)
        #expect(other.units.map(\.model) == ["ICE 4"])
        #expect(try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data("{}".utf8)).groups == nil)
    }

    /// bahn.de answered RE 6 at Itzehoe with another train's FLIRTs: units that all name a different
    /// train show neither as the train's type nor as its Wagenreihung.
    @Test func ignoresAnotherTrainsSequence() throws {
        let json = #"""
        {"groups": [
            {"name": "RP1", "transport": {"category": "RE", "number": 21075},
             "vehicles": [{"vehicleID": "948014300011"}, {"vehicleID": "948014300029"}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        #expect(BahnDeClient.formation(from: response, category: "RE", number: 11013).units.isEmpty)
        let sequence = BahnDeClient.coachSequence(from: response, category: "RE", number: 11013)
        #expect(sequence.coaches.isEmpty && sequence.groups.isEmpty)
        #expect(BahnDeClient.formation(from: response, category: "RE", number: 21075).modelSummary == "FLIRT")
    }

    /// A real bahn.de response (ICE 117 at Frankfurt (Main) Hbf, Gleis 12): coaches from the front,
    /// with class, amenities and platform positions.
    @Test func decodesCoachSequence() throws {
        let response = try fixture("bahnde-vehicle-sequence", as: BahnDeClient.SequenceResponse.self)
        let sequence = BahnDeClient.coachSequence(from: response, category: "ICE", number: 117)
        #expect(sequence.platform == "12")
        #expect(sequence.platformLength == 319.05)
        #expect(sequence.sectors.map(\.name) == ["A", "B", "C", "D", "E"])
        #expect(sequence.coaches.map(\.number) == ["21", "22", "23", "24", "25", "26", "27"])
        #expect(sequence.travelsTowardsPlatformEnd == true)
        #expect(sequence.differsFromSchedule)
        #expect(sequence.groups.first?.destination == "Graz Hbf")
        #expect(sequence.groups.first?.trainName == "ICE 117")
        #expect(sequence.groups.first?.unit?.number == "9226")
        #expect(!sequence.hasOtherTrains)

        let first = sequence.coaches[0]
        #expect(first.secondClass && !first.firstClass)
        #expect(first.sector == "D")
        #expect(first.start == 188.1)
        #expect(first.bikeSpaces == 8)
        #expect(first.amenities == [.bikeSpace, .severelyDisabledSeats])
        #expect(sequence.coaches[4].amenities.contains(.wheelchairSpace))
        #expect(sequence.coaches[5].kind == .halfDiningCar && sequence.coaches[5].firstClass)
        #expect(sequence.formation.units.first?.number == "9226")
    }

    /// bahn.de flags this ordinary ICE T as differing; compared with the plan nothing does, whichever
    /// way round the plan stands.
    @Test func coachSequenceDeviationsFromThePlan() throws {
        let response = try fixture("bahnde-vehicle-sequence", as: BahnDeClient.SequenceResponse.self)
        let actual = BahnDeClient.coachSequence(from: response, category: "ICE", number: 117)
        var plan = actual
        plan.source = .vagonweb(validFrom: nil, validUntil: nil)
        plan.coaches = actual.coaches.reversed()
        #expect(actual.differsFromSchedule)
        #expect(actual.deviations(fromPlan: plan).isEmpty)
        #expect(actual.deviations(fromPlan: plan.turned(after: ["Frankfurt (Main) Hbf"])).isEmpty)

        // A second trainset in the plan that didn't come, and a coach in the other class.
        var double = plan
        double.coaches += (31...37).map { number in
            var coach = actual.coaches[1]
            coach.number = String(number)
            return coach
        }
        double.coaches[6].firstClass = true
        #expect(actual.deviations(fromPlan: double) == ["Wagen 31–37 fehlen", "Wagen 21: 2. statt 1. Klasse"])

        // A shorter plan: the extra coaches are named.
        var short = plan
        short.coaches.removeAll { $0.number == "23" }
        #expect(actual.deviations(fromPlan: short) == ["Zusätzlich Wagen 23"])

        // Numbered differently: only the counts are compared.
        var renumbered = plan
        for index in renumbered.coaches.indices { renumbered.coaches[index].number = "\(index + 1)" }
        #expect(actual.deviations(fromPlan: renumbered).isEmpty)
        renumbered.coaches.removeLast()
        #expect(actual.deviations(fromPlan: renumbered).first == "7 statt 6 Wagen")
    }

    /// DB's seat maps (#365): ICE 117's 7-car ICE 4 gets the "412.7" sheet and each coach its layout. It
    /// stands with coach 27 on the left of the platform, so its coaches are shown turned round.
    @Test func seatMapsForAnICE4() throws {
        let response = try fixture("bahnde-vehicle-sequence", as: BahnDeClient.SequenceResponse.self)
        let sequence = BahnDeClient.coachSequence(from: response, category: "ICE", number: 117)
        #expect(sequence.groups.first?.seatMapSheet == "412.7")
        let endCar = try #require(sequence.seatMap(for: sequence.coaches[0]))
        #expect(endCar.numbers == ["21", "31"])
        #expect(endCar.type == "Bpmdzf 7812.2")
        #expect(endCar.seat("17") != nil)
        #expect(endCar.seats.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) })
        #expect(sequence.seatMap(for: sequence.coaches[5])?.title?.hasPrefix("Bordrestaurant") == true)

        let leftToRight = sequence.coaches.sorted { $0.start! < $1.start! }.compactMap(\.number)
        #expect(SeatMap.isTurned(numbersLeftToRight: leftToRight))
        #expect(!SeatMap.isTurned(numbersLeftToRight: ["21", "22", "29"]))

        // Not for vagonweb's plan.
        var plan = sequence
        plan.source = .vagonweb(validFrom: nil, validUntil: nil)
        #expect(plan.seatMap(for: plan.coaches[0]) == nil)
    }

    @Test func seatMapSheets() throws {
        let ice1 = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "11", "12", "14"]
        #expect(SeatMap.sheet(subtype: "401", coachNumbers: ice1) == "401")
        #expect(SeatMap.sheet(subtype: "401", coachNumbers: ["1", "2", "3", "4", "5", "6", "7", "11", "12"]) == "401.LDV")
        #expect(SeatMap.sheet(subtype: "403.S1", coachNumbers: []) == "403")
        #expect(SeatMap.sheet(subtype: "412", coachNumbers: ice1) == "412")
        #expect(SeatMap.sheet(subtype: "412", coachNumbers: ice1 + ["10"]) == "412.13")
        #expect(SeatMap.sheet(subtype: "406", coachNumbers: []) == nil)
        #expect(SeatMap.sheet(subtype: "445", coachNumbers: []) == nil)
        // Every sheet the app can pick has its coaches. Seats are numbered from 11 on: a smaller number would
        // be a seat number the PDF split into digits (the ICE T's "7", "5" for 75).
        for sheet in ["401", "401.LDV", "402", "403", "407", "408", "411.S1", "411.S2", "412", "412.7", "412.13"] {
            let coaches = SeatMap.sheets[sheet] ?? []
            #expect(!coaches.isEmpty, "\(sheet)")
            #expect(coaches.allSatisfy { $0.seats.allSatisfy { Int($0.number).map { $0 >= 11 } ?? false } }, "\(sheet)")
            #expect(coaches.allSatisfy { Set($0.seats.map(\.number)).count == $0.seats.count }, "\(sheet)")
        }
        // The pictograms are known, so a coach turned round can show them upright.
        let serviceCoach = try #require(SeatMap.coach("25", sheet: "403"))
        #expect(!serviceCoach.icons.isEmpty)
        #expect(serviceCoach.icons.allSatisfy { $0.x >= 0 && $0.y >= 0 && $0.x + $0.width <= 1.001 && $0.y + $0.height <= 1.001 })
        // DB's ICE 3neo sheet misprints coach 24's 76–78 as 75–77.
        #expect(SeatMap.coach("24", sheet: "408")?.seat("78") != nil)
        // As many seats as DB's sheets list.
        #expect(SeatMap.sheets["403"]?.reduce(0) { $0 + $1.seats.count } == 450)
        #expect(SeatMap.sheets["411.S2"]?.reduce(0) { $0 + $1.seats.count } == 376)
        #expect(SeatMap.coach("37", sheet: "403")?.type == "Bpmz 403.2")
    }

    /// The made-up Wagenreihung behind the app's `-seedSeatMapTrips`: every coach of the sheet, each with its seat map.
    @Test func seatMapDemoSequence() throws {
        let unit = TrainFormation.Unit(model: "ICE 1", number: "199")
        let ice1 = try #require(CoachSequence.seatMapDemo(sheet: "401", trainName: "ICE 9901", unit: unit, turned: true))
        #expect(ice1.coaches.count == 14)
        #expect(ice1.coaches.first?.kind == .powerCar && ice1.coaches.last?.kind == .powerCar)
        #expect(ice1.coaches.compactMap(\.number).first == "14")
        #expect(SeatMap.isTurned(numbersLeftToRight: ice1.coaches.compactMap(\.number)))
        #expect(ice1.coaches.filter(\.isPassengerCoach).allSatisfy { ice1.seatMap(for: $0) != nil })
        let neo = try #require(CoachSequence.seatMapDemo(sheet: "408", trainName: "ICE 9902", unit: unit))
        #expect(neo.coaches.compactMap(\.number) == ["21", "22", "23", "24", "25", "26", "28", "29"])
        #expect(neo.seatMap(for: neo.coaches[3])?.seat("78") != nil)
        #expect(CoachSequence.seatMapDemo(sheet: "445", trainName: "RE 1", unit: unit) == nil)
    }

    @Test func coachNumberList() {
        #expect(CoachSequence.numberList(["25"]) == "25")
        #expect(CoachSequence.numberList(["23", "21"]) == "21, 23")
        #expect(CoachSequence.numberList(["39", "31", "32", "33", "35", "36", "37", "38"]) == "31–33, 35–39")
        #expect(CoachSequence.numberList(["21", "22"]) == "21, 22")
    }

    /// A locomotive listed as its own group, ending where it is changed, is no train part with another destination.
    @Test func coachSequenceIgnoresLocomotiveChange() throws {
        let json = #"""
        {"groups": [
            {"name": "IC2013", "transport": {"category": "IC", "number": 2013, "destination": {"name": "Stuttgart Hbf"}},
             "vehicles": [{"type": {"category": "LOCOMOTIVE"}}]},
            {"name": "IC2013", "transport": {"category": "IC", "number": 2013, "destination": {"name": "Oberstdorf"}},
             "vehicles": [{"wagonIdentificationNumber": 1, "type": {"category": "PASSENGERCARRIAGE_FIRST_CLASS"}},
                          {"wagonIdentificationNumber": 2, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let sequence = BahnDeClient.coachSequence(from: response, category: "IC", number: 2013)
        #expect(sequence.isLocomotiveOnly(group: 0))
        #expect(!sequence.isLocomotiveOnly(group: 1))
        #expect(sequence.travellingGroups.compactMap(\.destination) == ["Oberstdorf"])
        #expect(!sequence.partsGoToDifferentPlaces)
        #expect(!sequence.hasOtherTrains)
        #expect(!sequence.hasSeveralTrains)
    }

    /// Coupled trains: the other half keeps its own destination, and power cars have no coach number.
    @Test func coachSequenceMarksOtherTrains() throws {
        let json = #"""
        {"platform": {"name": "7", "start": 10, "end": 410, "sectors": [{"name": "A", "start": 10, "end": 110}]},
         "groups": [
            {"name": "ICE8033", "transport": {"category": "ICE", "number": 940, "destination": {"name": "Münster (Westf) Hbf"}},
             "vehicles": [{"wagonIdentificationNumber": 38, "type": {"category": "POWERCAR"}, "platformPosition": {"start": 20, "end": 45}}]},
            {"name": "ICE8005", "transport": {"category": "ICE", "number": 950, "destination": {"name": "Berlin Hbf"}},
             "vehicles": [{"wagonIdentificationNumber": 21, "status": "CLOSED", "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 220, "end": 245}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let sequence = BahnDeClient.coachSequence(from: response, category: "ICE", number: 950)
        #expect(sequence.groups.map(\.isRequestedTrain) == [false, true])
        #expect(sequence.hasOtherTrains)
        #expect(sequence.coaches.map(\.number) == [nil, "21"])
        #expect(sequence.coaches[1].closed)
        #expect(sequence.coaches[1].secondClass)
        // Measured from the platform's start.
        #expect(sequence.coaches[0].start == 10)
        #expect(sequence.sectors.first?.end == 100)
        #expect(sequence.platformLength == 400)
        #expect(sequence.travelsTowardsPlatformEnd == false)
    }

    /// DB Regio's trains have coach sequences too, asked for by run number; categories bahn.de
    /// doesn't know are sent as RB, since an unknown one is refused with a 403.
    @Test func sequenceReferenceForRegionalTrains() {
        let re = Line(name: "RE 50", number: "50", product: .regionalExpress, operatorName: nil, tripNumber: "4530")
        #expect(BahnDeClient.sequenceReference(for: re)?.category == "RE")
        #expect(BahnDeClient.sequenceReference(for: re)?.number == "4530")
        let mex = Line(name: "MEX 12", number: "12", product: .regional, operatorName: nil, tripNumber: "19310")
        #expect(BahnDeClient.sequenceReference(for: mex)?.category == "RB")
        #expect(BahnDeClient.sequenceReference(for: Line(name: "RB 48", number: "48", product: .regional, operatorName: nil)) == nil)
        #expect(BahnDeClient.sequenceReference(for: Line(name: "S 8", number: "8", product: .suburban, operatorName: nil, tripNumber: "37856")) == nil)
    }

    /// A regional train's groups are named after fleet IDs, which are no Tz.
    @Test func regionalSequenceHasNoTrainsetNumbers() throws {
        let json = #"""
        {"departurePlatform": "9", "groups": [
            {"name": "918061462605", "transport": {"category": "RE", "number": 4530, "destination": {"name": "Fulda"}},
             "vehicles": [{"vehicleID": "918061462605", "type": {"category": "LOCOMOTIVE", "constructionType": "E1463"}, "platformPosition": {"start": 181.27, "end": 200.17}}]},
            {"name": "RP8352001", "transport": {"category": "RE", "number": 4530, "destination": {"name": "Fulda"}},
             "vehicles": [
                {"type": {"category": "DOUBLEDECK_FIRST_ECONOMY_CLASS", "hasEconomyClass": true, "hasFirstClass": true}, "platformPosition": {"start": 100.87, "end": 127.67}},
                {"type": {"category": "DOUBLEDECK_CONTROLCAR_ECONOMY_CLASS", "hasEconomyClass": true, "hasFirstClass": false},
                 "amenities": [{"type": "BIKE_SPACE", "status": "UNDEFINED", "amount": 0}], "platformPosition": {"start": 20, "end": 47.27}}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let sequence = BahnDeClient.coachSequence(from: response, category: "RE", number: 4530)
        #expect(sequence.groups.allSatisfy { $0.unit == nil })
        #expect(sequence.formation.unitDescription == nil)
        #expect(sequence.coaches.map(\.kind) == [.locomotive, .passenger, .passenger])
        #expect(sequence.coaches[1].firstClass && sequence.coaches[1].secondClass)
        #expect(sequence.coaches[2].amenities == [.bikeSpace])
        #expect(sequence.travelsTowardsPlatformEnd == true)
    }

    /// Transitous only knows Westerland as the combined "Westerland(Sylt) ZOB/Bahnhof" stop, and
    /// bahn.de's nearest hit is a meta station bundling it with the bus station, whose ID has no
    /// platforms in Timetables. The railway station itself must win.
    @Test func evaSkipsMetaStationsAndBusStops() {
        let make = { (id: String, name: String, lat: Double, lon: Double, trains: Bool) in
            BahnDeClient.Candidate(station: Station(id: id, name: name, coordinate: Coordinate(latitude: lat, longitude: lon),
                                                    evaNumber: id, source: .bahnDe), hasTrains: trains)
        }
        let candidates = [
            make("709827", "Westerland Bahnhof/ZOB, Sylt", 54.906185, 8.310824, true),
            make("8070262", "Westerland Alte Post, Sylt", 54.906900, 8.310900, false),
            make("8006369", "Westerland(Sylt)", 54.90763, 8.309979, true),
            make("8030918", "Westerland (Sylt) Autoverladung", 54.904736, 8.313638, true),
        ]
        let transitous = Station(id: "de-DELFI_de:01054:98523", name: "Westerland(Sylt) ZOB/Bahnhof",
                                 coordinate: Coordinate(latitude: 54.906837, longitude: 8.310925), evaNumber: nil, source: .transitous)
        #expect(BahnDeClient.bestEVA(for: transitous, among: candidates) == "8006369")
    }

    @Test func formationSummary() {
        let formation = TrainFormation(units: [.init(model: "ICE 3neo", number: "8030"), .init(model: "ICE 3neo", number: "8005")])
        #expect(formation.modelSummary == "ICE 3neo Redesign + ICE 3neo")
        #expect(formation.unitSummary == "Tz 8030 + 8005")
        #expect(formation.unitDescription == "Tz 8030 + 8005")
    }

    /// The Wagenreihung shows the front trainset's drawing; series without one show none (#167).
    @Test func formationDrawing() {
        #expect(TrainFormation(units: [.init(model: "ICE 1", number: "190")]).drawing
            == TrainDrawing(assetName: "Train-401", series: "BR 401"))
        #expect(TrainFormation(units: [.init(model: "ICE 3neo", number: "8030")]).drawing?.assetName == "Train-408")
        #expect(TrainFormation(units: [.init(model: "ICE T", number: "1190")]).drawing?.series == nil)
        #expect(TrainFormation(units: [.init(model: "ICE 3 Velaro", number: "4710")]).drawing?.series == "BR 407")
        #expect(TrainFormation(units: [.init(model: "ICE 3", number: "302")]).drawing == TrainDrawing(assetName: "Train-403", series: "BR 403"))
        let coupled = TrainFormation(units: [.init(model: "IC 2 KISS", number: "4110"), .init(model: "ICE 4", number: "9018")])
        #expect(coupled.drawing?.assetName == "Train-412")
        #expect(TrainFormation(units: [.init(model: "FLIRT", number: nil)]).drawing == nil)
    }

    /// When bahn.de answers without the train's coaches, the Wagenreihung's note says what the answer had.
    @Test func sequenceResponseSummary() throws {
        let json = #"{"groups":[{"name":"IC1","transport":{"category":"RB","number":5410},"vehicles":[{},{}]}]}"#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        #expect(BahnDeClient.summary(of: response) == "1 Gruppen, 2 Fahrzeuge, Züge RB 5410")
        #expect(BahnDeClient.summary(of: BahnDeClient.SequenceResponse()) == "0 Gruppen, 0 Fahrzeuge, Züge keine")
    }

    /// A pause after bahn.de blocked the app says what started it, so the Wagenreihung's note can show it.
    @Test func bahnDeBlockIsDescribed() async {
        let gate = BahnDeGate()
        #expect(await gate.blockDescription == nil)
        await gate.report(.http(status: 404, body: nil))
        #expect(await gate.blockDescription == nil)
        await gate.report(.http(status: 403, body: #"{"status":"ERROR","code":"OPS_BLOCKED"}"#),
                          url: URL(string: "https://example.com/web/api/reisebegleitung/wagenreihung/vehicle-sequence")!)
        let description = await gate.blockDescription
        #expect(description?.hasPrefix("Pause bis ") == true)
        #expect(description?.contains(#"403 {"status":"ERROR","code":"OPS_BLOCKED"}"#) == true)
        #expect(description?.hasSuffix("(…/vehicle-sequence)") == true)
        #expect(BahnDeGate.excerpt(String(repeating: "x", count: 100)).count == 81)
    }

    /// The Wagenreihung unfolds by itself from 30 minutes before the departure until 15 minutes after it.
    @Test func coachSequenceUnfoldsAroundDeparture() {
        let departure = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!CoachSequence.unfoldsByItself(departure: departure, now: departure.addingTimeInterval(-31 * 60)))
        #expect(CoachSequence.unfoldsByItself(departure: departure, now: departure.addingTimeInterval(-30 * 60)))
        #expect(CoachSequence.unfoldsByItself(departure: departure, now: departure))
        #expect(CoachSequence.unfoldsByItself(departure: departure, now: departure.addingTimeInterval(15 * 60)))
        #expect(!CoachSequence.unfoldsByItself(departure: departure, now: departure.addingTimeInterval(16 * 60)))
        #expect(!CoachSequence.unfoldsByItself(departure: nil))
    }

    /// Coupled trainsets of one series share a card in the Wagenreihung, other series get their own (#167).
    @Test func formationPartsBySeries() {
        let twin = TrainFormation(units: [.init(model: "ICE 3", number: "302"), .init(model: "ICE 3", number: "330")])
        #expect(twin.partsBySeries == [twin])
        #expect(twin.partsBySeries.first?.modelSummary == "2× ICE 3")
        // ICE 3neo with and without Redesign are both BR 408.
        let neo = TrainFormation(units: [.init(model: "ICE 3neo", number: "8030"), .init(model: "ICE 3neo", number: "8005")])
        #expect(neo.partsBySeries.count == 1)
        let mixed = TrainFormation(units: [.init(model: "ICE 4", number: "9018"), .init(model: nil, number: "9020"),
                                           .init(model: "ICE 3 Velaro", number: "4710")])
        #expect(mixed.partsBySeries.map { $0.units.compactMap(\.number) } == [["9018", "9020"], ["4710"]])
        #expect(TrainFormation(units: [.init(model: nil, number: "190")]).partsBySeries.count == 1)
        #expect(TrainFormation(units: []).partsBySeries.isEmpty)
    }

    @Test func formationURLUsesGermanDayAndUTCMilliseconds() throws {
        // 00:30 in Berlin on the 30th is still the 29th in UTC; bahn.de wants the German day (it
        // answers 404 for the 29th, e.g. ICE 1540 leaving Brandenburg Hbf at 00:41).
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T22:30:00Z"))
        let request = BahnDeClient.FormationRequest(category: "ICE", number: "693", station: station("8000105", "Frankfurt (Main) Hbf"), plannedDeparture: departure)
        let url = BahnDeClient.formationURL(request, eva: "8000105").absoluteString
        #expect(url.hasPrefix("https://betterbahn2.betterbahn.workers.dev/web/api/reisebegleitung/wagenreihung/vehicle-sequence?"))
        #expect(url.contains("administrationId=80"))
        #expect(url.contains("date=2026-09-30"))
        #expect(url.contains("time=2026-09-29T22:30:00.000Z"))
        #expect(url.contains("number=693"))
    }

    /// bahn.de only has Berlin Hbf's lower-level trains under "Berlin Hbf (tief)" (8098160), which station
    /// search never returns: a 404 at 8011160 is asked again there.
    @Test func coachSequenceTriesBerlinHbfLowerLevel() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LowerLevelSequenceProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let bahnDe = BahnDeClient(http: HTTPClient(session: session), gate: BahnDeGate())
        let departure = try #require(JSONDecoding.parseISODate("2026-10-01T21:51:00Z"))
        let request = BahnDeClient.FormationRequest(category: "ICE", number: "117", station: station("8011160", "Berlin Hbf"),
                                                    plannedDeparture: departure)

        let sequence = try await bahnDe.coachSequence(request)

        #expect(sequence?.coaches.isEmpty == false)
        #expect(LowerLevelSequenceProtocol.requestedEVAs.withLock { $0 } == ["8011160", "8098160"])
        #expect(BahnDeClient.otherLevel(of: "8000105") == nil)
    }

    /// Only a stop where the train still departs, and only when that is soon enough for bahn.de.
    @Test func formationRequestPicksNextDepartingStop() throws {
        let now = try #require(JSONDecoding.parseISODate("2026-09-29T12:00:00Z"))
        let line = Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil)
        let at = { (minutes: Double) in TimeInfo(planned: now.addingTimeInterval(minutes * 60), actual: nil) }
        let stops = [(station: station("1", "Gone"), departure: Optional(at(-10))),
                     (station: station("2", "Next"), departure: Optional(at(20))),
                     (station: station("3", "Later"), departure: Optional(at(60)))]
        #expect(BahnDeClient.formationRequest(line: line, stops: stops, now: now)?.station.name == "Next")
        #expect(BahnDeClient.formationRequest(line: line, stops: [(station: station("4", "Tonight"), departure: at(8 * 60))], now: now)?.station.name == "Tonight")
        #expect(BahnDeClient.formationRequest(line: line, stops: [(station: station("4", "Tomorrow morning"), departure: at(18 * 60))], now: now)?.station.name == "Tomorrow morning")
        #expect(BahnDeClient.formationRequest(line: line, stops: [(station: station("5", "Tomorrow"), departure: at(25 * 60))], now: now) == nil)
        // vagonweb's planned Wagenreihung has no lookahead.
        #expect(BahnDeClient.formationRequest(line: line, stops: [(station: station("5", "Tomorrow"), departure: at(25 * 60))], now: now, lookahead: nil)?.station.name == "Tomorrow")
        let regional = Line(name: "RE 5", number: "5", product: .regional, operatorName: nil)
        #expect(BahnDeClient.formationRequest(line: regional, stops: stops, now: now) == nil)
    }

    /// The Wagenreihung shown with a leg: the stop just left until it closes by itself, then the next one, with
    /// the stops before as fallbacks for when bahn.de has none there. ICE 9913 ends at Frankfurt (Main) Hbf, a
    /// terminus, where it departs nowhere: the last stop it left stays until the arrival.
    @Test func formationRequestsKeepTheStopJustLeft() throws {
        let now = try #require(JSONDecoding.parseISODate("2026-09-29T12:00:00Z"))
        let at = { (minutes: Double) in TimeInfo(planned: now.addingTimeInterval(minutes * 60), actual: nil) }
        let mannheim = station("8000244", "Mannheim Hbf"), weinheim = station("8000377", "Weinheim"),
            darmstadt = station("8000068", "Darmstadt Hbf"), frankfurt = station("8000105", "Frankfurt (Main) Hbf")
        var leg = Leg(origin: mannheim, destination: frankfurt, departure: at(-30), arrival: at(30),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "9913",
                      line: Line(name: "ICE 9913", number: "9913", product: .highSpeed, operatorName: nil),
                      direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .bahnDe)
        leg.stopovers = [Stopover(station: mannheim, arrival: nil, departure: at(-30), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                         Stopover(station: weinheim, arrival: at(-12), departure: at(-10), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                         Stopover(station: darmstadt, arrival: at(8), departure: at(10), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                         Stopover(station: frankfurt, arrival: at(30), departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)]
        func shown(after minutes: Double) -> [String] {
            BahnDeClient.formationRequests(for: leg, now: now.addingTimeInterval(minutes * 60)).map(\.station.name)
        }
        // Left Weinheim 10 minutes ago: still Weinheim's, else Mannheim's.
        #expect(shown(after: 0) == ["Weinheim", "Mannheim Hbf"])
        let first = try #require(BahnDeClient.formationRequests(for: leg, now: now).first)
        #expect(first.plannedDeparture == now.addingTimeInterval(-10 * 60))
        #expect(first.tripId == "9913")
        // 16 minutes after, Darmstadt's, with the two before it.
        #expect(shown(after: 6) == ["Darmstadt Hbf", "Weinheim", "Mannheim Hbf"])
        // On the last stretch, Darmstadt's until the arrival; nothing after.
        #expect(shown(after: 27) == ["Darmstadt Hbf", "Weinheim", "Mannheim Hbf"])
        #expect(shown(after: 35).isEmpty)
        // Without its stops, the departure where you got on.
        leg.stopovers = []
        #expect(shown(after: 0) == ["Mannheim Hbf"])
        // A day ahead only vagonweb's plan.
        leg.departure = at(25 * 60)
        leg.arrival = at(26 * 60)
        #expect(shown(after: 0).isEmpty)
        #expect(BahnDeClient.formationRequests(for: leg, now: now, lookahead: nil).map(\.station.name) == ["Mannheim Hbf"])
    }

    @Test func browserHeadersLikeDBRIS() {
        let headers = BahnDeClient.headers()
        #expect(headers["Origin"] == "https://www.bahn.de")
        #expect(headers["Referer"] == "https://www.bahn.de/buchung/fahrplan/suche")
        #expect(headers["User-Agent"]?.hasPrefix("Mozilla/5.0") == true)
        #expect(headers["User-Agent"]?.contains("XXXX") == false)
        #expect(headers["x-correlation-id"]?.contains("_") == true)
    }

    @Test func trainReferenceOnlyForLongDistance() {
        let line = { (name: String, number: String) in Line(name: name, number: number, product: .highSpeed, operatorName: nil) }
        #expect(BahnDeClient.trainReference(for: line("ICE 950", "950"))?.category == "ICE")
        #expect(BahnDeClient.trainReference(for: line("RE 5", "5")) == nil)
        #expect(BahnDeClient.trainReference(for: nil) == nil)
    }

    @Test func berlinDayUsesLocalCalendarDay() {
        // 23:30 UTC on the 19th is already the 20th in Berlin (CEST).
        let date = Date(timeIntervalSince1970: 1_789_860_600)
        #expect(BahnDeClient.berlinDay(date) == "2026-09-20")
    }

    /// A 403 (`OPS_BLOCKED`) pauses bahn.de entirely instead of retrying.
    @Test func blockPausesFurtherRequests() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BlockedProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let gate = BahnDeGate()
        let bahnDe = BahnDeClient(http: HTTPClient(session: session), gate: gate)
        let request = BahnDeClient.FormationRequest(category: "ICE", number: "693", station: station("8000105", "Frankfurt (Main) Hbf"), plannedDeparture: .now)

        await #expect(throws: TransitError.rateLimited) { try await bahnDe.formation(request) }
        #expect(await gate.isBlocked)
        await #expect(throws: TransitError.rateLimited) { try await bahnDe.formation(request) }
        #expect(BlockedProtocol.requests.withLock { $0 } == 1)
    }

    /// bahn.de's seat picker for ICE 593 Berlin Hbf → Leipzig Hbf, 2nd class (shortened): the seats in `ssr_data`,
    /// 1 free, 2 the one it would pick, 0 not to be had; the 1st-class coach 10 has none for 2nd class.
    @Test func readsTheSeatPickerPage() throws {
        let url = try #require(Bundle.module.url(forResource: "bahnde-gsd-ice593", withExtension: "html", subdirectory: "Fixtures"))
        let seats = try #require(BahnDeClient.seatAvailability(fromPage: String(contentsOf: url, encoding: .utf8)))
        #expect(seats.freeSeats(in: "1") == ["118", "114", "94", "54"])
        #expect(seats.freeSeats(in: "7") == ["104", "103", "106"])
        #expect(seats.coaches["7"]?["106"] == .suggested)
        #expect(seats.freeSeats(in: "10").isEmpty)
        #expect(seats.knows(coach: "10") && !seats.knows(coach: "21") && !seats.knows(coach: nil))
        #expect(seats.freeCount == 7)
        #expect(!seats.bookedOut)
        // An error page has no seats.
        #expect(BahnDeClient.seatAvailability(fromPage: #"<html><script type='application/json' id='ssr_data'>{"type":"error","errorCode":"HttpError","version":"v3"}</script></html>"#) == nil)
        #expect(BahnDeClient.seatAvailability(fromPage: "<html></html>") == nil)
    }

    /// ICE 1007 runs as two ICE 3 (BR 403): the seat picker lists both parts, each with its coaches and their types.
    @Test func readsTheSeatPickerParts() throws {
        let url = try #require(Bundle.module.url(forResource: "bahnde-gsd-ice1007", withExtension: "html", subdirectory: "Fixtures"))
        let seats = try #require(BahnDeClient.seatAvailability(fromPage: String(contentsOf: url, encoding: .utf8)))
        #expect(seats.parts.map { $0.map(\.number) } == [["21", "22", "23", "25", "27", "28", "29"], ["31", "32", "33", "35", "37", "38", "39"]])
        #expect(seats.parts[0][0].type == "I403F-403.RD-21")
        #expect(CoachType.series(ofCoachType: "I403F-403.RD-21") == "403")
        #expect(CoachType.series(ofCoachType: "I5812-412.(12-TLG.)-1") == "412")
        #expect(CoachType.series(ofCoachType: "R8911-ICEL.1.ABRUF-1") == nil)
        #expect(CoachType.isValidID("I5812-412.(12-TLG.)-1") && !CoachType.isValidID("a/b") && !CoachType.isValidID(""))
    }

    /// The ICE 4's coach 10: first class next to the restaurant, seats for the severely disabled.
    @Test func readsACoachType() throws {
        let url = try #require(Bundle.module.url(forResource: "bahnde-wagentyp-412-10", withExtension: "json", subdirectory: "Fixtures"))
        let type = try #require(CoachType.parse(Data(contentsOf: url)))
        #expect(type.firstClass && !type.secondClass)
        #expect(type.kind == .halfDiningCar)
        #expect(type.amenities.contains(.severelyDisabledSeats) && !type.amenities.contains(.bikeSpace))
        #expect(CoachType.parse(Data(#"{"id":"x","wagenteile":[]}"#.utf8)) == nil)
        let family = CoachType(classes: ["KLASSE_2"], symbols: ["FAMILIENBEREICH", "KLEINKINDABTEIL", "ROLLSTUHL", "RUHE", "FAHRRAD"])
        #expect(family.amenities == [.bikeSpace, .wheelchairSpace, .quietZone, .familyZone, .infantCabin])
        #expect(family.kind == .passenger)
    }

    /// The plan from the seat picker: one group per part with its series and seat-map sheet, classes from the types,
    /// a coach whose type is unknown still listed; no positions or direction.
    @Test func seatPickerPlan() throws {
        let seats = SeatAvailability(coaches: [:], parts: [
            [.init(number: "21", type: "I403F-403.RD-21"), .init(number: "28", type: "I403B-403.RD-28"), .init(number: "29", type: "I403A-403.RD-29")],
            [.init(number: "31", type: "I4035-403.RD-31")],
        ])
        let types = ["I403F-403.RD-21": CoachType(classes: ["KLASSE_2"], symbols: []),
                     "I403B-403.RD-28": CoachType(classes: ["KLASSE_1"], symbols: ["RUHE"])]
        let plan = try #require(CoachSequence.seatPickerPlan(seats, types: types, trainName: "ICE 1007"))
        #expect(plan.source == .seatPicker)
        #expect(plan.coaches.map(\.number) == ["21", "28", "29", "31"])
        #expect(plan.coaches.map(\.group) == [0, 0, 0, 1])
        #expect(plan.coaches[1].firstClass && plan.coaches[1].amenities == [.quietZone])
        #expect(plan.coaches[0].secondClass && !plan.coaches[2].firstClass && !plan.coaches[2].secondClass)
        #expect(plan.groups.map(\.unit?.model) == ["ICE 3", "ICE 3"])
        #expect(plan.groups[0].seatMapSheet == "403")
        #expect(plan.travelsTowardsPlatformEnd == nil && plan.platform == nil)
        #expect(plan.position(ofCoach: "28", train: "ICE 1007") == .noSectors(coachID: 1))
        #expect(plan.seatMap(for: plan.coaches[1]) != nil)
        #expect(CoachSequence.seatPickerPlan(SeatAvailability(coaches: [:], parts: []), types: [:], trainName: "ICE 1") == nil)
    }

    /// The seat picker's plan says "no bike spaces" for an ICE only when every coach type was loaded; with one
    /// missing (a failed request) it says nothing.
    @Test func seatPickerPlanBikeSpacesNeedEveryCoachType() throws {
        let ice = Line(name: "ICE 804", number: "804", product: .highSpeed, operatorName: "DB Fernverkehr AG")
        let seats = SeatAvailability(coaches: [:], parts: [[.init(number: "1", type: "I5812-412.(12-TLG.)-1"), .init(number: "2", type: "I2412-412.(12-TLG.)-2")]])
        let plain = CoachType(classes: ["KLASSE_2"], symbols: [])
        let complete = try #require(CoachSequence.seatPickerPlan(seats, types: ["I5812-412.(12-TLG.)-1": plain, "I2412-412.(12-TLG.)-2": plain], trainName: "ICE 804"))
        #expect(complete.knowsAllCoachTypes)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: complete) == false)
        let partial = try #require(CoachSequence.seatPickerPlan(seats, types: ["I2412-412.(12-TLG.)-2": plain], trainName: "ICE 804"))
        #expect(!partial.knowsAllCoachTypes)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: partial) == nil)
        let withBikes = try #require(CoachSequence.seatPickerPlan(seats, types: ["I5812-412.(12-TLG.)-1": CoachType(classes: ["KLASSE_2"], symbols: ["FAHRRAD"])], trainName: "ICE 804"))
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: withBikes) == true)
    }

    /// In vagonweb's order and direction, with vagonweb's dining car the seat picker doesn't list; a coach vagonweb
    /// doesn't plan stays at the end of its part. A plan numbered otherwise leaves the order alone.
    @Test func seatPickerPlanInVagonwebsOrder() throws {
        func coach(_ id: Int, _ number: String?, _ kind: CoachSequence.Coach.Kind = .passenger, first: Bool = false) -> CoachSequence.Coach {
            CoachSequence.Coach(id: id, number: number, kind: kind, firstClass: first, secondClass: !first, closed: false, amenities: [],
                                bikeSpaces: nil, start: nil, end: nil, sector: nil, group: 0)
        }
        let seats = SeatAvailability(coaches: [:], parts: [["1", "2", "3", "5", "9"].map { SeatAvailability.Coach(number: $0) }])
        let picker = try #require(CoachSequence.seatPickerPlan(seats, types: [:], trainName: "IC 2013"))
        var vagonweb = CoachSequence(platform: nil, platformLength: nil, sectors: [], groups: [.init(trainName: "IC 2013", isRequestedTrain: true)],
                                     coaches: [coach(0, nil, .locomotive), coach(1, "5", first: true), coach(2, "4", .diningCar),
                                               coach(3, "3"), coach(4, "2"), coach(5, "1")],
                                     travelsTowardsPlatformEnd: false, differsFromSchedule: false, formation: TrainFormation(units: []),
                                     source: .vagonweb(validFrom: nil, validUntil: nil))
        vagonweb.reversals = ["Köln Hbf"]
        let ordered = picker.ordered(like: vagonweb)
        #expect(ordered.coaches.map(\.number) == [nil, "5", "4", "3", "2", "1", "9"])
        #expect(ordered.coaches.map(\.kind) == [.locomotive, .passenger, .diningCar, .passenger, .passenger, .passenger, .passenger])
        #expect(ordered.coaches.map(\.id) == Array(0..<7))
        #expect(ordered.coaches.allSatisfy { $0.group == 0 })
        #expect(ordered.travelsTowardsPlatformEnd == false && ordered.reversals == ["Köln Hbf"])
        #expect(ordered.source == .seatPicker)
        // Planned coaches the seat picker doesn't have aren't added; a plan numbered otherwise changes nothing.
        #expect(!ordered.coaches.contains { $0.number == "4" && $0.kind == .passenger })
        vagonweb.coaches = [coach(0, "21"), coach(1, "22"), coach(2, "23")]
        #expect(picker.ordered(like: vagonweb) == picker)
    }

    /// The seat picker's ride for a Wagenreihung: from the stop to the train's next one, planned times.
    @Test func seatRequestForAFormationRequest() throws {
        let berlin = station("8011160", "Berlin Hbf"), spandau = station("8010404", "Berlin-Spandau"), hamburg = station("8002549", "Hamburg Hbf")
        let departure = Date(timeIntervalSince1970: 1_800_000_000)
        let request = BahnDeClient.FormationRequest(category: "ICE", number: "804", station: berlin, plannedDeparture: departure)
        #expect(BahnDeClient.seatRequest(for: request, travelClass: .second) == nil)
        let stops = [BahnDeClient.RideStop(station: station("8011113", "Berlin Südkreuz"), departure: departure - 600, arrival: nil),
                     BahnDeClient.RideStop(station: berlin, departure: departure, arrival: departure - 120),
                     BahnDeClient.RideStop(station: spandau, departure: nil, arrival: nil),
                     BahnDeClient.RideStop(station: hamburg, departure: nil, arrival: departure + 6000)]
        let withNext = BahnDeClient.withNextStop(request, in: stops)
        #expect(withNext.nextStop == hamburg && withNext.nextArrival == departure + 6000)
        let seats = try #require(BahnDeClient.seatRequest(for: withNext, travelClass: .first))
        #expect(seats.origin == berlin && seats.destination == hamburg && seats.plannedArrival == departure + 6000 && seats.travelClass == .first)
        // Regional trains have no seats to reserve.
        var regional = withNext
        regional.category = "RE"
        #expect(BahnDeClient.seatRequest(for: regional, travelClass: .second) == nil)
    }

    /// The request as bahn.de's booking sends it, times in German local time, everything escaped in `data`.
    @Test func seatPickerURL() throws {
        let departure = try #require(JSONDecoding.parseISODate("2026-11-05T04:27:00Z"))
        let arrival = try #require(JSONDecoding.parseISODate("2026-11-05T05:42:00Z"))
        let request = BahnDeClient.SeatRequest(category: "ICE", number: "593", origin: station("8011160", "Berlin Hbf"), plannedDeparture: departure,
                                               destination: station("8010205", "Leipzig Hbf & Co+"), plannedArrival: arrival, travelClass: .second)
        let url = BahnDeClient.seatURL(request, originEVA: "8098160", destinationEVA: "8010205", correlationID: "x")
        #expect(url.absoluteString.hasPrefix("https://betterbahn2.betterbahn.workers.dev/web/api/gsd/gsd_v3?data=%7B"))
        let query = try #require(url.query(percentEncoded: true))
        #expect(!query.dropFirst("data=".count).contains("&") && !query.contains("+"))
        let json = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "data" }?.value)
        let data = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let details = try #require((data["buchungskontext"] as? [String: Any])?["buchungsKontextDaten"] as? [String: Any])
        #expect(details["zugnummer"] as? String == "593")
        #expect((details["abfahrtHalt"] as? [String: String]) == ["locationId": "8098160", "abfahrtZeit": "2026-11-05T05:27:00"])
        #expect((details["ankunftHalt"] as? [String: String]) == ["locationId": "8010205", "ankunftZeit": "2026-11-05T06:42:00"])
        let need = try #require((details["platzbedarfe"] as? [[String: Any]])?.first)
        #expect(need["klasse"] as? String == "KLASSE_2" && need["anzahl"] as? Int == 1)
        #expect((data["displayinformation"] as? [String: String])?["ankunftsbahnhof"] == "Leipzig Hbf & Co+")
        #expect(data["correlationID"] as? String == "x")
        // The same ride gives the same URL, so our server's cache can answer it; another class or train doesn't.
        let same = BahnDeClient.seatURL(request, originEVA: "8098160", destinationEVA: "8010205")
        #expect(same == BahnDeClient.seatURL(request, originEVA: "8098160", destinationEVA: "8010205"))
        var first = request
        first.travelClass = .first
        #expect(same != BahnDeClient.seatURL(first, originEVA: "8098160", destinationEVA: "8010205"))
        #expect(same != BahnDeClient.seatURL(request, originEVA: "8011160", destinationEVA: "8010205"))
        #expect(BahnDeClient.stableHash("") == "cbf29ce484222325" && BahnDeClient.stableHash("a") == "af63dc4c8601ec8c")
        // Summer time: two hours ahead of UTC.
        #expect(BahnDeClient.berlinLocalTime(try #require(JSONDecoding.parseISODate("2026-07-01T22:05:09Z"))) == "2026-07-02T00:05:09")
    }

    /// From the leg's start until the train has left there, then from the next stop it still leaves; never for a
    /// regional train or once it has left its last stop before the end.
    @Test func seatRequestStartsWhereTheTrainLeavesNext() throws {
        let now = try #require(JSONDecoding.parseISODate("2026-11-05T12:00:00Z"))
        let at = { (minutes: Double) in TimeInfo(planned: now.addingTimeInterval(minutes * 60), actual: nil) }
        let berlin = station("8011160", "Berlin Hbf"), halle = station("8010159", "Halle(Saale)Hbf"), leipzig = station("8010205", "Leipzig Hbf")
        var leg = Leg(origin: berlin, destination: leipzig, departure: at(10), arrival: at(80),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "593",
                      line: Line(name: "ICE 593", number: "593", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                      direction: "München Hbf", isWalking: false, cancelled: false,
                      stopovers: [Stopover(station: halle, arrival: at(55), departure: at(58), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                                  Stopover(station: leipzig, arrival: at(80), departure: at(85), arrivalPlatform: nil, departurePlatform: nil, cancelled: false)],
                      remarks: [], source: .bahnDe)

        let before = try #require(BahnDeClient.seatRequest(for: leg, travelClass: .first, now: now))
        #expect(before.origin == berlin && before.destination == leipzig && before.travelClass == .first)
        #expect(before.plannedDeparture == at(10).planned && before.plannedArrival == at(80).planned)
        #expect(BahnDeClient.seatRequest(for: leg, travelClass: .second, now: now.addingTimeInterval(30 * 60))?.origin == halle)
        // Past Halle only Leipzig is left, where the leg ends.
        #expect(BahnDeClient.seatRequest(for: leg, travelClass: .second, now: now.addingTimeInterval(60 * 60)) == nil)

        leg.line = Line(name: "RE 5", number: "5", product: .regional, operatorName: nil)
        #expect(BahnDeClient.seatRequest(for: leg, travelClass: .second, now: now) == nil)
    }

    /// bahn.de's 409 when nothing is left is "booked out", not an error; a 422 at Berlin Hbf is asked again at
    /// its lower level, and nothing pauses the other requests.
    @Test func seatAvailabilityAnswers() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SeatPickerProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let gate = BahnDeGate()
        let bahnDe = BahnDeClient(http: HTTPClient(session: session), gate: gate)
        let departure = try #require(JSONDecoding.parseISODate("2026-11-05T04:27:00Z"))
        let request = { (train: String) in
            BahnDeClient.SeatRequest(category: "ICE", number: train, origin: station("8011160", "Berlin Hbf"), plannedDeparture: departure,
                                     destination: station("8010205", "Leipzig Hbf"), plannedArrival: departure.addingTimeInterval(4500),
                                     travelClass: .second)
        }

        let seats = try await bahnDe.seatAvailability(request("593"))
        #expect(seats?.freeSeats(in: "7") == ["104", "103", "106"])
        #expect(SeatPickerProtocol.origins.withLock { $0 } == ["8011160", "8098160"])

        #expect(try await bahnDe.seatAvailability(request("595")) == .bookedOutAnswer)
        SeatPickerProtocol.origins.withLock { $0 = [] }
        #expect(try await bahnDe.seatAvailability(request("1")) == nil)
        #expect(SeatPickerProtocol.origins.withLock { $0 } == ["8011160", "8098160"])
        #expect(!(await gate.isBlocked))
    }
}

/// Our own bahn.de server (#342) is the app's only way to bahn.de; while it fails, requests say so.
@Suite struct BahnDeProxyTests {
    private func client(proxyHost: String) -> (BahnDeClient, BahnDeProxy, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProxyRoutingProtocol.self]
        let session = URLSession(configuration: config)
        let proxy = BahnDeProxy(baseURL: URL(string: "https://\(proxyHost)")!, retryDelay: .zero)
        return (BahnDeClient(http: HTTPClient(session: session), gate: BahnDeGate(), proxy: proxy),
                proxy, session)
    }

    @Test func mapsWorkerRequestsOntoTheServer() {
        let proxy = BahnDeProxy(baseURL: URL(string: "https://proxy.example:8443")!)
        let url = BahnDeClient.baseURL.appending(path: "reiseloesung/orte").appending(queryItems: [.init(name: "suchbegriff", value: "Köln Hbf")])
        #expect(proxy.url(for: url)?.absoluteString == "https://proxy.example:8443/web/api/reiseloesung/orte?suchbegriff=K%C3%B6ln%20Hbf")
        #expect(proxy.url(for: URL(string: "https://betterbahn2.betterbahn.workers.dev/timetables/v1/station/8000105")!) == nil)
    }

    @Test func asksOnlyTheServer() async throws {
        ProxyRoutingProtocol.answers.withLock { $0["proxy-ok.test"] = 200 }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-ok.test")
        defer { session.invalidateAndCancel() }

        #expect(try await bahnDe.searchStations("ServerFirst").map(\.id) == ["8000105"])
        #expect(ProxyRoutingProtocol.count(host: "proxy-ok.test") == 1)
        #expect(ProxyRoutingProtocol.count(query: "ServerFirst", host: "betterbahn2.betterbahn.workers.dev") == 0)
        #expect(await !proxy.gate.isBlocked)
    }

    @Test func aFailingServerIsLeftAloneAndSaysSo() async throws {
        ProxyRoutingProtocol.answers.withLock { $0["proxy-down.test"] = 503 }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-down.test")
        defer { session.invalidateAndCancel() }

        await #expect(throws: TransitError.rateLimited) { try await bahnDe.searchStations("ServerDown") }
        #expect(await proxy.gate.isBlocked)
        await #expect(throws: TransitError.rateLimited) { try await bahnDe.searchStations("ServerDown") }
        // The server was asked once, then left alone; the Worker never.
        #expect(ProxyRoutingProtocol.count(host: "proxy-down.test") == 1)
        #expect(ProxyRoutingProtocol.count(query: "ServerDown", host: "betterbahn2.betterbahn.workers.dev") == 0)
    }

    /// ICE 905, 2026-10-20: one 502 (the server cut a request off) paused every bahn.de request for 2 minutes.
    @Test func triesAHiccupAgainBeforePausing() async throws {
        ProxyRoutingProtocol.sequences.withLock { $0["proxy-hiccup.test"] = [502, 502] }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-hiccup.test")
        defer { session.invalidateAndCancel() }

        #expect(try await bahnDe.searchStations("Hiccup").map(\.id) == ["8000105"])
        #expect(ProxyRoutingProtocol.count(host: "proxy-hiccup.test") == 3)
        #expect(await !proxy.gate.isBlocked)
    }

    @Test func pausesAfterThreeHiccups() async throws {
        ProxyRoutingProtocol.answers.withLock { $0["proxy-broken.test"] = 502 }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-broken.test")
        defer { session.invalidateAndCancel() }

        await #expect(throws: TransitError.rateLimited) { try await bahnDe.searchStations("Broken") }
        #expect(ProxyRoutingProtocol.count(host: "proxy-broken.test") == 3)
        #expect(await proxy.gate.isBlocked)
    }

    /// ICE 838, 2026-10-21: one journey request that timed out paused the Wagenreihung for 2 minutes.
    @Test func triesATimeoutOnceMore() async throws {
        ProxyRoutingProtocol.sequences.withLock { $0["proxy-slow.test"] = [ProxyRoutingProtocol.timedOut] }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-slow.test")
        defer { session.invalidateAndCancel() }

        #expect(try await bahnDe.searchStations("Slow").map(\.id) == ["8000105"])
        #expect(ProxyRoutingProtocol.count(host: "proxy-slow.test") == 2)
        #expect(await !proxy.gate.isBlocked)
    }

    @Test func aTimeoutDoesntPauseTheOthers() async throws {
        ProxyRoutingProtocol.sequences.withLock { $0["proxy-stuck.test"] = [ProxyRoutingProtocol.timedOut, ProxyRoutingProtocol.timedOut] }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-stuck.test")
        defer { session.invalidateAndCancel() }

        await #expect(throws: TransitError.timeout) { try await bahnDe.searchStations("Stuck") }
        #expect(ProxyRoutingProtocol.count(host: "proxy-stuck.test") == 2)
        #expect(await !proxy.gate.isBlocked)
        #expect(try await bahnDe.searchStations("Stuck").map(\.id) == ["8000105"])
    }

    /// ICE 506, 2026-10-29: the server refused a request without a valid token (401), and every bahn.de
    /// request paused for 2 minutes with "Zu viele Anfragen" (#472).
    @Test func aRefusedTokenDoesntPauseTheOthers() async throws {
        ProxyRoutingProtocol.sequences.withLock { $0["proxy-token.test"] = [401] }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-token.test")
        defer { session.invalidateAndCancel() }

        await #expect(throws: TransitError.unauthorized) { try await bahnDe.searchStations("Token") }
        #expect(await !proxy.gate.isBlocked)
        // Held back for a moment instead of asking again with every request.
        await #expect(throws: TransitError.unauthorized) { try await bahnDe.searchStations("Token") }
        #expect(ProxyRoutingProtocol.count(host: "proxy-token.test") == 1)
    }

    @Test func blocksArentTriedAgain() async throws {
        ProxyRoutingProtocol.answers.withLock { $0["proxy-refused.test"] = 452 }
        let (bahnDe, proxy, session) = client(proxyHost: "proxy-refused.test")
        defer { session.invalidateAndCancel() }

        await #expect(throws: TransitError.rateLimited) { try await bahnDe.searchStations("Refused") }
        #expect(ProxyRoutingProtocol.count(host: "proxy-refused.test") == 1)
        #expect(await proxy.gate.isBlocked)
    }

    @Test func aHiccupDoesntShortenABlocksPause() async {
        let gate = BahnDeGate()
        let url = BahnDeClient.baseURL.appending(path: "reiseloesung/abfahrten")
        await gate.pause(after: TransitError.http(status: 452, body: nil), url: url)
        await gate.pause(after: TransitError.http(status: 502, body: nil))
        #expect(await gate.blockDescription?.contains("452") == true)
        #expect(await gate.blockDescription?.contains("(…/abfahrten)") == true)
    }

    @Test func hiccupsAreTold() {
        #expect(BahnDeClient.isHiccup(TransitError.http(status: 502, body: #"{"error": "upstream_unreachable"}"#)))
        #expect(BahnDeClient.isHiccup(URLError(.networkConnectionLost)))
        #expect(!BahnDeClient.isHiccup(TransitError.http(status: 503, body: #"{"error": "paused"}"#)))
        #expect(!BahnDeClient.isHiccup(TransitError.rateLimited))
        #expect(!BahnDeClient.isHiccup(TransitError.http(status: 403, body: nil)))
        #expect(!BahnDeClient.isHiccup(URLError(.timedOut)))
        #expect(BahnDeClient.isTimeout(URLError(.timedOut)))
        #expect(!BahnDeClient.isTimeout(URLError(.networkConnectionLost)))
    }

    @Test func bahnDesOwnAnswersAndBlocksAreTold() {
        #expect(TransitError.http(status: 452, body: nil).isBlocked)
        #expect(!TransitError.http(status: 452, body: nil).isBahnDeAnswer)
        #expect(TransitError.http(status: 404, body: nil).isBahnDeAnswer)
        #expect(!TransitError.http(status: 401, body: nil).isBahnDeAnswer)
        #expect(!TransitError.rateLimited.isBahnDeAnswer)
    }
}

/// #411: bahn.de's journey IDs survive a restart of the app, and a run bahn.de doesn't list isn't looked for
/// on every refresh (each look is a departure board request).
@Suite struct JourneyIdStoreTests {
    actor Finds {
        var count = 0
        func add() { count += 1 }
    }

    let now = Date(timeIntervalSince1970: 1_792_445_760)

    @Test func keepsIdsOverARestart() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "journey-ids-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let finds = Finds()
        let first = try await JourneyIdStore(file: file).id(for: "ICE 905", now: now) {
            await finds.add()
            return "2|#VN#1"
        }
        #expect(first == "2|#VN#1")

        let restarted = JourneyIdStore(file: file)
        let again = try await restarted.id(for: "ICE 905", now: now.addingTimeInterval(3600)) {
            await finds.add()
            return "other"
        }
        #expect(again == "2|#VN#1")
        #expect(await finds.count == 1)
        #expect(await restarted.cached("ICE 905", now: now.addingTimeInterval(JourneyIdStore.maxAge + 1)) == nil)
    }

    @Test func remembersAMissingRunForAWhile() async {
        let finds = Finds()
        let store = JourneyIdStore(file: nil)
        let find: @Sendable () async throws -> String = {
            await finds.add()
            throw TransitError.notFound("ICE 9911")
        }
        await #expect(throws: TransitError.notFound("ICE 9911")) { try await store.id(for: "k", now: now, find: find) }
        await #expect(throws: TransitError.notFound("ICE 9911")) { try await store.id(for: "k", now: now.addingTimeInterval(60), find: find) }
        #expect(await finds.count == 1)
        let later = now.addingTimeInterval(JourneyIdStore.missingAge + 1)
        await #expect(throws: TransitError.notFound("ICE 9911")) { try await store.id(for: "k", now: later, find: find) }
        #expect(await finds.count == 2)
    }

    @Test func aFailureIsntRemembered() async throws {
        let store = JourneyIdStore(file: nil)
        await #expect(throws: TransitError.rateLimited) {
            try await store.id(for: "k", now: now) { throw TransitError.rateLimited }
        }
        let id = try await store.id(for: "k", now: now) { "2|#VN#1" }
        #expect(id == "2|#VN#1")
    }
}

/// The Worker answers a station search; a test's server answers with the status in `answers` (by host).
private final class ProxyRoutingProtocol: URLProtocol, @unchecked Sendable {
    static let answers = Mutex<[String: Int]>([:])
    /// Statuses a host answers first, one per request, before `answers`. `timedOut` answers nothing in time.
    static let timedOut = 0
    static let sequences = Mutex<[String: [Int]]>([:])
    static let requests = Mutex<[URL]>([])

    static func count(query: String? = nil, host: String) -> Int {
        requests.withLock { urls in
            urls.filter { url in url.host() == host && (query.map { url.absoluteString.contains($0) } ?? true) }.count
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.requests.withLock { $0.append(url) }
        let host = url.host() ?? ""
        let next = Self.sequences.withLock { sequences -> Int? in
            guard let first = sequences[host]?.first else { return nil }
            sequences[host]?.removeFirst()
            return first
        }
        let status = next ?? Self.answers.withLock { $0[host] } ?? 200
        if status == Self.timedOut {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let body = switch status {
        case 200: #"[{"extId":"8000105","name":"Frankfurt(Main)Hbf","type":"ST","products":["ICE"]}]"#
        case 401: #"{"error": "unauthorized"}"#
        default: #"{"error":"paused"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class BlockedProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"ERROR","code":"OPS_BLOCKED"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// bahn.expert is only used for the train type, since it has DB's planned formation for days ahead.
@Suite struct BahnExpertTrainTypeTests {
    @Test func familyStripsVariantAndClass() {
        #expect(TrainTypeLookup.family(of: "ICE 4 Lang (BR412)") == "ICE 4")
        #expect(TrainTypeLookup.family(of: "ICE 3neo (BR408)") == "ICE 3neo")
        #expect(TrainTypeLookup.family(of: "ICE 3") == "ICE 3")
    }

    @Test func familyPrefersBaureiheNumber() {
        let group = { (number: String?, name: String?) in
            TrainTypeLookup.Group(seriesName: name, baureihe: number, unitNumber: nil, origin: nil, destination: nil, coachCount: 0)
        }
        #expect(group("412", "ICE 4 Lang (BR412)").family == "ICE 4")
        #expect(group("407", "ICE 3 Velaro (BR407)").family == "ICE 3 Velaro")
        #expect(group("408", "ICE 3neo (BR408)").family == "ICE 3neo")
        #expect(group(nil, "ICE L").family == "ICE L")
        #expect(group(nil, nil).family == nil)
    }

    @Test func summaryDeduplicatesFamiliesAndFormationAddsTaufname() {
        let group = { (name: String, unit: String?) in
            TrainTypeLookup.Group(seriesName: name, baureihe: nil, unitNumber: unit, origin: nil, destination: nil, coachCount: 13)
        }
        let lookup = TrainTypeLookup(category: "ICE", number: "373", date: "2026-09-20", administration: "80",
                                     groups: [group("ICE 4 Lang (BR412)", "9457"), group("ICE 4 Kurz (BR412)", nil)], status: .realtime,
                                     source: "DB", retrievedAt: .now)
        #expect(lookup.summary == "ICE 4")
        #expect(lookup.formation.unitDescription == "Tz 9457 „Bundesrepublik Deutschland“")
    }

    @Test func summaryMarksRedesignedICE3neo() {
        let group = { (unit: String?) in
            TrainTypeLookup.Group(seriesName: "ICE 3neo (BR408)", baureihe: "408", unitNumber: unit, origin: nil, destination: nil, coachCount: 8)
        }
        let lookup = { (groups: [TrainTypeLookup.Group]) in
            TrainTypeLookup(category: "ICE", number: "144", date: "2026-10-02", administration: "80", groups: groups,
                            status: .realtime, source: "DB", retrievedAt: .now)
        }
        #expect(lookup([group("8020")]).summary == "ICE 3neo Redesign")
        #expect(lookup([group("8020")]).formation.modelSummary == "ICE 3neo Redesign")
        #expect(lookup([group("8020"), group("8005")]).summary == "ICE 3neo Redesign + ICE 3neo")
        #expect(lookup([group(nil)]).summary == "ICE 3neo")
        #expect(lookup([group("8039")]).hasUnitNumbers)
        #expect(!lookup([group(nil)]).hasUnitNumbers)
    }

    /// Formations remembered before the Redesign rule stored plain "ICE 3neo" for Tz 8039.
    @Test func rememberedFormationMarksRedesignedICE3neo() {
        let formation = TrainFormation(units: [.init(model: "ICE 3neo", number: "8039"), .init(model: "ICE 3neo", number: "8005")])
        #expect(formation.modelSummary == "ICE 3neo Redesign + ICE 3neo")
        #expect(TrainFormation(units: [.init(model: "ICE 3neo Redesign", number: "8039")]).modelSummary == "ICE 3neo Redesign")
        #expect(TrainFormation(units: [.init(model: "ICE 3neo", number: nil)]).modelSummary == "ICE 3neo")
    }

    /// bahn.expert's fallback for an IC 1 (IC 1189): its coach-set number is no Tz, an IC 2's Tz stays.
    @Test func bahnExpertIC1HasNoTrainsetNumber() throws {
        let json = """
        {"isRealtime": true, "source": "DB-risTransports", "sequence": {"groups": [
            {"name": "IC450007", "journeyNumber": 1189, "baureihe": null, "coaches": []},
            {"name": "ICD2868", "journeyNumber": 2271, "baureihe": null, "coaches": []}]}}
        """
        let response = try JSONDecoding.decoder.decode(BahnExpertClient.SequenceResponse.self, from: Data(json.utf8))
        let groups = try #require(response.sequence?.groups)
        #expect(BahnExpertClient.unitNumber(of: groups[0], seriesName: nil, category: "IC") == nil)
        #expect(BahnExpertClient.unitNumber(of: groups[1], seriesName: "IC 2 Twindexx", category: "IC") == "2868")
        #expect(BahnExpertClient.unitNumber(of: groups[1], seriesName: nil, category: "IC") == "2868")
    }

    /// Real response for IC 2271 (2026-10-01): bahn.expert has no Baureihe for IC 2 Twindexx sets.
    @Test func twindexxSeriesFromGroupName() throws {
        let json = """
        {"isRealtime": true, "source": "DB-risTransports", "sequence": {"groups": [
            {"name": "ICD2868", "journeyNumber": 2271, "baureihe": null, "coaches": []}]}}
        """
        let response = try JSONDecoding.decoder.decode(BahnExpertClient.SequenceResponse.self, from: Data(json.utf8))
        let group = try #require(response.sequence?.groups.first)
        #expect(BahnExpertClient.seriesName(of: group, category: "IC") == "IC 2 Twindexx")
        #expect(BahnExpertClient.seriesName(of: group, category: "ICE") == nil)
        #expect(TrainTypeLookup.Group(seriesName: "IC 2 Twindexx", baureihe: nil, unitNumber: "2868", origin: nil,
                                      destination: nil, coachCount: 0).family == "IC 2 Twindexx")
    }

    /// Real response for ICE 693 two days ahead (2026-10-01): DB's plan, no Tz yet.
    @Test func decodesPlannedSequence() throws {
        let json = """
        {"isRealtime": false, "source": "DB-plan", "sequence": {"groups": [
            {"name": "693-planned", "journeyNumber": 693, "originName": "Berlin Gesundbrunnen",
             "baureihe": {"identifier": "412", "baureihe": "412", "name": "ICE 4 (BR412)"},
             "coaches": [{"type": "Apmzf"}, {"type": "Bpmz"}]}]}}
        """
        let response = try JSONDecoding.decoder.decode(BahnExpertClient.SequenceResponse.self, from: Data(json.utf8))
        #expect(!response.isRealtime)
        #expect(response.sequence?.groups.first?.baureihe?.name == "ICE 4 (BR412)")
        #expect(response.sequence?.groups.first?.coaches?.count == 2)
    }

    @Test func decodesSplitTrainGroupsWithTheirOwnJourneyNumbers() throws {
        let json = #"""
        {"isRealtime": true, "sequence": {"groups": [
            {"name": "ICE9220", "journeyNumber": 940, "baureihe": {"baureihe": "412", "name": "ICE 4 Kurz (BR412)"}},
            {"name": "ICE9227", "journeyNumber": 950, "baureihe": {"baureihe": "412", "name": "ICE 4 Kurz (BR412)"}}]}}
        """#
        let response = try JSONDecoding.decoder.decode(BahnExpertClient.SequenceResponse.self, from: Data(json.utf8))
        #expect(response.sequence?.groups.map(\.journeyNumber) == [940, 950])
    }

    /// Without a Referer bahn.expert returns an empty 206 and every lookup silently fails.
    @Test func requestsCarryTheRefererBahnExpertRequires() throws {
        let request = try BahnExpertClient.request(procedure: "journey/find", input: ["json": ["journeyNumber": 373]])
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://bahn.expert/")
        #expect(request.url?.absoluteString == "https://bahn.expert/api/orpc/journey/find")
        #expect(request.httpMethod == "POST")
    }

    @Test func dayValidation() {
        #expect(BahnExpertClient.isValidDay("2026-09-20"))
        #expect(!BahnExpertClient.isValidDay("2026-02-31"))
        #expect(!BahnExpertClient.isValidDay("20.09.2026"))
    }
}

@Suite struct TrainNumberSearchTests {
    @Test func readsTypedTrainNumbers() {
        #expect(TrainNumberQuery("ICE 123") == TrainNumberQuery(category: "ICE", number: 123))
        #expect(TrainNumberQuery(" ice123 ") == TrainNumberQuery(category: "ICE", number: 123))
        #expect(TrainNumberQuery("123") == TrainNumberQuery(category: nil, number: 123))
        #expect(TrainNumberQuery("S 37856") == TrainNumberQuery(category: "S", number: 37856))
        #expect(TrainNumberQuery("ICE") == nil)
        #expect(TrainNumberQuery("") == nil)
        #expect(TrainNumberQuery("0") == nil)
    }

    /// bahn.expert's `journey/find` for 123 on 2026-10-07 (shortened): the ICE, Swiss and Austrian
    /// regional trains, a replacement bus filed as regional train and a tram.
    static let found = """
    [
      {"journeyId":"a","train":{"line":"ZB1","category":"R","journeyNumber":123,"transportType":"REGIONAL_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8100102","name":"Jenbach"}},"lastStop":{"stopPlace":{"evaNumber":"8100541","name":"Mayrhofen im Zillertal"}}},
      {"journeyId":"b","train":{"category":"ICE","journeyNumber":123,"transportType":"HIGH_SPEED_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8400058","name":"Amsterdam Centraal"}},"lastStop":{"stopPlace":{"evaNumber":"8000105","name":"Frankfurt(Main)Hbf"}}},
      {"journeyId":"c","train":{"line":"S2","category":"Bus","journeyNumber":123,"transportType":"REGIONAL_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"131825","name":"Bahnhof, Erding"}},"lastStop":{"stopPlace":{"evaNumber":"131826","name":"Bahnhof, Markt Schwaben"}}},
      {"journeyId":"d","train":{"line":"S8","category":"S","journeyNumber":123,"transportType":"CITY_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8010159","name":"Halle(Saale)Hbf"}},"lastStop":{"stopPlace":{"evaNumber":"8010077","name":"Dessau Hbf"}}},
      {"journeyId":"e","train":{"line":"63","category":"STR","journeyNumber":123,"transportType":"TRAM"},
       "firstStop":{"stopPlace":{"evaNumber":"733388","name":"Krankenhaus Köpenick"}},"lastStop":{"stopPlace":{"evaNumber":"733587","name":"Schöneweide"}}}
    ]
    """

    func results() throws -> [TrainSearchResult] {
        let runs = try JSONDecoding.decoder.decode([BahnExpertClient.FoundRun].self, from: Data(Self.found.utf8))
        return runs.compactMap(BahnExpertClient.result)
    }

    @Test func listsFasterTrainsFirstAndDropsBusesAndTrams() throws {
        let ranked = TrainNumberSearch.ranked(try results(), for: TrainNumberQuery(category: nil, number: 123))
        #expect(ranked.map(\.journeyId) == ["b", "a", "d"])
        #expect(ranked.map(\.name) == ["ICE 123", "R 123", "S 123"])
        #expect(ranked[2].lineName == "S8")
        #expect(ranked[0].lineName == nil)
    }

    @Test func kindsFilterTheTrains() throws {
        let all = try results()
        #expect(all.map(\.kind) == [.rb, .ice, .other, .sBahn, .other])
        let query = TrainNumberQuery(category: nil, number: 123)
        #expect(TrainNumberSearch.ranked(all, for: query, kinds: [.sBahn, .ice]).map(\.journeyId) == ["b", "d"])
        // "Sonstiges" brings the replacement bus and the tram back.
        #expect(TrainNumberSearch.ranked(all, for: query, kinds: Set(TrainSearchKind.allCases)).count == 5)
        let flx = TrainSearchResult(journeyId: "f", category: "FLX", number: 1246, line: nil, product: .longDistance,
                                    origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        #expect(flx.kind == .flx)
    }

    @Test func readsCountriesFromIfoptAndEVANumbers() throws {
        let all = try results()
        #expect(all.map(\.originCountry) == ["AT", "NL", nil, "DE", nil])
        #expect(TrainSearchCountry.code(eva: "131825", ifopt: "de:09177:3011") == "DE")
        #expect(TrainSearchCountry.code(eva: "8500174", ifopt: "ch:1:sloid:174") == "CH")
        #expect(TrainSearchCountry.code(eva: "8100102") == "AT")
        #expect(TrainSearchCountry.code(eva: "733388") == nil)
        #expect(TrainSearchCountry.all.first?.flag == "🇩🇪")
    }

    @Test func onlyTrainsThatMayCrossABorderAreLookedUp() throws {
        let all = try results()
        #expect(TrainNumberSearch.endsIn(["DE"], all[1]))
        #expect(!TrainNumberSearch.endsIn(["DE"], all[0]))
        // An ICE may run through Germany between two foreign stations, a regional train within Austria doesn't.
        #expect(TrainNumberSearch.mayPassThrough(all[1]))
        #expect(!TrainNumberSearch.mayPassThrough(all[0]))
    }

    /// Railjet 63 runs Salzburg – Innsbruck through Germany ("Deutsches Eck"); the Austrian regional
    /// train and the Swiss IR don't come near it.
    @Test func countriesFilterLooksUpStopsOfTrainsCrossingBorders() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrainSearchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let expert = BahnExpertClient(http: HTTPClient(session: session))
        let provider = CombinedProvider(primary: TransitousProvider(), bahnDe: nil, bahnExpert: expert, vagonweb: nil, trainPositions: nil)
        let search = try #require(TrainNumberSearch(provider: provider))
        let query = TrainNumberQuery(category: nil, number: 63)
        let german = try await search.trains(query, on: .now)
        #expect(german.map(\.journeyId) == ["rj", "s"])
        let swiss = try await search.trains(query, on: .now, filter: TrainSearchFilter(countries: ["CH"]))
        #expect(swiss.map(\.journeyId) == ["ir"])
        let anywhere = try await search.trains(query, on: .now, filter: TrainSearchFilter(countries: []))
        #expect(anywhere.count == 4)
        // Only the Railjet and the IR had their stops looked up: the regional train stays within Austria.
        #expect(TrainSearchProtocol.detailRequests.withLock { $0 }.isSuperset(of: ["rj", "ir"]))
        #expect(!TrainSearchProtocol.detailRequests.withLock { $0 }.contains("r"))
    }

    @Test func typedCategoryNarrowsTheResultsWhenItMatches() throws {
        let all = try results()
        #expect(TrainNumberSearch.ranked(all, for: TrainNumberQuery(category: "ICE", number: 123)).map(\.journeyId) == ["b"])
        // The line counts as well ("S8").
        #expect(TrainNumberSearch.ranked(all, for: TrainNumberQuery(category: "S8", number: 123)).map(\.journeyId) == ["d"])
        // Without an exact match the same kind of train: feeds disagree on RE vs. RB, ICE vs. ECE.
        #expect(TrainNumberSearch.ranked(all, for: TrainNumberQuery(category: "RE", number: 123)).map(\.journeyId) == ["a", "d"])
        #expect(TrainNumberSearch.ranked(all, for: TrainNumberQuery(category: "ECE", number: 123)).map(\.journeyId) == ["b"])
    }

    @Test func trainWithoutCategoryGoesByItsLine() {
        let result = TrainSearchResult(journeyId: "x", category: "-", number: 37856, line: "RS5", product: .regional,
                                       origin: "Delfzijl", destination: "Veendam", originEVA: "8400171", destinationEVA: nil)
        #expect(result.name == "RS5 37856")
        #expect(result.lineName == nil)
    }

    /// A train that has arrived (or not started) has no next stop, but its Wagenreihung can still be asked at
    /// every stop that has a time and a platform.
    @Test func formationStopsOfATrip() throws {
        func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
        func stop(_ name: String, arrival: String?, departure: String?, platform: String? = "4", cancelled: Bool = false) -> Stopover {
            Stopover(station: Station(id: name, name: name, coordinate: nil, evaNumber: nil, source: .transitous),
                     arrival: arrival.map { TimeInfo(planned: date($0), actual: nil) },
                     departure: departure.map { TimeInfo(planned: date($0), actual: nil) },
                     arrivalPlatform: nil, departurePlatform: platform.map { PlatformInfo(planned: $0, actual: nil) }, cancelled: cancelled)
        }
        let line = Line(name: "RJ 171", number: "171", product: .highSpeed, operatorName: nil)
        let trip = Trip(id: "t", line: line, direction: nil, stopovers: [
            stop("Hamburg-Altona", arrival: nil, departure: "2026-10-17T03:17:00Z"),
            stop("Hamburg Dammtor", arrival: "2026-10-17T03:25:00Z", departure: "2026-10-17T03:26:00Z"),
            stop("Hamburg Hbf", arrival: "2026-10-17T03:33:00Z", departure: "2026-10-17T03:36:00Z", cancelled: true),
            stop("Berlin Hbf", arrival: "2026-10-17T05:56:00Z", departure: "2026-10-17T05:59:00Z", platform: nil),
            stop("Praha hl.n.", arrival: "2026-10-17T09:25:00Z", departure: nil),
        ], cancelled: false, remarks: [], source: .transitous)

        // Not the cancelled stop, nor the one without a platform.
        #expect(BahnDeClient.formationStops(of: trip).map(\.station.name) == ["Hamburg-Altona", "Hamburg Dammtor", "Praha hl.n."])
        let dammtor = try #require(BahnDeClient.formationRequest(for: trip, at: trip.stopovers[1]))
        #expect(dammtor.category == "RJ" && dammtor.number == "171")
        #expect(dammtor.plannedDeparture == date("2026-10-17T03:26:00Z"))
        #expect(dammtor.stopsBefore == ["Hamburg-Altona"])
        // The last stop has an arrival only.
        #expect(BahnDeClient.formationRequest(for: trip, at: trip.stopovers[4])?.plannedDeparture == date("2026-10-17T09:25:00Z"))
        // Nothing for a train bahn.de has no sequence for.
        var bus = trip
        bus.line = Line(name: "Bus 7", number: "7", product: .bus, operatorName: nil)
        #expect(BahnDeClient.formationStops(of: bus).isEmpty)
    }

    @Test func looksTheTrainUpAtGermanStopsFirst() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let stops = [
            TrainSearchStop(evaNumber: "8400058", name: "Amsterdam Centraal", plannedDeparture: start),
            TrainSearchStop(evaNumber: "8400530", name: "Utrecht Centraal", plannedDeparture: start + 1800),
            TrainSearchStop(evaNumber: "8000086", name: "Duisburg Hbf", plannedDeparture: start + 7200),
            TrainSearchStop(evaNumber: "8000085", name: "Düsseldorf Hbf", plannedDeparture: start + 8400),
            TrainSearchStop(evaNumber: "8000105", name: "Frankfurt(Main)Hbf", plannedDeparture: nil),
        ]
        #expect(TrainNumberSearch.lookupStops(stops).map(\.name) == ["Duisburg Hbf", "Düsseldorf Hbf", "Amsterdam Centraal"])
    }

    @Test func findsTheBoardEntryByNumberAndPlannedTime() {
        let planned = Date(timeIntervalSince1970: 1_800_000_000)
        let station = Station(id: "8000086", name: "Duisburg Hbf", coordinate: nil, evaNumber: "8000086", source: .transitous)
        func entry(_ line: Line, _ time: Date) -> BoardEntry {
            BoardEntry(kind: .departures, tripId: line.name, station: station, line: line, otherEnd: nil,
                       time: TimeInfo(planned: time, actual: nil), platform: PlatformInfo(planned: "1", actual: nil),
                       cancelled: false, terminatesOrOriginatesHere: false, remarks: [], source: .transitous)
        }
        let ice = TrainSearchResult(journeyId: "b", category: "ICE", number: 123, line: nil, product: .highSpeed,
                                    origin: "Amsterdam Centraal", destination: "Frankfurt(Main)Hbf", originEVA: "8400058", destinationEVA: "8000105")
        let entries = [
            entry(Line(name: "RE 1", number: "1", product: .regionalExpress, operatorName: nil), planned),
            entry(Line(name: "ICE 123", number: "123", product: .highSpeed, operatorName: nil), planned + 3600),
            entry(Line(name: "ICE 123", number: "123", product: .highSpeed, operatorName: nil), planned + 30),
        ]
        #expect(TrainNumberSearch.entry(for: ice, departing: planned, in: entries)?.time.planned == planned + 30)
        // A regional train by its run number.
        let re = TrainSearchResult(journeyId: "r", category: "RE", number: 4711, line: "RE1", product: .regionalExpress,
                                   origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        let run = entry(Line(name: "RE 1", number: "1", product: .regionalExpress, operatorName: nil, tripNumber: "4711"), planned)
        #expect(TrainNumberSearch.entry(for: re, departing: planned, in: [run]) == run)
        let otherLine = entry(Line(name: "RE 2", number: "2", product: .regionalExpress, operatorName: nil), planned)
        #expect(TrainNumberSearch.entry(for: re, departing: planned, in: [otherLine]) == nil)
        // An S-Bahn whose run number Transitous doesn't know, by its line.
        let s2 = TrainSearchResult(journeyId: "s", category: "S", number: 2023, line: "S2", product: .suburban,
                                   origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        let sBahn = entry(Line(name: "S 2", number: "2", product: .suburban, operatorName: nil), planned)
        #expect(TrainNumberSearch.entry(for: s2, departing: planned, in: [entries[0], sBahn]) == sBahn)
    }

    /// RJ 171 Hamburg-Altona → Děčín (2026-10-17): the train search has DB's "RJ 171", Transitous' trip
    /// calls it "ICE 171". The train's page shows DB's name in its title and in its header.
    @Test func namesTheRunAfterTheSearchResult() {
        let planned = Date(timeIntervalSince1970: 1_800_000_000)
        let station = Station(id: "8002553", name: "Hamburg-Altona", coordinate: nil, evaNumber: "8002553", source: .transitous)
        let ice = Line(name: "ICE 171", number: "171", product: .highSpeed, operatorName: nil)
        let entry = BoardEntry(kind: .departures, tripId: "t", station: station, line: ice, otherEnd: "Děčín hl.n.",
                               time: TimeInfo(planned: planned, actual: nil), platform: PlatformInfo(planned: "1", actual: nil),
                               cancelled: false, terminatesOrOriginatesHere: true, remarks: [], source: .transitous)
        let trip = Trip(id: "t", line: ice, direction: "Děčín hl.n.", stopovers: [], cancelled: false, remarks: [], source: .transitous)
        let rj = TrainSearchResult(journeyId: "rj", category: "RJ", number: 171, line: nil, product: .highSpeed,
                                   origin: "Hamburg-Altona", destination: "Děčín hl.n.", originEVA: nil, destinationEVA: nil)
        let named = TrainNumberSearch.named(after: rj, entry: entry, trip: trip)
        #expect(named.entry.line.name == "RJ 171")
        #expect(named.trip.line?.name == "RJ 171")
        #expect(named.trip.line?.alternateName == "ICE 171")
        // Same name: untouched. Another train number or a regional train: never renamed.
        let same = TrainSearchResult(journeyId: "i", category: "ICE", number: 171, line: nil, product: .highSpeed,
                                     origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        #expect(TrainNumberSearch.named(after: same, entry: entry, trip: trip).trip == trip)
        let other = TrainSearchResult(journeyId: "o", category: "RJ", number: 175, line: nil, product: .highSpeed,
                                      origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        #expect(TrainNumberSearch.named(after: other, entry: entry, trip: trip).trip == trip)
        let re = TrainSearchResult(journeyId: "r", category: "RE", number: 171, line: "RE1", product: .regionalExpress,
                                   origin: "", destination: "", originEVA: nil, destinationEVA: nil)
        #expect(TrainNumberSearch.named(after: re, entry: entry, trip: trip).trip == trip)
    }

    static let found63 = """
    [
      {"journeyId":"r","train":{"category":"R","journeyNumber":63,"transportType":"REGIONAL_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8100102","name":"Jenbach"}},"lastStop":{"stopPlace":{"evaNumber":"8100541","name":"Mayrhofen"}}},
      {"journeyId":"rj","train":{"category":"RJ","journeyNumber":63,"transportType":"HIGH_SPEED_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8100002","name":"Salzburg Hbf"}},"lastStop":{"stopPlace":{"evaNumber":"8100108","name":"Innsbruck Hbf"}}},
      {"journeyId":"ir","train":{"category":"IR","journeyNumber":63,"transportType":"INTER_REGIONAL_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8505000","name":"Luzern"}},"lastStop":{"stopPlace":{"evaNumber":"8506302","name":"St. Gallen"}}},
      {"journeyId":"s","train":{"line":"S1","category":"S","journeyNumber":63,"transportType":"CITY_TRAIN"},
       "firstStop":{"stopPlace":{"evaNumber":"8000105","name":"Frankfurt(Main)Hbf"}},"lastStop":{"stopPlace":{"evaNumber":"8000250","name":"Wiesbaden Hbf"}}}
    ]
    """

    static func details(_ journeyId: String) -> String {
        let evas = journeyId == "rj" ? ["8100002", "8000320", "8000325", "8100108"] : ["8505000", "8506302"]
        return #"{"stops":["# + evas.map { #"{"stopPlace":{"evaNumber":"\#($0)","name":"\#($0)"}}"# }.joined(separator: ",") + "]}"
    }

    @Test func mapsBahnExpertTransportTypes() {
        #expect(BahnExpertClient.product(transportType: "HIGH_SPEED_TRAIN", category: "ICE") == .highSpeed)
        #expect(BahnExpertClient.product(transportType: "INTERCITY_TRAIN", category: "IC") == .longDistance)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "RE") == .regionalExpress)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "RB") == .regional)
        // Other operators' own category: ODEG's RE8 62025 is "OE", the line says it's an RE.
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "OE", line: "RE8") == .regionalExpress)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "vlx", line: "RE2") == .regionalExpress)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "OE", line: "RB10") == .regional)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "Bus", line: "RE3") == .bus)
        #expect(BahnExpertClient.product(transportType: "REGIONAL_TRAIN", category: "Bus") == .bus)
        #expect(BahnExpertClient.product(transportType: "CITY_TRAIN", category: "S") == .suburban)
        #expect(BahnExpertClient.product(transportType: "FERRY", category: "Fähre") == .ferry)
    }
}

private final class TrainSearchProtocol: URLProtocol, @unchecked Sendable {
    static let detailRequests = Mutex<Set<String>>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body: String
        if request.url?.path.hasSuffix("journey/detailsByJourneyId") == true {
            let input = Self.bodyData(of: request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let id = input?["json"] as? String ?? ""
            Self.detailRequests.withLock { _ = $0.insert(id) }
            body = #"{"json":"# + TrainNumberSearchTests.details(id) + "}"
        } else {
            body = #"{"json":"# + TrainNumberSearchTests.found63 + "}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    /// URLSession hands a POST body to protocols as a stream.
    static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

@Suite struct BahnDeJourneyTests {
    /// Real ICE 372 run (2026-09-22): it skipped Frankfurt (Main) Hbf and instead picked up an
    /// unscheduled stop at Frankfurt (Main) Süd. bahn.de flags that pair either directly
    /// (`canceled` / `additional`) or through messages, which DBRIS reads the same way.
    static let details = #"""
    {"halte": [
        {"id": "A=1@O=Mannheim Hbf@X=8469268@Y=49479181@L=8000244@", "extId": "8000244", "name": "Mannheim Hbf",
         "ankunftsZeitpunkt": "2026-09-22T12:22:00", "ezAnkunftsZeitpunkt": "2026-09-22T12:58:00",
         "abfahrtsZeitpunkt": "2026-09-22T12:30:00", "ezAbfahrtsZeitpunkt": "2026-09-22T13:02:00", "gleis": "3"},
        {"id": "A=1@O=Frankfurt(Main)Hbf@L=8000105@", "name": "Frankfurt(Main)Hbf",
         "abfahrt": {"sollzeit": "2026-09-22T13:15:00"},
         "priorisierteMeldungen": [{"type": "HALT_AUSFALL", "text": "Halt entfällt"}]},
        {"id": "A=1@O=Frankfurt(Main)Süd@X=8686303@Y=50099365@L=8002041@", "extId": "8002041", "name": "Frankfurt(Main)Süd",
         "abfahrt": {"sollzeit": "2026-09-22T13:19:00", "echtzeit": "2026-09-22T13:58:04"}, "gleis": "6", "ezGleis": "7",
         "priorisierteMeldungen": [{"text": "Zusatzhalt"}]},
        {"extId": "8000150", "name": "Hanau Hbf", "canceled": false,
         "ankunftsZeitpunkt": "2026-09-22T13:28:00", "abfahrtsZeitpunkt": "2026-09-22T13:30:00"},
        {"extId": "8000152", "name": "Hannover Hbf", "risMeldungen": [{"key": "text.realtime.stop.cancelled", "value": "Halt entfällt"}]}
    ]}
    """#

    static func stops() throws -> [JourneyStop] {
        try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(details.utf8)).halte.compactMap(JourneyStop.init)
    }

    /// Stations without a platform (bahn.de's `"gleis": ""` in Czechia) show no empty "Gleis" badge,
    /// and journeys saved with one drop it too; a missing platform can then still be filled in.
    @Test func blankPlatformsCountAsNone() throws {
        let details = #"{"halte": [{"extId": "5400014", "name": "Praha hl.n.", "ankunftsZeitpunkt": "2026-10-07T11:25:00", "gleis": "", "ezGleis": " "}]}"#
        let stop = try #require(try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(details.utf8))
            .halte.compactMap(JourneyStop.init).first)
        #expect(stop.arrivalPlatform?.best == nil)
        #expect(stop.arrivalPlatform?.hasChanged == false)
        let saved = try JSONDecoding.decoder.decode(PlatformInfo.self, from: Data(#"{"planned": "", "actual": "7"}"#.utf8))
        #expect(saved == PlatformInfo(planned: nil, actual: "7"))
        #expect(PlatformInfo(planned: "3", actual: "").best == "3")
        let reencoded = try JSONDecoder().decode(PlatformInfo.self, from: JSONEncoder().encode(PlatformInfo(planned: "3", actual: "4")))
        #expect(reencoded == PlatformInfo(planned: "3", actual: "4"))
    }

    @Test func decodesStopsLikeDBRIS() throws {
        let stops = try Self.stops()
        #expect(stops.map(\.evaNumber) == ["8000244", "8000105", "8002041", "8000150", "8000152"])
        #expect(stops[1].isCancelled && !stops[1].isAdditional)
        #expect(stops[2].isAdditional && !stops[2].isCancelled)
        #expect(stops[4].isCancelled)
        #expect(!stops[0].isAdditional && !stops[0].isCancelled && !stops[3].isCancelled)
        // Zone-less local times are Berlin time (CEST = UTC+2).
        #expect(stops[0].arrival?.planned == JSONDecoding.parseISODate("2026-09-22T10:22:00Z"))
        #expect(stops[0].departure?.actual == JSONDecoding.parseISODate("2026-09-22T11:02:00Z"))
        #expect(stops[2].departure?.actual == JSONDecoding.parseISODate("2026-09-22T11:58:04Z"))
        #expect(stops[2].departurePlatform == PlatformInfo(planned: "6", actual: "7"))
        let coordinate = try #require(stops[2].coordinate)
        #expect(abs(coordinate.latitude - 50.099365) < 0.000001 && abs(coordinate.longitude - 8.686303) < 0.000001)
    }

    /// bahn.de's "Liegewagen"/"Schlafwagen" attributes mark a night train the feeds don't (#241):
    /// Snälltåget's "D 301" Malmö → Berlin and SJ's "EN 345", trimmed to the attributes.
    @Test func sleepingCarsMarkANightTrain() throws {
        func details(_ attributes: String) throws -> BahnDeClient.JourneyDetails {
            let json = #"{"zugName": "D 301", "halte": [], "zugattribute": "# + attributes + #"}"#
            return try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(json.utf8))
        }
        #expect(try details(#"[{"kategorie": "BORDBISTRO", "key": "BR", "value": "Bordrestaurant"}, {"kategorie": "INFORMATION", "key": "LW", "value": "Liegewagen"}]"#).hasSleepingCars)
        #expect(try details(#"[{"kategorie": "SCHLAFWAGEN", "key": "SW", "value": "Schlafwagen"}]"#).hasSleepingCars)
        #expect(try !details(#"[{"kategorie": "BORDBISTRO", "key": "BR", "value": "Bordrestaurant"}]"#).hasSleepingCars)
        #expect(try !JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(Self.details.utf8)).hasSleepingCars)

        let day = Line(name: "D 301", number: "301", product: .longDistance, operatorName: nil)
        let leg = Leg(origin: station("7400004", "Malmö C"), destination: station("8011102", "Berlin Gesundbrunnen"),
                      departure: TimeInfo(planned: .now, actual: nil), arrival: TimeInfo(planned: .now, actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "t", line: day, direction: nil,
                      isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        #expect(!leg.line!.isNightTrain)
        #expect(BahnDeClient.markingNightTrain(leg, hasSleepingCars: true).line?.isNightTrain == true)
        #expect(BahnDeClient.markingNightTrain(leg, hasSleepingCars: false).line?.isNightTrain == false)
    }

    /// Real Snälltåget D 301 Malmö Central – Berlin Gesundbrunnen (2026-10-08): bahn.de marks the train with
    /// the attribute RP ("Reservierungspflicht"); the other attributes don't make it reservation-only.
    @Test func readsTheReservationObligationFromTrainAttributes() throws {
        let json = #"""
        {"zugName": "D 301", "halte": [{"extId": "7400004", "name": "Malmö Central", "abfahrt": {"sollzeit": "2026-10-08T21:55:00"}}],
         "zugattribute": [{"kategorie": "BORDBISTRO", "key": "BR", "value": "Bordrestaurant"},
                          {"kategorie": "INFORMATION", "key": "RP", "value": "Reservierungspflicht"},
                          {"kategorie": "INFORMATION", "key": "GP", "value": "Globalpreis"}]}
        """#
        let details = try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(json.utf8))
        #expect(details.requiresReservation)
        #expect(!(try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self,
                                                  from: Data(#"{"halte": [], "zugattribute": [{"key": "BR", "value": "Bordrestaurant"}]}"#.utf8))).requiresReservation)
        // Details without any attributes (the older format) simply have no obligation.
        #expect(!(try Self.decodedDetails()).requiresReservation)
    }

    /// Real Nightjet NJ 471 (2026-10-08) carries RP too, but also "FR" ("Fahrradmitnahme reservierungspflichtig"), which only
    /// concerns bikes: the key decides, never the wording. A train with just the bike attribute is not reservation-only.
    @Test func bikeReservationIsNotATrainReservationObligation() throws {
        func details(_ attributes: String) throws -> BahnDeClient.JourneyDetails {
            try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(#"{"halte": [], "zugattribute": [\#(attributes)]}"#.utf8))
        }
        let bike = #"{"kategorie": "FAHRRADMITNAHME", "key": "FR", "value": "Fahrradmitnahme reservierungspflichtig", "teilstreckenHinweis": "(Basel SBB - Zürich HB)"}"#
        let sleeper = #"{"kategorie": "SCHLAFWAGEN", "key": "SW", "value": "Schlafwagen"}"#
        let reservation = #"{"kategorie": "INFORMATION", "key": "RP", "value": "Reservierungspflicht"}"#
        #expect(try details([bike, sleeper, reservation].joined(separator: ",")).requiresReservation)
        #expect(try !details([bike, sleeper].joined(separator: ",")).requiresReservation)
    }

    /// #398: bahn.de's bike attribute "FR" for a section of the train, in journey details built from what Nightjet NJ 471
    /// carried on 2026-10-08 (RP, SW and FR for "Basel SBB - Zürich HB"; the stops are trimmed to four for the test).
    @Test func readsTheBikeReservationForTheSectionRidden() throws {
        let details = try fixture("bahnde-fahrt-bikes", as: BahnDeClient.JourneyDetails.self)
        #expect(details.requiresReservation)
        #expect(details.bikeAttributes == [.init(kind: .reservationRequired, section: .init(from: "Basel SBB", to: "Zürich HB"))])
        let stops = details.halte.compactMap(JourneyStop.init)
        let line = Line(name: "NJ 471", number: "471", product: .nightTrain, operatorName: "ÖBB")
        func leg(_ from: Int, _ to: Int) throws -> Leg {
            let origin = stops[from], destination = stops[to]
            return Leg(origin: station(origin.evaNumber, origin.name), destination: station(destination.evaNumber, destination.name),
                       departure: try #require(origin.departure), arrival: try #require(destination.arrival),
                       departurePlatform: nil, arrivalPlatform: nil, tripId: "nj", line: line, direction: nil,
                       isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        // Riding only that section: a reservation, nothing more to say about where.
        #expect(BahnDeClient.bikeTransport(details.bikeAttributes, riding: try leg(2, 3), stops: stops)
                == BikeTransport(kind: .reservationRequired, isConfirmed: true))
        // Riding through to Zürich: the reservation holds for the last part.
        #expect(BahnDeClient.bikeTransport(details.bikeAttributes, riding: try leg(0, 3), stops: stops)
                == BikeTransport(kind: .reservationRequired, section: "Basel SBB – Zürich HB", isConfirmed: true))
        // Hamburg → Hannover doesn't touch it, and getting off in Basel neither.
        #expect(BahnDeClient.bikeTransport(details.bikeAttributes, riding: try leg(0, 1), stops: stops) == nil)
        #expect(BahnDeClient.bikeTransport(details.bikeAttributes, riding: try leg(0, 2), stops: stops) == nil)
    }

    /// Bike attributes by their key, else by their wording; other attributes are none.
    @Test func readsBikeAttributes() {
        #expect(BikeTransport.kind(ofAttribute: "FR", category: nil, value: nil) == .reservationRequired)
        #expect(BikeTransport.kind(ofAttribute: "FB", category: "FAHRRADMITNAHME", value: "Fahrradmitnahme begrenzt möglich") == .limited)
        #expect(BikeTransport.kind(ofAttribute: "XY", category: "FAHRRADMITNAHME", value: "Fahrradmitnahme möglich") == .allowed)
        #expect(BikeTransport.kind(ofAttribute: "XY", category: nil, value: "Fahrradmitnahme nicht möglich") == .notAllowed)
        #expect(BikeTransport.kind(ofAttribute: "XY", category: nil, value: "Fahrradmitnahme reservierungspflichtig") == .reservationRequired)
        #expect(BikeTransport.kind(ofAttribute: "RP", category: "INFORMATION", value: "Reservierungspflicht") == nil)
        #expect(BikeTransport.kind(ofAttribute: "BR", category: "BORDBISTRO", value: "Bordrestaurant") == nil)
        // Of several sections the strictest counts.
        #expect(BikeTransport.strictest([BikeTransport(kind: .allowed, isConfirmed: true),
                                         BikeTransport(kind: .reservationRequired, section: "A – B", isConfirmed: true)])?.kind
                == .reservationRequired)
    }

    static func bikeStation(_ dhid: String, _ name: String) -> Station {
        Station(id: "de-DELFI_\(dhid)", name: name, coordinate: nil, evaNumber: nil, source: .transitous)
    }

    static func bikeLeg(_ name: String, _ product: Product, _ from: Station, _ to: Station, at departure: String = "2026-10-24T10:00:00+02:00",
                        messages: [String] = []) -> Leg {
        let time = TimeInfo(planned: JSONDecoding.parseISODate(departure)!, actual: nil)
        return Leg(origin: from, destination: to, departure: time, arrival: time, departurePlatform: nil, arrivalPlatform: nil,
                   tripId: "t", line: Line(name: name, number: nil, product: product, operatorName: nil), direction: nil,
                   isWalking: false, cancelled: false, stopovers: [], remarks: [],
                   messages: messages.map { TrainMessage(kind: .notice, text: $0, timestamp: nil) }, source: .transitous)
    }

    /// Where bahn.de has nothing: long-distance trains need the Fahrradkarte Fernverkehr with a reservation, regional
    /// trains in Germany take bikes with the Verbund's ticket, regional trains abroad and buses get no guess. DB's
    /// notices on the leg win.
    @Test func bikeRules() {
        let berlin = Self.bikeStation("de:11000:900003201", "Berlin Hbf")
        let eberswalde = Self.bikeStation("de:12060:900350160", "Eberswalde Hbf")
        let basel = Station(id: "ch_8500010", name: "Basel SBB", coordinate: nil, evaNumber: "8500010", source: .transitous)
        let zurich = Station(id: "ch_8503000", name: "Zürich HB", coordinate: nil, evaNumber: "8503000", source: .transitous)
        let re3 = Self.bikeLeg("RE 3", .regionalExpress, berlin, eberswalde)
        #expect(BikeTransport.rule(for: re3) == BikeTransport(kind: .allowed, isConfirmed: false,
                                                              ticket: "VBB 24-Stunden-Karte Fahrrad (ab 5,10 €)"))
        #expect(BikeTransport.rule(for: re3)?.title == "Fahrrad mit Fahrradkarte")
        #expect(BikeTransport.rule(for: Self.bikeLeg("ICE 1001", .highSpeed, berlin, eberswalde))
                == BikeTransport(kind: .reservationRequired, isConfirmed: false, ticket: BikeTransport.fernverkehrTicket))
        #expect(BikeTransport.rule(for: Self.bikeLeg("IC 2", .longDistance, basel, zurich))?.ticket == "Fahrradkarte")
        #expect(BikeTransport.rule(for: Self.bikeLeg("IR 36", .regional, basel, zurich)) == nil)
        #expect(BikeTransport.rule(for: Self.bikeLeg("200", .bus, berlin, eberswalde)) == nil)

        #expect(BikeTransport.resolved(bahnDe: nil, for: re3)?.kind == .allowed)
        #expect(BikeTransport.resolved(bahnDe: nil, for: Self.bikeLeg("RE 3", .regionalExpress, berlin, eberswalde,
                                                                      messages: ["Fahrradmitnahme nicht möglich"]))
                == BikeTransport(kind: .notAllowed, isConfirmed: true))
        #expect(BikeTransport.resolved(bahnDe: nil, for: Self.bikeLeg("RE 3", .regionalExpress, berlin, eberswalde,
                                                                      messages: ["Eingeschränkte Fahrradmitnahme"]))?.kind == .limited)
        // A needed reservation stays one when bike spaces are limited, and keeps the rules' ticket.
        let fr = BikeTransport(kind: .reservationRequired, isConfirmed: true)
        let ice = Self.bikeLeg("ICE 1001", .highSpeed, berlin, eberswalde, messages: ["Eingeschränkte Fahrradmitnahme"])
        #expect(BikeTransport.resolved(bahnDe: fr, for: ice)
                == BikeTransport(kind: .reservationRequired, isConfirmed: true, ticket: BikeTransport.fernverkehrTicket))
        // A train without bike spaces takes none, a folded folding bike always comes along.
        #expect(BikeTransport.resolved(bahnDe: fr, for: ice, hasBikeSpaces: false)?.kind == .notAllowed)
        #expect(BikeTransport.resolved(bahnDe: nil, for: ice, bike: .foldingBike, hasBikeSpaces: false)
                == BikeTransport(kind: .luggage, isConfirmed: true))
        #expect(BikeTransport.resolved(bahnDe: nil, for: re3, bike: .hidden) == nil)
    }

    /// The Verbund's bike ticket and Sperrzeiten, else the state's rule, else the nationwide ticket.
    @Test func bikeTariffsByVerbund() {
        let hamburg = Self.bikeStation("de:02000:10950", "Hamburg Hbf")
        let altona = Self.bikeStation("de:02000:10951", "Hamburg-Altona")
        let monday7 = "2026-10-19T07:00:00+02:00", monday10 = "2026-10-19T10:00:00+02:00", saturday7 = "2026-10-24T07:00:00+02:00"
        // HVV: no bikes in the S-Bahn on weekdays 6–9, free otherwise; a ticket in RE/RB at any time.
        let s1Peak = BikeTransport.rule(for: Self.bikeLeg("S1", .suburban, hamburg, altona, at: monday7))
        #expect(s1Peak?.kind == .notAllowed)
        #expect(s1Peak?.note == "Mo–Fr 6–9 und 16–18 Uhr keine Fahrräder in der S-Bahn")
        let s1Weekend = BikeTransport.rule(for: Self.bikeLeg("S1", .suburban, hamburg, altona, at: saturday7))
        #expect(s1Weekend?.kind == .allowed && s1Weekend?.ticket == nil)
        #expect(BikeTransport.rule(for: Self.bikeLeg("RE 7", .regionalExpress, hamburg, altona, at: monday7))?.ticket
                == "hvv Fahrradticket (3,50 €)")

        // Baden-Württemberg outside the Verbünde: bwFAHRRAD only on weekdays 6–9.
        let ulm = Self.bikeStation("de:08421:1008", "Ulm Hbf"), biberach = Self.bikeStation("de:08426:2000", "Biberach (Riß)")
        let peak = BikeTransport.rule(for: Self.bikeLeg("RE 5", .regionalExpress, ulm, biberach, at: monday7))
        #expect(peak?.ticket == "bwFAHRRAD (6 €)")
        #expect(peak?.note == "Nur Mo–Fr 6–9 Uhr kostenpflichtig")
        let later = BikeTransport.rule(for: Self.bikeLeg("RE 5", .regionalExpress, ulm, biberach, at: monday10))
        #expect(later?.ticket == nil && later?.note == "Mo–Fr 6–9 Uhr: bwFAHRRAD (6 €)")

        // Sachsen-Anhalt: free in every regional train. Berlin → Leipzig crosses states: the nationwide ticket.
        let magdeburg = Self.bikeStation("de:15003:8010224", "Magdeburg Hbf")
        let stendal = Self.bikeStation("de:15090:8010334", "Stendal Hbf")
        #expect(BikeTransport.rule(for: Self.bikeLeg("RE 20", .regionalExpress, magdeburg, stendal))?.ticket == nil)
        let leipzig = Self.bikeStation("de:14713:8010205", "Leipzig Hbf")
        #expect(BikeTransport.rule(for: Self.bikeLeg("RE 3", .regionalExpress, Self.bikeStation("de:11000:900003201", "Berlin Hbf"), leipzig))?.ticket
                == "Fahrradtageskarte Nahverkehr (7,50 €)")
        // Within Niedersachsen, Bremen and Hamburg the Niedersachsen card.
        #expect(BikeTariff.tariff(from: "03404", to: "04011").name == "Niedersachsen")
        #expect(BikeTariff.tariff(from: "05315", to: "05334").name == "Rheinlandtarif")
        #expect(BikeTariff.tariff(from: "05315", to: "05711").name == "Nordrhein-Westfalen")
        // Every district is in Germany's 16 states, and no Verbund lists one twice.
        let listed = BikeTariff.verbuende.filter { $0.name != "HVV" && $0.name != "VBB" }.flatMap(\.districts)
        #expect(Set(listed).count == listed.count)
        #expect(BikeTariff.verbuende.flatMap(\.districts).allSatisfy { $0.count == 5 && BikeTariff.states[String($0.prefix(2))] != nil })
    }

    /// ICE 1, ICE 2 and ICE 3 have no bike spaces; nor has an ICE whose Wagenreihung from bahn.de shows none.
    @Test func knowsTrainsWithoutBikeSpaces() throws {
        let ice = Line(name: "ICE 597", number: "597", product: .highSpeed, operatorName: nil)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: ["ICE 1"], sequence: nil) == false)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: ["ICE 3", "ICE 3"], sequence: nil) == false)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: ["ICE 4"], sequence: nil) == nil)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: ["ICE 3", "ICE 3neo"], sequence: nil) == nil)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: nil) == nil)
        let ic = Line(name: "IC 2045", number: "2045", product: .longDistance, operatorName: nil)
        #expect(BikeTransport.hasBikeSpaces(line: ic, families: ["ICE 1"], sequence: nil) == nil)
        let re = Line(name: "RE 1", number: nil, product: .regionalExpress, operatorName: nil)
        #expect(BikeTransport.hasBikeSpaces(line: re, families: ["ICE 1"], sequence: nil) == nil)

        func sequence(bikes: Bool) throws -> CoachSequence {
            let amenity = bikes ? #", "amenities": [{"type": "BIKE_SPACE", "status": "AVAILABLE", "amount": 8}]"# : ""
            let json = #"{"groups": [{"name": "ICE9012", "transport": {"category": "ICE", "number": 597}, "vehicles": [{"wagonIdentificationNumber": 1, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}\#(amenity)}]}]}"#
            let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
            return BahnDeClient.coachSequence(from: response, category: "ICE", number: 597)
        }
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: try sequence(bikes: false)) == false)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: ["ICE 1"], sequence: try sequence(bikes: true)) == true)
        var planned = try sequence(bikes: false)
        planned.source = .vagonweb(validFrom: nil, validUntil: nil)
        #expect(BikeTransport.hasBikeSpaces(line: ice, families: [], sequence: planned) == nil)
    }

    /// In bike mode the Wagenreihung names the coaches with bike spaces and where they stop.
    @Test func findsTheCoachesWithBikeSpaces() throws {
        let json = #"""
        {"platform": {"name": "7", "start": 0, "end": 400, "sectors": [
            {"name": "A", "start": 0, "end": 100}, {"name": "B", "start": 100, "end": 200},
            {"name": "C", "start": 200, "end": 300}, {"name": "D", "start": 300, "end": 400}]},
         "groups": [
            {"name": "ICE9012", "transport": {"category": "ICE", "number": 940},
             "vehicles": [
                {"wagonIdentificationNumber": 1, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 10, "end": 36},
                 "amenities": [{"type": "BIKE_SPACE", "status": "AVAILABLE", "amount": 8}]},
                {"wagonIdentificationNumber": 2, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 40, "end": 66}},
                {"wagonIdentificationNumber": 7, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 290, "end": 316},
                 "amenities": [{"type": "BIKE_SPACE", "status": "AVAILABLE", "amount": 0}]}]},
            {"name": "ICE9013", "transport": {"category": "ICE", "number": 942},
             "vehicles": [
                {"wagonIdentificationNumber": 21, "type": {"category": "PASSENGERCARRIAGE_ECONOMY_CLASS"}, "platformPosition": {"start": 350, "end": 376},
                 "amenities": [{"type": "BIKE_SPACE", "status": "AVAILABLE", "amount": 8}]}]}
        ]}
        """#
        let response = try JSONDecoding.decoder.decode(BahnDeClient.SequenceResponse.self, from: Data(json.utf8))
        let sequence = BahnDeClient.coachSequence(from: response, category: "ICE", number: 940, coupledNumbers: [])
        // Only the requested train's part: coach 21 runs as ICE 942 elsewhere.
        #expect(sequence.bikeCoaches.map(\.number) == ["1", "7"])
        #expect(sequence.bikeCoaches.first?.spaces == 8)
        #expect(sequence.bikeSectors == ["A", "C", "D"])
        #expect(sequence.bikeCoachSummary == "Wagen 1 und 7 · Abschnitt A, C, D")
    }

    static func decodedDetails() throws -> BahnDeClient.JourneyDetails {
        try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(details.utf8))
    }

    /// The reservation check also asks about trains of other railways (D 301), which `journeyStops` leaves alone.
    @Test func looksUpForeignLongDistanceTrainsForTheReservationCheck() {
        let night = Line(name: "D 301", number: "301", product: .longDistance, operatorName: "Snälltåget")
        #expect(BahnDeClient.journeyReference(for: night) == nil)
        #expect(BahnDeClient.lookupReference(for: night)?.number == "301")
        #expect(BahnDeClient.lookupReference(for: night)?.isRegional == false)
        // Nightjet (NJ 471) may come in as a train of no particular class.
        #expect(BahnDeClient.lookupReference(for: Line(name: "NJ 471", number: "471", product: .other, operatorName: "ÖBB"))?.category == "NJ")
        #expect(BahnDeClient.lookupReference(for: Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil))?.category == "ICE")
        // Regional and local trains without a run number, and buses, stay out.
        #expect(BahnDeClient.lookupReference(for: Line(name: "RE3", number: "3", product: .regionalExpress, operatorName: nil)) == nil)
        #expect(BahnDeClient.lookupReference(for: Line(name: "S1", number: "1", product: .suburban, operatorName: nil)) == nil)
        #expect(BahnDeClient.lookupReference(for: nil) == nil)
    }

    @Test func findsTheZusatzhaltHop() throws {
        let stops = try Self.stops()
        let zusatzhalt = station("8002041", "Frankfurt (Main) Süd")
        let match = try #require(BahnDeClient.nextRegularStop(after: zusatzhalt, in: stops))
        #expect(match.zusatzhalt.evaNumber == "8002041")
        #expect(match.nextRegular.evaNumber == "8000150")
        // A regular (non-additional) stop is never mistaken for a Zusatzhalt.
        #expect(BahnDeClient.nextRegularStop(after: station("8000244", "Mannheim Hbf"), in: stops) == nil)
        // No regular stop left after the Zusatzhalt (e.g. it's also the run's last stop).
        #expect(BahnDeClient.nextRegularStop(after: zusatzhalt, in: Array(stops.prefix(3))) == nil)
    }

    /// `Trip`/`Leg` stopovers only ever come from Transitous, which never has a Zusatzhalt at all —
    /// `inserting(_:into:)` splices Frankfurt (Main) Süd into the existing (already realtime-overlaid)
    /// stop list rather than it being silently missing from the journey view.
    @Test func insertsTheZusatzhaltAtItsRightfulPlace() throws {
        let stops = try Self.stops()
        let existing = [
            station("8000244", "Mannheim Hbf"),
            station("8000105", "Frankfurt (Main) Hbf"),
            station("8000150", "Hanau Hbf"),
        ].enumerated().map { index, s in
            Stopover(station: s, arrival: nil, departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: index == 1)
        }

        let merged = BahnDeClient.inserting(stops, into: existing)

        #expect(merged.map(\.station.name) == ["Mannheim Hbf", "Frankfurt (Main) Hbf", "Frankfurt(Main)Süd", "Hanau Hbf"])
        #expect(merged[1].cancelled)
        #expect(merged[2].isAdditional)
        #expect(!merged[0].isAdditional && !merged[3].isAdditional)

        // Nothing to insert: the list comes back untouched.
        #expect(BahnDeClient.inserting(stops.filter { !$0.isAdditional }, into: existing) == existing)
        // Stopovers never loaded for this leg/trip: stays empty rather than showing a partial list.
        #expect(BahnDeClient.inserting(stops, into: []).isEmpty)
        // Re-running on an already merged list doesn't duplicate the Zusatzhalt.
        #expect(BahnDeClient.inserting(stops, into: merged) == merged)
    }

    /// DB's feed in Transitous has no platforms at Hamburg Hbf and Hamburg-Altona at all; bahn.de's
    /// journey details fill them in, matched by planned time and place even under another name.
    @Test func fillsMissingPlatformsFromBahnDeJourney() throws {
        let start = try #require(JSONDecoding.parseISODate("2026-10-02T07:16:00Z"))
        func at(_ minutes: Double) -> TimeInfo { TimeInfo(planned: start.addingTimeInterval(minutes * 60), actual: nil) }
        let altona = Station(id: "de-DELFI_de:02000:80953", name: "Hamburg-Altona", coordinate: Coordinate(latitude: 53.5527, longitude: 9.9352),
                             evaNumber: nil, source: .transitous)
        let hbf = Station(id: "de-DELFI_de:02000:10950", name: "Hamburg Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        let spandau = Station(id: "de-DELFI_spandau", name: "S Spandau Bhf (Berlin)", coordinate: Coordinate(latitude: 52.5343, longitude: 13.1975),
                              evaNumber: nil, source: .transitous)
        let leg = Leg(origin: altona, destination: spandau, departure: at(0), arrival: at(100),
                      departurePlatform: PlatformInfo(planned: nil, actual: nil), arrivalPlatform: PlatformInfo(planned: "5", actual: nil),
                      tripId: "rj", line: Line(name: "RJ 175", number: "175", product: .highSpeed, operatorName: nil),
                      direction: nil, isWalking: false, cancelled: false,
                      stopovers: [Stopover(station: altona, arrival: nil, departure: at(0), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                                  Stopover(station: hbf, arrival: at(16), departure: at(18), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
                                  Stopover(station: spandau, arrival: at(100), departure: nil, arrivalPlatform: PlatformInfo(planned: "5", actual: nil),
                                           departurePlatform: nil, cancelled: false)],
                      remarks: [], source: .transitous)
        let stops = [
            JourneyStop(evaNumber: "8002553", name: "Hamburg-Altona", coordinate: Coordinate(latitude: 53.5526, longitude: 9.9351),
                        departure: at(0), departurePlatform: PlatformInfo(planned: "9", actual: nil)),
            JourneyStop(evaNumber: "8002549", name: "Hamburg Hbf", arrival: at(16), departure: at(18),
                        arrivalPlatform: PlatformInfo(planned: "8", actual: "7"), departurePlatform: PlatformInfo(planned: "8", actual: "7")),
            JourneyStop(evaNumber: "8010404", name: "Berlin-Spandau", coordinate: Coordinate(latitude: 52.5344, longitude: 13.1974),
                        arrival: at(100), arrivalPlatform: PlatformInfo(planned: "4", actual: nil)),
        ]

        let filled = BahnDeClient.fillingMissingPlatforms(in: leg, from: stops)

        #expect(filled.departurePlatform?.best == "9")
        #expect(filled.stopovers[0].departurePlatform?.best == "9")
        #expect(filled.stopovers[1].arrivalPlatform?.best == "7")
        #expect(filled.stopovers[1].departurePlatform?.best == "7")
        // Platforms Transitous already has stay.
        #expect(filled.arrivalPlatform?.best == "5")
        #expect(filled.stopovers[2].arrivalPlatform?.best == "5")
        #expect(BahnDeClient.lacksPlatforms(leg))
        #expect(!BahnDeClient.lacksPlatforms(filled))
        // Another time at the same station isn't this stop.
        let later = stops.map { var stop = $0; stop.departure = stop.departure.map { TimeInfo(planned: $0.planned.addingTimeInterval(3600), actual: nil) }; return stop }
        #expect(BahnDeClient.fillingMissingPlatforms(in: leg, from: later).departurePlatform?.best == nil)
    }

    /// A Nightjet (NJ 403 Frankfurt–Zürich) has no platforms in Transitous' feed. bahn.de lists it on its board
    /// too, so its platforms are looked up, though nothing else (no Zusatzhalte, no times) is taken from it.
    @Test func asksBahnDeForTheMissingPlatformsOfANightjet() throws {
        let now = try #require(JSONDecoding.parseISODate("2026-10-15T00:00:00Z"))
        func at(_ minutes: Double) -> TimeInfo { TimeInfo(planned: now.addingTimeInterval(minutes * 60), actual: nil) }
        let frankfurt = Station(id: "f", name: "Frankfurt (Main) Hbf", coordinate: nil, evaNumber: nil, source: .transitous)
        let zurich = Station(id: "z", name: "Zürich HB", coordinate: nil, evaNumber: nil, source: .transitous)
        func leg(_ name: String, platform: PlatformInfo?) -> Leg {
            Leg(origin: frankfurt, destination: zurich, departure: at(60), arrival: at(380),
                departurePlatform: platform, arrivalPlatform: platform,
                tripId: "t", line: Line(name: name, number: String(name.dropFirst(3)), product: .longDistance, operatorName: nil),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        let nightjet = Line(name: "NJ 403", number: "403", product: .longDistance, operatorName: nil)
        #expect(BahnDeClient.takesOnlyPlatforms(nightjet))
        #expect(BahnDeClient.takesOnlyPlatforms(Line(name: "EN 40465", number: "40465", product: .longDistance, operatorName: nil)))
        // DB's own long-distance trains are handled in full, regional ones are neither.
        #expect(!BahnDeClient.takesOnlyPlatforms(Line(name: "ICE 599", number: "599", product: .highSpeed, operatorName: nil)))
        #expect(!BahnDeClient.takesOnlyPlatforms(Line(name: "RJX 161", number: "161", product: .highSpeed, operatorName: nil)))
        #expect(!BahnDeClient.takesOnlyPlatforms(Line(name: "RE 5", number: "5", product: .regionalExpress, operatorName: nil)))
        #expect(!BahnDeClient.takesOnlyPlatforms(nil))

        let missing = PlatformInfo(planned: nil, actual: nil)
        #expect(JourneyRefresher.needsPlatforms(leg("NJ 403", platform: missing), now: now))
        // A Nightjet is asked even with all platforms: the ÖBB feed has odd ones ("87" at Köln Hbf).
        #expect(JourneyRefresher.needsPlatforms(leg("NJ 403", platform: PlatformInfo(planned: "87", actual: nil)), now: now))
        // DB's own train that has them all isn't.
        #expect(!JourneyRefresher.needsPlatforms(leg("ICE 599", platform: PlatformInfo(planned: "19", actual: nil)), now: now))
        #expect(JourneyRefresher.needsPlatforms(leg("ICE 599", platform: missing), now: now))
        // Still nothing for a train bahn.de isn't asked about at all.
        #expect(!JourneyRefresher.needsPlatforms(leg("FLX 20", platform: missing), now: now))

        // bahn.de's stops fill the platforms the same way as for a DB train.
        let stops = [JourneyStop(evaNumber: "8000105", name: "Frankfurt (Main) Hbf", departure: at(60),
                                 departurePlatform: PlatformInfo(planned: "19", actual: nil)),
                     JourneyStop(evaNumber: "8503000", name: "Zürich HB", arrival: at(380), arrivalPlatform: PlatformInfo(planned: "13", actual: nil))]
        let filled = BahnDeClient.fillingMissingPlatforms(in: leg("NJ 403", platform: missing), from: stops)
        #expect(filled.departurePlatform?.best == "19" && filled.arrivalPlatform?.best == "13")

        // The ÖBB feed's "87" for Köln Hbf is replaced by DB's platform, one it doesn't know stays.
        let odd = leg("NJ 403", platform: PlatformInfo(planned: "87", actual: nil))
        #expect(BahnDeClient.fillingMissingPlatforms(in: odd, from: stops).departurePlatform?.best == "87")
        let replaced = BahnDeClient.fillingMissingPlatforms(in: odd, from: stops, overwriting: true)
        #expect(replaced.departurePlatform?.best == "19" && replaced.arrivalPlatform?.best == "13")
        let unknown = [JourneyStop(evaNumber: "8000105", name: "Frankfurt (Main) Hbf", departure: at(60))]
        #expect(BahnDeClient.fillingMissingPlatforms(in: odd, from: unknown, overwriting: true).departurePlatform?.best == "87")
    }

    /// EC 163 and NJ 403 have no platforms at the stations of the SBB and ÖBB in bahn.de's journey details; bahn.expert
    /// lists the ones its sources know for the whole run.
    @Test func fillsMissingPlatformsFromBahnExpert() throws {
        let json = #"""
        {"stops": [
          {"stopPlace": {"evaNumber": "8503000", "name": "Zürich HB"},
           "departure": {"scheduledTime": "2026-10-17T06:00:00.000Z"}},
          {"stopPlace": {"evaNumber": "8100108", "name": "Innsbruck Hbf"},
           "arrival": {"scheduledTime": "2026-10-17T09:43:00.000Z", "scheduledPlatform": "7", "platform": "7"},
           "departure": {"scheduledTime": "2026-10-17T10:20:00.000Z", "scheduledPlatform": "7", "platform": "8"}},
          {"stopPlace": {"evaNumber": "8100173", "name": "Wörgl Hbf"},
           "arrival": {"scheduledTime": "2026-10-17T10:53:00.000Z", "scheduledPlatform": "1"}},
          {"stopPlace": {"evaNumber": "8100028", "name": "Kirchberg in Tirol"},
           "arrival": {"scheduledTime": "2026-10-17T11:11:00.000Z", "scheduledPlatform": "2"}}
        ]}
        """#
        let run = try JSONDecoding.decoder.decode(BahnExpertClient.RunPlatforms.self, from: Data(json.utf8))
        let stops = BahnExpertClient.journeyStops(from: run)
        #expect(stops.count == 4)
        #expect(stops[0].departurePlatform == nil)
        #expect(stops[1].arrivalPlatform?.best == "7" && stops[1].departurePlatform?.best == "8")
        // Planned only (bahn.expert has no live platform yet).
        #expect(stops[2].arrivalPlatform?.planned == "1" && stops[2].arrivalPlatform?.actual == nil)

        func at(_ iso: String) -> TimeInfo { TimeInfo(planned: JSONDecoding.parseISODate(iso)!, actual: nil) }
        func stopover(_ id: String, _ name: String, arrival: String? = nil, departure: String? = nil, platform: String? = nil) -> Stopover {
            Stopover(station: Station(id: id, name: name, coordinate: nil, evaNumber: nil, source: .transitous),
                     arrival: arrival.map(at), departure: departure.map(at),
                     arrivalPlatform: platform.map { PlatformInfo(planned: $0, actual: nil) },
                     departurePlatform: platform.map { PlatformInfo(planned: $0, actual: nil) }, cancelled: false)
        }
        let stopovers = [stopover("z", "Zürich HB", departure: "2026-10-17T06:00:00Z"),
                         stopover("i", "Innsbruck Hbf", arrival: "2026-10-17T09:43:00Z", departure: "2026-10-17T10:20:00Z"),
                         // Platforms Transitous already has stay, whatever bahn.expert says.
                         stopover("w", "Wörgl Hbf", arrival: "2026-10-17T10:53:00Z", platform: "4")]
        let filled = BahnDeClient.fillingMissingPlatforms(in: stopovers, from: stops, matchingByTimeAlone: true)
        #expect(filled[0].departurePlatform?.best == nil)
        #expect(filled[1].arrivalPlatform?.best == "7" && filled[1].departurePlatform?.best == "8")
        #expect(filled[2].arrivalPlatform?.best == "4")
        // Another time at Innsbruck isn't this stop.
        let later = [stopover("i", "Innsbruck Hbf", arrival: "2026-10-17T12:43:00Z")]
        #expect(BahnDeClient.fillingMissingPlatforms(in: later, from: stops, matchingByTimeAlone: true)[0].arrivalPlatform?.best == nil)

        // Transitous calls stops differently ("Kirchberg i. T. Bahnhof", "Sargans Bahnhof"): the planned minute decides.
        let renamed = [stopover("k", "Kirchberg i. T. Bahnhof", arrival: "2026-10-17T11:11:00Z"),
                       stopover("w", "Wörgl Hauptbahnhof", arrival: "2026-10-17T10:53:00Z")]
        let byTime = BahnDeClient.fillingMissingPlatforms(in: renamed, from: stops, matchingByTimeAlone: true)
        #expect(byTime[0].arrivalPlatform?.best == "2" && byTime[1].arrivalPlatform?.best == "1")
        // bahn.de's stops are matched by place as well: the other name doesn't fit there.
        let byName = BahnDeClient.fillingMissingPlatforms(in: renamed, from: stops)
        #expect(byName[0].arrivalPlatform?.best == nil)
    }

    @Test func asksBahnExpertForPlatformsOfOtherRailwaysTrainsOnly() {
        func line(_ name: String, _ number: String, _ product: Product, _ operatorName: String?) -> Line {
            Line(name: name, number: number, product: product, operatorName: operatorName)
        }
        let nightjet = BahnExpertClient.platformReference(for: line("NJ 403", "403", .longDistance, "OEBB Personenverkehr AG"))
        #expect(nightjet?.category == "NJ" && nightjet?.number == 403)
        // A Nightjet without a named railway is asked too.
        #expect(BahnExpertClient.platformReference(for: line("NJ 403", "403", .longDistance, nil))?.number == 403)
        // The SBB's EC 163 and ÖBB's RJX 161, which bahn.de has no platforms for abroad.
        #expect(BahnExpertClient.platformReference(for: line("EC 163", "163", .longDistance, "Schweizerische Bundesbahnen"))?.category == "EC")
        #expect(BahnExpertClient.platformReference(for: line("RJX 161", "161", .highSpeed, "OEBB Personenverkehr AG"))?.number == 161)
        // DB's own trains have theirs from bahn.de.
        #expect(BahnExpertClient.platformReference(for: line("ICE 599", "599", .highSpeed, "DB Fernverkehr AG")) == nil)
        #expect(BahnExpertClient.platformReference(for: line("IC 2013", "2013", .longDistance, "Deutsche Bahn")) == nil)
        #expect(BahnExpertClient.platformReference(for: line("ICE 599", "599", .highSpeed, nil)) == nil)
        #expect(BahnExpertClient.platformReference(for: line("RE 5", "5", .regionalExpress, "Schweizerische Bundesbahnen")) == nil)
        #expect(BahnExpertClient.platformReference(for: nil) == nil)
    }

    @Test func findsJourneyIdOnBoard() throws {
        let json = #"""
        {"entries": [
            {"journeyId": "2|#VN#1#ST#1|wrong-time", "zeit": "2026-09-29T15:02:00", "verkehrmittel": {"name": "ICE 693"}},
            {"journeyId": "2|#VN#1#ST#1|other-train", "zeit": "2026-09-29T14:30:00", "verkehrmittel": {"name": "ICE 1093"}},
            {"journeyId": "2|#VN#1#ST#1|right", "zeit": "2026-09-29T14:31:00", "verkehrmittel": {"name": "ICE 693"}}
        ]}
        """#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8))
        let line = Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil)
        let planned = try #require(JSONDecoding.parseISODate("2026-09-29T12:30:00Z"))
        #expect(BahnDeClient.journeyId(in: board, for: line, plannedDeparture: planned) == "2|#VN#1#ST#1|right")
        let farOff = try #require(JSONDecoding.parseISODate("2026-09-29T06:00:00Z"))
        #expect(BahnDeClient.journeyId(in: board, for: line, plannedDeparture: farOff) == nil)
    }

    /// RE 3 from Bernau (bei Berlin) at 12:08 (2026-10-05) stopped additionally at Berlin-Lichtenberg.
    /// Regional trains are looked up by their run number (3307, Transitous' trip short name "003307")
    /// on bahn.de's regional board; the journey ID's number tells apart the RE 3 the other way.
    @Test func findsRegionalJourneyIdByRunNumber() throws {
        let json = #"""
        {"entries": [
            {"journeyId": "2|#VN#1#ST#1#PI#0#ZI#1#TA#0#DA#51026#1S#8010381#CA#RE#ZE#3306#ZB#RE 3    #PC#3#", "zeit": "2026-10-05T12:07:00", "verkehrmittel": {"name": "RE 3"}},
            {"journeyId": "2|#VN#1#ST#1#PI#0#ZI#2#TA#0#DA#51026#1S#8010338#CA#RE#ZE#3307#ZB#RE 3    #PC#3#", "zeit": "2026-10-05T12:08:00", "verkehrmittel": {"name": "RE 3"}}
        ]}
        """#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8))
        let line = Line(name: "RE3", number: "3", product: .regionalExpress, operatorName: nil, tripNumber: "3307")
        let ref = try #require(BahnDeClient.journeyReference(for: line))
        #expect(ref.category == "RE" && ref.number == "3307" && ref.isRegional)
        #expect(BahnDeClient.journeyReference(for: Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil))?.isRegional == false)
        // Without a run number a regional train can't be told apart from the line's other runs.
        #expect(BahnDeClient.journeyReference(for: Line(name: "RE3", number: "3", product: .regionalExpress, operatorName: nil)) == nil)

        let planned = try #require(JSONDecoding.parseISODate("2026-10-05T10:08:00Z"))
        #expect(BahnDeClient.journeyId(in: board, for: line, plannedDeparture: planned)?.contains("#ZE#3307#") == true)
        #expect(BahnDeClient.journeyNumber(in: board.entries[0].journeyId) == "3306")

        let url = BahnDeClient.boardURL(eva: "8010338", at: planned, products: BahnDeClient.regionalProducts).absoluteString
        #expect(url.contains("verkehrsmittel%5B%5D=REGIONAL") || url.contains("verkehrsmittel[]=REGIONAL"))
        #expect(!url.contains("EC_IC"))
    }

    /// Transitous' VBB names ("S Bernau Bhf") and missing EVA numbers don't match bahn.de's own
    /// ("Bernau(b Berlin)"), so the Zusatzhalt is placed by display name or coordinates instead of
    /// landing in front of the whole run.
    @Test func insertsRegionalZusatzhaltByPlace() throws {
        func stopover(_ name: String, _ lat: Double, _ lon: Double) -> Stopover {
            Stopover(station: Station(id: "de-DELFI_\(name)", name: name, coordinate: Coordinate(latitude: lat, longitude: lon),
                                      evaNumber: nil, source: .transitous),
                     arrival: nil, departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let existing = [
            stopover("Eberswalde, Hauptbahnhof", 52.8331, 13.7871),
            stopover("S Bernau Bhf", 52.6755, 13.5915),
            stopover("S+U Gesundbrunnen Bhf (Berlin)", 52.5486, 13.3887),
            stopover("S+U Berlin Hauptbahnhof", 52.5250, 13.3696),
        ]
        let stops = [
            JourneyStop(evaNumber: "8010334", name: "Eberswalde Hbf", coordinate: Coordinate(latitude: 52.8329, longitude: 13.7877)),
            JourneyStop(evaNumber: "8010338", name: "Bernau(b Berlin)", coordinate: Coordinate(latitude: 52.6757, longitude: 13.5920)),
            JourneyStop(evaNumber: "8010036", name: "Berlin-Lichtenberg", coordinate: Coordinate(latitude: 52.5100, longitude: 13.4967),
                        isAdditional: true),
            JourneyStop(evaNumber: "8011102", name: "Berlin Gesundbrunnen", coordinate: Coordinate(latitude: 52.5489, longitude: 13.3881)),
            JourneyStop(evaNumber: "8011160", name: "Berlin Hbf", coordinate: Coordinate(latitude: 52.5251, longitude: 13.3694)),
        ]

        let merged = BahnDeClient.inserting(stops, into: existing)

        #expect(merged.map(\.station.name) == ["Eberswalde, Hauptbahnhof", "S Bernau Bhf", "Berlin-Lichtenberg",
                                               "S+U Gesundbrunnen Bhf (Berlin)", "S+U Berlin Hauptbahnhof"])
        #expect(merged[2].isAdditional)
    }

    /// bahn.de's journey details cover the train's whole run, a leg only part of it: ICE 601 diverted
    /// via Büchen, Ludwigslust and Wittenberge before Berlin showed those Zusatzhalte on a leg boarding
    /// at Berlin Hbf. Only the ones between the leg's first and last stop belong to it.
    @Test func leavesOutZusatzhalteOutsideTheLeg() throws {
        func stopover(_ eva: String, _ name: String) -> Stopover {
            Stopover(station: Station(id: "de-DELFI_\(eva)", name: name, coordinate: nil, evaNumber: eva, source: .transitous),
                     arrival: nil, departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let existing = [
            stopover("8011160", "Berlin Hbf"),
            stopover("8011113", "Berlin Südkreuz"),
            stopover("8010205", "Leipzig Hbf"),
        ]
        let stops = [
            JourneyStop(evaNumber: "8002549", name: "Hamburg Hbf"),
            JourneyStop(evaNumber: "8000058", name: "Büchen", isAdditional: true),
            JourneyStop(evaNumber: "8010216", name: "Ludwigslust", isAdditional: true),
            JourneyStop(evaNumber: "8010382", name: "Wittenberge", isAdditional: true),
            JourneyStop(evaNumber: "8011160", name: "Berlin Hbf"),
            JourneyStop(evaNumber: "8011113", name: "Berlin Südkreuz"),
            JourneyStop(evaNumber: "8010050", name: "Bitterfeld", isAdditional: true),
            JourneyStop(evaNumber: "8010205", name: "Leipzig Hbf"),
            JourneyStop(evaNumber: "8010101", name: "Erfurt Hbf", isAdditional: true),
            JourneyStop(evaNumber: "8000261", name: "München Hbf"),
        ]

        let merged = BahnDeClient.inserting(stops, into: existing)

        #expect(merged.map(\.station.name) == ["Berlin Hbf", "Berlin Südkreuz", "Bitterfeld", "Leipzig Hbf"])
        #expect(merged[2].isAdditional)

        // A journey saved before keeps the outlying ones until it is repaired.
        let saved = [Stopover(stops[1]), Stopover(stops[2])] + merged + [Stopover(stops[8])]
        #expect(BahnDeClient.droppingOutlyingZusatzhalte(from: saved) == merged)
        #expect(BahnDeClient.droppingOutlyingZusatzhalte(from: merged) == merged)
    }

    /// Transitous calls the ČD Railjet Hamburg–Dresden "ICE 171"; bahn.de's board has "RJ 171".
    @Test func findsJourneyIdByNumberWhenBrandsDiffer() throws {
        let json = #"{"entries": [{"journeyId": "rj", "zeit": "2026-09-30T05:34:00", "verkehrmittel": {"name": "RJ 171"}}]}"#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8))
        let line = Line(name: "ICE 171", number: "171", product: .highSpeed, operatorName: nil)
        let planned = try #require(JSONDecoding.parseISODate("2026-09-30T03:34:00Z"))
        #expect(BahnDeClient.journeyId(in: board, for: line, plannedDeparture: planned) == "rj")
    }

    @Test func takesTrainNamesFromBahnDeBoard() throws {
        let json = #"""
        {"entries": [
            {"journeyId": "a", "zeit": "2026-09-30T05:34:00", "verkehrmittel": {"name": "RJ 171"}},
            {"journeyId": "b", "zeit": "2026-09-30T05:45:00", "verkehrmittel": {"name": "ICE 515"}},
            {"journeyId": "c", "zeit": "2026-09-30T07:34:00", "verkehrmittel": {"name": "RJ 175"}}
        ]}
        """#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8)).entries
        let hamburg = station("8002549", "Hamburg Hbf")
        func departure(_ name: String, _ number: String, _ product: Product, _ utc: String) throws -> BoardEntry {
            BoardEntry(kind: .departures, tripId: name, station: hamburg,
                       line: Line(name: name, number: number, product: product, operatorName: nil),
                       otherEnd: "Dresden Hbf", time: TimeInfo(planned: try #require(JSONDecoding.parseISODate(utc)), actual: nil),
                       platform: PlatformInfo(planned: "13", actual: nil), cancelled: false,
                       terminatesOrOriginatesHere: false, remarks: [], source: .transitous)
        }
        let entries = [
            try departure("ICE 171", "171", .highSpeed, "2026-09-30T03:34:00Z"),
            try departure("ICE 515", "515", .highSpeed, "2026-09-30T03:45:00Z"),
            try departure("RE 5", "5", .regional, "2026-09-30T03:40:00Z"),
            // Same number as a bahn.de entry, but hours apart: a different run.
            try departure("ICE 175", "175", .highSpeed, "2026-09-30T03:50:00Z"),
        ]

        let corrected = BahnDeClient.correctingTrainNames(entries, using: board)

        #expect(corrected.map(\.line.name) == ["RJ 171", "ICE 515", "RE 5", "ICE 175"])
        #expect(corrected[0].line.alternateName == "ICE 171")
        #expect(corrected[0].line.number == "171")
        #expect(corrected[1] == entries[1])
    }

    /// DB's live time from bahn.de's board replaces Transitous' (DELFI's forecast had ICE 146 leave
    /// Berlin Hbf at 9:08, a minute early); trains without one there keep Transitous' time.
    @Test func takesLiveTimesFromBahnDeBoard() throws {
        let json = #"""
        {"entries": [
            {"journeyId": "a", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:12:00", "verkehrmittel": {"name": "ICE 146"}},
            {"journeyId": "b", "zeit": "2026-10-06T09:20:00", "verkehrmittel": {"name": "ICE 1005"}}
        ]}
        """#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8)).entries
        let berlin = station("8011160", "Berlin Hbf")
        func departure(_ name: String, _ number: String, planned: String, actual: String?) throws -> BoardEntry {
            BoardEntry(kind: .departures, tripId: name, station: berlin,
                       line: Line(name: name, number: number, product: .highSpeed, operatorName: nil),
                       otherEnd: "Amsterdam Centraal",
                       time: TimeInfo(planned: try #require(JSONDecoding.parseISODate(planned)),
                                      actual: actual.flatMap(JSONDecoding.parseISODate)),
                       platform: PlatformInfo(planned: "6", actual: nil), cancelled: false,
                       terminatesOrOriginatesHere: false, remarks: [], source: .transitous)
        }
        let entries = [
            try departure("ICE 146", "146", planned: "2026-10-06T07:09:00Z", actual: "2026-10-06T07:08:00Z"),
            try departure("ICE 1005", "1005", planned: "2026-10-06T07:20:00Z", actual: "2026-10-06T07:25:00Z"),
            try departure("ICE 148", "148", planned: "2026-10-06T07:30:00Z", actual: nil),
        ]

        let corrected = BahnDeClient.applyingLiveTimes(entries, using: board)

        #expect(corrected[0].time.actual == JSONDecoding.parseISODate("2026-10-06T07:12:00Z"))
        #expect(corrected[1] == entries[1])
        #expect(corrected[2] == entries[2])
        // Regional and S-Bahn trains by their run number, which bahn.de's journey ID carries; a line
        // name alone only at the same minute and when just one entry has it.
        let localJSON = #"""
        {"entries": [
            {"journeyId": "2|#VN#1#ST#1#PI#0#ZI#1#TA#0#DA#61025#1S#1#1T#1#LS#1#LT#1#PU#80#RT#1#CA#RE#ZE#3148#ZB#RE 4#PC#3#FR#1#FT#1#TO#1#TT#1#", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:11:00", "verkehrmittel": {"name": "RE 4", "produktGattung": "REGIONAL"}},
            {"journeyId": "2|#CA#S#ZE#5540#ZB#S 5#", "zeit": "2026-10-06T09:11:00", "ezZeit": "2026-10-06T09:13:00", "verkehrmittel": {"name": "S 5", "produktGattung": "SBAHN"}},
            {"journeyId": "x", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:30:00", "verkehrmittel": {"name": "S 9", "produktGattung": "SBAHN"}},
            {"journeyId": "y", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:40:00", "verkehrmittel": {"name": "S 9", "produktGattung": "SBAHN"}}
        ]}
        """#
        let localBoard = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(localJSON.utf8)).entries
        func local(_ name: String, _ product: Product, run: String?, planned: String) throws -> BoardEntry {
            var entry = try departure(name, "", planned: planned, actual: planned)
            entry.line = Line(name: name, number: nil, product: product, operatorName: nil, tripNumber: run)
            return entry
        }
        let locals = [
            try local("RE4", .regionalExpress, run: "3148", planned: "2026-10-06T07:09:00Z"),
            try local("S5", .suburban, run: "5540", planned: "2026-10-06T07:11:00Z"),
            // Another S5 run at the same minute: not this entry.
            try local("S5", .suburban, run: "5541", planned: "2026-10-06T07:11:00Z"),
            // Two S 9 at that minute on bahn.de, no run number: ambiguous, unchanged.
            try local("S9", .suburban, run: nil, planned: "2026-10-06T07:09:00Z"),
        ]
        let localCorrected = BahnDeClient.applyingLiveTimes(locals, using: localBoard)
        #expect(localCorrected[0].time.actual == JSONDecoding.parseISODate("2026-10-06T07:11:00Z"))
        #expect(localCorrected[1].time.actual == JSONDecoding.parseISODate("2026-10-06T07:13:00Z"))
        #expect(localCorrected[2] == locals[2])
        #expect(localCorrected[3] == locals[3])
        // Long-distance trains of other brands (NJ, FLX) by name and minute, never from a regional entry.
        let otherJSON = #"""
        {"entries": [
            {"journeyId": "nj", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:19:00", "verkehrmittel": {"name": "NJ 40491", "produktGattung": "EC_IC"}},
            {"journeyId": "rb", "zeit": "2026-10-06T09:09:00", "ezZeit": "2026-10-06T09:30:00", "verkehrmittel": {"name": "NJ 40491", "produktGattung": "REGIONAL"}}
        ]}
        """#
        let otherBoard = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(otherJSON.utf8)).entries
        let nightjet = try local("NJ 40491", .longDistance, run: nil, planned: "2026-10-06T07:09:00Z")
        #expect(BahnDeClient.applyingLiveTimes([nightjet], using: otherBoard).first?.time.actual
                == JSONDecoding.parseISODate("2026-10-06T07:19:00Z"))
        // Subway, tram and bus are never looked up.
        let tram = try local("M5", .tram, run: nil, planned: "2026-10-06T07:09:00Z")
        #expect(!BahnDeClient.isLookedUp(tram.line))
        #expect(BahnDeClient.isLookedUp(nightjet.line))
        // A long-distance train never takes a regional entry's time, even with the same number.
        let ice4 = try departure("ICE 4", "4", planned: "2026-10-06T07:09:00Z", actual: nil)
        #expect(BahnDeClient.applyingLiveTimes([ice4], using: localBoard) == [ice4])

        // A departures board never touches arrivals.
        var arrival = entries[0]
        arrival.kind = .arrivals
        #expect(BahnDeClient.applyingLiveTimes([arrival], using: board) == [arrival])
    }

    /// Arrivals are matched against bahn.de's arrivals board, by arrival time.
    @Test func takesTrainNamesFromBahnDeArrivalsBoard() throws {
        let json = #"{"entries": [{"journeyId": "a", "zeit": "2026-09-30T09:07:00", "verkehrmittel": {"name": "RJ 171"}}]}"#
        let board = try JSONDecoding.decoder.decode(BahnDeClient.Board.self, from: Data(json.utf8)).entries
        let arrival = BoardEntry(kind: .arrivals, tripId: "ice-171", station: station("8010085", "Dresden Hbf"),
                                 line: Line(name: "ICE 171", number: "171", product: .highSpeed, operatorName: nil),
                                 otherEnd: "Hamburg Hbf", time: TimeInfo(planned: try #require(JSONDecoding.parseISODate("2026-09-30T07:07:00Z")), actual: nil),
                                 platform: PlatformInfo(planned: "9", actual: nil), cancelled: false,
                                 terminatesOrOriginatesHere: true, remarks: [], source: .transitous)

        #expect(BahnDeClient.correctingTrainNames([arrival], using: board, kind: .arrivals).map(\.line.name) == ["RJ 171"])
        // A departures board never renames arrivals.
        #expect(BahnDeClient.correctingTrainNames([arrival], using: board).map(\.line.name) == ["ICE 171"])

        let departure = try #require(JSONDecoding.parseISODate("2026-09-30T07:07:00Z"))
        #expect(BahnDeClient.boardURL(eva: "8010085", at: departure, kind: .arrivals).path().hasSuffix("/reiseloesung/ankuenfte"))
    }

    /// Journey search legs get bahn.de's name too, from its board at the leg's origin.
    @Test func takesTrainNamesFromBahnDeBoardForJourneyLegs() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HamburgBoardProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let bahnDe = BahnDeClient(http: HTTPClient(session: session), gate: BahnDeGate())

        let departure = try #require(JSONDecoding.parseISODate("2026-09-30T03:34:00Z"))
        func leg(_ name: String, _ number: String, product: Product = .highSpeed) -> Leg {
            Leg(origin: station("8002549", "Hamburg Hbf"), destination: station("8010085", "Dresden Hbf"),
                departure: TimeInfo(planned: departure, actual: nil),
                arrival: TimeInfo(planned: departure.addingTimeInterval(4 * 3600), actual: nil),
                departurePlatform: nil, arrivalPlatform: nil, tripId: name,
                line: Line(name: name, number: number, product: product, operatorName: nil),
                direction: "Dresden Hbf", isWalking: false, cancelled: false, stopovers: [], remarks: [],
                source: .transitous)
        }
        let journeys = [Journey(legs: [leg("ICE 171", "171")], source: .transitous),
                        Journey(legs: [leg("RE 5", "5", product: .regional)], source: .transitous)]

        let corrected = await bahnDe.correctingTrainNames(in: journeys)

        #expect(corrected[0].legs[0].line?.name == "RJ 171")
        #expect(corrected[0].legs[0].line?.alternateName == "ICE 171")
        #expect(corrected[1] == journeys[1])
    }

    /// DB's feed calls the ČD Railjet Berlin–Hamburg "ICE 176", bahn.de "RJ 176". When bahn.de answered too late,
    /// the search showed "ICE 176": a name bahn.de gave once is remembered on the device and used right away.
    @Test func remembersBahnDeTrainNames() throws {
        let suite = "TrainNameMemoryTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let learned = try #require(JSONDecoding.parseISODate("2026-10-21T14:34:00Z"))

        let memory = TrainNameMemory(defaultsSuite: suite)
        #expect(memory.name(for: "ICE 176", now: learned) == nil)
        memory.remember("RJ 176", for: "ICE 176", now: learned)
        #expect(memory.name(for: "ICE176", now: learned) == "RJ 176")
        // Kept on the device, forgotten after a few weeks.
        let reopened = TrainNameMemory(defaultsSuite: suite)
        #expect(reopened.name(for: "ICE 176", now: learned.addingTimeInterval(7 * 24 * 3600)) == "RJ 176")
        #expect(reopened.name(for: "ICE 176", now: learned.addingTimeInterval(TrainNameMemory.maxAge + 1)) == nil)
        // bahn.de calling it like Transitous again forgets it.
        reopened.remember("ICE 176", for: "ICE 176", now: learned)
        #expect(TrainNameMemory(defaultsSuite: suite).name(for: "ICE 176", now: learned) == nil)

        memory.remember("RJ 176", for: "ICE 176", now: learned)
        let departure = learned
        func leg(_ name: String, _ number: String, product: Product = .highSpeed, trip: String) -> Leg {
            Leg(origin: station("8011160", "Berlin Hbf"), destination: station("8002549", "Hamburg Hbf"),
                departure: TimeInfo(planned: departure, actual: nil),
                arrival: TimeInfo(planned: departure.addingTimeInterval(6600), actual: nil),
                departurePlatform: nil, arrivalPlatform: nil, tripId: trip,
                line: Line(name: name, number: number, product: product, operatorName: nil),
                direction: "Hamburg-Altona", isWalking: false, cancelled: false, stopovers: [], remarks: [],
                source: .transitous)
        }
        let journeys = [Journey(legs: [leg("RE 3", "3", product: .regionalExpress, trip: "re"), leg("ICE 176", "176", trip: "rj")],
                                source: .transitous)]
        let named = BahnDeClient.applyingRememberedTrainNames(to: journeys, from: memory, now: learned)
        #expect(named[0].legs.map { $0.line?.name } == ["RE 3", "RJ 176"])
        #expect(named[0].legs[1].line?.alternateName == "ICE 176")

        // A late answer renames the legs of the list as it is by then, nothing else.
        var shown = journeys
        shown[0].legs[0].departurePlatform = PlatformInfo(planned: "5", actual: nil, source: nil)
        let taken = BahnDeClient.takingTrainNames(from: named, into: shown)
        #expect(taken[0].legs.map { $0.line?.name } == ["RE 3", "RJ 176"])
        #expect(taken[0].legs[0].departurePlatform?.planned == "5")
    }

    @Test func requestURLs() throws {
        let journey = BahnDeClient.journeyURL("2|#VN#1#ST#1759#PI#0#ZI#1#TA#0#DA#290926#").absoluteString
        #expect(journey == "https://betterbahn2.betterbahn.workers.dev/web/api/reiseloesung/fahrt?journeyId=2%7C%23VN%231%23ST%231759%23PI%230%23ZI%231%23TA%230%23DA%23290926%23&poly=false")

        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T12:30:00Z"))
        let board = try #require(URLComponents(url: BahnDeClient.boardURL(eva: "8000105", at: departure), resolvingAgainstBaseURL: false))
        let items = board.queryItems ?? []
        #expect(items.first { $0.name == "datum" }?.value == "2026-09-29")
        #expect(items.first { $0.name == "zeit" }?.value == "14:29:00")
        #expect(items.first { $0.name == "ortExtId" }?.value == "8000105")
        #expect(items.filter { $0.name == "verkehrsmittel[]" }.map(\.value) == ["ICE", "EC_IC"])
    }
}

@Suite struct BahnJetztTests {
    static let list = #"""
    [
      {"journeyId": "20260929-65771c12", "position": [9.1162, 48.7455], "speed": null, "name": "RE14a",
       "details": {"origin": {"evaNumber": "8000096", "name": "Stuttgart Hbf"}, "destination": {"evaNumber": "8000322", "name": "Rottweil"},
                   "transportAtStart": {"type": "REGIONAL_TRAIN", "journeyName": "RE14a", "journeyNumber": 17677, "category": "RE", "label": ""}}},
      {"journeyId": "20260928-aaaa", "position": [11.0, 50.0], "speed": 120.0, "name": "ICE 693",
       "details": {"transportAtStart": {"type": "HIGH_SPEED_TRAIN", "journeyName": "ICE 693", "journeyNumber": 693, "category": "ICE"}}},
      {"journeyId": "20260929-bbbb", "position": [8.6632, 50.1068], "speed": 243.5, "name": "ICE 693",
       "details": {"transportAtStart": {"type": "HIGH_SPEED_TRAIN", "journeyName": "ICE 693", "journeyNumber": 693, "category": "ICE"}}}
    ]
    """#

    @Test func matchesByNumberAndPrefersTheLegsDay() throws {
        let journeys = try JSONDecoding.decoder.decode([BahnJetztClient.Journey].self, from: Data(Self.list.utf8))
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        #expect(BahnJetztClient.match(category: "ICE", number: 693, departure: departure, in: journeys)?.journeyId == "20260929-bbbb")
        #expect(BahnJetztClient.match(category: "IC", number: 693, departure: departure, in: journeys) == nil)
        // Just after midnight, yesterday's run still underway is the one.
        let earlyNextDay = try #require(JSONDecoding.parseISODate("2026-09-29T22:30:00Z"))
        #expect(BahnJetztClient.match(category: "ICE", number: 693, departure: earlyNextDay, in: journeys)?.journeyId == "20260929-bbbb")
    }

    /// Regional trains by their run number; RE vs. RB doesn't matter, but a long-distance train with
    /// the same number never counts.
    @Test func matchesRegionalTrainsByRunNumber() throws {
        let journeys = try JSONDecoding.decoder.decode([BahnJetztClient.Journey].self, from: Data(Self.list.utf8))
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        let re = Line(name: "RE 14a", number: "14", product: .regionalExpress, operatorName: nil, tripNumber: "17677")
        let ref = try #require(BahnJetztClient.reference(for: re))
        #expect(ref.category == "RE" && ref.number == "17677")
        #expect(BahnJetztClient.match(category: "RB", number: 17677, departure: departure, in: journeys)?.journeyId == "20260929-65771c12")
        #expect(BahnJetztClient.match(category: "RB", number: 693, departure: departure, in: journeys) == nil)
        // Without a run number the line number would match some other train.
        #expect(!BahnJetztClient.supports(Line(name: "RE 14a", number: "14", product: .regionalExpress, operatorName: nil)))
        #expect(BahnJetztClient.supports(Line(name: "S 1", number: "1", product: .suburban, operatorName: nil, tripNumber: "7746")))
        #expect(!BahnJetztClient.supports(Line(name: "U 2", number: "2", product: .subway, operatorName: nil, tripNumber: "12")))
    }

    /// A regional run number can belong to a train in another country: the match must head for the
    /// same destination or be near the route.
    @Test func regionalMatchMustFitTheRoute() throws {
        let json = #"""
        {"journeyId": "20260930-x", "position": [8.54, 47.37], "name": "RB 19170",
         "details": {"destination": {"evaNumber": "8000096", "name": "Stuttgart Hbf"},
                     "transportAtStart": {"category": "RB", "journeyNumber": 19170}}}
        """#
        let journey = try JSONDecoding.decoder.decode(BahnJetztClient.Journey.self, from: Data(json.utf8))
        let here = Coordinate(latitude: 48.70, longitude: 9.10)
        // Zürich S11 to Aarau, around Zürich: neither destination nor route fits a train near Stuttgart.
        let zurich = BahnJetztClient.RouteHint(destination: "Aarau", path: [Coordinate(latitude: 47.378, longitude: 8.540),
                                                                          Coordinate(latitude: 47.392, longitude: 8.051)])
        #expect(!BahnJetztClient.isPlausible(journey, at: here, for: zurich))
        // Same destination (spelled as Transitous does), even far from the leg.
        #expect(BahnJetztClient.isPlausible(journey, at: here, for: .init(destination: "Stuttgart Hauptbahnhof", path: zurich.path)))
        // Close to the route between two stops 60 km apart.
        let route = [Coordinate(latitude: 48.40, longitude: 9.10), Coordinate(latitude: 48.94, longitude: 9.10)]
        #expect(BahnJetztClient.isPlausible(journey, at: here, for: .init(destination: "Heilbronn Hbf", path: route)))
        #expect(try #require(BahnJetztClient.distance(from: here, to: route)) < 100)
    }

    @Test func positionFromSharedList() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BahnJetztListProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = BahnJetztClient(http: HTTPClient(session: session), state: BahnJetztClient.State())
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        let leg = Leg(origin: station("8000105", "Frankfurt (Main) Hbf"), destination: station("8000261", "München Hbf"),
                      departure: TimeInfo(planned: departure, actual: nil), arrival: TimeInfo(planned: departure.addingTimeInterval(14_400), actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: nil,
                      line: Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil),
                      direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)

        let position = try #require(try await client.position(for: leg))
        #expect(position.coordinate == Coordinate(latitude: 50.1068, longitude: 8.6632))
        #expect(position.speedKmh == 243.5)
        #expect(position.source == "bahn.jetzt")
        // A second leg in the same refresh reuses the list instead of fetching it again.
        _ = try await client.position(for: leg)
        #expect(BahnJetztListProtocol.requests.withLock { $0 } == 1)
        #expect(BahnJetztListProtocol.userAgent.withLock { $0 } == HTTPClient.identifyingUserAgent)
    }

    @Test func userAgentNamesVersionAndContact() {
        #expect(HTTPClient.userAgent(version: "1.2") == "BetterBahn/1.2 (iOS; +https://betterbahn.betterbahn.workers.dev/support)")
        #expect(HTTPClient.identifyingUserAgent.hasPrefix("BetterBahn/"))
        #expect(HTTPClient.identifyingUserAgent.contains(HTTPClient.contactURL))
    }

    @Test func staleness() {
        let position = TrainPosition(coordinate: .init(latitude: 50, longitude: 8), time: .now, speedKmh: nil, source: nil)
        #expect(!position.isStale(now: position.time.addingTimeInterval(30)))
        #expect(position.isStale(now: position.time.addingTimeInterval(300)))
    }
}

/// Answers `/v5/trip` with the Köln–Duisburg ICE leg that has its `legGeometry`.
private final class TripGeometryProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = Bundle.module.url(forResource: "transitous-leg-geometry", withExtension: "json", subdirectory: "Fixtures")!
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? Data(contentsOf: url)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class BahnJetztListProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex(0)
    static let userAgent = Mutex<String?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        Self.userAgent.withLock { $0 = request.value(forHTTPHeaderField: "User-Agent") }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(BahnJetztTests.list.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// RIS::Maps through our Worker (`RISMapsClient`) and the "Worker, then bahn.jetzt" entry point (`TrainPositionClient`).
@Suite struct TrainPositionClientTests {
    /// The Worker's compact list (Cloudflare/positions), from a real RIS::Maps answer.
    static let workerList = #"""
    {"fetchedAt": "2026-11-03T03:24:00.000Z", "trains": [
      {"id": "20261102-517e7679", "category": "ICE", "number": 693, "name": "ICE 693", "type": "HIGH_SPEED_TRAIN",
       "origin": "Frankfurt (Main) Hbf", "originEva": "8000105", "destination": "München Hbf", "destinationEva": "8000261",
       "lat": 50.11, "lon": 8.66, "speed": 26.74, "time": "2026-11-03T03:23:48Z", "source": "SENSOR"},
      {"id": "20260929-7ce51213", "category": "RE", "number": 17677, "name": "RE14a", "line": "RE14a", "destination": "Rottweil",
       "lat": 48.7455, "lon": 9.1162, "time": "2026-11-03T03:21:37Z", "source": "SIGNALLING"}
    ]}
    """#

    static func leg(_ line: Line, departure: Date, direction: String? = nil) -> Leg {
        Leg(origin: station("8000105", "Frankfurt (Main) Hbf"), destination: station("8000261", "München Hbf"),
            departure: TimeInfo(planned: departure, actual: nil), arrival: TimeInfo(planned: departure.addingTimeInterval(14_400), actual: nil),
            departurePlatform: nil, arrivalPlatform: nil, tripId: nil, line: line,
            direction: direction, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
    }

    static let ice = Line(name: "ICE 693", number: "693", product: .highSpeed, operatorName: nil)
    static let ic = Line(name: "IC 2033", number: "2033", product: .longDistance, operatorName: nil)
    static let re = Line(name: "RE 14a", number: "14a", product: .regionalExpress, operatorName: nil, tripNumber: "17677")

    /// A client whose Worker answers `worker` at its own host, so tests running in parallel don't share counts.
    static func client(_ worker: PositionsProtocol.Answer, host: String, health: TrainPositionClient.Health = .init())
        -> (TrainPositionClient, URLSession) {
        PositionsProtocol.answers.withLock { $0[host] = worker }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PositionsProtocol.self]
        let session = URLSession(configuration: config)
        let http = HTTPClient(session: session)
        let client = TrainPositionClient(
            primary: RISMapsClient(http: http, state: .init(), baseURL: URL(string: "https://\(host)")!),
            fallback: BahnJetztClient(http: http, state: .init(), baseURL: URL(string: "https://jetzt-\(host)/api")!),
            health: health)
        return (client, session)
    }

    static func requests(_ host: String) -> Int { PositionsProtocol.requests.withLock { $0[host] ?? 0 } }

    @Test func workerTrainsAreMatchedLikeBahnJetzts() throws {
        let answer = try JSONDecoder().decode(RISMapsClient.Answer.self, from: Data(Self.workerList.utf8))
        let snapshot = BahnJetztClient.Snapshot(journeys: RISMapsClient.journeys(in: answer), fetchedAt: .now, source: RISMapsClient.source)
        let departure = try #require(JSONDecoding.parseISODate("2026-11-03T02:00:00Z"))

        let ice = try #require(BahnJetztClient.position(of: Self.ice, plannedDeparture: departure, route: nil, in: snapshot))
        #expect(ice.coordinate == Coordinate(latitude: 50.11, longitude: 8.66))
        #expect(ice.speedKmh == 26.74)
        #expect(ice.source == "RIS::Maps")
        #expect(ice.fixTime == JSONDecoding.parseISODate("2026-11-03T03:23:48Z"))
        // Regional trains by their run number, and only where destination or route fits.
        let rottweil = BahnJetztClient.RouteHint(destination: "Rottweil", path: [])
        #expect(BahnJetztClient.position(of: Self.re, plannedDeparture: departure, route: rottweil, in: snapshot)?.speedKmh == nil)
        #expect(BahnJetztClient.position(of: Self.re, plannedDeparture: departure, route: rottweil, in: snapshot) != nil)
        let zurich = BahnJetztClient.RouteHint(destination: "Aarau", path: [Coordinate(latitude: 47.378, longitude: 8.540)])
        #expect(BahnJetztClient.position(of: Self.re, plannedDeparture: departure, route: zurich, in: snapshot) == nil)
        // Long-distance trains must match their category.
        #expect(BahnJetztClient.position(of: Line(name: "IC 693", number: "693", product: .longDistance, operatorName: nil),
                                         plannedDeparture: departure, route: nil, in: snapshot) == nil)

        let running = BahnJetztClient.runningTrains(in: snapshot)
        #expect(running.map(\.name) == ["ICE 693", "RE14a"])
        #expect(running.allSatisfy { $0.position.source == "RIS::Maps" })
        #expect(running.last?.destination == "Rottweil")
    }

    @Test func trainsWithoutTransitousTripOpenTheirRunAndShowWhereTheyGo() throws {
        let answer = try JSONDecoder().decode(RISMapsClient.Answer.self, from: Data(Self.workerList.utf8))
        let snapshot = BahnJetztClient.Snapshot(journeys: RISMapsClient.journeys(in: answer), fetchedAt: .now, source: RISMapsClient.source)
        let running = BahnJetztClient.runningTrains(in: snapshot)
        let ice = try #require(running.first?.journey)
        #expect(ice.journeyId == "20261102-517e7679")
        #expect(ice.name == "ICE 693")
        #expect(ice.product == .highSpeed)
        #expect(ice.line == nil)
        #expect(ice.origin == "Frankfurt (Main) Hbf")
        #expect(ice.destinationEVA == "8000261")
        let re = try #require(running.last?.journey)
        #expect(re.product == .regionalExpress)
        #expect(re.number == 17677)
        #expect(re.line == "RE14a")

        // No Transitous trip matches (e.g. it runs later than Transitous thinks): the marker still opens the run.
        let markers = LiveTrainField(segments: [], running: running).markers(at: .now)
        let marker = try #require(markers.first { $0.name == "ICE 693" })
        #expect(marker.tripId == nil)
        #expect(marker.opening == .journey(ice))
        #expect(marker.nextStop == Station.displayName(for: "München Hbf"))
    }

    @Test func workerFirstThenNoBahnJetzt() async throws {
        let host = "ris-ok.test"
        let (client, session) = Self.client(.ok(Self.workerList), host: host)
        defer { session.invalidateAndCancel() }
        let departure = try #require(JSONDecoding.parseISODate("2026-11-03T02:00:00Z"))
        let position = try #require(try await client.position(for: Self.leg(Self.ice, departure: departure)))
        #expect(position.source == "RIS::Maps")
        #expect(try await client.runningTrains().count == 2)
        #expect(Self.requests(host) == 1)
        #expect(Self.requests("jetzt-\(host)") == 0)
    }

    @Test func trainTheWorkerDoesNotKnowComesFromBahnJetzt() async throws {
        let host = "ris-unknown.test"
        let (client, session) = Self.client(.ok(Self.workerList), host: host)
        defer { session.invalidateAndCancel() }
        // bahn.jetzt's list (BahnJetztTests.list) has ICE 693 on 29 September; the Worker's list has no IC 2033 at all.
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        #expect(try await client.position(for: Self.leg(Self.ic, departure: departure)) == nil)
        #expect(Self.requests("jetzt-\(host)") == 1)
        // Known to the Worker: bahn.jetzt isn't asked again.
        #expect(try await client.position(for: Self.leg(Self.ice, departure: departure))?.source == "RIS::Maps")
        #expect(Self.requests("jetzt-\(host)") == 1)
    }

    @Test func failingWorkerFallsBackAndIsLeftAloneForAWhile() async throws {
        let host = "ris-down.test"
        let (client, session) = Self.client(.status(502), host: host)
        defer { session.invalidateAndCancel() }
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        let position = try #require(try await client.position(for: Self.leg(Self.ice, departure: departure)))
        #expect(position.source == "bahn.jetzt")
        #expect(position.coordinate == Coordinate(latitude: 50.1068, longitude: 8.6632))
        #expect(try await client.runningTrains().first?.position.source == "bahn.jetzt")
        // The second lookup within the cooldown goes straight to bahn.jetzt.
        #expect(Self.requests(host) == 1)
    }

    @Test func workerIsAskedAgainAfterTheCooldown() async {
        let health = TrainPositionClient.Health(cooldown: 60)
        let start = Date.now
        #expect(await health.mayAsk(now: start))
        await health.failed(now: start)
        #expect(!(await health.mayAsk(now: start.addingTimeInterval(30))))
        #expect(await health.mayAsk(now: start.addingTimeInterval(61)))
    }

    @Test func withoutWorkerOnlyBahnJetzt() async throws {
        let host = "ris-none.test"
        let (full, session) = Self.client(.ok(Self.workerList), host: host)
        defer { session.invalidateAndCancel() }
        let client = TrainPositionClient(primary: nil, fallback: full.fallback, health: .init())
        let departure = try #require(JSONDecoding.parseISODate("2026-09-29T10:00:00Z"))
        #expect(try await client.position(for: Self.leg(Self.ice, departure: departure))?.source == "bahn.jetzt")
        #expect(Self.requests(host) == 0)
        // Unsupported lines aren't looked up anywhere.
        #expect(try await client.position(of: Line(name: "U 2", number: "2", product: .subway, operatorName: nil, tripNumber: "12"),
                                          plannedDeparture: departure) == nil)
    }

    @Test func positionKeepsDecodingWithoutFixTime() throws {
        // Positions the app stored for the widgets before `fixTime` existed.
        let json = #"{"coordinate": {"latitude": 50, "longitude": 8}, "time": 0, "speedKmh": null, "source": "bahn.jetzt"}"#
        let position = try JSONDecoder().decode(TrainPosition.self, from: Data(json.utf8))
        #expect(position.fixTime == nil)
        #expect(position.source == "bahn.jetzt")
    }
}

/// Trains running later than Transitous thinks: their stretch is no longer in the map's window.
@Suite struct LateLiveTrainTests {
    // Köln → Siegburg → Frankfurt Flughafen, roughly along the line.
    static let koeln = Coordinate(latitude: 50.943, longitude: 6.959)
    static let siegburg = Coordinate(latitude: 50.794, longitude: 7.203)
    static let flughafen = Coordinate(latitude: 50.053, longitude: 8.570)
    static let mannheim = Coordinate(latitude: 49.479, longitude: 8.469)
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func segment(from: Coordinate, to: Coordinate, departure: Date, minutes: Double) -> LiveTrainSegment {
        LiveTrainSegment(tripId: "t105", name: "ICE 105", from: "A", to: "B", departure: departure,
                         arrival: departure.addingTimeInterval(minutes * 60), track: TrackPath([from, to]), isLongDistance: true)
    }

    static func ice105(at coordinate: Coordinate, time: Date) -> BahnJetztClient.RunningTrain {
        .init(id: "ris-105", name: "ICE 105", category: "ICE", number: 105, lineName: "ICE 105", destination: "Chur",
              position: TrainPosition(coordinate: coordinate, time: time, speedKmh: 250, source: "RIS::Maps"))
    }

    @Test func aTrainBehindItsLoadedStretchesAsksForItsWholeTrip() throws {
        // Only the stretch after Flughafen is loaded; the train is still between Siegburg and Flughafen.
        let next = Self.segment(from: Self.flughafen, to: Self.mannheim, departure: Self.start, minutes: 30)
        let between = Coordinate(latitude: 50.40, longitude: 7.90)
        let late = Self.ice105(at: between, time: Self.start.addingTimeInterval(60))
        let field = LiveTrainField(segments: [next], running: [late])
        #expect(field.tripsToComplete == ["t105"])
        let standing = try #require(field.markers(at: Self.start.addingTimeInterval(60)).first { $0.tripId == nil })
        #expect(!standing.followsTrack)

        // With the whole trip it runs on its track towards Flughafen.
        let earlier = Self.segment(from: Self.siegburg, to: Self.flughafen, departure: Self.start.addingTimeInterval(-40 * 60), minutes: 38)
        let completed = LiveTrainField(segments: [earlier, next], running: [late])
        #expect(completed.tripsToComplete.isEmpty)
        let markers = completed.markers(at: Self.start.addingTimeInterval(60))
        // One marker for the train, on its track; none left standing.
        #expect(markers.count == 1)
        let first = try #require(markers.first)
        let later = try #require(completed.markers(at: Self.start.addingTimeInterval(80)).first)
        #expect(first.followsTrack)
        #expect(first.tripId == "t105")
        #expect(first.coordinate.distance(to: later.coordinate) > 1_000)
        #expect(later.coordinate.distance(to: Self.flughafen) < first.coordinate.distance(to: Self.flughafen))
    }

    @Test func trainsWithoutAnyLoadedTripAskForNothing() {
        let field = LiveTrainField(segments: [], running: [Self.ice105(at: Self.siegburg, time: Self.start)])
        #expect(field.tripsToComplete.isEmpty)
    }

    @Test func wholeTripIsSplitAtItsStops() throws {
        let shape = Polyline.encode([Self.koeln, Self.siegburg, Self.flughafen, Self.mannheim])
        func place(_ name: String, _ c: Coordinate, arrival: String?, departure: String?) -> String {
            let times = [arrival.map { "\"arrival\": \"\($0)\"" }, departure.map { "\"departure\": \"\($0)\"" }].compactMap { $0 }
            return #"{"name": "\#(name)", "lat": \#(c.latitude), "lon": \#(c.longitude)\#(times.isEmpty ? "" : ", " + times.joined(separator: ", "))}"#
        }
        let json = #"""
        {"legs": [{"mode": "HIGHSPEED_RAIL", "startTime": "2027-01-15T08:00:00Z", "endTime": "2027-01-15T09:40:00Z",
          "routeShortName": "105", "tripId": "t105",
          "from": \#(place("Köln Hbf", Self.koeln, arrival: nil, departure: "2027-01-15T08:00:00Z")),
          "intermediateStops": [\#(place("Siegburg/Bonn", Self.siegburg, arrival: "2027-01-15T08:15:00Z", departure: "2027-01-15T08:17:00Z")),
                                \#(place("Frankfurt(M) Flughafen Fernbf", Self.flughafen, arrival: "2027-01-15T08:55:00Z", departure: "2027-01-15T08:58:00Z"))],
          "to": \#(place("Mannheim Hbf", Self.mannheim, arrival: "2027-01-15T09:40:00Z", departure: nil)),
          "legGeometry": {"points": "\#(shape)", "precision": 6}}]}
        """#
        let itinerary = try JSONDecoding.decoder.decode(MItinerary.self, from: Data(json.utf8))
        let loaded = Self.segment(from: Self.flughafen, to: Self.mannheim, departure: Self.start, minutes: 42)
        let whole = TransitousProvider.liveTrainSegments(completing: loaded, from: itinerary)
        #expect(whole.map(\.to) == ["Siegburg/Bonn", "Frankfurt(M) Flughafen Fernbf", "Mannheim Hbf"])
        // Named like the loaded stretch, so they join its trip.
        #expect(whole.allSatisfy { $0.tripId == "t105" && $0.name == "ICE 105" && $0.isLongDistance })
        #expect(whole[1].departure == JSONDecoding.parseISODate("2027-01-15T08:17:00Z"))
        #expect(whole[1].arrival == JSONDecoding.parseISODate("2027-01-15T08:55:00Z"))
        let middle = whole[1].track
        #expect(try #require(middle.points.first).distance(to: Self.siegburg) < 50)
        #expect(try #require(middle.points.last).distance(to: Self.flughafen) < 50)
    }

    @Test func trackPartBetweenTwoPoints() {
        let track = TrackPath([Self.koeln, Self.siegburg, Self.flughafen])
        let first = Self.koeln.distance(to: Self.siegburg)
        let part = track.points(from: first / 2, to: first + 1_000)
        #expect(part.count == 3)
        #expect(part[1] == Self.siegburg)
        #expect(track.points(from: 500, to: 100).isEmpty)
    }
}

/// Answers the Worker's `/journeys` per host as configured, and bahn.jetzt's list on `jetzt-*` hosts.
final class PositionsProtocol: URLProtocol, @unchecked Sendable {
    enum Answer: Sendable { case ok(String), status(Int) }
    static let answers = Mutex<[String: Answer]>([:])
    static let requests = Mutex<[String: Int]>([:])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.requests.withLock { $0[host, default: 0] += 1 }
        let answer: Answer = host.hasPrefix("jetzt-") ? .ok(BahnJetztTests.list) : Self.answers.withLock { $0[host] } ?? .status(404)
        let (status, body): (Int, String) = switch answer {
        case .ok(let body): (200, body)
        case .status(let status): (status, "{}")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct GeometryTests {
    @Test func polylineRoundTrip() {
        let coords = [Coordinate(latitude: 50.943029, longitude: 6.958729), Coordinate(latitude: 51.21996, longitude: 6.794315),
                      Coordinate(latitude: 52.524925, longitude: 13.369629)]
        let decoded = Polyline.decode(Polyline.encode(coords))
        #expect(decoded.count == 3)
        #expect(abs(decoded[2].longitude - 13.369629) < 0.000002)
    }

    @Test func transitousLegHasTrackGeometry() throws {
        let itinerary = try fixture("transitous-leg-geometry", as: MItinerary.self)
        let ice = try #require(itinerary.legs.first).toLeg()
        let geometry = try #require(ice.geometry)
        // Following the tracks is longer than the straight line between Köln and Duisburg.
        let straight = try #require(ice.origin.coordinate).distance(to: try #require(ice.destination.coordinate))
        #expect(geometry.count > 50)
        #expect(Polyline.length(geometry) > straight)
    }

    /// A train opened from the board (not a journey) keeps its track geometry, so its live map
    /// follows the tracks instead of joining the stops with straight lines.
    @Test func transitousTripHasTrackGeometry() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TripGeometryProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let provider = TransitousProvider(http: HTTPClient(session: session))

        let trip = try await provider.trip(id: "ice")

        let geometry = try #require(trip.geometry)
        #expect(geometry.count > 50)
        let decoded = try JSONDecoder().decode(Trip.self, from: JSONEncoder().encode(trip))
        #expect(decoded.geometry == geometry)
    }

    @Test func slice() {
        let line = (0...10).map { Coordinate(latitude: 50, longitude: 7 + Double($0) * 0.1) }
        let part = Polyline.slice(line, from: Coordinate(latitude: 50, longitude: 7.31), to: Coordinate(latitude: 50, longitude: 7.69))
        #expect(part.count == 5)
    }

    @Test func sliceKeepsTheTrackWhenTheShapeRunsBackwards() {
        // A shape stored against the direction of travel used to collapse into a straight line
        // between the two stations, drawn right across the map.
        let track = (0...10).map { Coordinate(latitude: 50 + 0.05 * sin(Double($0)), longitude: 7 + Double($0) * 0.1) }
        let part = Polyline.slice(track.reversed(), from: track[2], to: track[8])
        #expect(part.count == 7)
        #expect(part.first?.longitude == track[2].longitude)
        #expect(part.last?.longitude == track[8].longitude)
    }

    @Test func sliceKeepsTheWholeShapeWhenTheEndsDontFit() {
        let track = (0...10).map { Coordinate(latitude: 50, longitude: 7 + Double($0) * 0.1) }
        // Endpoints from a different trip entirely.
        let part = Polyline.slice(track, from: Coordinate(latitude: 48, longitude: 11), to: Coordinate(latitude: 53, longitude: 10))
        #expect(part.count == track.count)
    }

    @Test func straightLineBetweenCitiesIsNotTrackGeometry() {
        let straight = [Coordinate(latitude: 50.943, longitude: 6.958), Coordinate(latitude: 52.376, longitude: 9.741)]
        #expect(!RouteGeometryService.followsTracks(straight))
        // A short hop between neighbouring stops legitimately has only two points.
        let hop = [Coordinate(latitude: 50.943, longitude: 6.958), Coordinate(latitude: 50.951, longitude: 6.969)]
        #expect(RouteGeometryService.followsTracks(hop))
    }

    @Test func simplifyKeepsTheShape() {
        let track = (0...500).map { i -> Coordinate in
            let t = Double(i) / 500
            return Coordinate(latitude: 50 + 0.3 * t + 0.02 * sin(t * 12), longitude: 7 + 0.4 * t)
        }
        let simplified = Polyline.simplify(track, tolerance: 8)
        #expect(simplified.count < track.count / 4)
        // Every dropped point was within the tolerance of what's left.
        for point in track {
            let deviation = zip(simplified, simplified.dropFirst())
                .map { Polyline.distance(from: point, toSegment: $0.0, $0.1) }.min() ?? .infinity
            #expect(deviation < 10)
        }
    }

    @Test func heatmapCountsOverlaps() {
        let a = (0...20).map { Coordinate(latitude: 50, longitude: 7 + Double($0) * 0.01) }
        let b = (10...30).map { Coordinate(latitude: 50.0001, longitude: 7 + Double($0) * 0.01) } // parallel track
        let runs = SegmentHeatmap().runs(for: [a, b])
        #expect(runs.contains { $0.count == 2 })
        #expect(runs.contains { $0.count == 1 })
        #expect(runs.map(\.count).max() == 2)
    }

    @Test func heatmapFollowsTheOriginalGeometry() {
        // A curve whose points sit nowhere near the centres of a 0.0015° grid.
        let curve = (0 ... 200).map { i -> Coordinate in
            let t = Double(i) / 200
            return Coordinate(latitude: 50.00073 + 0.2 * t, longitude: 7.00061 + 0.3 * t + 0.02 * sin(t * 8))
        }
        let runs = SegmentHeatmap().runs(for: [curve])
        let drawn = runs.flatMap(\.coordinates)
        #expect(!drawn.isEmpty)
        // Every drawn point lies on the original line, not on a grid centre.
        func distanceToCurve(_ p: Coordinate) -> Double {
            zip(curve, curve.dropFirst()).map { a, b in
                // Project onto the segment in degrees, then measure in meters.
                let dx = b.longitude - a.longitude, dy = b.latitude - a.latitude
                let square = dx * dx + dy * dy
                let t = square == 0 ? 0 : max(0, min(1, ((p.longitude - a.longitude) * dx + (p.latitude - a.latitude) * dy) / square))
                return p.distance(to: Coordinate(latitude: a.latitude + dy * t, longitude: a.longitude + dx * t))
            }.min() ?? .infinity
        }
        for point in drawn { #expect(distanceToCurve(point) < 1) }
        // And the line keeps its length instead of being replaced by a staircase.
        let length = runs.reduce(0.0) { $0 + Polyline.length($1.coordinates) }
        #expect(abs(length - Polyline.length(curve)) < Polyline.length(curve) * 0.01)
    }

    @Test func heatmapDrawsASharedStretchWithoutGaps() {
        // Same track twice, sampled differently by each source.
        let fine = (0 ... 100).map { Coordinate(latitude: 50, longitude: 7 + Double($0) * 0.002) }
        let coarse = (0 ... 10).map { Coordinate(latitude: 50.0004, longitude: 7 + Double($0) * 0.02) }
        let runs = SegmentHeatmap().runs(for: [fine, coarse])
        #expect(runs.allSatisfy { $0.count == 2 })
        let covered = runs.reduce(0.0) { $0 + Polyline.length($1.coordinates) }
        #expect(covered > Polyline.length(fine) * 0.98)
    }
}

@Suite struct RideMatchTests {
    private func leg(_ line: String?, number: String? = nil, from: String, to: String,
                     departure: String, arrival: String) -> Leg {
        func date(_ value: String) -> Date {
            let formatter = ISO8601DateFormatter()
            return formatter.date(from: value)!
        }
        func station(_ name: String) -> Station {
            Station(id: name, name: name, coordinate: nil, evaNumber: nil, source: .transitous)
        }
        return Leg(origin: station(from), destination: station(to),
                   departure: TimeInfo(planned: date(departure), actual: nil),
                   arrival: TimeInfo(planned: date(arrival), actual: nil),
                   departurePlatform: nil, arrivalPlatform: nil, tripId: nil,
                   line: line.map { Line(name: $0, number: number, product: .highSpeed, operatorName: nil) },
                   direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [],
                   source: .transitous)
    }

    @Test func checkinStartingLaterStillMatches() {
        let saved = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                        departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        // Checked in one stop late and under a slightly different spelling.
        let checkin = leg("ICE645", from: "Köln Messe/Deutz", to: "Hannover Hbf",
                          departure: "2026-03-04T09:12:00Z", arrival: "2026-03-04T11:34:00Z")
        #expect(RideMatch.isSameRide(checkin, saved))
        #expect(RideMatch.deduplicated([Journey(legs: [checkin], source: .traewelling)],
                                       against: [Journey(legs: [saved], source: .transitous)]).isEmpty)
    }

    @Test func checkinGetsTheTzRememberedForItsSavedLeg() {
        let saved = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                        departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let checkin = leg("ICE645", from: "Köln Messe/Deutz", to: "Hannover Hbf",
                          departure: "2026-03-04T09:12:00Z", arrival: "2026-03-04T11:30:00Z")
        let other = leg("ICE 647", from: "Köln Hbf", to: "Hannover Hbf",
                        departure: "2026-03-04T09:15:00Z", arrival: "2026-03-04T11:45:00Z")
        let tz = TrainFormation(units: [TrainFormation.Unit(model: "ICE 4", number: "9018")])
        let remembered = [(legs: [saved], formations: [saved.formationKey: tz])]
        #expect(RideMatch.rememberedFormation(for: saved, in: remembered) == tz)
        #expect(RideMatch.rememberedFormation(for: checkin, in: remembered) == tz)
        // Another train on the same stretch at the same time isn't the one the Tz was seen on.
        #expect(RideMatch.rememberedFormation(for: other, in: remembered) == nil)
    }

    @Test func differentNameButSameStretchMatches() {
        let saved = leg("RE 5", from: "Koblenz Hbf", to: "Bonn Hbf",
                        departure: "2026-03-04T14:00:00Z", arrival: "2026-03-04T15:00:00Z")
        let checkin = leg("RE 5 (12345)", from: "Koblenz Hbf", to: "Bonn Hbf",
                          departure: "2026-03-04T14:02:00Z", arrival: "2026-03-04T15:01:00Z")
        #expect(RideMatch.isSameRide(checkin, saved))
    }

    @Test func sameTrainOnAnotherDayIsKept() {
        let saved = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                        departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let checkin = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                          departure: "2026-03-11T09:00:00Z", arrival: "2026-03-11T11:30:00Z")
        #expect(!RideMatch.isSameRide(checkin, saved))
        #expect(RideMatch.deduplicated([Journey(legs: [checkin], source: .traewelling)],
                                       against: [Journey(legs: [saved], source: .transitous)]).count == 1)
    }

    @Test func aDifferentTrainOnTheSameDayIsKept() {
        let saved = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                        departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let checkin = leg("RE 1", from: "Hannover Hbf", to: "Bremen Hbf",
                          departure: "2026-03-04T12:00:00Z", arrival: "2026-03-04T13:00:00Z")
        #expect(!RideMatch.isSameRide(checkin, saved))
    }

    /// A ride checked in twice must count once even with saved journeys hidden; before, the
    /// duplicate only collapsed against a saved journey and the map showed the stretch twice.
    @Test func duplicateCheckinsCountOnce() {
        let first = leg("RE 6", from: "Hamburg-Altona", to: "Husum",
                        departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:00:00Z")
        let again = leg("RE6", from: "Hamburg-Altona", to: "Husum",
                        departure: "2026-03-04T09:01:00Z", arrival: "2026-03-04T11:02:00Z")
        let other = leg("RE 6", from: "Husum", to: "Hamburg-Altona",
                        departure: "2026-03-04T15:00:00Z", arrival: "2026-03-04T17:00:00Z")
        let checkins = [first, again, other].map { Journey(legs: [$0], source: .traewelling) }
        #expect(RideMatch.deduplicated(checkins).count == 2)
        #expect(RideMatch.deduplicated(checkins, against: [Journey(legs: [first], source: .transitous)]).count == 1)
    }

    /// A saved journey with a checked-in leg keeps only its other legs, so turning saved journeys
    /// on adds rides to the Träwelling map instead of trading check-ins for a saved copy.
    @Test func checkinWinsOverSavedLeg() {
        let ice = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                      departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let regional = leg("RE 1", from: "Hannover Hbf", to: "Bremen Hbf",
                           departure: "2026-03-04T11:45:00Z", arrival: "2026-03-04T13:00:00Z")
        let checkin = leg("ICE645", from: "Köln Messe/Deutz", to: "Hannover Hbf",
                          departure: "2026-03-04T09:12:00Z", arrival: "2026-03-04T11:34:00Z")
        let result = RideMatch.uncovered([Journey(legs: [ice, regional], source: .transitous)],
                                         by: [Journey(legs: [checkin], source: .traewelling)])
        #expect(result.map { $0.legs.map(\.line?.name) } == [["RE 1"]])

        let both = Journey(legs: [checkin, leg("RE1", from: "Hannover Hbf", to: "Bremen Hbf",
                                               departure: "2026-03-04T11:45:00Z", arrival: "2026-03-04T13:01:00Z")],
                           source: .traewelling)
        #expect(RideMatch.uncovered([Journey(legs: [ice, regional], source: .transitous)], by: [both]).isEmpty)
    }

    /// Saved, but another train taken at that time: the plan isn't drawn next to the real ride.
    @Test func savedPlanNotTakenIsDropped() {
        let saved = leg("ICE 1000", from: "Hamburg Hbf", to: "Berlin Hbf",
                        departure: "2026-03-04T10:00:00Z", arrival: "2026-03-04T11:45:00Z")
        let checkin = leg("RE 8", from: "Hamburg Hbf", to: "Wittenberge",
                          departure: "2026-03-04T10:10:00Z", arrival: "2026-03-04T12:00:00Z")
        #expect(RideMatch.uncovered([Journey(legs: [saved], source: .transitous)],
                                    by: [Journey(legs: [checkin], source: .traewelling)]).isEmpty)
    }

    @Test func connectionAfterCheckinIsKept() {
        let checkin = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                          departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let connection = leg("RE 1", from: "Hannover Hbf", to: "Bremen Hbf",
                             departure: "2026-03-04T11:30:00Z", arrival: "2026-03-04T12:45:00Z")
        #expect(RideMatch.uncovered([Journey(legs: [connection], source: .transitous)],
                                    by: [Journey(legs: [checkin], source: .traewelling)]).count == 1)
    }

    @Test func rideOverMidnightMatches() {
        let saved = leg("ICE 1000", from: "München Hbf", to: "Nürnberg Hbf",
                        departure: "2026-03-04T23:30:00Z", arrival: "2026-03-05T00:40:00Z")
        let checkin = leg("ICE 1000", from: "Ingolstadt Hbf", to: "Nürnberg Hbf",
                          departure: "2026-03-05T00:05:00Z", arrival: "2026-03-05T00:40:00Z")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        #expect(RideMatch.uncovered([Journey(legs: [saved], source: .transitous)],
                                    by: [Journey(legs: [checkin], source: .traewelling)], calendar: utc).isEmpty)
    }

    /// The same train checked in twice across midnight, the later check-in first (as stored):
    /// both the repeat and a saved copy departing after midnight are recognised.
    @Test func repeatedCheckinOverMidnightCountsOnce() {
        let early = leg("ICE 1000", from: "München Hbf", to: "Nürnberg Hbf",
                        departure: "2026-03-04T23:55:00Z", arrival: "2026-03-05T00:30:00Z")
        let late = leg("ICE1000", from: "München Hbf", to: "Nürnberg Hbf",
                       departure: "2026-03-05T00:05:00Z", arrival: "2026-03-05T00:30:00Z")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let checkins = [late, early].map { Journey(legs: [$0], source: .traewelling) }
        #expect(RideMatch.deduplicated(checkins, calendar: utc).count == 1)
        #expect(RideMatch.deduplicated([Journey(legs: [early], source: .traewelling)],
                                       against: [Journey(legs: [late], source: .transitous)],
                                       calendar: utc).isEmpty)
    }

    /// Checked out at Itzehoe and in again on the same train a bit later: two rides, not a repeat.
    @Test func checkinsOnTheSameTrainOneAfterAnotherAreKept() {
        let first = leg("ICE 2074", from: "Berlin Gesundbrunnen", to: "Itzehoe",
                        departure: "2026-10-06T06:09:00Z", arrival: "2026-10-06T09:00:00Z")
        let second = leg("ICE 2074", from: "Itzehoe", to: "Westerland(Sylt)",
                         departure: "2026-10-06T09:02:00Z", arrival: "2026-10-06T11:31:00Z")
        let checkins = [second, first].map { Journey(legs: [$0], source: .traewelling) }
        #expect(RideMatch.deduplicated(checkins).count == 2)
    }

    /// The local copy still has a check-in's first version (to the train's last stop) next to a
    /// later, since cancelled check-in on the same train: one is drawn, but the saved ride is
    /// covered either way.
    @Test func savedRideCoveredByCheckinDroppedAsDuplicate() {
        let saved = leg("ICE 2074", from: "Berlin Gesundbrunnen", to: "Itzehoe",
                        departure: "2026-10-06T06:09:00Z", arrival: "2026-10-06T09:00:00Z")
        let stale = leg("ICE 2074", from: "Berlin Gesundbrunnen", to: "Westerland(Sylt)",
                        departure: "2026-10-06T06:09:00Z", arrival: "2026-10-06T11:31:00Z")
        let later = leg("ICE 2074", from: "Heide (Holst)", to: "Westerland(Sylt)",
                        departure: "2026-10-06T09:16:00Z", arrival: "2026-10-06T11:31:00Z")
        let checkins = [later, stale].map { Journey(legs: [$0], source: .traewelling) }
        #expect(RideMatch.deduplicated(checkins).map { $0.legs[0].origin.name } == ["Heide (Holst)"])
        #expect(RideMatch.uncovered([Journey(legs: [saved], source: .transitous)], by: checkins).isEmpty)
    }

    @Test func sameRideSavedTwiceCountsOnce() {
        let ride = leg("ICE 645", from: "Köln Hbf", to: "Hannover Hbf",
                       departure: "2026-03-04T09:00:00Z", arrival: "2026-03-04T11:30:00Z")
        let saved = [ride, ride].map { Journey(legs: [$0], source: .transitous) }
        #expect(RideMatch.uncovered(saved, by: []).count == 1)
    }
}

@Suite struct TraewellingHistoryTests {
    @Test func statusToJourney() throws {
        let page = try fixture("traewelling-statuses", as: TraewellingClient.StatusPage.self)
        #expect(page.data.count == 2)
        #expect(page.links?.next != nil)
        let status = page.data[0]
        let geometry = [Coordinate(latitude: 50.943, longitude: 6.958), Coordinate(latitude: 52.376, longitude: 9.741)]
        let journey = try #require(status.journey(geometry: geometry))
        let leg = try #require(journey.legs.first)
        #expect(leg.line?.product == .highSpeed)
        #expect(leg.line?.name == "ICE 645")
        #expect(leg.departure.delayMinutes == 4)
        #expect(leg.geometry?.count == 2)
        #expect(leg.source == .traewelling)
        #expect(page.data[1].product == .suburban)
        #expect(status.body == "Mit :ice: unterwegs")
        #expect(status.visibility == .unlisted)
        #expect(status.business == .commute)
        #expect(page.data[1].body == nil)
    }
}

@Suite struct ConnectionCheckTests {
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    func leg(_ line: String, _ from: String, _ to: String, dep: Double, arr: Double, depDelay: Double = 0, arrDelay: Double = 0,
             cancelled: Bool = false, walking: Bool = false) -> Leg {
        Leg(origin: station(from, from), destination: station(to, to),
            departure: TimeInfo(planned: base.addingTimeInterval(dep * 60), actual: base.addingTimeInterval((dep + depDelay) * 60)),
            arrival: TimeInfo(planned: base.addingTimeInterval(arr * 60), actual: base.addingTimeInterval((arr + arrDelay) * 60)),
            departurePlatform: nil, arrivalPlatform: nil, tripId: walking ? nil : line,
            line: walking ? nil : Line(name: line, number: nil, product: .highSpeed, operatorName: nil),
            direction: nil, isWalking: walking, cancelled: cancelled, stopovers: [], remarks: [], source: .bahnDe)
    }

    @Test func onTimeHasNoIssues() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        #expect(journey.connectionIssues().isEmpty)
    }

    /// The same train to Dresden or on to Praha are different journeys: opening the one to Praha
    /// showed the one to Dresden remembered from before, since only the legs' starts counted.
    @Test func journeysToDifferentDestinationsOnTheSameTrainDiffer() {
        let toDresden = Journey(legs: [leg("RJ 171", "Berlin Hbf", "Dresden Hbf", dep: 0, arr: 99)], source: .transitous)
        let toPraha = Journey(legs: [leg("RJ 171", "Berlin Hbf", "Praha hl.n.", dep: 0, arr: 237)], source: .transitous)
        #expect(toDresden.id != toPraha.id)
        #expect(toDresden.id == Journey(legs: [leg("RJ 171", "Berlin Hbf", "Dresden Hbf", dep: 0, arr: 99)], source: .transitous).id)
        #expect(LiveActivityLink.journeyID(from: LiveActivityLink.url(journeyID: toPraha.id)) == toPraha.id)
    }

    @Test func delayBreaksTransfer() {
        let journey = Journey(legs: [
            leg("ICE 1", "A", "B", dep: 0, arr: 60, arrDelay: 12),
            leg("", "B", "B", dep: 60, arr: 63, walking: true),
            leg("ICE 2", "B", "C", dep: 70, arr: 120),
        ], source: .bahnDe)
        let issues = journey.connectionIssues()
        #expect(issues.count == 1)
        guard case .transferMissed(let at, _, _, let buffer) = issues[0] else { Issue.record("wrong issue"); return }
        #expect(at == "B")
        #expect(buffer == -2)
        #expect(issues[0].isBlocking)
    }

    @Test func issuesUseDisplayNames() {
        let hbf = "S+U Berlin Hauptbahnhof"
        let journey = Journey(legs: [leg("RE 3", "A", hbf, dep: 0, arr: 60, arrDelay: 15), leg("ICE 2", hbf, "C", dep: 70, arr: 120)],
                              source: .bahnDe)
        #expect(journey.connectionIssues().first?.title == "Umstieg in Berlin Hbf klappt nicht mehr")
    }

    /// The Alternative sheet showed "Problemstelle nicht gefunden" when the S-Bahn's raw station name
    /// ("S+U Gesundbrunnen Bhf (Berlin)") differed from the issue's display name "Berlin Gesundbrunnen".
    @Test func issueFindsItsLegDespiteRawStationNames() {
        let ice = leg("ICE 1002", "München Hbf", "Berlin Gesundbrunnen", dep: 0, arr: 270, arrDelay: 18)
        let s2 = leg("S 2", "S+U Gesundbrunnen Bhf (Berlin)", "Bernau", dep: 284, arr: 320)
        let journey = Journey(legs: [ice, leg("", "Berlin Gesundbrunnen", "S+U Gesundbrunnen Bhf (Berlin)", dep: 270, arr: 272, walking: true), s2],
                              source: .bahnDe)
        let issue = journey.connectionIssues().first
        #expect(issue?.title == "Umstieg in Berlin Gesundbrunnen klappt nicht mehr")
        #expect(issue.flatMap(journey.leg(for:)) == ice)

        let cancelled = leg("RE 3", "S+U Berlin Hauptbahnhof", "Stralsund", dep: 0, arr: 60, cancelled: true)
        let withCancellation = Journey(legs: [cancelled], source: .bahnDe)
        #expect(withCancellation.connectionIssues().first.flatMap(withCancellation.leg(for:)) == cancelled)
    }

    @Test func tightButPossible() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60, arrDelay: 6), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        #expect(journey.connectionIssues().first?.isBlocking == false)
    }

    @Test func cancellation() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60, cancelled: true)], source: .bahnDe)
        #expect(journey.connectionIssues().first?.title == "ICE 1 fällt aus")
    }

    @Test func walkingTimeDoesNotShrinkTheTransferBuffer() {
        // A 3 min walk between platforms used to be subtracted from the buffer; it no longer is.
        let journey = Journey(legs: [
            leg("ICE 1", "A", "B", dep: 0, arr: 60),
            leg("", "B", "B", dep: 60, arr: 63, walking: true),
            leg("ICE 2", "B", "C", dep: 65, arr: 120),
        ], source: .bahnDe)
        #expect(journey.connectionIssues().isEmpty)
    }

    @Test func oneMinuteRealtimeBufferIsStillPossible() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60, arrDelay: 9), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        #expect(journey.connectionIssues().allSatisfy { !$0.isBlocking })
    }

    @Test func zeroMinuteRealtimeBufferIsImpossible() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60, arrDelay: 10), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        guard case .transferMissed(_, _, _, let buffer) = journey.connectionIssues().first else { Issue.record("wrong issue"); return }
        #expect(buffer == 0)
    }

    /// A search result looked fine when found; the live data loaded afterwards shows ICE 1 now 15
    /// minutes late, so the 10-minute transfer to ICE 2 no longer works.
    @Test func refreshingEndsFindsAMissedTransfer() async {
        func stop(_ name: String, _ minute: Double, delay: Double) -> Stopover {
            let time = TimeInfo(planned: base.addingTimeInterval(minute * 60), actual: base.addingTimeInterval((minute + delay) * 60))
            return Stopover(station: station(name, name), arrival: time, departure: time,
                            arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let mock = MockProvider(source: .bahnDe)
        mock.trips["ICE 1"] = Trip(id: "ICE 1", line: nil, direction: nil,
                                   stopovers: [stop("A", 0, delay: 15), stop("B", 60, delay: 15)],
                                   cancelled: false, remarks: [], source: .bahnDe)
        let found = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        #expect(found.connectionIssues().isEmpty)
        let refresher = JourneyRefresher(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil))

        let live = await refresher.refreshEnds(found, now: base)

        #expect(live.id == found.id)
        #expect(live.legs[0].arrival.actual == base.addingTimeInterval(75 * 60))
        #expect(live.connectionIssues().first?.title == "Umstieg in B klappt nicht mehr")
        #expect(live.connectionIssues().first?.isBlocking == true)

        // Meanwhile the results got ICE 2's platform from DB; the live version keeps it.
        var filled = found
        filled.legs[1].departurePlatform = PlatformInfo(planned: "7", actual: nil)
        #expect(JourneyRefresher.keepingPlatforms(of: filled, in: live).legs[1].departurePlatform?.best == "7")
    }

    @Test func onlyResultsStartingSoonAndNotOverAreCheckedLive() {
        let journey = Journey(legs: [leg("ICE 1", "A", "B", dep: 0, arr: 60), leg("ICE 2", "B", "C", dep: 70, arr: 120)], source: .bahnDe)
        #expect(JourneyRefresher.isWorthLiveCheck(journey, now: base.addingTimeInterval(-11 * 3600)))
        #expect(JourneyRefresher.isWorthLiveCheck(journey, now: base.addingTimeInterval(90 * 60)))
        #expect(!JourneyRefresher.isWorthLiveCheck(journey, now: base.addingTimeInterval(-13 * 3600)))
        #expect(!JourneyRefresher.isWorthLiveCheck(journey, now: base.addingTimeInterval(121 * 60)))
    }

    @Test func refreshOnRingLinePicksTheVisitAtTheSavedTime() {
        // S41 passes Gesundbrunnen and Wedding every hour on the same trip; the saved 9:41 ride must
        // not be moved to the trip's first 6:41 pass when refreshed.
        func stop(_ name: String, _ minute: Double) -> Stopover {
            let time = TimeInfo(planned: base.addingTimeInterval(minute * 60), actual: base.addingTimeInterval((minute + 2) * 60))
            return Stopover(station: station(name, name), arrival: time, departure: time,
                            arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let laps = [0.0, 60, 120, 180, 240]
        let trip = Trip(id: "S41", line: nil, direction: nil,
                        stopovers: laps.flatMap { [stop("Gesundbrunnen", $0), stop("Wedding", $0 + 2)] },
                        cancelled: false, remarks: [], source: .bahnDe)
        let saved = leg("S41", "Gesundbrunnen", "Wedding", dep: 180, arr: 182)
        let refreshed = JourneyRefresher.apply(trip, to: saved)
        #expect(refreshed.departure.planned == saved.departure.planned)
        #expect(refreshed.arrival.planned == saved.arrival.planned)
        #expect(refreshed.departure.actual == base.addingTimeInterval(182 * 60))

        let fromTripView = trip.leg(fromIndex: 6, toIndex: 7)
        #expect(fromTripView?.departure.planned == saved.departure.planned)
        #expect(fromTripView?.arrival.planned == saved.arrival.planned)
    }

    /// Issue #68: a Berlin–Amsterdam ICE's journey leg names only where the German feed stops
    /// modelling it ("Hengelo"); the trip runs through to Amsterdam, and the refresh adopts that.
    @Test func refreshTakesTheDirectionOfTheWholeTrip() {
        func stop(_ name: String, _ minute: Double) -> Stopover {
            let time = TimeInfo(planned: base.addingTimeInterval(minute * 60), actual: nil)
            return Stopover(station: station(name, name), arrival: time, departure: time,
                            arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let trip = Trip(id: "ICE 144", line: nil, direction: "Amsterdam Centraal",
                        stopovers: [stop("Berlin", 0), stop("Osnabrück", 180), stop("Hengelo", 240), stop("Amsterdam Centraal", 360)],
                        cancelled: false, remarks: [], source: .bahnDe)
        var saved = leg("ICE 144", "Berlin", "Osnabrück", dep: 0, arr: 180)
        saved.direction = "Hengelo"
        #expect(JourneyRefresher.apply(trip, to: saved).direction == "Amsterdam Centraal")

        // A trip cut short at the border doesn't reach a leg merged across it: keep the leg's direction.
        let cutShort = Trip(id: "ICE 144", line: nil, direction: "Hengelo",
                            stopovers: [stop("Berlin", 0), stop("Hengelo", 240)], cancelled: false, remarks: [], source: .bahnDe)
        var merged = leg("ICE 144", "Berlin", "Amsterdam Centraal", dep: 0, arr: 360)
        merged.direction = "Amsterdam Centraal"
        #expect(JourneyRefresher.apply(cutShort, to: merged).direction == "Amsterdam Centraal")

        // Nor does DB's trip of the EC 47, which its feed ends at Rzepin: the search found Warszawa.
        let rzepin = Station(id: "de-DELFI_pl:unknown:EVANR-5100082", name: "Rzepin", coordinate: nil, evaNumber: nil, source: .transitous)
        let ec47 = Trip(id: "20261027_11:44_de-DELFI_1", line: Line(name: "IC 47", number: "47", product: .longDistance, operatorName: nil),
                        direction: "Rzepin",
                        stopovers: [stop("Berlin", 0), stop("Osnabrück", 180),
                                    Stopover(station: rzepin, arrival: TimeInfo(planned: base.addingTimeInterval(200 * 60), actual: nil),
                                             departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)],
                        cancelled: false, remarks: [], source: .transitous)
        var searched = leg("ICE 144", "Berlin", "Osnabrück", dep: 0, arr: 180)
        searched.direction = "Warszawa Wschodnia"
        #expect(JourneyRefresher.apply(ec47, to: searched).direction == "Warszawa Wschodnia")
    }
}

// MARK: - Train route planning

/// Mock that answers boards and journey queries per station pair, so chained planning can be tested.
final class RoutingMockProvider: TransitProvider, @unchecked Sendable {
    let source: DataSource = .bahnDe
    /// Departure boards keyed by station name.
    var boards: [String: [BoardEntry]] = [:]
    var trips: [String: Trip] = [:]
    /// Journeys keyed by "<from> -> <to>"; the planner filters them by time itself.
    var routes: [String: [Journey]] = [:]
    /// Stations whose next board request fails (once each).
    var failingBoards: Set<String> = []
    private(set) var journeyQueries: [String] = []
    private let lock = NSLock()

    func searchStations(_ query: String) async throws -> [Station] { [] }

    func journeys(_ query: JourneyQuery) async throws -> JourneyPage {
        let key = "\(query.from.name) -> \(query.to.name)"
        lock.withLock { journeyQueries.append(key) }
        return JourneyPage(journeys: routes[key] ?? [], earlierCursor: nil, laterCursor: nil, source: source)
    }

    func board(_ kind: BoardKind, at station: Station, date: Date, duration: Int, products: Set<Product>) async throws -> [BoardEntry] {
        let fails = lock.withLock { failingBoards.remove(station.name) != nil }
        if fails { throw TransitError.notFound(station.name) }
        return (boards[station.name] ?? []).filter {
            $0.time.best >= date && $0.time.best <= date.addingTimeInterval(TimeInterval(duration * 60))
        }
    }

    func trip(id: String) async throws -> Trip {
        guard let trip = trips[id] else { throw TransitError.notFound(id) }
        return trip
    }
}

/// Expert option "Nur Ein-/Ausstieg ignorieren": a train you may not board at the origin that ends
/// short of the destination, continued from where it stops (ICE 204 Harburg → Hamburg Hbf, RJ 177 on).
@Suite struct RestrictedTrainContinuationTests {
    let harburg = station("8000147", "Hamburg-Harburg", 53.456, 9.992)
    let hbf = station("8002549", "Hamburg Hbf", 53.553, 10.007)
    let altona = station("8002553", "Hamburg-Altona", 53.552, 9.935)
    let berlin = station("8011160", "Berlin Hbf", 52.525, 13.369)
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    func time(_ minutes: Double) -> TimeInfo { TimeInfo(planned: base.addingTimeInterval(minutes * 60), actual: nil) }

    func trip(_ id: String, _ name: String, _ stops: [Stopover]) -> Trip {
        Trip(id: id, line: Line(name: name, number: String(name.split(separator: " ").last!), product: .highSpeed,
                                operatorName: nil),
             direction: stops.last?.station.name, stopovers: stops, cancelled: false, remarks: [], source: .bahnDe)
    }

    @Test func ridesRestrictedTrainAndContinues() async throws {
        let ice204 = trip("ice204", "ICE 204", [
            Stopover(station: harburg, arrival: time(-2), departure: time(0), arrivalPlatform: nil, departurePlatform: nil,
                     cancelled: false, access: .exitOnly),
            Stopover(station: hbf, arrival: time(11), departure: time(14), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: altona, arrival: time(22), departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ])
        let rj177 = trip("rj177", "RJ 177", [
            Stopover(station: hbf, arrival: nil, departure: time(28), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: berlin, arrival: time(139), departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ])
        let slower = trip("ice801", "ICE 801", [
            Stopover(station: hbf, arrival: nil, departure: time(47), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: berlin, arrival: time(167), departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ])
        let mock = RoutingMockProvider()
        mock.trips["ice204"] = ice204
        mock.routes["\(hbf.name) -> \(berlin.name)"] = [Journey(legs: [slower.leg(from: hbf, to: berlin)!], source: .bahnDe),
                                                         Journey(legs: [rj177.leg(from: hbf, to: berlin)!], source: .bahnDe)]
        let entry = BoardEntry(kind: .departures, tripId: "ice204", station: harburg, line: ice204.line!, otherEnd: altona.name,
                               time: time(0), platform: PlatformInfo(planned: "2", actual: nil), cancelled: false,
                               terminatesOrOriginatesHere: false, remarks: [], access: .exitOnly, source: .bahnDe)
        let calls = StationCalls(departuresAtOrigin: [entry], departuresAtDestination: [], arrivalsAtDestination: [])
        let picker = TrainPicker(provider: CombinedProvider(primary: mock, bahnDe: nil, bahnExpert: nil, vagonweb: nil, trainPositions: nil))

        let journeys = await picker.journeysContinuingFromRestrictedTrains(
            JourneyQuery(from: harburg, to: berlin, date: base), calls: calls, end: base.addingTimeInterval(3600), maxAlightStops: 1)
        let best = try #require(journeys.first)
        #expect(journeys.count == 1)
        #expect(best.transitLegs.map { $0.line?.name } == ["ICE 204", "RJ 177"])
        #expect(best.transitLegs.first?.breaksBoardingRules == true)
        #expect(best.arrival?.planned == time(139).planned)
    }
}

@Suite struct TrainRoutePlannerTests {
    let koeln = station("8000207", "Köln Hbf", 50.943, 6.958)
    let duesseldorf = station("8000085", "Düsseldorf Hbf", 51.219, 6.794)
    let hamm = station("8000149", "Hamm (Westf)", 51.678, 7.808)
    let hannover = station("8000152", "Hannover Hbf", 52.377, 9.741)
    let berlin = station("8011160", "Berlin Hbf", 52.525, 13.369)
    let base = Date(timeIntervalSince1970: 1_800_000_000)

    func time(_ minutes: Double) -> TimeInfo { TimeInfo(planned: base.addingTimeInterval(minutes * 60), actual: nil) }

    func stop(_ s: Station, arr: Double?, dep: Double?) -> Stopover {
        Stopover(station: s, arrival: arr.map(time), departure: dep.map(time),
                 arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
    }

    func trip(_ id: String, _ name: String, _ stops: [Stopover]) -> Trip {
        Trip(id: id, line: Line(name: name, number: String(name.split(separator: " ").last!), product: .highSpeed,
                                operatorName: "DB Fernverkehr AG"),
             direction: stops.last?.station.name, stopovers: stops, cancelled: false, remarks: [], source: .bahnDe)
    }

    func entry(_ trip: Trip, at station: Station, minutes: Double) -> BoardEntry {
        BoardEntry(kind: .departures, tripId: trip.id, station: station, line: trip.line!,
                   otherEnd: trip.stopovers.last?.station.name, time: time(minutes),
                   platform: PlatformInfo(planned: nil, actual: nil), cancelled: false,
                   terminatesOrOriginatesHere: false, remarks: [], source: .bahnDe)
    }

    func journey(_ name: String, _ from: Station, _ to: Station, dep: Double, arr: Double) -> Journey {
        let ride = trip("t-\(name)-\(dep)", name, [stop(from, arr: nil, dep: dep), stop(to, arr: arr, dep: nil)])
        return Journey(legs: [ride.leg(from: from, to: to)!], source: .bahnDe)
    }

    func makeProvider() -> RoutingMockProvider { RoutingMockProvider() }

    func planner(_ mock: RoutingMockProvider) -> TrainRoutePlanner {
        TrainRoutePlanner(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil))
    }

    /// Exit named: the ride ends there and the fastest onward connection is appended.
    @Test func continuesFromNamedExitStation() async throws {
        let mock = makeProvider()
        let ice = trip("ice423", "ICE 423", [
            stop(koeln, arr: nil, dep: 10), stop(hamm, arr: 70, dep: 72), stop(hannover, arr: 130, dep: nil),
        ])
        mock.trips[ice.id] = ice
        mock.boards[koeln.name] = [entry(ice, at: koeln, minutes: 10)]
        mock.routes["Hamm (Westf) -> Berlin Hbf"] = [
            journey("ICE 500", hamm, berlin, dep: 80, arr: 260),
            journey("IC 140", hamm, berlin, dep: 75, arr: 300),
        ]

        let requirement = TrainRequirement(trainName: "423", boarding: koeln, exit: hamm)
        let plan = try await planner(mock).plan([requirement], from: koeln, to: berlin, date: base)
        let best = try #require(plan.best)
        #expect(best.transitLegs.map { $0.line?.name } == ["ICE 423", "ICE 500"])
        #expect(best.legs.first?.origin.isSamePlace(as: koeln) == true)
        #expect(best.legs.last?.destination.isSamePlace(as: berlin) == true)
        #expect(plan.resolvedNames[requirement.id] == "ICE 423")
    }

    /// No exit named: every stop after boarding is tried and the fastest way on wins.
    @Test func picksFastestAlightingStopWhenNoneGiven() async throws {
        let mock = makeProvider()
        let ice = trip("ice423", "ICE 423", [
            stop(koeln, arr: nil, dep: 10), stop(duesseldorf, arr: 30, dep: 32),
            stop(hamm, arr: 70, dep: 72), stop(hannover, arr: 130, dep: nil),
        ])
        mock.trips[ice.id] = ice
        mock.boards[koeln.name] = [entry(ice, at: koeln, minutes: 10)]
        // Staying on until Hannover is slowest; Hamm has the sprinter.
        mock.routes["Düsseldorf Hbf -> Berlin Hbf"] = [journey("IC 2", duesseldorf, berlin, dep: 40, arr: 330)]
        mock.routes["Hamm (Westf) -> Berlin Hbf"] = [journey("ICE 500", hamm, berlin, dep: 80, arr: 250)]
        mock.routes["Hannover Hbf -> Berlin Hbf"] = [journey("ICE 700", hannover, berlin, dep: 140, arr: 280)]

        let plan = try await planner(mock).plan(
            [TrainRequirement(trainName: "ICE 423", boarding: koeln)], from: koeln, to: berlin, date: base)
        let best = try #require(plan.best)
        #expect(best.transitLegs.map { $0.line?.name } == ["ICE 423", "ICE 500"])
        #expect(best.transitLegs.first?.destination.isSamePlace(as: hamm) == true)
        #expect(best.arrival?.best == base.addingTimeInterval(250 * 60))
        // All three onward options were compared.
        #expect(plan.journeys.count > 1)
    }

    /// Riding through to the destination wins when nothing faster branches off.
    @Test func staysOnBoardWhenTrainReachesDestination() async throws {
        let mock = makeProvider()
        let ice = trip("ice423", "ICE 423", [
            stop(koeln, arr: nil, dep: 10), stop(hamm, arr: 70, dep: 72), stop(berlin, arr: 250, dep: nil),
        ])
        mock.trips[ice.id] = ice
        mock.boards[koeln.name] = [entry(ice, at: koeln, minutes: 10)]
        mock.routes["Hamm (Westf) -> Berlin Hbf"] = [journey("IC 140", hamm, berlin, dep: 80, arr: 330)]

        let plan = try await planner(mock).plan(
            [TrainRequirement(trainName: "ICE 423", boarding: koeln)], from: koeln, to: berlin, date: base)
        #expect(plan.best?.transitLegs.map { $0.line?.name } == ["ICE 423"])
    }

    /// A second requirement is added to the first one, not replacing it.
    @Test func chainsTwoRequirements() async throws {
        let mock = makeProvider()
        let first = trip("ice423", "ICE 423", [stop(koeln, arr: nil, dep: 10), stop(hamm, arr: 70, dep: nil)])
        let second = trip("ice500", "ICE 500", [stop(hannover, arr: nil, dep: 150), stop(berlin, arr: 270, dep: nil)])
        mock.trips[first.id] = first
        mock.trips[second.id] = second
        mock.boards[koeln.name] = [entry(first, at: koeln, minutes: 10)]
        mock.boards[hannover.name] = [entry(second, at: hannover, minutes: 150)]
        mock.routes["Hamm (Westf) -> Hannover Hbf"] = [journey("RE 1", hamm, hannover, dep: 80, arr: 140)]

        let plan = try await planner(mock).plan([
            TrainRequirement(trainName: "ICE 423", boarding: koeln, exit: hamm),
            TrainRequirement(trainName: "ICE 500", boarding: hannover, exit: berlin),
        ], from: koeln, to: berlin, date: base)
        let best = try #require(plan.best)
        #expect(best.transitLegs.map { $0.line?.name } == ["ICE 423", "RE 1", "ICE 500"])
        #expect(best.arrival?.best == base.addingTimeInterval(270 * 60))
    }

    /// The traveller has to get to the boarding station first – that feeder is part of the route.
    @Test func addsFeederToBoardingStation() async throws {
        let mock = makeProvider()
        let ice = trip("ice423", "ICE 423", [stop(hamm, arr: nil, dep: 90), stop(berlin, arr: 260, dep: nil)])
        mock.trips[ice.id] = ice
        mock.boards[hamm.name] = [entry(ice, at: hamm, minutes: 90)]
        mock.routes["Köln Hbf -> Hamm (Westf)"] = [
            journey("RE 1", koeln, hamm, dep: 5, arr: 60),
            journey("RE 3", koeln, hamm, dep: 30, arr: 85),
        ]

        let plan = try await planner(mock).plan(
            [TrainRequirement(trainName: "ICE 423", boarding: hamm)], from: koeln, to: berlin, date: base)
        let best = try #require(plan.best)
        // Both feeders make it – the later one is the more comfortable choice.
        #expect(best.transitLegs.map { $0.line?.name } == ["RE 3", "ICE 423"])
    }

    @Test func reportsUnknownTrain() async throws {
        let mock = makeProvider()
        mock.boards[koeln.name] = []
        await #expect(throws: TransitError.self) {
            try await planner(mock).plan([TrainRequirement(trainName: "ICE 999", boarding: koeln)],
                                         from: koeln, to: berlin, date: base)
        }
    }

    /// The board's own feed brands the train differently from how the user typed it (an ÖBB "RJ" that
    /// DB's own feed would call "ICE", per `TransitousProvider`'s own doc comments on this) – direct
    /// name matching finds nothing, so the DB Timetables API's real category/number/time is used to
    /// find it anyway, purely by which board entry departs closest to that confirmed time.
    @Test func rescuesTrainReportedUnderADifferentBrandViaTimetables() async throws {
        let mock = makeProvider()
        let rj = trip("rj423", "RJ 423", [stop(koeln, arr: nil, dep: 10), stop(berlin, arr: 240, dep: nil)])
        mock.trips[rj.id] = rj
        mock.boards[koeln.name] = [entry(rj, at: koeln, minutes: 10)]

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimetablesPlanProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))
        let planner = TrainRoutePlanner(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil), timetables: timetables)

        let plan = try await planner.plan([TrainRequirement(trainName: "ICE 423", boarding: koeln)],
                                          from: koeln, to: berlin, date: base)

        #expect(plan.best?.transitLegs.map(\.tripId) == ["rj423"])
        #expect(plan.resolvedNames.values.first == "RJ 423")
    }

    /// Without any Timetables client configured, an unmatched name still just fails to find the
    /// train – no crash, no silent misbehavior.
    @Test func skipsRescueWithoutTimetablesConfigured() async throws {
        let mock = makeProvider()
        let rj = trip("rj423", "RJ 423", [stop(koeln, arr: nil, dep: 10), stop(berlin, arr: 240, dep: nil)])
        mock.trips[rj.id] = rj
        mock.boards[koeln.name] = [entry(rj, at: koeln, minutes: 10)]

        await #expect(throws: TransitError.self) {
            try await planner(mock).plan([TrainRequirement(trainName: "ICE 423", boarding: koeln)],
                                         from: koeln, to: berlin, date: base)
        }
    }

    @Test func parsesCategoryAndNumberFromFreeText() {
        let iceMatch = TrainRoutePlanner.parseCategoryAndNumber("ICE 423")
        #expect(iceMatch?.category == "ICE")
        #expect(iceMatch?.number == "423")
        let numberOnly = TrainRoutePlanner.parseCategoryAndNumber("423")
        #expect(numberOnly?.category == nil)
        #expect(numberOnly?.number == "423")
        #expect(TrainRoutePlanner.parseCategoryAndNumber("ICE") == nil)
        let bracketed = TrainRoutePlanner.parseCategoryAndNumber("RE3 (3346)")
        #expect(bracketed?.category == "RE")
        #expect(bracketed?.number == "3346")
    }

    func regional(_ id: String, line: String, run: String, _ stops: [Stopover]) -> Trip {
        Trip(id: id, line: Line(name: line, number: String(line.split(separator: " ").last!), product: .regionalExpress,
                                operatorName: nil, tripNumber: run),
             direction: stops.last?.station.name, stopovers: stops, cancelled: false, remarks: [], source: .bahnDe)
    }

    /// #225: a regional train goes by its run number ("3300") as well as its line ("RE 3").
    @Test func matchesRunNumbersOfRegionalTrains() {
        let re3 = Line(name: "RE 3", number: "3", product: .regionalExpress, operatorName: nil, tripNumber: "3300")
        for typed in ["3300", "RE 3300", "re3300", "RE 3 (3300)", "RE3 (3300)", "RE 3", "RE3", "3"] {
            #expect(TrainNameQuery(typed).matches(re3), "\(typed)")
        }
        for typed in ["3346", "RE3 (3346)", "ICE 3300", "RE 33", "RB 3300"] {
            #expect(!TrainNameQuery(typed).matches(re3), "\(typed)")
        }
        let ice = Line(name: "ICE 91", number: "91", product: .highSpeed, operatorName: nil)
        #expect(TrainNameQuery("ICE 91").matches(ice))
        #expect(TrainNameQuery("091").matches(ice))
        // While typing, the beginning counts too, but less than a full match.
        #expect(TrainNameQuery("ICE 9").score(ice) == 1)
        #expect(TrainNameQuery("ICE 91").score(ice) == 2)
        // A bare number lists a regional train only by its whole run number, not its line or a part.
        #expect(TrainNameQuery("33").score(re3) == nil)
        #expect(TrainNameQuery("3").score(re3) == nil)
        #expect(TrainNameQuery("3300").score(re3) == 2)
        #expect(TrainNameQuery("RE3").score(re3) == 2)
        #expect(TrainNameQuery("RE 33").score(re3) == 1)
        #expect(TrainNameQuery("RE").score(re3) == 1)
        let s9 = Line(name: "S9", number: "9", product: .suburban, operatorName: nil, tripNumber: "91234")
        #expect(TrainNameQuery("91").score(s9) == nil)
        #expect(TrainNameQuery("9").score(s9) == nil)
        #expect(TrainNameQuery("S9").score(s9) == 2)
        #expect(TrainNameQuery("S").score(s9) == 1)
        #expect(TrainNameQuery("91234").score(s9) == 2)
        // Without a run number the line's number is no run number.
        let s9WithoutRun = Line(name: "S 9", number: "9", product: .suburban, operatorName: nil)
        #expect(TrainNameQuery("9").score(s9WithoutRun) == nil)
        #expect(TrainNameQuery("S 9").score(s9WithoutRun) == 2)
        #expect(TrainNameQuery("IC 9").score(ice) == 1)
        #expect(TrainNameQuery("RB 9").score(ice) == nil)
    }

    @Test func ridesRegionalTrainTypedByRunNumber() async throws {
        let mock = makeProvider()
        let re = regional("re3300", line: "RE 3", run: "3300", [stop(koeln, arr: nil, dep: 10), stop(hamm, arr: 90, dep: nil)])
        let other = regional("re3302", line: "RE 3", run: "3302", [stop(koeln, arr: nil, dep: 5), stop(hamm, arr: 85, dep: nil)])
        mock.trips[re.id] = re
        mock.trips[other.id] = other
        mock.boards[koeln.name] = [entry(other, at: koeln, minutes: 5), entry(re, at: koeln, minutes: 10)]

        for typed in ["3300", "RE 3 (3300)"] {
            let plan = try await planner(mock).plan([TrainRequirement(trainName: typed, boarding: koeln, exit: hamm)],
                                                    from: koeln, to: hamm, date: base)
            #expect(plan.best?.transitLegs.map(\.tripId) == ["re3300"], "\(typed)")
        }
    }

    /// A run picked from the list is ridden as it is, without asking the boarding station's board.
    @Test func ridesPickedRunWithoutBoard() async throws {
        let mock = makeProvider()
        let re = regional("re3346", line: "RE 3", run: "3346", [stop(hamm, arr: nil, dep: 100), stop(berlin, arr: 300, dep: nil)])
        let ice = trip("ice91", "ICE 91", [stop(koeln, arr: nil, dep: 10), stop(hamm, arr: 70, dep: 72), stop(hannover, arr: 130, dep: nil)])
        mock.trips[re.id] = re
        mock.trips[ice.id] = ice
        let plan = try await planner(mock).plan([
            TrainRequirement(trainName: "ICE 91", boarding: koeln, tripId: ice.id, tripSource: .bahnDe),
            TrainRequirement(trainName: "RE3 (3346)", boarding: hamm, exit: berlin, tripId: re.id, tripSource: .bahnDe),
        ], from: koeln, to: berlin, date: base)
        let best = try #require(plan.best)
        #expect(best.transitLegs.map(\.tripId) == ["ice91", "re3346"])
        #expect(best.transitLegs.first?.destination.isSamePlace(as: hamm) == true)
    }

    @Test func reportsPickedRunThatLeftAlready() async throws {
        let mock = makeProvider()
        let ice = trip("ice91", "ICE 91", [stop(hamm, arr: nil, dep: 30), stop(berlin, arr: 200, dep: nil)])
        mock.trips[ice.id] = ice
        mock.routes["Köln Hbf -> Hamm (Westf)"] = [journey("RE 1", koeln, hamm, dep: 5, arr: 60)]
        await #expect(throws: TransitError.self) {
            try await planner(mock).plan([TrainRequirement(trainName: "ICE 91", boarding: hamm, tripId: ice.id)],
                                         from: koeln, to: berlin, date: base)
        }
    }

    /// The list of trains while typing: the one going to the destination first, then the one getting
    /// closest, and a train only found by its run number too.
    @Test func ranksCandidatesByRoute() async throws {
        let mock = makeProvider()
        let toBerlin = trip("ice500", "ICE 500", [stop(koeln, arr: nil, dep: 40), stop(hannover, arr: 160, dep: 162), stop(berlin, arr: 260, dep: nil)])
        let toHannover = trip("ice501", "ICE 501", [stop(koeln, arr: nil, dep: 20), stop(hannover, arr: 140, dep: nil)])
        let toDuesseldorf = trip("ice502", "ICE 502", [stop(koeln, arr: nil, dep: 10), stop(duesseldorf, arr: 30, dep: nil)])
        let re = regional("re3300", line: "RE 3", run: "3300", [stop(koeln, arr: nil, dep: 15), stop(hamm, arr: 90, dep: nil)])
        for t in [toBerlin, toHannover, toDuesseldorf, re] { mock.trips[t.id] = t }
        mock.boards[koeln.name] = [entry(toDuesseldorf, at: koeln, minutes: 10), entry(re, at: koeln, minutes: 15),
                                   entry(toHannover, at: koeln, minutes: 20), entry(toBerlin, at: koeln, minutes: 40)]
        // No bahn.expert: only the boards are asked, never the network.
        let finder = TrainCandidateFinder(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil, bahnExpert: nil))

        let found = await finder.routeCandidates(for: "ICE 50", stations: [koeln], target: berlin, date: base)
        #expect(found.map(\.trip.id) == ["ice500", "ice501", "ice502"])
        #expect(found.first?.exit?.station.isSamePlace(as: berlin) == true)
        #expect(found.first?.boarding?.station.isSamePlace(as: koeln) == true)

        // A full match beats the ones only starting with what was typed.
        let exact = await finder.routeCandidates(for: "ICE 502", stations: [koeln], target: berlin, date: base)
        #expect(exact.map(\.trip.id) == ["ice502"])

        let byRun = await finder.routeCandidates(for: "3300", stations: [koeln], target: berlin, date: base)
        #expect(byRun.map(\.trip.id) == ["re3300"])
    }

    func numbered(_ number: Int, _ category: String, from origin: String, to destination: String,
                  originEVA: String = "8000001", destinationEVA: String = "8000002") -> TrainSearchResult {
        TrainSearchResult(journeyId: "j\(number)\(origin)", category: category, number: number, line: nil,
                          product: .highSpeed, origin: origin, destination: destination,
                          originEVA: originEVA, destinationEVA: destinationEVA)
    }

    /// A run found by number is matched to the route by its stops: boarded at the first route station
    /// it leaves from, and whether it goes on to the destination.
    @Test func fitsNumberedRunToTheRoute() {
        let stops = [
            TrainSearchStop(evaNumber: "8002549", name: "Hamburg Hbf", plannedDeparture: base),
            TrainSearchStop(evaNumber: koeln.evaNumber!, name: "Köln Hbf", plannedDeparture: base.addingTimeInterval(4 * 3600)),
            TrainSearchStop(evaNumber: "8000096", name: "Bonn Hbf", plannedDeparture: base.addingTimeInterval(5 * 3600)),
            TrainSearchStop(evaNumber: "8100002", name: "Wien Hbf", plannedDeparture: nil),
        ]
        let bonn = station("8000096", "Bonn Hbf", 50.732, 7.097)
        let fit = TrainCandidateFinder.fit(stops: stops, stations: [hamm, koeln], target: bonn, countries: ["DE"])
        #expect(fit.boarding?.isSamePlace(as: koeln) == true)
        #expect(fit.departure == base.addingTimeInterval(4 * 3600))
        #expect(fit.reachesTarget)
        #expect(fit.inCountries)

        let away = TrainCandidateFinder.fit(stops: stops, stations: [hamm], target: berlin, countries: ["CH"])
        #expect(away.boarding == nil)
        #expect(!away.reachesTarget)
        #expect(!away.inCountries)
    }

    /// The countries from Settings → Zugschnellsuche: a run ending there shows at once, a regional
    /// train elsewhere never, a long-distance train elsewhere once its stops show it passes through.
    @Test func filtersNumberedRunsByCountry() {
        let german = numbered(91, "ICE", from: "Hamburg-Altona", to: "Wien Hbf", originEVA: "8002553", destinationEVA: "8103000")
        var swiss = numbered(91, "IR", from: "Basel SBB", to: "Zürich HB", originEVA: "8500010", destinationEVA: "8503000")
        swiss.product = .regional
        let through = numbered(91, "EC", from: "Salzburg Hbf", to: "Innsbruck Hbf", originEVA: "8100002", destinationEVA: "8100108")
        #expect(TrainCandidateFinder.countryStatus(german, countries: ["DE"]) == true)
        #expect(TrainCandidateFinder.countryStatus(swiss, countries: ["DE"]) == false)
        #expect(TrainCandidateFinder.countryStatus(through, countries: ["DE"]) == nil)
        #expect(TrainCandidateFinder.countryStatus(swiss, countries: []) == true)
    }

    @Test func ranksNumberedRunsByRoute() {
        let a = NumberedTrain(result: numbered(91, "ICE", from: "A", to: "B"),
                              fit: RouteFit(boarding: nil, departure: nil, reachesTarget: false, inCountries: true))
        let b = NumberedTrain(result: numbered(91, "RE", from: "C", to: "D"),
                              fit: RouteFit(boarding: koeln, departure: base, reachesTarget: false, inCountries: true))
        let c = NumberedTrain(result: numbered(91, "IC", from: "E", to: "F"),
                              fit: RouteFit(boarding: koeln, departure: base.addingTimeInterval(3600), reachesTarget: true, inCountries: true))
        let unknown = NumberedTrain(result: numbered(91, "S", from: "G", to: "H"))
        let ranked = TrainCandidateFinder.ranked([unknown, a, b, c], date: base)
        #expect(ranked.map(\.result.category) == ["IC", "RE", "S", "ICE"])
    }

    /// With a number typed, the boards only add trains that aren't runs of it (those come from the list).
    @Test func boardExtrasLeaveOutTheNumberedRuns() {
        let ice = trip("ice91", "ICE 91", [stop(koeln, arr: nil, dep: 10), stop(berlin, arr: 250, dep: nil)])
        let other = trip("ice910", "ICE 910", [stop(koeln, arr: nil, dep: 20), stop(berlin, arr: 260, dep: nil)])
        let candidates = [ice, other].map { TrainCandidate(trip: $0, boardingIndex: 0, exitIndex: 1, isExact: false) }
        #expect(TrainCandidateFinder.boardExtras(candidates, besides: 91).map(\.trip.id) == ["ice910"])
        // A line's number isn't a run number: RE 3 (3300) stays when "3" was searched by number.
        let re = regional("re3300", line: "RE 3", run: "3300", [stop(koeln, arr: nil, dep: 15), stop(hamm, arr: 90, dep: nil)])
        let regionalCandidate = TrainCandidate(trip: re, boardingIndex: 0, exitIndex: nil, isExact: true)
        #expect(TrainCandidateFinder.boardExtras([regionalCandidate], besides: 3).count == 1)
        #expect(TrainCandidateFinder.boardExtras([regionalCandidate], besides: 3300).isEmpty)
    }

    /// A board that failed to load isn't kept as empty: the next letter typed asks again and finds the train.
    @Test func retriesBoardThatFailed() async throws {
        let mock = makeProvider()
        let ice = trip("ice91", "ICE 91", [stop(koeln, arr: nil, dep: 10), stop(berlin, arr: 250, dep: nil)])
        mock.trips[ice.id] = ice
        mock.boards[koeln.name] = [entry(ice, at: koeln, minutes: 10)]
        mock.failingBoards = [koeln.name]
        let finder = TrainCandidateFinder(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil, bahnExpert: nil))

        let first = await finder.routeCandidates(for: "9", stations: [koeln], target: berlin, date: base)
        #expect(first.isEmpty)
        let second = await finder.routeCandidates(for: "91", stations: [koeln], target: berlin, date: base)
        #expect(second.map(\.trip.id) == ["ice91"])
    }

    /// #225: continuations come fastest first, without routes a later one beats outright.
    @Test func ordersContinuationsByArrival() {
        let slowEarly = journey("RE 1", hamm, berlin, dep: 80, arr: 320)
        let fast = journey("ICE 500", hamm, berlin, dep: 95, arr: 260)
        let earlierSlower = journey("IC 140", hamm, berlin, dep: 75, arr: 280)
        let later = journey("ICE 600", hamm, berlin, dep: 150, arr: 300)
        let result = JourneyReplanner.fastestFirst([slowEarly, earlierSlower, fast, later])
        // RE 1 leaves before ICE 500 and arrives after it; ICE 600 leaves later, so it stays.
        #expect(result.map { $0.transitLegs.first?.line?.name } == ["ICE 500", "ICE 600"])
    }
}

/// Serves a fixed DB Timetables `/plan` XML response (one ICE 423 departure) regardless of which
/// hour bucket is requested, so `scheduledTimes`'s multi-bucket pagination doesn't need a fragile
/// hour-by-hour fixture.
private final class TimetablesPlanProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // `base` (2026-01-15 08:00 UTC) plus 10 minutes, in Berlin local time, IRIS "YYMMDDHHmm" form.
        let body = Data("""
        <timetable station='Köln Hbf'><s id="1"><tl f="N" t="p" o="80" c="ICE" n="423"/><dp pt="2701150910" pp="7"/></s></timetable>
        """.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct TimetablesPlanHoursTests {
    // 2027-01-15 13:50 UTC == 14:50 Europe/Berlin (CET).
    let from = Date(timeIntervalSince1970: 1_800_000_000 + 6 * 3600 - 600)

    func berlinHours(_ dates: [Date]) -> [Int] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return dates.map { calendar.component(.hour, from: $0) }
    }

    @Test func shortWindowIncludesTheNextHourBucket() {
        #expect(berlinHours(TimetablesClient.planHours(from: from, duration: 30)) == [14, 15])
    }

    @Test func longWindowIncludesTheBucketOfItsEnd() {
        #expect(berlinHours(TimetablesClient.planHours(from: from, duration: 480)) == Array(14...22))
    }

    @Test func fullHourWindowDoesNotAddAnExtraBucket() {
        let onTheHour = from.addingTimeInterval(600)
        #expect(berlinHours(TimetablesClient.planHours(from: onTheHour, duration: 60)) == [15])
    }
}

@Suite struct TimetablesCategoryTests {
    @Test func splitsCategoryAndNumberWhenSeparatedBySpace() {
        #expect(TimetablesClient.category(from: "ICE 571") == "ICE")
        #expect(TimetablesClient.category(from: "RE 5") == "RE")
    }

    /// Transitous names S-Bahn (and some other) lines with no space between the letter prefix and the
    /// number ("S15", not "S 15") — this must still split into IRIS's own "S" category, or every
    /// Timetables lookup for an S-Bahn train silently matches nothing.
    @Test func splitsCategoryAndNumberWithNoSpace() {
        #expect(TimetablesClient.category(from: "S15") == "S")
        #expect(TimetablesClient.category(from: "U8") == "U")
    }
}

/// Real-world scenario reported for the S15 (Berlin Hbf → Berlin Gesundbrunnen): Transitous returns
/// no platform at all for some S-Bahn stops, even though DB's own Timetables ("IRIS") `plan` feed
/// always carries the scheduled one. `TimetablesClient.realtime(for:)` should fill that gap, while
/// still preferring a genuine Gleisänderung (`fchg`'s `cp`) over the leg's own planned platform when
/// the leg already has one.
@Suite struct TimetablesRealtimePlatformTests {
    let berlinHbf = station("8011160", "Berlin Hbf", 52.525, 13.369, source: .bahnDe)
    let gesundbrunnen = station("8011102", "Berlin Gesundbrunnen", 52.549, 13.391, source: .bahnDe)
    // 2027-01-15 08:00 UTC == 09:00 Europe/Berlin (CET) -> IRIS "2701150900".
    let departure = Date(timeIntervalSince1970: 1_800_000_000)

    func leg(departurePlatform: PlatformInfo?) -> Leg {
        Leg(origin: berlinHbf, destination: gesundbrunnen,
            departure: TimeInfo(planned: departure, actual: nil),
            arrival: TimeInfo(planned: departure.addingTimeInterval(600), actual: nil),
            departurePlatform: departurePlatform, arrivalPlatform: nil, tripId: "s15",
            // No space between category and number, matching how Transitous actually names S-Bahn
            // lines ("S15", not "S 15") - this is what tripped up `category(from:)` originally.
            line: Line(name: "S15", number: "15", product: .suburban, operatorName: nil),
            direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [],
            source: .transitous)
    }

    func client(_ protocolClass: URLProtocol.Type) -> (TimetablesClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolClass]
        let session = URLSession(configuration: config)
        let client = TimetablesClient(http: HTTPClient(session: session))
        return (client, session)
    }

    @Test func fillsInAMissingPlatformFromDBsOwnScheduleWhenNothingChanged() async throws {
        let (timetables, session) = client(UnchangedS15Protocol.self)
        defer { session.invalidateAndCancel() }

        let override = await timetables.realtime(for: leg(departurePlatform: nil))

        #expect(override?.departurePlatform?.planned == "12")
        #expect(override?.departurePlatform?.actual == nil)
    }

    @Test func doesNotOverwriteAnExistingPlatformWithoutARealtimeChange() async throws {
        let (timetables, session) = client(UnchangedS15Protocol.self)
        defer { session.invalidateAndCancel() }

        let override = await timetables.realtime(for: leg(departurePlatform: PlatformInfo(planned: "3", actual: nil)))

        #expect(override?.departurePlatform == nil)
    }

    @Test func overlaysAGleisaenderungOntoTheExistingPlannedPlatform() async throws {
        let (timetables, session) = client(ChangedS15Protocol.self)
        defer { session.invalidateAndCancel() }

        let override = await timetables.realtime(for: leg(departurePlatform: PlatformInfo(planned: "3", actual: nil)))

        #expect(override?.departurePlatform == PlatformInfo(planned: "3", actual: "14"))
    }

    /// DB lists only changes, so a scheduled stop without one is on time, once the train is about to run.
    @Test func unchangedTrainAboutToRunIsOnTime() async throws {
        let (timetables, session) = client(UnchangedS15Protocol.self)
        defer { session.invalidateAndCancel() }

        let override = await timetables.realtime(for: leg(departurePlatform: nil), now: departure.addingTimeInterval(-600))

        #expect(override?.departure?.actual == departure)
        #expect(override?.departure?.delayMinutes == 0)
    }

    /// A journey tomorrow: DB has the schedule but nothing live yet, so no made-up "pünktlich".
    @Test func unchangedTrainTomorrowHasNoLiveTime() async throws {
        let (timetables, session) = client(UnchangedS15Protocol.self)
        defer { session.invalidateAndCancel() }

        let override = await timetables.realtime(for: leg(departurePlatform: nil), now: departure.addingTimeInterval(-86_400))

        #expect(override?.departure?.actual == nil)
        #expect(override?.departure?.delayMinutes == nil)
        #expect(override?.departurePlatform?.planned == "12")
    }

    /// Saved journeys keep an earlier refresh's made-up "on time" until the train is close.
    @Test func refreshDropsInferredOnTimeForTrainsHoursAhead() {
        var saved = leg(departurePlatform: nil)
        saved.departure.actual = departure
        saved.arrival.actual = departure.addingTimeInterval(720)
        saved.stopovers = [Stopover(station: berlinHbf, arrival: nil, departure: TimeInfo(planned: departure, actual: departure),
                                    arrivalPlatform: nil, departurePlatform: nil, cancelled: false)]

        let tomorrow = JourneyRefresher.droppingInferredOnTime(saved, now: departure.addingTimeInterval(-86_400))
        #expect(tomorrow.departure.actual == nil)
        #expect(tomorrow.arrival.actual == departure.addingTimeInterval(720))
        #expect(tomorrow.stopovers[0].departure?.actual == nil)

        let soon = JourneyRefresher.droppingInferredOnTime(saved, now: departure.addingTimeInterval(-600))
        #expect(soon == saved)
    }
}

/// Issue #76, for a station not in `lowerLevels`: station search only finds "Hamburg-Altona" (8002553),
/// whose `plan` has none of the S-Bahn; DB lists those under "Hamburg-Altona(S)" (8098553), named in
/// 8002553's `/station` `meta` (real data from 2026-10-02).
@Suite struct TimetablesOtherLevelTests {
    let dammtor = station("8002548", "Hamburg Dammtor", 53.560, 9.990, source: .bahnDe)
    let altona = station("8002553", "Hamburg-Altona", 53.552, 9.935, source: .bahnDe)
    // 2027-01-15 08:00 UTC == 09:00 Europe/Berlin (CET) -> IRIS "2701150900".
    let departure = Date(timeIntervalSince1970: 1_800_000_000)

    var leg: Leg {
        Leg(origin: dammtor, destination: altona,
            departure: TimeInfo(planned: departure, actual: nil),
            arrival: TimeInfo(planned: departure.addingTimeInterval(180), actual: departure.addingTimeInterval(180)),
            departurePlatform: nil, arrivalPlatform: nil, tripId: "s7",
            line: Line(name: "S7", number: "7", product: .suburban, operatorName: nil, tripNumber: "47137"),
            direction: "Altona", isWalking: false, cancelled: false, stopovers: [], remarks: [],
            source: .transitous)
    }

    @Test func findsTheSBahnAtTheStationsOtherLevel() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HamburgSBahnLevelProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))

        let override = try #require(await timetables.realtime(for: leg))

        #expect(override.arrival?.actual == departure.addingTimeInterval(360))
        #expect(override.arrivalPlatform == PlatformInfo(planned: "4", actual: nil))
        #expect(override.departure?.actual == departure.addingTimeInterval(180))
        let requested = HamburgSBahnLevelProtocol.requestedPaths.withLock { $0 }
        // Bus stops and other non-EVA ids in `meta` are never asked for.
        #expect(!requested.contains { $0.contains("140269") || $0.contains("692757") })
    }
}

/// #411, ICE 905 on 2026-10-19: Transitous' stop for Berlin Südkreuz has no EVA number, and the offline list has
/// two for its levels (8011113, 8089073). DB's delay must come without bahn.de's station search, which was paused.
@Suite struct TimetablesMultiLevelStationTests {
    @Test func findsTheDelayAtAStationWithSeveralLevelsWithoutBahnDe() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SuedkreuzProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))
        let suedkreuz = Station(id: "de-DELFI_de:11000:900058101:3:54", name: "S Südkreuz Bhf (Berlin)",
                                coordinate: Coordinate(latitude: 52.4757, longitude: 13.3655), evaNumber: nil, source: .transitous)
        // 2026-10-19 23:36 in Berlin.
        let departure = Date(timeIntervalSince1970: 1_792_445_760)
        let stop = Stopover(station: suedkreuz, arrival: TimeInfo(planned: departure.addingTimeInterval(-120), actual: nil),
                            departure: TimeInfo(planned: departure, actual: nil), arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        let line = Line(name: "ICE 905", number: "905", product: .highSpeed, operatorName: nil)
        let trip = Trip(id: "905", line: line, direction: "München Hbf", stopovers: [stop], cancelled: false, remarks: [], source: .transitous)

        let live = await timetables.tripWithRealtime(trip, now: departure)

        #expect(live.stopovers[0].departure?.actual == departure.addingTimeInterval(60))
        #expect(live.stopovers[0].arrival?.actual == departure.addingTimeInterval(-60))
        #expect(!SuedkreuzProtocol.requestedPaths.withLock { $0 }.contains { $0.contains("reiseloesung/orte") })
    }
}

private final class SuedkreuzProtocol: URLProtocol, @unchecked Sendable {
    static let requestedPaths = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url!.path
        Self.requestedPaths.withLock { $0.append(path) }
        // As IRIS answered (ids shortened); bahn.de's station search fails like during its pause.
        let (status, body) = switch path {
        case _ where path.hasSuffix("plan/8011113/261019/23"):
            (200, #"<timetable station="Berlin Südkreuz"><s id="905-3"><tl c="ICE" n="905"/><ar pt="2610192334" pp="5"/><dp pt="2610192336" pp="5"/></s></timetable>"#)
        case _ where path.hasSuffix("fchg/8011113"):
            (200, #"<timetable station="Berlin Südkreuz"><s id="905-3" eva="8011113"><ar ct="2610192335"/><dp ct="2610192337"/></s></timetable>"#)
        case _ where path.contains("reiseloesung/orte"):
            (503, #"{"error":"paused"}"#)
        default:
            (200, "<timetable></timetable>")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class HamburgSBahnLevelProtocol: URLProtocol, @unchecked Sendable {
    static let requestedPaths = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url!.path
        Self.requestedPaths.withLock { $0.append(path) }
        let body = switch path {
        case _ where path.hasSuffix("plan/8002548/270115/09"):
            #"<timetable station='Hamburg Dammtor'><s id="d"><tl c="S" n="47137"/><ar pt="2701150859"/><dp pt="2701150900" pp="3"/></s></timetable>"#
        case _ where path.hasSuffix("fchg/8002548"):
            #"<timetable station='Hamburg Dammtor'><s id="d" eva="8002548"><ar ct="2701150902"/><dp ct="2701150903"/></s></timetable>"#
        case _ where path.hasSuffix("plan/8002553/270115/09"):
            #"<timetable station='Hamburg-Altona'><s id="re"><tl c="RE" n="21007"/><ar pt="2701150903" pp="9"/></s></timetable>"#
        case _ where path.hasSuffix("station/8002553"):
            #"<stations><station meta="140269|210426|510421|692757|8098553" name="Hamburg-Altona" eva="8002553"/></stations>"#
        case _ where path.hasSuffix("plan/8098553/270115/09"):
            #"<timetable station='Hamburg-Altona(S)'><s id="a"><tl c="S" n="47137"/><ar pt="2701150903" pp="4"/></s></timetable>"#
        case _ where path.hasSuffix("fchg/8098553"):
            #"<timetable station='Hamburg-Altona(S)'><s id="a" eva="8098553"><ar ct="2701150906"/></s></timetable>"#
        default:
            "<timetable></timetable>"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Issue #76 as seen in a saved journey: S7 Bergedorf 12:58 → Hamburg Hbf 13:19 running 3 minutes late.
/// Transitous had no realtime for it (its stops then carry the plan as "actual"), so only DB's
/// Timetables can tell, and the refreshed leg must end with DB's +3 like the trip view does.
@Suite(.serialized) struct JourneyRefresherSBahnLevelTests {
    @Test func refreshedLegEndsWithDBsDelayAtTheSBahnLevel() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BergedorfS7Protocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))

        let bergedorf = station("8000148", "Hamburg-Bergedorf", 53.490, 10.206, source: .bahnDe)
        let hauptbahnhof = station("8002549", "Hamburg Hbf", 53.553, 10.007, source: .bahnDe)
        let departure = try #require(ISO8601DateFormatter().date(from: "2026-10-02T10:58:00Z"))
        let arrival = departure.addingTimeInterval(21 * 60)
        let line = Line(name: "S7", number: "7", product: .suburban, operatorName: nil, tripNumber: "47124")
        let stops = [
            Stopover(station: bergedorf, arrival: TimeInfo(planned: departure.addingTimeInterval(-60), actual: departure.addingTimeInterval(-60)),
                     departure: TimeInfo(planned: departure, actual: departure), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: hauptbahnhof, arrival: TimeInfo(planned: arrival, actual: arrival),
                     departure: TimeInfo(planned: arrival.addingTimeInterval(60), actual: arrival.addingTimeInterval(60)),
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ]
        let mock = MockProvider(source: .transitous)
        mock.trips["s7"] = Trip(id: "s7", line: line, direction: "Altona", stopovers: stops, cancelled: false, remarks: [], source: .transitous)
        let leg = Leg(origin: bergedorf, destination: hauptbahnhof,
                      departure: TimeInfo(planned: departure, actual: nil), arrival: TimeInfo(planned: arrival, actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "s7", line: line, direction: "Altona",
                      isWalking: false, cancelled: false, stopovers: stops, remarks: [], source: .transitous)
        let refresher = JourneyRefresher(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil), timetables: timetables)

        let refreshed = await refresher.refresh(Journey(legs: [leg], source: .transitous), now: departure)

        #expect(refreshed.legs[0].departure.actual == departure.addingTimeInterval(180))
        #expect(refreshed.legs[0].arrival.actual == arrival.addingTimeInterval(180))
        #expect(refreshed.legs[0].stopovers.last?.arrival?.actual == arrival.addingTimeInterval(180))
    }

    /// The first request for Hamburg Hbf's (large) `fchg` fails, as a timeout would; the stops'
    /// lookup right after gets through. The leg's end must still show DB's +3, not Transitous' "+0".
    @Test func legEndKeepsTheStopsDelayWhenItsOwnLookupFailed() async throws {
        BergedorfS7Protocol.failHbfChangesOnce.withLock { $0 = true }
        defer { BergedorfS7Protocol.failHbfChangesOnce.withLock { $0 = false } }
        try await refreshedLegEndsWithDBsDelayAtTheSBahnLevel()
    }

    /// Hours after the ride neither source has live data any more: Transitous sends the bare schedule
    /// and DB has dropped the train from `fchg`. The delay saved while it ran must stay, not become "+0".
    @Test func finishedLegKeepsItsDelayOnceLiveDataIsGone() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BergedorfS7Protocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))

        let bergedorf = station("8000148", "Hamburg-Bergedorf", 53.490, 10.206, source: .bahnDe)
        let hauptbahnhof = station("8002549", "Hamburg Hbf", 53.553, 10.007, source: .bahnDe)
        let departure = try #require(ISO8601DateFormatter().date(from: "2026-10-02T10:58:00Z"))
        let arrival = departure.addingTimeInterval(21 * 60)
        let line = Line(name: "S7", number: "7", product: .suburban, operatorName: nil, tripNumber: "47124")
        let scheduled = [
            Stopover(station: bergedorf, arrival: nil, departure: TimeInfo(planned: departure, actual: nil),
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: hauptbahnhof, arrival: TimeInfo(planned: arrival, actual: nil), departure: nil,
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ]
        var known = scheduled
        known[0].departure?.actual = departure.addingTimeInterval(120)
        known[1].arrival?.actual = arrival.addingTimeInterval(300)
        let mock = MockProvider(source: .transitous)
        mock.trips["s7"] = Trip(id: "s7", line: line, direction: "Altona", stopovers: scheduled, cancelled: false, remarks: [], source: .transitous)
        let leg = Leg(origin: bergedorf, destination: hauptbahnhof,
                      departure: TimeInfo(planned: departure, actual: departure.addingTimeInterval(120)),
                      arrival: TimeInfo(planned: arrival, actual: arrival.addingTimeInterval(300)),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "s7", line: line, direction: "Altona",
                      isWalking: false, cancelled: false, stopovers: known, remarks: [], source: .transitous)
        let refresher = JourneyRefresher(provider: CombinedProvider(primary: mock, fallback: nil, bahnDe: nil), timetables: timetables)

        let refreshed = await refresher.refresh(Journey(legs: [leg], source: .transitous), now: arrival.addingTimeInterval(6 * 3600))

        #expect(refreshed.legs[0].departure.actual == departure.addingTimeInterval(120))
        #expect(refreshed.legs[0].arrival.actual == arrival.addingTimeInterval(300))
        #expect(refreshed.legs[0].stopovers.last?.arrival?.actual == arrival.addingTimeInterval(300))
    }

    /// A journey finished over 24 hours ago shows no delay at all, neither "+0" nor a real one.
    @Test func droppingActualTimesShowsTheJourneyAsPlanned() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let a = station("a", "A"), b = station("b", "B"), c = station("c", "C")
        let stops = [
            Stopover(station: a, arrival: nil, departure: TimeInfo(planned: start, actual: start),
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: b, arrival: TimeInfo(planned: start.addingTimeInterval(60), actual: start.addingTimeInterval(240)),
                     departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: c, arrival: TimeInfo(planned: start.addingTimeInterval(120), actual: start.addingTimeInterval(300)),
                     departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
        ]
        let leg = Leg(origin: a, destination: c, departure: TimeInfo(planned: start, actual: start),
                      arrival: TimeInfo(planned: start.addingTimeInterval(120), actual: start.addingTimeInterval(300)),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "ic", line: nil, direction: nil,
                      isWalking: false, cancelled: false, stopovers: stops, remarks: [], source: .transitous)

        let cleaned = Journey(legs: [leg], source: .transitous).droppingActualTimes().legs[0]

        #expect(cleaned.departure == TimeInfo(planned: start, actual: nil))
        #expect(cleaned.arrival == TimeInfo(planned: start.addingTimeInterval(120), actual: nil))
        #expect(cleaned.stopovers.allSatisfy { $0.arrival?.actual == nil && $0.departure?.actual == nil })
        #expect(cleaned.stopovers[1].arrival?.planned == start.addingTimeInterval(60))
    }

    /// Only the legs asked for lose their live times; the others keep the last ones they were saved with.
    @Test func droppingActualTimesOfSomeLegsKeepsTheOthers() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func leg(_ id: String, from: String, to: String) -> Leg {
            Leg(origin: station(from, from), destination: station(to, to),
                departure: TimeInfo(planned: start, actual: start.addingTimeInterval(60)),
                arrival: TimeInfo(planned: start.addingTimeInterval(120), actual: start.addingTimeInterval(300)),
                departurePlatform: nil, arrivalPlatform: nil, tripId: id, line: nil, direction: nil,
                isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        let first = leg("one", from: "a", to: "b"), second = leg("two", from: "b", to: "c")
        let journey = Journey(legs: [first, second], source: .transitous)

        let cleaned = journey.droppingActualTimes(ofLegs: [first.id])

        #expect(cleaned.legs[0].arrival.actual == nil)
        #expect(cleaned.legs[1].arrival.actual == start.addingTimeInterval(300))
        #expect(journey.droppingActualTimes(ofLegs: nil) == journey.droppingActualTimes())
    }

    /// MOTIS repeats the schedule as a stop's time when it has no realtime; that's not a live "+0".
    @Test func transitousStopsWithoutRealtimeHaveNoActualTime() throws {
        let json = """
        {"mode": "SUBURBAN", "realTime": false, "tripId": "s7", "displayName": "S7",
         "from": {"name": "Hamburg-Bergedorf", "lat": 53.49, "lon": 10.2,
                  "departure": "2026-10-02T10:58:00Z", "scheduledDeparture": "2026-10-02T10:58:00Z"},
         "to": {"name": "Hamburg Hbf", "lat": 53.55, "lon": 10.0,
                "arrival": "2026-10-02T11:19:00Z", "scheduledArrival": "2026-10-02T11:19:00Z"},
         "startTime": "2026-10-02T10:58:00Z", "endTime": "2026-10-02T11:19:00Z"}
        """
        let leg = try JSONDecoding.decoder.decode(MLeg.self, from: Data(json.utf8)).toLeg()

        #expect(leg.stopovers.count == 2)
        #expect(leg.stopovers.allSatisfy { $0.arrival?.actual == nil && $0.departure?.actual == nil })
        #expect(leg.stopovers.last?.arrival?.planned == leg.arrival.planned)
        #expect(leg.arrival.delayMinutes == nil)
    }
}

/// IRIS for S 47124 on 2026-10-02 (real ids/times): Bergedorf lists it, Hamburg Hbf (8002549) doesn't,
/// "Hamburg Hbf (S-Bahn)" (8098549) does, 3 minutes late.
private final class BergedorfS7Protocol: URLProtocol, @unchecked Sendable {
    static let failHbfChangesOnce = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url!.path
        if path.hasSuffix("fchg/8098549"), Self.failHbfChangesOnce.withLock({ fail in defer { fail = false }; return fail }) {
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = switch path {
        case _ where path.contains("plan/8000148/"):
            #"<timetable station='Hamburg-Bergedorf'><s id="b"><tl c="S" n="47124"/><ar pt="2610021257" pp="5"/><dp pt="2610021258" pp="5"/></s></timetable>"#
        case _ where path.hasSuffix("fchg/8000148"):
            #"<timetable station='Hamburg-Bergedorf'><s id="b" eva="8000148"><ar ct="2610021259"/><dp ct="2610021301"/></s></timetable>"#
        case _ where path.contains("plan/8098549/"):
            #"<timetable station='Hamburg Hbf (S-Bahn)'><s id="-7201046121150801590-2610021248-12"><tl c="S" n="47124"/><ar pt="2610021319" pp="1" l="S7"/><dp pt="2610021320" pp="1" l="S7"/></s></timetable>"#
        case _ where path.hasSuffix("fchg/8098549"):
            #"<timetable station='Hamburg Hbf (S-Bahn)'><s id="-7201046121150801590-2610021248-12" eva="8098549"><ar ct="2610021322" l="S7"/><dp ct="2610021324" l="S7"/></s></timetable>"#
        default:
            "<timetable></timetable>"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Issue #76: an S4 ending at München Hbf showed its arrival on time while running 3 minutes late.
/// DB's Timetables only lists the S-Bahn under "München Hbf (tief)", which station search never finds.
@Suite struct TimetablesLowerLevelTests {
    @Test func findsTheSBahnUnderTheStationsLowerLevel() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LowerLevelS4Protocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))
        // 2027-01-15 08:00 UTC == 09:00 Europe/Berlin (CET).
        let departure = Date(timeIntervalSince1970: 1_800_000_000)
        let leg = Leg(origin: station("8004158", "München-Pasing", 48.150, 11.461, source: .bahnDe),
                      destination: station("8000261", "München Hbf", 48.140, 11.558, source: .bahnDe),
                      departure: TimeInfo(planned: departure, actual: nil),
                      arrival: TimeInfo(planned: departure.addingTimeInterval(600), actual: departure.addingTimeInterval(600)),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "s4",
                      line: Line(name: "S4", number: "4", product: .suburban, operatorName: nil, tripNumber: "6467"),
                      direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)

        let override = await timetables.realtime(for: leg)

        #expect(override?.arrival?.actual == departure.addingTimeInterval(13 * 60))
    }
}

/// München Hbf's own `/plan` doesn't have the S4; its lower level (8098263) does, 3 minutes late.
private final class LowerLevelS4Protocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: Data
        if path.contains("plan/8098263/") {
            body = Data("""
            <timetable station='München Hbf (tief)'><s id="7"><tl c="S" n="6467"/><ar pt="2701150910" pp="1" l="4"/></s></timetable>
            """.utf8)
        } else if path.contains("fchg/8098263") {
            body = Data("""
            <timetable station='München Hbf (tief)'><s id="7"><ar ct="2701150913"/></s></timetable>
            """.utf8)
        } else {
            body = Data("<timetable></timetable>".utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// `/plan` has a scheduled platform for the S15 at Berlin Hbf, but `/fchg` reports no Gleisänderung
/// (or anything else) yet. `/fchg` for Gesundbrunnen (the arrival side, not under test) is likewise
/// empty for every request, matched here by responding the same way regardless of path.
private final class UnchangedS15Protocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: Data = path.contains("plan/")
            ? Data("""
              <timetable station='Berlin Hbf'><s id="1"><tl c="S" n="15"/><dp pt="2701150900" pp="12"/></s></timetable>
              """.utf8)
            : Data("<timetable></timetable>".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Same schedule as `UnchangedS15Protocol`, but `/fchg` now reports a Gleisänderung (platform 12 -> 14).
private final class ChangedS15Protocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: Data
        if path.contains("plan/") {
            body = Data("""
            <timetable station='Berlin Hbf'><s id="1"><tl c="S" n="15"/><dp pt="2701150900" pp="12"/></s></timetable>
            """.utf8)
        } else if path.contains("fchg/8011160") {
            // `event(from:)` only builds an event when a time (planned or changed) is present, so a
            // pure platform swap still needs `ct` — here unchanged from `pt`, i.e. no delay.
            body = Data("""
            <timetable station='Berlin Hbf'><s id="1"><dp ct="2701150900" cp="14"/></s></timetable>
            """.utf8)
        } else {
            body = Data("<timetable></timetable>".utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Real-world scenario reported for the departure board at Berlin Gesundbrunnen: Transitous carries a
/// platform for the U8 (U-Bahn) but not for the S15 (S-Bahn) on the very same board, even though DB's
/// own IRIS schedule has the S15's. `fillMissingPlatforms(in:at:)` should fill only the actual gap and
/// leave an entry that already has a platform untouched (and not fire a lookup for it at all).
@Suite struct TimetablesBoardPlatformTests {
    let gesundbrunnen = station("8011102", "Berlin Gesundbrunnen", 52.549, 13.391, source: .bahnDe)
    // 2027-01-15 08:00 UTC == 09:00 Europe/Berlin (CET) -> IRIS "2701150900".
    let departure = Date(timeIntervalSince1970: 1_800_000_000)

    func entry(line: Line, platform: PlatformInfo) -> BoardEntry {
        BoardEntry(kind: .departures, tripId: line.name, station: gesundbrunnen, line: line, otherEnd: nil,
                   time: TimeInfo(planned: departure, actual: nil), platform: platform, cancelled: false,
                   terminatesOrOriginatesHere: nil, remarks: [], source: .transitous)
    }

    @Test func fillsOnlyTheEntryMissingAPlatform() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GesundbrunnenBoardProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let timetables = TimetablesClient(http: HTTPClient(session: session))

        let u8 = entry(line: Line(name: "U8", number: "8", product: .subway, operatorName: nil),
                        platform: PlatformInfo(planned: "2", actual: nil))
        let s15 = entry(line: Line(name: "S15", number: "15", product: .suburban, operatorName: nil),
                         platform: PlatformInfo(planned: nil, actual: nil))

        let filled = await timetables.fillMissingPlatforms(in: [u8, s15], at: gesundbrunnen)

        #expect(filled[0].platform == PlatformInfo(planned: "2", actual: nil))
        #expect(filled[1].platform.planned == "12")
    }
}

private final class GesundbrunnenBoardProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: Data = path.contains("plan/")
            ? Data("""
              <timetable station='Berlin Gesundbrunnen'><s id="1"><tl c="S" n="15"/><dp pt="2701150900" pp="12"/></s></timetable>
              """.utf8)
            : Data("<timetable></timetable>".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct BahnDeEvaNumberTests {
    /// Real-world bug found while investigating the Gesundbrunnen platform report: bahn.de's own
    /// search for "Berlin Gesundbrunnen" also returns two closely clustered, separately-EVA'd
    /// entrances ("Gesundbrunnen Bahnhof (S+U)" and "Gesundbrunnen Bahnhof Badstr.") a few hundred
    /// meters from the main station. `evaNumber(for:)` used to pick whichever was nearest by raw
    /// coordinate distance, which landed on "610701" (Badstr.) - a sub-entrance with no Timetables
    /// ("IRIS") schedule of its own - instead of the actual station EVA "8011102", silently making
    /// every DB Timetables lookup for Gesundbrunnen come back empty. A name match must be preferred.
    @Test func prefersExactNameMatchOverNearerDecoyEntrance() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GesundbrunnenSearchProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let bahnDe = BahnDeClient(http: HTTPClient(session: session))

        // Transitous's own coordinate for the station, closer to the "Badstr." decoy than to the
        // main station's own bahn.de coordinate - reproducing the real report.
        let station = Station(id: "de:11000:900003201", name: "S+U Gesundbrunnen Bhf (Berlin)",
                               coordinate: Coordinate(latitude: 52.548424, longitude: 13.388507),
                               evaNumber: nil, source: .transitous)

        let eva = try await bahnDe.evaNumber(for: station)

        #expect(eva == "8011102")
    }
}

private final class GesundbrunnenSearchProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Data("""
        [
          {"extId":"8011102","name":"Berlin Gesundbrunnen","lat":52.548656,"lon":13.39106,"type":"ST"},
          {"extId":"730796","name":"Gesundbrunnen Bahnhof (S+U), Berlin","lat":52.54897,"lon":13.388264,"type":"ST"},
          {"extId":"610701","name":"Gesundbrunnen Bahnhof Badstr., Berlin","lat":52.548424,"lon":13.388507,"type":"ST"}
        ]
        """.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct TimetablesMatchTests {
    /// DB files private operators' trains under the operator's code (National Express's RE1 is
    /// `c="NX"`), and an ÖBB Railjet can be "RJ" in DB's feed but "ICE" in Transitous'.
    static let plan = TimetablesXMLParser.parse(Data("""
    <timetable station="Aachen Hbf">
      <s id="nx"><tl t="p" o="NXRE" c="NX" n="26836"/><ar pt="2609301507" pp="2" l="RE1"/></s>
      <s id="rj"><tl t="p" o="81" c="RJ" n="171"/><dp pt="2609301530" pp="6"/></s>
      <s id="re"><tl t="p" o="800" c="RE" n="171"/><dp pt="2609301800" pp="3" l="RE9"/></s>
    </timetable>
    """.utf8))

    static func time(_ hour: Int, _ minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimetablesClient.berlin
        return calendar.date(from: DateComponents(year: 2026, month: 9, day: 30, hour: hour, minute: minute))!
    }

    @Test func matchesPrivateOperatorByLineName() {
        let stop = TimetablesClient.match(Self.plan, category: "RE", number: "26836", plannedTime: Self.time(15, 7), side: \.arrival)
        #expect(stop?.id == "nx")
        #expect(stop?.arrival?.plannedPlatform == "2")
    }

    @Test func matchesDifferentlyBrandedTrainByNumberAndTime() {
        let stop = TimetablesClient.match(Self.plan, category: "ICE", number: "171", plannedTime: Self.time(15, 30), side: \.departure)
        #expect(stop?.id == "rj")
        #expect(TimetablesClient.match(Self.plan, category: "ICE", number: "172", plannedTime: Self.time(15, 30), side: \.departure) == nil)
        #expect(TimetablesClient.match(Self.plan, category: "ICE", number: "171", plannedTime: Self.time(16, 30), side: \.departure) == nil)
    }
}

@Suite struct TimetablesMessageTests {
    /// A `fchg` stop with a delay reason, a quality notice and a deleted message, as DB Navigator
    /// shows them under "Aktuelle Informationen".
    @Test func parsesDelayReasonsAndNotices() {
        let xml = Data("""
        <timetable station="Hamm(Westf)Hbf" eva="8000149">
          <s id="-123-2409221000-5" eva="8000149">
            <m id="r1" t="q" c="93" ts="2409221010"/>
            <ar ct="2409221215">
              <m id="r2" t="d" c="34" ts="2409221210"/>
              <m id="r3" t="d" c="43" ts="2409221205" del="1"/>
            </ar>
          </s>
        </timetable>
        """.utf8)

        let stops = TimetablesXMLParser.parse(xml)
        let messages = TimetablesMessage.resolve(stops.flatMap(\.messages))

        #expect(stops.count == 1)
        #expect(messages.map(\.text) == ["Keine behindertengerechte Einrichtung", "Reparatur an einem Signal"])
        #expect(messages.map(\.kind) == [.notice, .delay])
        #expect(messages.containsDelayReason)
    }

    /// "Keine Qualitätsmängel" clears the quality notices reported before it, and isn't shown itself.
    @Test func allClearRemovesOlderNotices() {
        let messages = TimetablesMessage.resolve([
            TimetablesMessage(code: 70, timestamp: Date(timeIntervalSince1970: 100)),
            TimetablesMessage(code: 88, timestamp: Date(timeIntervalSince1970: 200)),
            TimetablesMessage(code: 91, timestamp: Date(timeIntervalSince1970: 300)),
            TimetablesMessage(code: 99, timestamp: Date(timeIntervalSince1970: 50)),
        ])

        #expect(messages.map(\.text) == ["Verzögerungen im Betriebsablauf", "Fahrradmitnahme nicht möglich"])
    }

    /// The same notice reported at several stations shows once, at its first report.
    @Test func mergesRepeatedMessages() {
        let merged = TrainMessage.merged([
            TrainMessage(kind: .notice, text: "WLAN nicht verfügbar", timestamp: Date(timeIntervalSince1970: 200)),
            TrainMessage(kind: .notice, text: "WLAN nicht verfügbar", timestamp: Date(timeIntervalSince1970: 100)),
        ])

        #expect(merged.count == 1)
        #expect(merged.first?.timestamp == Date(timeIntervalSince1970: 100))
    }

    /// Journeys saved before `messages` existed still decode.
    @Test func decodesLegWithoutMessages() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PreviewLegs.leg)) as! [String: Any]
        json.removeValue(forKey: "messages")
        let leg = try JSONDecoder().decode(Leg.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(leg.messages.isEmpty)
    }
}

private enum PreviewLegs {
    static let station = Station(id: "8000149", name: "Hamm(Westf)Hbf", coordinate: nil, evaNumber: "8000149", source: .transitous)
    static let leg = Leg(origin: station, destination: station, departure: TimeInfo(planned: .now, actual: nil),
                         arrival: TimeInfo(planned: .now, actual: nil), departurePlatform: nil, arrivalPlatform: nil,
                         tripId: "t", line: nil, direction: nil, isWalking: false, cancelled: false, stopovers: [],
                         remarks: [], messages: [TrainMessage(kind: .delay, text: "Bauarbeiten", timestamp: nil)],
                         source: .transitous)
}

// MARK: - Stop cancellations

/// Real-world case reported for RE 3318 (Lutherstadt Wittenberg → Pasewalk) on 2026-09-27:
/// Transitous' realtime feed flagged Wittenberg–Zahna and the Pasewalk terminus as skipped, while
/// DB's own IRIS feed had the train running from Wittenberg and arriving in Pasewalk as planned.
/// DB's per-side status has to win over Transitous' single per-stop flag wherever DB knows the stop.
@Suite struct StopCancellationTests {
    let wittenberg = station("8010222", "Lutherstadt Wittenberg Hbf")
    let bloensdorf = station("8011210", "Blönsdorf")
    let pasewalk = station("8010268", "Pasewalk")
    /// 2026-09-27 19:51 Europe/Berlin (CEST).
    let start = Date(timeIntervalSince1970: 1_790_531_460)

    func trip(cancelled: Bool) -> Trip {
        func at(_ minutes: Double) -> TimeInfo { TimeInfo(planned: start.addingTimeInterval(minutes * 60), actual: nil) }
        let stops = [
            Stopover(station: wittenberg, arrival: nil, departure: at(0), arrivalPlatform: nil, departurePlatform: nil, cancelled: cancelled),
            Stopover(station: bloensdorf, arrival: at(17), departure: at(18), arrivalPlatform: nil, departurePlatform: nil, cancelled: false),
            Stopover(station: pasewalk, arrival: at(208), departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: cancelled),
        ]
        return Trip(id: "re3318", line: Line(name: "RE 3", number: "3318", product: .regionalExpress, operatorName: nil,
                                             tripNumber: "3318"),
                    direction: "Pasewalk", stopovers: stops, cancelled: false, remarks: [], source: .transitous)
    }

    func client(_ protocolClass: URLProtocol.Type) -> (TimetablesClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [protocolClass]
        let session = URLSession(configuration: config)
        return (TimetablesClient(http: HTTPClient(session: session)), session)
    }

    @Test func dbRunningLiftsTransitousSkippedStops() async {
        let (timetables, session) = client(RE3318RunningProtocol.self)
        defer { session.invalidateAndCancel() }

        let result = await timetables.tripWithRealtime(trip(cancelled: true), now: start)

        #expect(result.stopovers.allSatisfy { !$0.cancelled })
    }

    /// IRIS reports a cancellation as a bare `cs="c"` with no time at all — it must still count.
    @Test func dbCancellationWithoutTimeIsKept() async {
        let (timetables, session) = client(RE3318CancelledProtocol.self)
        defer { session.invalidateAndCancel() }

        let result = await timetables.tripWithRealtime(trip(cancelled: false), now: start)

        #expect(result.stopovers[2].arrivalCancelled)
        #expect(result.stopovers[2].cancelled)
        #expect(!result.stopovers[1].cancelled)
    }

    /// A train cut short keeps its arrival; only the departure is gone — not the whole stop.
    @Test func departureOnlyCancellationKeepsTheArrival() {
        var stop = Stopover(station: pasewalk, arrival: TimeInfo(planned: start, actual: nil),
                            departure: TimeInfo(planned: start.addingTimeInterval(120), actual: nil),
                            arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        stop.departureCancelled = true
        #expect(!stop.cancelled)
        stop.arrivalCancelled = true
        #expect(stop.cancelled)
    }

    /// Without `fchg` DB can't tell whether the train runs, so Transitous' verdict stands.
    @Test func keepsTransitousCancellationWhenChangesAreUnavailable() async {
        let (timetables, session) = client(RE3318NoChangesProtocol.self)
        defer { session.invalidateAndCancel() }

        let result = await timetables.tripWithRealtime(trip(cancelled: true), now: start)

        #expect(result.stopovers[2].cancelled)
    }

    @Test func decodesStopoversSavedWithTheOldSingleFlag() throws {
        let saved = Stopover(station: pasewalk, arrival: TimeInfo(planned: start, actual: nil), departure: nil,
                             arrivalPlatform: nil, departurePlatform: nil, cancelled: true)
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        old["arrivalCancelled"] = nil
        old["departureCancelled"] = nil
        let stop = try JSONDecoder().decode(Stopover.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(stop.arrivalCancelled && stop.departureCancelled)

        let roundTripped = try JSONDecoder().decode(Stopover.self, from: JSONEncoder().encode(stop))
        #expect(roundTripped == stop)
    }
}

/// IRIS `plan` for RE 3318 at Wittenberg (departure), Blönsdorf and Pasewalk (arrival only, the
/// train terminates there). `fchg` is empty except for Pasewalk, which each subclass sets; `nil`
/// makes every `fchg` request fail.
private class RE3318Protocol: URLProtocol, @unchecked Sendable {
    class var fchgPasewalk: String? { "<timetable></timetable>" }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        var status = 200
        let body: String
        if path.contains("plan/8010222") {
            body = #"<timetable><s id="3318-lw"><tl c="RE" n="3318"/><dp pt="2609271951" pp="1"/></s></timetable>"#
        } else if path.contains("plan/8011210") {
            body = #"<timetable><s id="3318-lbd"><tl c="RE" n="3318"/><ar pt="2609272008"/><dp pt="2609272009"/></s></timetable>"#
        } else if path.contains("plan/8010268") {
            body = #"<timetable><s id="3318-pw"><tl c="RE" n="3318"/><ar pt="2609272319" pp="1"/></s></timetable>"#
        } else if path.contains("fchg/8010268") {
            if let fchg = Self.fchgPasewalk { body = fchg } else { status = 500; body = "" }
        } else if path.contains("fchg/"), Self.fchgPasewalk == nil {
            status = 500; body = ""
        } else {
            body = "<timetable></timetable>"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RE3318RunningProtocol: RE3318Protocol, @unchecked Sendable {}

private final class RE3318CancelledProtocol: RE3318Protocol, @unchecked Sendable {
    override class var fchgPasewalk: String? {
        #"<timetable station='Pasewalk'><s id="3318-pw"><ar cs="c" clt="2609271500"/></s></timetable>"#
    }
}

@Suite struct TransitLogoTests {
    private func logo(_ product: Product, _ operatorName: String?) -> TransitLogo? {
        TransitLogo(product: product, operatorName: operatorName)
    }

    /// Agency names as Transitous reports them on the boards of the bigger cities (#350).
    @Test func recognisesCityNetworks() {
        #expect(logo(.subway, "Berliner Verkehrsbetriebe") == .uBahnBerlin)
        #expect(logo(.subway, "BVG") == .uBahnBerlin)
        #expect(logo(.subway, "Hochbahn U-Bahn") == .uBahnHamburg)
        #expect(logo(.subway, "Hamburger Hochbahn AG") == .uBahnHamburg)
        #expect(logo(.subway, "U-Bahn München") == .uBahnMuenchen)
        #expect(logo(.subway, "Münchner Verkehrsgesellschaft mbH") == .uBahnMuenchen)
        #expect(logo(.subway, "U-Bahn Nürnberg") == .uBahnNuernberg)
        #expect(logo(.subway, "VAG Verkehrs-Aktiengesellschaft Nürnberg") == .uBahnNuernberg)
        #expect(logo(.subway, "Stadtwerke Verkehrsgesellschaft Frankfurt") == .uBahnFrankfurt)
        #expect(logo(.subway, "Wiener Linien GmbH & Co KG") == .uBahnWien)
        #expect(logo(.subway, "Stadtbahn") == .stadtbahnStuttgart)
        #expect(logo(.subway, "SSB Stuttgarter Straßenbahnen AG") == .stadtbahnStuttgart)
    }

    @Test func otherSubwaysGetThePlainU() {
        #expect(logo(.subway, "üstra Hannoversche Verkehrsbetriebe AG") == .uBahn)
        #expect(logo(.subway, "Rheinbahn Stadtbahn") == .uBahn)
        #expect(logo(.subway, "DVG Strab") == .uBahn)
        #expect(logo(.subway, nil) == .uBahn)
    }

    @Test func sBahnsGetTheirS() {
        #expect(logo(.suburban, "S-Bahn Berlin GmbH") == .sBahn)
        #expect(logo(.suburban, "DB Regio AG S-Bahn Rhein-Main") == .sBahn)
        #expect(logo(.suburban, "DB Regio AG Bayern") == .sBahn)
        #expect(logo(.suburban, "S-Bahn Hannover (Transdev)") == .sBahn)
        #expect(logo(.suburban, nil) == .sBahn)
        #expect(logo(.suburban, "OEBB Personenverkehr AG Kundenservice") == .sBahnAustria)
        #expect(logo(.suburban, "Salzburg AG (Salzburger Lokalbahn)") == .sBahnAustria)
        // S-Bahn Zürich and Copenhagen's S-tog aren't S-Bahns with DB's "S".
        #expect(logo(.suburban, "Schweizerische Bundesbahnen SBB") == nil)
        #expect(logo(.suburban, "DSB") == nil)
    }

    @Test func otherProductsHaveNoLogo() {
        #expect(logo(.tram, "Berliner Verkehrsbetriebe") == nil)
        #expect(logo(.regional, "DB Regio AG NRW") == nil)
        #expect(logo(.bus, "Hochbahn U-Bahn") == nil)
        #expect(Line(name: "S9", number: nil, product: .suburban, operatorName: "S-Bahn Berlin GmbH").transitLogo == .sBahn)
        #expect(Line(name: "U2", number: nil, product: .subway, operatorName: "Berliner Verkehrsbetriebe").transitLogo == .uBahnBerlin)
    }

    /// Every logo needs its image in the app's asset catalog, else the tile would stay empty.
    @Test func everyTransitLogoHasAnImage() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appending(path: "BetterBahn/Assets.xcassets").path) {
            try #require(dir.path != "/", "repository root not found")
            dir.deleteLastPathComponent()
        }
        let logos = dir.appending(path: "BetterBahn/Assets.xcassets/TransitLogos")
        for logo in TransitLogo.allCases {
            let pdf = logos.appending(path: "\(logo.assetName).imageset/\(logo.assetName).pdf")
            #expect(FileManager.default.fileExists(atPath: pdf.path), "\(logo)")
        }
    }
}

@Suite struct OperatorBrandTests {
    /// Agency names as Transitous reports them on German, Swiss and Austrian boards (#166).
    @Test func recognisesFeedAgencyNames() {
        let expected: [String: OperatorBrand] = [
            "DB Fernverkehr AG": .db, "DB Fernverkehr (Codesharing)": .db, "DB Regio AG NRW": .dbregio, "DB Regio AG": .dbregio,
            "DB Regio AG S-Bahn München": .sbahn, "DB RegioNetz Verkehrs GmbH Kurhessenbahn": .db,
            "Deutsche Bahn AG": .db, "S-Bahn Hamburg": .sbahn, "S-Bahn Berlin GmbH": .sbahn,
            "DB Regio AG S-Bahn Rhein-Main": .sbahn, "DB Regio AG S-Bahn Stuttgart": .sbahn,
            "DB Regio AG Südost": .dbregio, "DB Regio AG Bayern": .dbregio,
            "S-Bahn Hannover (Transdev)": .transdev, "S-Bahn Hannover": .transdev,
            "Schweizerische Bundesbahnen SBB": .sbb, "SBB GmbH (Grenzverkehr)": .sbb,
            "Schweizerische Südostbahn (sob)": .sob, "THURBO": .thurbo, "BLS AG (bls)": .bls,
            "OEBB Personenverkehr AG Kundenservice": .oebb, "Österreichische Bundesbahnen": .oebb, "ÖBB": .oebb,
            "FlixTrain-de": .flixtrain, "National Express": .nationalexpress, "NordWestBahn": .nordwestbahn,
            "Nordbahn Eisenbahngesellschaft": .nordbahn, "erixx": .erixx, "metronom": .metronom, "enno": .enno,
            "Ostdeutsche Eisenbahn GmbH": .odeg, "ODEG Ostdeutsche Eisenbahn GmbH": .odeg,
            "cantus Verkehrsgesellschaft": .cantus, "agilis": .agilis, "agilis-Schnellzug": .agilis,
            "Arverio Bayern GmbH": .arverio, "Südwestdeutsche Verkehrs-AG": .sweg,
            "alex - Die Länderbahn GmbH DLB": .alex, "trilex - Die Länderbahn GmbH DLB1": .laenderbahn,
            "oberpfalzbahn - Die Länderbahn GmbH DLB": .laenderbahn, "MittelrheinBahn (Trans Regio)": .transregio,
            "Süd-Thüringen-Bahn": .suedthueringenbahn, "Süd-Thüringen-Bahn Express": .suedthueringenbahn,
            "Erfurter Bahn": .erfurterbahn, "Hessische Landesbahn GmbH": .hlb, "Bayerische Regiobahn": .brb,
            "Mitteldeutsche Regiobahn": .mrb, "Abellio Rail Mitteldeutschland GmbH": .abellio,
            "vlexx": .vlexx, "vlexx1": .vlexx, "Eurobahn": .eurobahn, "WestfalenBahn": .westfalenbahn,
            "NS International": .ns, "European Sleeper": .europeansleeper, "PKP Intercity": .pkpic,
            "PolRegio": .polregio, "Raaberbahn AG GYSEV Zrt.": .gysev,
            "Železničná spoločnosť Slovensko, a.s.": .zssk, "DSB": .dsb, "DSB (Danske Statsbaner)": .dsb, "Dänische Staatsbahnen": .dsb,
        ]
        for (name, brand) in expected {
            #expect(OperatorBrand(operatorName: name) == brand, "\(name)")
        }
    }

    @Test func unknownOperatorsKeepTheIcon() {
        for name in ["SÜWEX", "KVG Tram", "VIAS Rail GmbH", "BördeBus Verkehrsgesellschaft mbH", "MAV", "", "Transnetz"] {
            #expect(OperatorBrand(operatorName: name) == nil, "\(name)")
        }
        #expect(Line(name: "RE 1", number: nil, product: .regionalExpress, operatorName: nil).operatorBrand == nil)
        #expect(Line(name: "ICE 1", number: "1", product: .highSpeed, operatorName: "DB Fernverkehr AG").operatorBrand == .db)
    }

    @Test func shortensLongOperatorNames() {
        #expect(OperatorBrand.displayName(for: "ODEG Ostdeutsche Eisenbahn GmbH") == "ODEG")
        #expect(OperatorBrand.displayName(for: "Ostdeutsche Eisenbahn GmbH") == "ODEG")
        #expect(OperatorBrand.displayName(for: "S-Bahn Hannover (Transdev)") == "Transdev")
        #expect(OperatorBrand.displayName(for: "S-Bahn Hannover") == "Transdev")
        #expect(OperatorBrand.displayName(for: "Transdev Rhein-Ruhr") == "Transdev Rhein-Ruhr")
        #expect(OperatorBrand.displayName(for: "DB Regio AG S-Bahn München") == "DB Regio AG S-Bahn München")
        #expect(OperatorBrand.displayName(for: "DB Regio AG Nordost") == "DB Regio AG Nordost")
        #expect(OperatorBrand.displayName(for: "VIAS Rail GmbH") == "VIAS Rail GmbH")
    }

    /// Every brand needs its logo in the app's asset catalog, else it would silently keep the icon.
    @Test func everyBrandHasALogo() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appending(path: "BetterBahn/Assets.xcassets").path) {
            try #require(dir.path != "/", "repository root not found")
            dir.deleteLastPathComponent()
        }
        let operators = dir.appending(path: "BetterBahn/Assets.xcassets/Operators")
        for brand in OperatorBrand.allCases {
            let png = operators.appending(path: "\(brand.assetName).imageset/\(brand.assetName)@3x.png")
            #expect(FileManager.default.fileExists(atPath: png.path), "\(brand)")
        }
    }

    /// bahn.de lists one "BEF" attribute per operator, with its section on trains run by several.
    @Test func parsesOperatorsFromBahnDeAttributes() throws {
        let details = """
        {"halte": [], "zugattribute": [
          {"kategorie": "BEFÖRDERER", "key": "BEF", "value": "DB Fernverkehr AG", "teilstreckenHinweis": "(Berlin Hbf - Bad Schandau)"},
          {"kategorie": "BORDBISTRO", "key": "BR", "value": "Bordrestaurant"},
          {"kategorie": "BEFÖRDERER", "key": "BEF", "value": "České dráhy, a.s.", "teilstreckenHinweis": "(Děčín hl.n. - Praha hl.n.)"},
          {"kategorie": "BEFÖRDERER", "key": "BEF", "value": "DB Fernverkehr AG", "teilstreckenHinweis": "(Berlin Hbf - Bad Schandau)"}
        ]}
        """
        let decoded = try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(details.utf8))
        let operators = BahnDeClient.operators(in: decoded.zugattribute ?? [])
        #expect(operators == [
            TrainOperator(name: "DB Fernverkehr AG", section: .init(from: "Berlin Hbf", to: "Bad Schandau")),
            TrainOperator(name: "České dráhy, a.s.", section: .init(from: "Děčín hl.n.", to: "Praha hl.n.")),
        ])
        #expect(BahnDeClient.section("(Berlin-Spandau - Dresden-Neustadt)") == .init(from: "Berlin-Spandau", to: "Dresden-Neustadt"))
        #expect(BahnDeClient.section("Berlin Hbf") == nil)
        // Older responses without attributes still decode.
        #expect(try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(#"{"halte": []}"#.utf8)).zugattribute == nil)
    }

    /// Real RJ 171 Hamburg-Altona → Praha hl.n. (bahn.de journey details, 2026-10-07, shortened): no
    /// "BEF" attribute at all, but each stop's `adminID` – "80" (DB) up to Bad Schandau, "54" (ČD) after.
    @Test func operatorsFromTheStopsAdministration() throws {
        let details = #"""
        {"zugName": "RJ 171", "zugattribute": [{"kategorie": "BORDBISTRO", "key": "BR", "value": "Bordrestaurant"}], "halte": [
          {"id": "A=1@O=Berlin Hbf@X=13369549@Y=52525589@U=80@L=8098160@", "extId": "8098160", "name": "Berlin Hbf", "adminID": "80", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T07:23:00"}, "abfahrt": {"sollzeit": "2026-10-07T07:28:00"}},
          {"id": "A=1@O=Dresden Hbf@X=13732039@Y=51040562@U=80@L=8010085@", "extId": "8010085", "name": "Dresden Hbf", "adminID": "80", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T09:07:00"}, "abfahrt": {"sollzeit": "2026-10-07T09:10:00"}},
          {"id": "A=1@O=Bad Schandau@X=14137542@Y=50919289@U=80@L=8010022@", "extId": "8010022", "name": "Bad Schandau", "adminID": "80", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T09:35:00"}, "abfahrt": {"sollzeit": "2026-10-07T09:37:00"}},
          {"id": "A=1@O=Decin hl.n.@X=14201249@Y=50773412@U=80@L=5400003@", "extId": "5400003", "name": "Decin hl.n.", "adminID": "54", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T09:53:00"}, "abfahrt": {"sollzeit": "2026-10-07T09:57:00"}},
          {"id": "A=1@O=Praha hl.n.@X=14436038@Y=50083058@U=80@L=5400014@", "extId": "5400014", "name": "Praha hl.n.", "adminID": "54", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T11:25:00"}}
        ]}
        """#
        let decoded = try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(details.utf8))
        #expect(BahnDeClient.operators(in: decoded.zugattribute ?? []).isEmpty)
        let operators = BahnDeClient.operators(byAdministration: decoded.halte)
        #expect(operators == [
            TrainOperator(name: "DB Fernverkehr AG", section: .init(from: "Berlin Hbf", to: "Bad Schandau")),
            TrainOperator(name: "České dráhy, a.s.", section: .init(from: "Decin hl.n.", to: "Praha hl.n.")),
        ])
        #expect(operators.map { OperatorBrand(operatorName: $0.name) } == [.db, .cd])

        let stops = decoded.halte.compactMap(JourneyStop.init)
        func time(_ text: String) throws -> TimeInfo { TimeInfo(planned: try #require(BahnDeClient.parseBerlinTime(text)), actual: nil) }
        func station(_ name: String, _ lat: Double, _ lon: Double) -> Station {
            Station(id: "t:\(name)", name: name, coordinate: Coordinate(latitude: lat, longitude: lon), evaNumber: nil, source: .transitous)
        }
        let berlin = station("S+U Berlin Hauptbahnhof", 52.5252, 13.3694)
        func leg(to destination: Station, arriving: String) throws -> Leg {
            Leg(origin: berlin, destination: destination, departure: try time("2026-10-07T07:28:00"), arrival: try time(arriving),
                departurePlatform: nil, arrivalPlatform: nil, tripId: "rj", line: Line(name: "RJ 171", number: "171", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        let toDresden = try leg(to: station("Dresden Hbf", 51.0405, 13.7320), arriving: "2026-10-07T09:07:00")
        let toPraha = try leg(to: station("Praha hl.n.", 50.0830, 14.4360), arriving: "2026-10-07T11:25:00")
        #expect(BahnDeClient.operators(operators, riding: toDresden, stops: stops) == [TrainOperator(name: "DB Fernverkehr AG")])
        #expect(BahnDeClient.operators(operators, riding: toPraha, stops: stops) == operators)

        // The route marks where the train changes hands: DB at the start and at Bad Schandau, ČD at Děčín.
        func stopover(_ station: Station, _ arrival: String?, _ departure: String?) throws -> Stopover {
            Stopover(station: station, arrival: try arrival.map(time), departure: try departure.map(time),
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        let route = [
            try stopover(berlin, "2026-10-07T07:23:00", "2026-10-07T07:28:00"),
            try stopover(station("Dresden Hbf", 51.0405, 13.7320), "2026-10-07T09:07:00", "2026-10-07T09:10:00"),
            try stopover(station("Bad Schandau", 50.9193, 14.1375), "2026-10-07T09:35:00", "2026-10-07T09:37:00"),
            try stopover(station("Děčín hl.n.", 50.7734, 14.2012), "2026-10-07T09:53:00", "2026-10-07T09:57:00"),
            try stopover(station("Praha hl.n.", 50.0830, 14.4360), "2026-10-07T11:25:00", nil),
        ]
        #expect(BahnDeClient.operatorStops(operators, stops: stops, stopovers: route) == [
            route[0].id: ["DB Fernverkehr AG"], route[2].id: ["DB Fernverkehr AG"], route[3].id: ["České dráhy, a.s."],
        ])
        #expect(BahnDeClient.operatorStops([TrainOperator(name: "DB Fernverkehr AG")], stops: stops, stopovers: route).isEmpty)

        // A train run by one railway throughout keeps the feed's operator, and an unknown code isn't guessed.
        #expect(BahnDeClient.operators(byAdministration: Array(decoded.halte.prefix(3))).isEmpty)
        var unknown = decoded.halte
        unknown[4].adminID = "99"
        #expect(BahnDeClient.operators(byAdministration: unknown).isEmpty)
    }

    /// RJ 383 København H → Praha hl.n. is run by DSB, DB and ČD. Attributes naming only one of them
    /// don't hide the others the stops' railways name; attributes naming them all are kept.
    @Test func operatorsFromTheStopsWhenTheAttributesNameFewer() throws {
        func details(_ attributes: String) throws -> BahnDeClient.JourneyDetails {
            let json = """
            {"zugattribute": [\(attributes)], "halte": [
              {"name": "København H", "adminID": "86", "kategorie": "RJ", "abfahrt": {"sollzeit": "2026-10-07T06:22:00"}},
              {"name": "Padborg st", "adminID": "86", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T09:03:00"}, "abfahrt": {"sollzeit": "2026-10-07T09:13:00"}},
              {"name": "Flensburg", "adminID": "80", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T09:25:00"}, "abfahrt": {"sollzeit": "2026-10-07T09:27:00"}},
              {"name": "Bad Schandau", "adminID": "80", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T15:35:00"}, "abfahrt": {"sollzeit": "2026-10-07T15:37:00"}},
              {"name": "Decin hl.n.", "adminID": "54", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T15:53:00"}, "abfahrt": {"sollzeit": "2026-10-07T15:57:00"}},
              {"name": "Praha hl.n.", "adminID": "54", "kategorie": "RJ", "ankunft": {"sollzeit": "2026-10-07T17:25:00"}}
            ]}
            """
            return try JSONDecoding.decoder.decode(BahnDeClient.JourneyDetails.self, from: Data(json.utf8))
        }
        let onlyDSB = try details(#"{"key": "BEF", "value": "DSB", "teilstreckenHinweis": "(København H - Padborg st)"}"#)
        #expect(BahnDeClient.operators(of: onlyDSB) == [
            TrainOperator(name: "DSB", section: .init(from: "København H", to: "Padborg st")),
            TrainOperator(name: "DB Fernverkehr AG", section: .init(from: "Flensburg", to: "Bad Schandau")),
            TrainOperator(name: "České dráhy, a.s.", section: .init(from: "Decin hl.n.", to: "Praha hl.n.")),
        ])
        #expect(BahnDeClient.operators(of: onlyDSB).map { OperatorBrand(operatorName: $0.name) } == [.dsb, .db, .cd])

        let all = try details(#"""
            {"key": "BEF", "value": "DSB", "teilstreckenHinweis": "(København H - Padborg st)"},
            {"key": "BEF", "value": "DB Fernverkehr AG", "teilstreckenHinweis": "(Flensburg - Bad Schandau)"},
            {"key": "BEF", "value": "České dráhy, a.s.", "teilstreckenHinweis": "(Děčín hl.n. - Praha hl.n.)"}
            """#)
        #expect(BahnDeClient.operators(of: all).map(\.name) == ["DSB", "DB Fernverkehr AG", "České dráhy, a.s."])
        #expect(BahnDeClient.operators(of: all)[2].section?.from == "Děčín hl.n.")
    }

    /// Real RJ 383 København H → Praha hl.n. (bahn.de journey details, 2026-10-07, shortened): no
    /// "BEF" attribute and no `adminID`, while bahn.de's page names DSB, DB Fernverkehr and ČD. The
    /// stations' numbers give their country (86, 80, 54).
    @Test func operatorsFromTheStationsCountries() throws {
        let details = try fixture("bahnde-fahrt-rj383", as: BahnDeClient.JourneyDetails.self)
        let operators = BahnDeClient.operators(of: details)
        #expect(operators == [
            TrainOperator(name: "DSB", section: .init(from: "Koebenhavn H", to: "Padborg st")),
            TrainOperator(name: "DB Fernverkehr AG", section: .init(from: "Schleswig", to: "Bad Schandau")),
            TrainOperator(name: "České dráhy, a.s.", section: .init(from: "Decin hl.n.", to: "Praha hl.n.")),
        ])
        #expect(operators.map { OperatorBrand(operatorName: $0.name) } == [.dsb, .db, .cd])
        #expect(BahnDeClient.operators(of: details, feedOperator: "DSB") == operators)
        #expect(BahnDeClient.operators(of: details, feedOperator: "Dänische Staatsbahnen") == operators)

        // A train the feed says someone else runs (Die Länderbahn's trilex to Liberec, RegioJet, an operator
        // the app doesn't know) keeps the feed's operator: the countries only stand for national railways.
        #expect(BahnDeClient.operators(of: details, feedOperator: "trilex - Die Länderbahn GmbH DLB").isEmpty)
        #expect(BahnDeClient.operators(of: details, feedOperator: "RegioJet a.s.").isEmpty)
        #expect(BahnDeClient.operators(of: details, feedOperator: "European Sleeper").isEmpty)

        // A train ending at the first stop abroad stays its own railway's.
        let toDecin = Array(details.halte.filter { $0.extId?.hasPrefix("80") == true }) + [details.halte[13]]
        #expect(BahnDeClient.operators(byAdministration: toDecin, trainName: "RJ 383").isEmpty)
    }

    /// RJ 383 on 2026-10-07: Transitous had no delay at Bad Schandau (and DB Timetables none either),
    /// bahn.de +57. Its live times win at the leg's ends and stops; a stop it doesn't know keeps its own.
    @Test func appliesBahnDeLiveTimes() throws {
        let details = try fixture("bahnde-fahrt-rj383", as: BahnDeClient.JourneyDetails.self)
        let stops = details.halte.compactMap(JourneyStop.init)
        func date(_ text: String) throws -> Date { try #require(JSONDecoding.parseISODate(text)) }
        func station(_ name: String, _ lat: Double, _ lon: Double) -> Station {
            Station(id: "t:\(name)", name: name, coordinate: Coordinate(latitude: lat, longitude: lon), evaNumber: nil, source: .transitous)
        }
        let schandau = Stopover(station: station("Bad Schandau Nationalparkbahnhof", 50.91921, 14.137704),
                                arrival: TimeInfo(planned: try date("2026-10-07T13:35:00Z"), actual: try date("2026-10-07T13:33:00Z")),
                                departure: TimeInfo(planned: try date("2026-10-07T13:37:00Z"), actual: try date("2026-10-07T13:35:00Z")),
                                arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        let elsewhere = Stopover(station: station("Pirna", 50.9622, 13.9426),
                                 arrival: TimeInfo(planned: try date("2026-10-07T13:20:00Z"), actual: try date("2026-10-07T13:21:00Z")),
                                 departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        let leg = Leg(origin: station("S+U Berlin Hauptbahnhof", 52.5252, 13.3694), destination: station("Praha hl.n.", 50.0830, 14.4360),
                      departure: TimeInfo(planned: try date("2026-10-07T11:28:00Z"), actual: nil),
                      arrival: TimeInfo(planned: try date("2026-10-07T15:25:00Z"), actual: try date("2026-10-07T15:25:00Z")),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "rj", line: Line(name: "RJ 383", number: "383", product: .highSpeed, operatorName: "DSB"),
                      direction: nil, isWalking: false, cancelled: false, stopovers: [elsewhere, schandau], remarks: [], source: .transitous)

        let live = BahnDeClient.applyingLiveTimes(from: stops, to: leg)
        #expect(live.departure.delayMinutes == 62)
        #expect(live.arrival.delayMinutes == 57)
        #expect(live.stopovers[1].arrival?.delayMinutes == 57)
        #expect(live.stopovers[1].departure?.delayMinutes == 57)
        #expect(live.stopovers[0].arrival?.delayMinutes == 1)
    }

    /// Berlin → Praha is run by DB and ČD; riding only to Dresden shows DB alone, riding to Praha both.
    @Test func narrowsOperatorsToTheLegsSection() throws {
        let start = try #require(JSONDecoding.parseISODate("2026-10-08T07:00:00Z"))
        func at(_ minutes: Double) -> TimeInfo { TimeInfo(planned: start.addingTimeInterval(minutes * 60), actual: nil) }
        func station(_ name: String) -> Station { Station(id: "t:\(name)", name: name, coordinate: nil, evaNumber: nil, source: .transitous) }
        let stops = [
            JourneyStop(evaNumber: "8011160", name: "Berlin Hbf", departure: at(0)),
            JourneyStop(evaNumber: "8010085", name: "Dresden Hbf", arrival: at(110), departure: at(115)),
            JourneyStop(evaNumber: "8010022", name: "Bad Schandau", arrival: at(140), departure: at(141)),
            JourneyStop(evaNumber: "5400019", name: "Děčín hl.n.", arrival: at(155), departure: at(157)),
            JourneyStop(evaNumber: "5400014", name: "Praha hl.n.", arrival: at(250)),
        ]
        let operators = [
            TrainOperator(name: "DB Fernverkehr AG", section: .init(from: "Berlin Hbf", to: "Bad Schandau")),
            TrainOperator(name: "České dráhy, a.s.", section: .init(from: "Bad Schandau", to: "Praha hl.n.")),
        ]
        func leg(_ from: String, _ fromMinutes: Double, _ to: String, _ toMinutes: Double) -> Leg {
            Leg(origin: station(from), destination: station(to), departure: at(fromMinutes), arrival: at(toMinutes),
                departurePlatform: nil, arrivalPlatform: nil, tripId: "ec", line: Line(name: "EC 171", number: "171", product: .longDistance, operatorName: "DB Fernverkehr AG"),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }

        #expect(BahnDeClient.operators(operators, riding: leg("Berlin Hbf", 0, "Praha hl.n.", 250), stops: stops) == operators)
        #expect(BahnDeClient.operators(operators, riding: leg("Berlin Hbf", 0, "Dresden Hbf", 110), stops: stops)
                    == [TrainOperator(name: "DB Fernverkehr AG")])
        #expect(BahnDeClient.operators(operators, riding: leg("Děčín hl.n.", 157, "Praha hl.n.", 250), stops: stops)
                    == [TrainOperator(name: "České dráhy, a.s.")])
        // A leg bahn.de's stops don't show keeps every operator rather than guessing.
        #expect(BahnDeClient.operators(operators, riding: leg("Wien Hbf", 0, "Praha hl.n.", 250), stops: stops) == operators)
    }

    /// ICE 101 Berlin Hbf → Dortmund Hbf: real bahn.de stops (`halte` of a journey search on 2024-12-18, from
    /// db-vendo-client's `dbweb-refresh-journey.json` fixture, ISC license), with one change: Hannover Hbf's
    /// 2nd class raised from 1 to 3, so the section matters. Each stop's level is for the train leaving it.
    @Test func occupancyForTheLegsSection() throws {
        let details = try fixture("bahnde-fahrt-ice101", as: BahnDeClient.JourneyDetails.self)
        let stops = details.halte.compactMap(JourneyStop.init)
        #expect(stops.first?.occupancy.isEmpty == true)  // level 0: no forecast
        #expect(stops[2].occupancy == [.first: .low, .second: .low])

        func time(_ text: String) throws -> TimeInfo { TimeInfo(planned: try #require(BahnDeClient.parseBerlinTime(text)), actual: nil) }
        func station(_ name: String) -> Station { Station(id: "t:\(name)", name: name, coordinate: nil, evaNumber: nil, source: .transitous) }
        func leg(_ from: String, _ departure: String, _ to: String, _ arrival: String) throws -> Leg {
            Leg(origin: station(from), destination: station(to), departure: try time(departure), arrival: try time(arrival),
                departurePlatform: nil, arrivalPlatform: nil, tripId: "ice", line: Line(name: "ICE 101", number: "101", product: .highSpeed, operatorName: nil),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }

        // Only level 0 on the way: nothing to show.
        #expect(BahnDeClient.occupancy(of: try leg("Berlin Hbf", "2024-12-18T00:22:00", "Berlin Zoologischer Garten", "2024-12-18T00:26:00"),
                                       stops: stops) == nil)
        // The exit's own level is for the ride after it.
        let toHannover = try #require(BahnDeClient.occupancy(of: try leg("Berlin Hbf", "2024-12-18T00:22:00", "Hannover Hbf", "2024-12-18T03:09:00"),
                                                             stops: stops))
        #expect(toHannover.level(for: .second) == .low)
        let toBielefeld = try #require(BahnDeClient.occupancy(of: try leg("Berlin Hbf", "2024-12-18T00:22:00", "Bielefeld Hbf", "2024-12-18T04:26:00"),
                                                              stops: stops))
        #expect(toBielefeld.level(for: .second) == .high)
        #expect(toBielefeld.level(for: .first) == .low)
        #expect(toBielefeld.otherLevels(than: .second).map(\.level) == [.low])
        // A leg bahn.de's stops don't show gets no forecast rather than the whole train's.
        #expect(BahnDeClient.occupancy(of: try leg("Köln Hbf", "2024-12-18T00:22:00", "Bielefeld Hbf", "2024-12-18T04:26:00"), stops: stops) == nil)

        // The train view: the whole run, or from the picked stops.
        #expect(BahnDeClient.occupancy(in: stops, boarding: nil, exit: nil)?.level(for: .second) == .high)
        let minden = Stopover(station: station("Minden(Westf)"), arrival: try time("2024-12-18T03:59:00"), departure: try time("2024-12-18T04:00:00"),
                              arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        #expect(BahnDeClient.occupancy(in: stops, boarding: minden, exit: nil)?.level(for: .second) == .low)
        let elsewhere = Stopover(station: station("Köln Hbf"), arrival: nil, departure: try time("2024-12-18T04:00:00"),
                                 arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        #expect(BahnDeClient.occupancy(in: stops, boarding: elsewhere, exit: nil) == nil)

        // A journey shows its fullest leg.
        #expect(OccupancyForecast.highest([toHannover, nil, toBielefeld], in: .second) == .high)
        #expect(OccupancyForecast.highest([nil], in: .second) == nil)
    }

    /// DB's levels and texts (bahn.de's `auslastungstexte`): 0 is no forecast, 99 is the highest.
    @Test func occupancyLevels() throws {
        #expect(OccupancyLevel(stufe: 0) == nil)
        #expect(OccupancyLevel(stufe: nil) == nil)
        #expect(OccupancyLevel(stufe: 5) == nil)
        #expect(OccupancyLevel(stufe: 3)?.text == "Hohe Auslastung erwartet")
        #expect(OccupancyLevel(stufe: 99) == .exceptionalInBothClasses)
        #expect(OccupancyLevel.exceptionalInBothClasses > .exceptional)
        #expect(OccupancyLevel.exceptional.text == "Außergewöhnlich hohe Auslastung erwartet")
        #expect(OccupancyLevel.exceptional.isExceptional && !OccupancyLevel.high.isExceptional)

        // Journey details without the field (RJ 383, 2026-10-07) have no forecast.
        let details = try fixture("bahnde-fahrt-rj383", as: BahnDeClient.JourneyDetails.self)
        #expect(details.halte.compactMap(JourneyStop.init).allSatisfy { $0.occupancy.isEmpty })
        #expect(BahnDeClient.occupancy(in: details.halte.compactMap(JourneyStop.init), boarding: nil, exit: nil) == nil)
    }
}

private final class RE3318NoChangesProtocol: RE3318Protocol, @unchecked Sendable {
    override class var fchgPasewalk: String? { nil }
}

private final class HamburgBoardProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Data(#"{"entries": [{"journeyId": "rj", "zeit": "2026-09-30T05:34:00", "verkehrmittel": {"name": "RJ 171"}}]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class MainStationGeocodeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let text = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "text" }?.value
        let potsdam = #"[{"name":"Deutschland","adminLevel":2},{"name":"Brandenburg","adminLevel":4},{"name":"Potsdam","adminLevel":6,"default":true}]"#
        let body = text == "Potsdam Hbf"
            ? #"[{"type":"STOP","id":"potsdamHbf","name":"S Potsdam Hauptbahnhof","lat":52.391,"lon":13.067,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL","SUBURBAN"],"importance":0.0038,"areas":\#(potsdam)},"#
                + #"{"type":"STOP","id":"erfurtHbf","name":"Erfurt, Hauptbahnhof","lat":50.972,"lon":11.038,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.0059}]"#
            : #"[{"type":"STOP","id":"golm","name":"Potsdam, Golm Bhf","lat":52.409,"lon":12.970,"country":"DE","modes":["REGIONAL_RAIL","BUS"],"importance":0.0008,"areas":\#(potsdam)}]"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// "Po Hbf" answers at once, "Po Bahnhof" only after 5 s, everything else with nothing.
private final class SlowExtraGeocodeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private let stopped = Mutex(false)
    /// Set once the slow "Po Bahnhof" answer is due, whether or not the request was still waiting for it.
    static let answeredSlowly = Mutex(false)
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        let text = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "text" }?.value ?? ""
        let body = text == "Po Hbf"
            ? #"[{"type":"STOP","id":"potsdamHbf","name":"S Potsdam Hauptbahnhof","lat":52.391,"lon":13.067,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.0038}]"#
            : "[]"
        let finish: @Sendable () -> Void = { [self] in
            guard !stopped.withLock({ $0 }) else { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        if text == "Po Bahnhof" {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                Self.answeredSlowly.withLock { $0 = true }
                finish()
            }
        } else {
            finish()
        }
    }
}

/// Geocode answers for `searchStationsAsksForStationsInTheNearbyTownAndAliases`.
private final class NearbyGeocodeProtocol: URLProtocol, @unchecked Sendable {
    static let requestedTexts = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let text = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "text" }?.value ?? ""
        Self.requestedTexts.withLock { $0.append(text) }
        let berlin = #"[{"name":"Deutschland","adminLevel":2},{"name":"Berlin","adminLevel":4,"default":true}]"#
        let body = switch text {
        case "ost":
            #"[{"type":"STOP","id":"ulmOst","name":"Ulm Ost","lat":48.407,"lon":9.995,"country":"DE","modes":["REGIONAL_RAIL"],"importance":0.00025}]"#
        case "Berlin ost":
            #"[{"type":"STOP","id":"ostbf","name":"Berlin Ostbf","lat":52.510,"lon":13.435,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL","SUBURBAN"],"importance":0.0057,"areas":\#(berlin)},"#
                + #"{"type":"STOP","id":"hbf","name":"Berlin Hbf","lat":52.525,"lon":13.369,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.02,"areas":\#(berlin)}]"#
        case "ber":
            #"[{"type":"STOP","id":"bern","name":"Bern","lat":46.949,"lon":7.439,"country":"CH","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.0518}]"#
        case "Flughafen BER":
            #"[{"type":"STOP","id":"ber","name":"Flughafen BER","lat":52.365,"lon":13.510,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL","SUBURBAN"],"importance":0.0033},"#
                + #"{"type":"STOP","id":"zrh","name":"Zürich Flughafen","lat":47.450,"lon":8.562,"country":"CH","modes":["LONG_DISTANCE"],"importance":0.019}]"#
        case "Be Hbf":
            #"[{"type":"STOP","id":"berlinHbf","name":"Berlin Hauptbahnhof","lat":52.525,"lon":13.369,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.02},"#
                + #"{"type":"STOP","id":"erfurtHbf","name":"Erfurt, Hauptbahnhof","lat":50.972,"lon":11.038,"country":"DE","modes":["LONG_DISTANCE","REGIONAL_RAIL"],"importance":0.0059}]"#
        default:
            "[]"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// 404 for Berlin Hbf's upper level, the fixture's coach sequence for its lower level.
private final class LowerLevelSequenceProtocol: URLProtocol, @unchecked Sendable {
    static let requestedEVAs = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let eva = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "evaNumber" })?.value ?? ""
        Self.requestedEVAs.withLock { $0.append(eva) }
        let found = eva == "8098160"
        let body = found
            ? (try? Data(contentsOf: Bundle.module.url(forResource: "bahnde-vehicle-sequence", withExtension: "json", subdirectory: "Fixtures")!)) ?? Data()
            : Data(#"{"code":"WEB_RBL_NOTFOUND","status":"ERROR"}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: found ? 200 : 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// bahn.de's seat picker: ICE 593 only under Berlin Hbf's lower level (422 at the upper one), ICE 595 booked out
/// (409), any other train unknown (422).
private final class SeatPickerProtocol: URLProtocol, @unchecked Sendable {
    static let origins = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let json = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "data" }?.value ?? ""
        let data = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        let details = (data?["buchungskontext"] as? [String: Any])?["buchungsKontextDaten"] as? [String: Any]
        let origin = (details?["abfahrtHalt"] as? [String: String])?["locationId"] ?? ""
        Self.origins.withLock { $0.append(origin) }
        let train = details?["zugnummer"] as? String
        let status = train == "595" ? 409 : train == "593" && origin == "8098160" ? 200 : 422
        let body = status == 200
            ? (try? Data(contentsOf: Bundle.module.url(forResource: "bahnde-gsd-ice593", withExtension: "html", subdirectory: "Fixtures")!)) ?? Data()
            : Data(#"<html><script type='application/json' id='ssr_data'>{"type":"error","errorCode":"HttpError"}</script></html>"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Fails every request: for tests that must not reach the network.
private final class NoNetworkProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
