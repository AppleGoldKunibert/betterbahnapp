import Foundation
import Synchronization
import Testing
@testable import BetterBahnKit

@Suite struct TraewellingAuthTests {
    private let redirectURI = "https://betterbahn.betterbahn.workers.dev/oauth/traewelling/callback"

    @Test func defaultHTTPSCallback() {
        let config = TraewellingConfig(clientID: "public-client")
        #expect(config.redirectURI == redirectURI)
        #expect(config.callbackHost == "betterbahn.betterbahn.workers.dev")
        #expect(config.callbackPath == "/oauth/traewelling/callback")
        #expect(config.callbackScheme == "betterbahn")
    }

    @Test func callbackComponentsFollowRedirectURI() {
        var config = TraewellingConfig(clientID: "public-client")
        config.redirectURI = "https://example.com/another/callback"
        #expect(config.callbackHost == "example.com")
        #expect(config.callbackPath == "/another/callback")
    }

    @Test(arguments: ["", "not a URL", "http://example.com/callback", "example:/callback",
                      "https:///callback", "https://example.com", "https://exa mple.com/callback",
                      "https://example.com/call back", "https://user:password@example.com/callback",
                      "https://example.com/callback#fragment"])
    func invalidCallbacksAreRejected(_ redirectURI: String) {
        let config = TraewellingConfig(clientID: "public-client", redirectURI: redirectURI)
        #expect(config.callbackHost == nil)
        #expect(config.callbackPath == nil)
        #expect(OAuthError.invalidRedirectURI.localizedDescription.contains("HTTPS"))
    }

    @Test func authorizationRequestPreservesPKCEAndPublicClientParameters() throws {
        let config = TraewellingConfig(clientID: "public-client")
        let pkce = PKCE()
        let components = try #require(URLComponents(url: config.authorizeURL(pkce: pkce), resolvingAgainstBaseURL: false))
        let items = try #require(components.queryItems)
        let parameters = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(parameters == [
            "client_id": "public-client",
            "redirect_uri": redirectURI,
            "response_type": "code",
            "scope": "read-statuses write-statuses read-search write-likes read-notifications",
            "state": pkce.state,
            "code_challenge": pkce.challenge,
            "code_challenge_method": "S256",
        ])
        #expect(parameters["client_secret"] == nil)
    }

    /// #452: our server exchanges the code and keeps the login.
    @Test func ourServerExchangesTheCodeWithTheVerifier() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthTokenRequestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = TraewellingClient(
            config: TraewellingConfig(clientID: "public-client"),
            http: HTTPClient(session: session),
            store: TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        )
        let callback = try #require(URL(string: "betterbahn://oauth?code=test-code&state=test-state"))
        // The mock rejects the sign-in after inspecting it, so nothing is written to the Keychain.
        await #expect(throws: TransitError.http(status: 400, body: "{}")) {
            try await client.completeLogin(callbackURL: callback, pkce: PKCE(verifier: "test-verifier", state: "test-state"))
        }
        await #expect(throws: OAuthError.stateMismatch) {
            try await client.completeLogin(callbackURL: callback, pkce: PKCE(state: "wrong-state"))
        }
    }

    @Test func updateCheckinSendsBothManualTimeKeySpellings() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusUpdateRequestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(
            config: TraewellingConfig(clientID: "public-client"),
            http: HTTPClient(session: session),
            store: store
        )
        let departure = Date(timeIntervalSince1970: 1_700_000_000)
        let arrival = Date(timeIntervalSince1970: 1_700_003_600)
        _ = try await client.updateCheckin(statusId: 42, departure: departure, arrival: arrival)
    }
}

/// Real-world case: ICE 372 skipped Frankfurt (Main) Hbf on 2026-09-22 and picked up an unscheduled
/// stop at Frankfurt (Main) Süd instead — Träwelling's own timetable data never has a Zusatzhalt like
/// that, so a plain checkin from there always fails with `.tripNotFound` even though Träwelling knows
/// the train. `checkin(_:fromZusatzhalt:toNextRegularStop:)` is what bridges that gap: a short manual
/// trip for the Zusatzhalt hop, then an ordinary HAFAS-matched checkin from the next regular stop
/// onwards, end to end against a mocked Träwelling API.
@Suite struct TraewellingZusatzhaltCheckinTests {
    static let zusatzhaltDeparture = TimeInfo(planned: Date(timeIntervalSince1970: 1_790_161_140), actual: Date(timeIntervalSince1970: 1_790_163_484))
    static let nextRegularArrival = Date(timeIntervalSince1970: 1_790_161_680)
    static let nextRegularDeparture = Date(timeIntervalSince1970: 1_790_161_800)
    static let finalArrival = Date(timeIntervalSince1970: 1_790_170_000)

    @Test func bridgesTheZusatzhaltWithAManualTripThenChecksInNormally() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ZusatzhaltCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        let hanau = station("8000150", "Hanau Hbf", 50.1066, 8.9166)
        let leg = Leg(origin: station("8002041", "Frankfurt (Main) Süd", 50.0937, 8.6822),
                     destination: station("8098160", "Berlin Hbf", 52.5251, 13.3694),
                     departure: Self.zusatzhaltDeparture,
                     arrival: TimeInfo(planned: Self.finalArrival, actual: nil),
                     departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                     line: Line(name: "ICE 372", number: "372", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                     direction: "Berlin Hbf", isWalking: false, cancelled: false,
                     stopovers: [Stopover(station: hanau, arrival: nil, departure: nil, arrivalPlatform: nil, departurePlatform: nil, cancelled: false)],
                     remarks: [], source: .transitous)
        let draft = CheckinDraft(leg: leg, message: "unterwegs", visibility: .publicVisible, business: .privateTrip, toot: false)

        let iso = { (s: String) in JSONDecoding.parseISODate(s)! }
        let stops = [
            JourneyStop(evaNumber: "8002041", name: "Frankfurt (Main) Süd",
                        departure: TimeInfo(planned: iso("2026-09-22T11:19:00Z"), actual: iso("2026-09-22T11:58:04Z")), isAdditional: true),
            JourneyStop(evaNumber: "8000150", name: "Hanau Hbf",
                        arrival: TimeInfo(planned: iso("2026-09-22T11:28:00Z"), actual: iso("2026-09-22T12:07:20Z")),
                        departure: TimeInfo(planned: iso("2026-09-22T11:30:00Z"), actual: iso("2026-09-22T12:09:01Z"))),
        ]

        let result = try await client.checkin(draft, fromZusatzhalt: stops[0], toNextRegularStop: stops[1])

        #expect(result.statusId == 9002)
        #expect(result.points == 47)
        #expect(result.alsoOnThisConnection == 2)
        #expect(result.zusatzhaltHop?.statusId == 9001)
        #expect(result.zusatzhaltHop?.leg.origin.name == "Frankfurt (Main) Süd")
        #expect(result.zusatzhaltHop?.leg.destination.name == "Hanau Hbf")
    }
}

@Suite struct TraewellingErrorTests {
    @Test func onlyAValidationErrorAsksToFixTheInput() {
        #expect(TraewellingError.api(status: 422, message: "The body field must not be greater than 280 characters.").isInvalidInput)
        #expect(!TraewellingError.api(status: 500, message: nil).isInvalidInput)
        #expect(!TraewellingError.collision.isInvalidInput)
        #expect(!TraewellingError.tripNotFound("ICE 594").isInvalidInput)
    }
}

/// Real-world case: a manual trip from Hamburg Hbf started at the U-Bahn stop "Hauptbahnhof Süd",
/// because that stop lay closer to Transitous' coordinate than Träwelling's Hbf.
@Suite struct TraewellingStationMatchTests {
    static let hbf = TraewellingStation(id: 1, name: "Hamburg Hbf", latitude: 53.5530, longitude: 10.0060)
    static let uSued = TraewellingStation(id: 2, name: "Hauptbahnhof Süd, Hamburg", latitude: 53.5526, longitude: 10.0077)
    static let dammtor = TraewellingStation(id: 3, name: "Hamburg Dammtor", latitude: 53.5605, longitude: 9.9896)

    @Test func prefersTheSameNameOverACloserStop() {
        let ours = station("hh", "Hamburg Hbf", 53.5527, 10.0075, source: .transitous)
        let ranked = TraewellingClient.ranked([Self.dammtor, Self.uSued, Self.hbf], for: ours)
        #expect(ranked.map(\.0.id) == [1, 2, 3])
    }

    @Test func prefersTheSameEvaNumber() {
        var hbf = Self.hbf
        hbf.name = "Hamburg Hauptbahnhof (tief)"
        hbf.ibnr = "8002549"
        let ranked = TraewellingClient.ranked([Self.uSued, hbf], for: station("8002549", "Hamburg Hbf", 53.5527, 10.0075))
        #expect(ranked.first?.0.id == 1)
    }

    @Test func fallsBackToTheNearestStop() {
        // A same-named station far away doesn't count; without a name match the nearest wins.
        let elsewhere = TraewellingStation(id: 4, name: "Neustadt", latitude: 49.35, longitude: 8.14)
        let near = TraewellingStation(id: 5, name: "Neustadt (Holst)", latitude: 54.10, longitude: 10.81)
        let ranked = TraewellingClient.ranked([elsewhere, near], for: station("x", "Neustadt", 54.101, 10.812, source: .transitous))
        #expect(ranked.map(\.0.id) == [5, 4])
    }

    @Test func decodesTheIbnrAsNumberOrString() throws {
        let number = try JSONDecoding.decoder.decode(TraewellingStation.self, from: Data(#"{"id":1,"name":"Hamburg Hbf","ibnr":8002549}"#.utf8))
        #expect(number.ibnr == "8002549")
        let text = try JSONDecoding.decoder.decode(TraewellingStation.self, from: Data(#"{"id":1,"name":"Hamburg Hbf","ibnr":"8002549"}"#.utf8))
        #expect(text.ibnr == "8002549")
        let none = try JSONDecoding.decoder.decode(TraewellingStation.self, from: Data(#"{"id":1,"name":"Hamburg Hbf","ibnr":null}"#.utf8))
        #expect(none.ibnr == nil)
    }

    @Test func decodesWhetherThePointsSystemIsEnabled() throws {
        let off = try JSONDecoding.decoder.decode(TraewellingUser.self, from: Data(#"{"id":1,"displayName":"Gertrud","username":"gertrud","points":0,"pointsEnabled":false}"#.utf8))
        #expect(off.pointsEnabled == false)
        let on = try JSONDecoding.decoder.decode(TraewellingUser.self, from: Data(#"{"id":1,"displayName":"Gertrud","username":"gertrud","points":42,"pointsEnabled":true}"#.utf8))
        #expect(on.pointsEnabled == true)
        let missing = try JSONDecoding.decoder.decode(TraewellingUser.self, from: Data(#"{"id":1,"displayName":"Gertrud","username":"gertrud"}"#.utf8))
        #expect(missing.pointsEnabled == nil)
    }
}

/// Real-world case: the IC Zürich HB – Stuttgart Hbf is one run in Transitous, but Träwelling splits
/// it at the border into a Swiss trip ending in Singen (Hohentwiel) and a German one from there, so
/// Stuttgart was never on the trip found at Zürich and the checkin failed with `.stopNotOnTrip`.
/// Now each part is checked in one after the other.
@Suite struct TraewellingSplitTrainCheckinTests {
    static func time(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    static let zurich = station("8503000", "Zürich HB", 47.3782, 8.5402)
    static let schaffhausen = station("8503424", "Schaffhausen", 47.6981, 8.6325)
    static let singen = station("8000073", "Singen (Hohentwiel)", 47.7590, 8.8403)
    static let stuttgart = station("8000096", "Stuttgart Hbf", 48.7843, 9.1818)

    static let leg: Leg = {
        func stop(_ station: Station, arr: String?, dep: String?) -> Stopover {
            Stopover(station: station, arrival: arr.map { TimeInfo(planned: time($0), actual: nil) },
                     departure: dep.map { TimeInfo(planned: time($0), actual: nil) },
                     arrivalPlatform: nil, departurePlatform: nil, cancelled: false)
        }
        return Leg(origin: zurich, destination: stuttgart,
                   departure: TimeInfo(planned: time("2026-09-27T06:04:00Z"), actual: nil),
                   arrival: TimeInfo(planned: time("2026-09-27T08:20:00Z"), actual: nil),
                   departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                   line: Line(name: "IC 181", number: "181", product: .longDistance, operatorName: "DB Fernverkehr AG"),
                   direction: "Stuttgart Hbf", isWalking: false, cancelled: false,
                   stopovers: [stop(zurich, arr: nil, dep: "2026-09-27T06:04:00Z"),
                               stop(schaffhausen, arr: "2026-09-27T06:40:00Z", dep: "2026-09-27T06:42:00Z"),
                               stop(singen, arr: "2026-09-27T06:55:00Z", dep: "2026-09-27T06:58:00Z"),
                               stop(stuttgart, arr: "2026-09-27T08:20:00Z", dep: nil)],
                   remarks: [], source: .transitous)
    }()

    @Test func checksInEachPartOfATrainTraewellingSplitsAtTheBorder() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SplitTrainCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        let result = try await client.checkin(CheckinDraft(leg: Self.leg, message: "Gäubahn"))

        #expect(result.statusId == 8001)
        #expect(result.connectingStatusIds == [8002])
        #expect(result.points == 30)
        #expect(!result.isManualTrip)
    }

    @Test func splitStopoverIsTheIntermediateStopWhereTraewellingsTripEnds() throws {
        let end = try JSONDecoding.decoder.decode(TraewellingTrip.Stop.self, from: Data("""
        {"id":200,"name":"Singen(Hohentwiel)","station":{"id":200,"name":"Singen(Hohentwiel)","latitude":47.7591,"longitude":8.8401},
         "arrivalPlanned":"2026-09-27T06:55:00Z"}
        """.utf8))
        let split = try #require(TraewellingClient.splitStopover(tripEnd: end, in: Self.leg.stopovers))
        #expect(split.station == Self.singen)

        let rest = try #require(TraewellingClient.remainder(of: Self.leg, from: split))
        #expect(rest.origin == Self.singen)
        #expect(rest.departure.planned == Self.time("2026-09-27T06:58:00Z"))
        #expect(rest.stopovers.map(\.station) == [Self.singen, Self.stuttgart])

        // Träwelling's trip ending at our own destination (or origin) is no split.
        var atDestination = end
        atDestination.name = "Stuttgart Hbf"
        atDestination.station = nil
        atDestination.arrivalPlanned = Self.time("2026-09-27T08:20:00Z")
        #expect(TraewellingClient.splitStopover(tripEnd: atDestination, in: Self.leg.stopovers) == nil)
    }

    /// Träwelling's current trip stopovers have no top-level `name` and their `id` is the stopover's,
    /// not the station's: name and station ID come from `station`.
    @Test func tripStopWithoutNameUsesItsStation() throws {
        let stop = try JSONDecoding.decoder.decode(TraewellingTrip.Stop.self, from: Data("""
        {"id":987654,"uuid":null,"station":{"id":200,"name":"Singen(Hohentwiel)","ibnr":8000073},
         "arrivalPlanned":"2026-09-27T06:55:00+02:00","departurePlanned":null,"cancelled":false}
        """.utf8))
        #expect(stop.name == "Singen(Hohentwiel)")
        #expect(stop.stationID == 200)
    }
}

/// Real-world case (#449): Träwelling's board in Berlin Hbf lists ICE 1206 twice at 16:09, first
/// from Austrian data with only the main stops, then from German data with all of them. The checkin
/// to Büchen took the first and failed with `.stopNotOnTrip` instead of trying the second.
@Suite struct TraewellingDuplicateDepartureCheckinTests {
    static func time(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    static let berlin = station("8011160", "Berlin Hbf", 52.5251, 13.3694)
    static let buechen = station("8001263", "Büchen", 53.4789, 10.6197)

    static let leg = Leg(origin: berlin, destination: buechen,
                         departure: TimeInfo(planned: time("2026-10-28T15:09:00Z"), actual: nil),
                         arrival: TimeInfo(planned: time("2026-10-28T16:45:00Z"), actual: nil),
                         departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                         line: Line(name: "ICE 1206", number: "1206", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                         direction: "Hamburg-Altona", isWalking: false, cancelled: false,
                         stopovers: [], remarks: [], source: .transitous)

    @Test func checksIntoTheOtherTripOfTheSameTimeThatHasTheStop() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DuplicateDepartureCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        let result = try await client.checkin(CheckinDraft(leg: Self.leg))

        #expect(result.statusId == 1206)
    }

    @Test func listsEveryTripThatMayBeTheTrainOnce() {
        func departure(_ trip: String, minutes: Double) -> TraewellingDeparture {
            TraewellingDeparture(tripId: trip, plannedWhen: Self.leg.departure.planned.addingTimeInterval(minutes * 60), when: nil,
                                 line: .init(name: "ICE 1206", fahrtNr: "1206"), direction: nil, station: nil)
        }
        let board = [departure("late", minutes: 1), departure("at", minutes: 0), departure("de", minutes: 0), departure("at", minutes: 0)]
        #expect(TraewellingClient.matches(board, for: Self.leg, tolerance: 120).map(\.tripId) == ["at", "de", "late"])
        #expect(TraewellingClient.bestMatch(board, for: Self.leg, tolerance: 120)?.tripId == "at")
    }
}

private final class DuplicateDepartureCheckinProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let json: String
        switch true {
        case path.contains("autocomplete"):
            json = #"{"data":[{"id":100,"name":"Berlin Hbf","latitude":52.5251,"longitude":13.3694}]}"#
        case path == "/api/v1/station/100/departures":
            json = """
            {"data":[{"tripId":"at-trip","plannedWhen":"2026-10-28T15:09:00Z","line":{"name":"ICE 1206","fahrtNr":"1206"},"direction":"Hamburg-Altona"},
                     {"tripId":"de-trip","plannedWhen":"2026-10-28T15:09:00Z","line":{"name":"ICE 1206","fahrtNr":"1206"},"direction":"Hamburg-Altona"}]}
            """
        case path == "/api/v1/trains/trip" && query.contains(.init(name: "hafasTripId", value: "at-trip")):
            json = """
            {"data":{"id":1,"lineName":"ICE 1206","stopovers":[
                {"id":100,"name":"Berlin Hbf","station":{"id":100,"name":"Berlin Hbf"},"departurePlanned":"2026-10-28T15:09:00Z"},
                {"id":300,"name":"Hamburg Hbf","station":{"id":300,"name":"Hamburg Hbf"},"arrivalPlanned":"2026-10-28T17:10:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/trip" && query.contains(.init(name: "hafasTripId", value: "de-trip")):
            json = """
            {"data":{"id":2,"lineName":"ICE 1206","stopovers":[
                {"id":100,"name":"Berlin Hbf","station":{"id":100,"name":"Berlin Hbf"},"departurePlanned":"2026-10-28T15:09:00Z"},
                {"id":200,"name":"Büchen","station":{"id":200,"name":"Büchen"},"arrivalPlanned":"2026-10-28T16:45:00Z","departurePlanned":"2026-10-28T16:48:00Z"},
                {"id":300,"name":"Hamburg Hbf","station":{"id":300,"name":"Hamburg Hbf"},"arrivalPlanned":"2026-10-28T17:10:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/checkin":
            let body = Self.body(of: request)
            #expect(body?["tripId"] as? String == "de-trip")
            #expect(body?["start"] as? Int == 100)
            #expect(body?["destination"] as? Int == 200)
            json = #"{"data":{"status":{"id":1206},"points":{"points":20},"alsoOnThisConnection":[]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private final class SplitTrainCheckinProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let body = Self.body(of: request)
        let json: String
        switch true {
        case path.contains("autocomplete") && path.contains("Zürich"):
            json = #"{"data":[{"id":100,"name":"Zürich HB","latitude":47.3782,"longitude":8.5402}]}"#
        case path.contains("autocomplete") && path.contains("Singen"):
            json = #"{"data":[{"id":200,"name":"Singen(Hohentwiel)","latitude":47.7591,"longitude":8.8401}]}"#
        case path == "/api/v1/station/100/departures":
            json = """
            {"data":[{"tripId":"ch-trip","plannedWhen":"2026-09-27T06:04:00Z",
                      "line":{"name":"IC 181","fahrtNr":"181"},"direction":"Singen(Hohentwiel)"}]}
            """
        case path == "/api/v1/station/200/departures":
            json = """
            {"data":[{"tripId":"de-trip","plannedWhen":"2026-09-27T06:58:00Z",
                      "line":{"name":"IC 181","fahrtNr":"181"},"direction":"Stuttgart Hbf"}]}
            """
        case path == "/api/v1/trains/trip" && query.contains(.init(name: "hafasTripId", value: "ch-trip")):
            json = """
            {"data":{"id":1,"lineName":"IC 181","stopovers":[
                {"id":100,"name":"Zürich HB","station":{"id":100,"name":"Zürich HB"},"departurePlanned":"2026-09-27T06:04:00Z"},
                {"id":150,"name":"Schaffhausen","station":{"id":150,"name":"Schaffhausen"},"arrivalPlanned":"2026-09-27T06:40:00Z","departurePlanned":"2026-09-27T06:42:00Z"},
                {"id":200,"name":"Singen(Hohentwiel)","station":{"id":200,"name":"Singen(Hohentwiel)","latitude":47.7591,"longitude":8.8401},"arrivalPlanned":"2026-09-27T06:55:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/trip" && query.contains(.init(name: "hafasTripId", value: "de-trip")):
            json = """
            {"data":{"id":2,"lineName":"IC 181","stopovers":[
                {"id":200,"name":"Singen(Hohentwiel)","station":{"id":200,"name":"Singen(Hohentwiel)"},"departurePlanned":"2026-09-27T06:58:00Z"},
                {"id":300,"name":"Stuttgart Hbf","station":{"id":300,"name":"Stuttgart Hbf"},"arrivalPlanned":"2026-09-27T08:20:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/checkin" && body?["tripId"] as? String == "ch-trip":
            #expect(body?["start"] as? Int == 100)
            #expect(body?["destination"] as? Int == 200)
            #expect(body?["arrival"] as? String == "2026-09-27T06:55:00Z")
            #expect(body?["body"] as? String == "Gäubahn")
            json = #"{"data":{"status":{"id":8001},"points":{"points":12},"alsoOnThisConnection":[]}}"#
        case path == "/api/v1/trains/checkin" && body?["tripId"] as? String == "de-trip":
            #expect(body?["start"] as? Int == 200)
            #expect(body?["destination"] as? Int == 300)
            #expect(body?["departure"] as? String == "2026-09-27T06:58:00Z")
            #expect(body?["body"] == nil)
            json = #"{"data":{"status":{"id":8002},"points":{"points":18},"alsoOnThisConnection":[]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private final class ZusatzhaltCheckinProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        let body = Self.body(of: request)
        let json: String
        switch true {
        case path.contains("autocomplete") && path.contains("Hanau"):
            // `findDeparture`'s distance check needs a coordinate on the candidate too, not just on
            // the `Station` being searched for — close to `hanau`'s own coordinate in the test leg.
            json = #"{"data":[{"id":555,"name":"Hanau Hbf","latitude":50.1066,"longitude":8.9166}]}"#
        case path.contains("autocomplete"):
            json = #"{"data":[{"id":901,"name":"Frankfurt (Main) Süd"}]}"#
        case path == "/api/v1/trips":
            json = #"{"data":{"tripId":"hop-trip","lineName":"ICE 372","origin":{"id":901},"destination":{"id":555}}}"#
        case path.contains("/departures"):
            json = """
            {"data":[{"tripId":"main-trip","plannedWhen":"2026-09-22T11:30:00Z",
                      "line":{"name":"ICE 372","fahrtNr":"372"},"direction":"Berlin Hbf",
                      "station":{"id":555,"name":"Hanau Hbf"}}]}
            """
        case path == "/api/v1/trains/trip":
            json = """
            {"data":{"id":1,"lineName":"ICE 372","stopovers":[
                {"id":555,"name":"Hanau Hbf","station":{"id":555,"name":"Hanau Hbf"},"departurePlanned":"2026-09-22T11:30:00Z"},
                {"id":777,"name":"Berlin Hbf","station":{"id":777,"name":"Berlin Hbf"},"arrivalPlanned":"2026-09-24T21:46:40Z"}
            ]}}
            """
        case path == "/api/v1/trains/checkin" && body?["tripId"] as? String == "hop-trip":
            json = #"{"data":{"status":{"id":9001},"points":{"points":5},"alsoOnThisConnection":[]}}"#
        case path == "/api/v1/trains/checkin":
            json = #"{"data":{"status":{"id":9002},"points":{"points":42},"alsoOnThisConnection":[{"id":1},{"id":2}]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private final class OAuthTokenRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        #expect(request.url?.absoluteString == "https://betterbahn-push.betterbahn.workers.dev/logins")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let parameters = (try? JSONSerialization.jsonObject(with: body)) as? [String: String]
        #expect(parameters == ["code": "test-code", "codeVerifier": "test-verifier"])
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class StatusUpdateRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        #expect(request.url?.absoluteString == "https://traewelling.de/api/v1/status/42")
        #expect(request.httpMethod == "PUT")
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect(json?["manualDeparture"] as? String == "2023-11-14T22:13:20Z")
        #expect(json?["manual_departure"] as? String == "2023-11-14T22:13:20Z")
        #expect(json?["manualArrival"] as? String == "2023-11-14T23:13:20Z")
        #expect(json?["manual_arrival"] as? String == "2023-11-14T23:13:20Z")
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let statusJSON = """
        {"data":{"id":101,"createdAt":"2026-09-10T08:00:00+00:00","checkin":{"trip":5,"category":"nationalExpress","lineName":"ICE 645","journeyNumber":645,"distance":290000,"duration":160,"manualDeparture":null,"manualArrival":null,
        "origin":{"name":"Köln Hbf","station":{"id":1,"name":"Köln Hbf","latitude":50.943,"longitude":6.958},"departurePlanned":"2026-09-10T08:12:00+00:00","departureReal":"2026-09-10T08:16:00+00:00"},
        "destination":{"name":"Hannover Hbf","station":{"id":2,"name":"Hannover Hbf","latitude":52.376,"longitude":9.741},"arrivalPlanned":"2026-09-10T10:54:00+00:00","arrivalReal":null}}}}
        """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(statusJSON.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The token syncs through iCloud Keychain, so a 401 may just mean another device refreshed it
/// meanwhile – that must not delete the (newer) token for every device.
@Suite(.serialized) struct TraewellingSyncedTokenTests {
    @Test func retriesWithATokenRefreshedOnAnotherDevice() async throws {
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "old", refreshToken: nil, expiresAt: .distantFuture))
        RotatedTokenProtocol.store = store
        RotatedTokenProtocol.requests = []
        let client = client(store)

        _ = try await client.authorizedData("user")

        #expect(RotatedTokenProtocol.requests == ["Bearer old", "Bearer new"])
        #expect(store.load()?.accessToken == "new")
    }

    @Test func logsOutWhenTheStoredTokenIsRejected() async throws {
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "revoked", refreshToken: nil, expiresAt: .distantFuture))
        RotatedTokenProtocol.store = nil
        RotatedTokenProtocol.requests = []
        let client = client(store)

        await #expect(throws: OAuthError.notLoggedIn) { try await client.authorizedData("user") }
        #expect(RotatedTokenProtocol.requests == ["Bearer revoked"])
        #expect(store.load() == nil)
    }

    private func client(_ store: TokenStore) -> TraewellingClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RotatedTokenProtocol.self]
        return TraewellingClient(config: TraewellingConfig(clientID: "public-client"),
                                 http: HTTPClient(session: URLSession(configuration: configuration)), store: store)
    }
}

/// Rejects "Bearer old"/"Bearer revoked" with 401; for "old" it first puts a "new" token into the
/// store, as if another device had refreshed it and iCloud Keychain synced it in.
private final class RotatedTokenProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var store: TokenStore?
    nonisolated(unsafe) static var requests: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        Self.requests.append(auth)
        let status = auth == "Bearer new" ? 200 : 401
        if auth == "Bearer old" {
            Self.store?.save(OAuthToken(accessToken: "new", refreshToken: nil, expiresAt: .distantFuture))
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// #106: a train Träwelling doesn't know in a big city (here Berlin, six stations within 8 km) asked
/// every station's departures one after the other, twice, then again under another name and once
/// more when creating the manual trip, so it took minutes. Now only the nearest few are asked, at
/// once, and nothing is asked twice.
@Suite(.serialized) struct TraewellingUnknownTrainCheckinTests {
    @Test func searchesTheNearestStationsOnceThenChecksInManually() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnknownTrainCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        UnknownTrainCheckinProtocol.paths.withLock { $0 = [] }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        let departure = Date(timeIntervalSince1970: 1_790_000_000)
        let leg = Leg(origin: station("8011160", "Berlin Hbf", 52.5251, 13.3694),
                      destination: station("8011102", "Berlin Gesundbrunnen", 52.5487, 13.3881),
                      departure: TimeInfo(planned: departure, actual: nil),
                      arrival: TimeInfo(planned: departure.addingTimeInterval(8 * 60), actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                      line: Line(name: "ICE 594", number: "594", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                      direction: "Berlin Gesundbrunnen", isWalking: false, cancelled: false,
                      stopovers: [], remarks: [], source: .transitous)
        let draft = CheckinDraft(leg: leg)

        await #expect(throws: TraewellingError.tripNotFound("ICE 594")) { try await client.checkin(draft) }
        let departureRequests = { UnknownTrainCheckinProtocol.paths.withLock { $0.filter { $0.hasSuffix("/departures") }.count } }
        // 3 nearest within 1.5 km (all departures and only long-distance trains), then the 4 nearest
        // within 8 km with the wider time window (only long-distance trains).
        #expect(departureRequests() == 10)

        // Trying again under another name reuses what was just loaded.
        var renamed = draft
        renamed.leg.line?.name = "ICE 1594"
        await #expect(throws: TraewellingError.tripNotFound("ICE 1594")) { try await client.checkin(renamed) }
        #expect(departureRequests() == 10)

        let result = try await client.checkinAsManualTrip(draft)
        #expect(result.isManualTrip)
        #expect(result.statusId == 7001)
        #expect(departureRequests() == 10)
        #expect(UnknownTrainCheckinProtocol.paths.withLock { $0.filter { $0.contains("autocomplete") }.count } == 2)
    }
}

private final class UnknownTrainCheckinProtocol: URLProtocol, @unchecked Sendable {
    static let paths = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        Self.paths.withLock { $0.append(path) }
        let json: String
        switch true {
        case path.contains("autocomplete") && path.contains("Gesundbrunnen"):
            json = #"{"data":[{"id":20,"name":"Berlin Gesundbrunnen","latitude":52.5487,"longitude":13.3881}]}"#
        case path.contains("autocomplete"):
            // Hbf itself, three more within 1.5 km and two further out (all within 8 km).
            json = """
            {"data":[{"id":1,"name":"Berlin Hbf","latitude":52.5251,"longitude":13.3694},
                     {"id":2,"name":"Berlin Hbf (tief)","latitude":52.5252,"longitude":13.3695},
                     {"id":3,"name":"Berlin Hbf (S-Bahn)","latitude":52.5253,"longitude":13.3696},
                     {"id":4,"name":"Berlin Hbf (Europaplatz)","latitude":52.5262,"longitude":13.3680},
                     {"id":5,"name":"Berlin Friedrichstraße","latitude":52.5203,"longitude":13.3869},
                     {"id":6,"name":"Berlin Alexanderplatz","latitude":52.5215,"longitude":13.4110}]}
            """
        case path.hasSuffix("/departures"):
            json = #"{"data":[{"tripId":"other","plannedWhen":"2026-09-21T14:00:00Z","line":{"name":"RE 1","fahrtNr":"1"}}]}"#
        case path == "/api/v1/trips":
            json = #"{"data":{"tripId":"manual-trip","lineName":"ICE 594","origin":{"id":1},"destination":{"id":20}}}"#
        case path == "/api/v1/trains/checkin":
            json = #"{"data":{"status":{"id":7001},"points":{"points":3},"alsoOnThisConnection":[]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Träwelling still has the user on the previous train when it arrived early (it only knows the
/// scheduled arrival), so the next check-in collides. `CheckinDraft.force` sends it anyway.
@Suite(.serialized) struct TraewellingForcedCheckinTests {
    @Test func collisionThenForcedCheckinSendsForce() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CollidingCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        CollidingCheckinProtocol.forceFlags.withLock { $0 = [] }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        let departure = Date(timeIntervalSince1970: 1_790_000_000)
        let leg = Leg(origin: Station(id: "8000105", name: "Frankfurt (Main) Hbf", coordinate: Coordinate(latitude: 50.1071, longitude: 8.6632),
                                      evaNumber: "8000105", source: .transitous),
                      destination: Station(id: "8000068", name: "Darmstadt Hbf", coordinate: Coordinate(latitude: 49.8725, longitude: 8.6294),
                                           evaNumber: "8000068", source: .transitous),
                      departure: TimeInfo(planned: departure, actual: nil),
                      arrival: TimeInfo(planned: departure.addingTimeInterval(20 * 60), actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                      line: Line(name: "RE 60", number: "4560", product: .regional, operatorName: "DB Regio AG"),
                      direction: "Darmstadt Hbf", isWalking: false, cancelled: false,
                      stopovers: [], remarks: [], source: .transitous)
        var draft = CheckinDraft(leg: leg)

        await #expect(throws: TraewellingError.collision) { try await client.checkinAsManualTrip(draft) }
        draft.force = true
        let result = try await client.checkinAsManualTrip(draft)
        #expect(result.statusId == 7002)
        #expect(result.points == 0)
        #expect(CollidingCheckinProtocol.forceFlags.withLock { $0 } == [false, true])
    }
}

private final class CollidingCheckinProtocol: URLProtocol, @unchecked Sendable {
    /// Whether each `trains/checkin` request carried `force: true`.
    static let forceFlags = Mutex<[Bool]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        var status = 200
        let json: String
        switch true {
        case path.contains("autocomplete") && path.contains("Darmstadt"):
            json = #"{"data":[{"id":2,"name":"Darmstadt Hbf","latitude":49.8725,"longitude":8.6294}]}"#
        case path.contains("autocomplete"):
            json = #"{"data":[{"id":1,"name":"Frankfurt (Main) Hbf","latitude":50.1071,"longitude":8.6632}]}"#
        case path == "/api/v1/trips":
            json = #"{"data":{"tripId":"manual-trip","lineName":"RE 60","origin":{"id":1},"destination":{"id":2}}}"#
        case path == "/api/v1/trains/checkin":
            let body = (try? JSONSerialization.jsonObject(with: Self.body(of: request))) as? [String: Any]
            let force = body?["force"] as? Bool ?? false
            Self.forceFlags.withLock { $0.append(force) }
            if force {
                json = #"{"data":{"status":{"id":7002},"points":{"points":0},"alsoOnThisConnection":[]}}"#
            } else {
                status = 409
                json = #"{"message":{"status_id":7001,"lineName":"ICE 1"},"data":{"conflicts":[]}}"#
            }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        return body
    }
}

/// #452: our server keeps the login and renews it; the app only fetches access tokens there and hands a
/// login from before over once.
@Suite(.serialized) struct TraewellingServerLoginTests {
    private let login = ServerLogin(id: "L1", secret: "S1", readsNotifications: true)

    @Test func handsTheOldLoginOverOnceAndDeletesItsRefreshToken() async throws {
        let store = store()
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "expired", refreshToken: "old-refresh", expiresAt: .distantPast))
        LoginServerProtocol.reset()
        let keptAlive = Mutex<[String]>([])
        let client = client(store) {
            keptAlive.withLock { $0.append("begin") }
            return { keptAlive.withLock { $0.append("end") } }
        }

        async let first = client.currentUser()
        async let second = client.currentUser()
        let users = try await [first, second]

        #expect(users.map(\.username) == ["gertrud", "gertrud"])
        #expect(LoginServerProtocol.requests() == ["POST /logins refreshToken=old-refresh"])
        #expect(LoginServerProtocol.bearers() == ["Bearer handed", "Bearer handed"])
        #expect(store.loadLogin() == ServerLogin(id: "L1", secret: "S1", readsNotifications: false))
        #expect(store.load() == nil)
        // The app is kept running until the answer with the login has arrived.
        #expect(keptAlive.withLock { $0 } == ["begin", "end"])
    }

    @Test func aRefusedHandoverKeepsTheOldTokenAndIsNotSentAgain() async throws {
        let store = store()
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "expired", refreshToken: "used-up", expiresAt: .distantPast))
        LoginServerProtocol.reset()
        let client = client(store)

        await #expect(throws: OAuthError.sessionExpired) { try await client.currentUser() }
        await #expect(throws: OAuthError.sessionExpired) { try await client.currentUser() }
        #expect(LoginServerProtocol.requests() == ["POST /logins refreshToken=used-up"])
        // Deleting it would delete the synced Keychain item on every device; another may have handed it over.
        #expect(store.load()?.refreshToken == "used-up")
        #expect(await client.isLoggedIn)
    }

    @Test func usesTheOldTokenWhileOurServerCantTakeItOver() async throws {
        let store = store()
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "still-valid", refreshToken: "old-refresh", expiresAt: .now.addingTimeInterval(1800)))
        LoginServerProtocol.reset(serverDown: true)
        let client = client(store)

        _ = try await client.currentUser()

        #expect(LoginServerProtocol.bearers() == ["Bearer still-valid"])
        #expect(store.load()?.refreshToken == "old-refresh")
    }

    @Test func keepsTheTokenAndFetchesTheNextAheadInItsLastTenMinutes() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(login)
        store.saveAccess(OAuthToken(accessToken: "fresh", refreshToken: nil, expiresAt: .now.addingTimeInterval(50 * 60)), for: "L1")
        LoginServerProtocol.reset()
        let client = client(store)

        _ = try await client.currentUser()
        await client.prepareAccessToken()
        #expect(LoginServerProtocol.requests().isEmpty)

        store.saveAccess(OAuthToken(accessToken: "ending", refreshToken: nil, expiresAt: .now.addingTimeInterval(5 * 60)), for: "L1")
        let ending = self.client(store)
        _ = try await ending.currentUser()
        await ending.prepareAccessToken()

        #expect(LoginServerProtocol.bearers() == ["Bearer fresh", "Bearer ending"])
        #expect(LoginServerProtocol.requests() == ["POST /logins/L1/token"])
        #expect(store.loadAccess(for: "L1")?.accessToken == "fetched")
    }

    @Test func asksForANewTokenWhenTraewellingRefusesOne() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(login)
        store.saveAccess(OAuthToken(accessToken: "refused", refreshToken: nil, expiresAt: .now.addingTimeInterval(50 * 60)), for: "L1")
        LoginServerProtocol.reset()
        let client = client(store)

        let user = try await client.currentUser()

        #expect(user.username == "gertrud")
        #expect(LoginServerProtocol.requests() == ["POST /logins/L1/token rejected=refused"])
        #expect(LoginServerProtocol.bearers() == ["Bearer refused", "Bearer fetched"])
    }

    @Test func logsOutWhenOurServerNoLongerHasTheLogin() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(login)
        LoginServerProtocol.reset(loginEnded: true)
        let client = client(store)

        await #expect(throws: OAuthError.loginEnded) { try await client.currentUser() }
        #expect(store.loadLogin() == nil)
        #expect(await client.isLoggedIn == false)
    }

    /// A server that doesn't offer logins yet answers 404: that is no ended login.
    @Test func aServerWithoutLoginsIsUnavailableNotAnEndedLogin() async throws {
        let store = store()
        defer { store.clear() }
        store.save(OAuthToken(accessToken: "expired", refreshToken: "old-refresh", expiresAt: .distantPast))
        LoginServerProtocol.reset(loginEnded: true)
        let client = client(store)
        let pkce = PKCE(state: "state")

        await #expect(throws: OAuthError.serverUnavailable) {
            try await client.completeLogin(callbackURL: URL(string: "betterbahn://oauth?code=new-code&state=state")!, pkce: pkce)
        }
        await #expect(throws: OAuthError.serverUnavailable) { try await client.currentUser() }
        #expect(store.load()?.refreshToken == "old-refresh")
    }

    @Test func saysOurServerIsDownInsteadOfAServerError() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(login)
        LoginServerProtocol.reset(serverDown: true)
        let client = client(store)

        await #expect(throws: OAuthError.serverUnavailable) { try await client.currentUser() }
        #expect(store.loadLogin() == login)
    }

    @Test func signingInWhileLoggedInKeepsTheLogin() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(ServerLogin(id: "L1", secret: "S1", readsNotifications: false))
        LoginServerProtocol.reset()
        let client = client(store)
        let pkce = PKCE(state: "state")

        try await client.completeLogin(callbackURL: URL(string: "betterbahn://oauth?code=new-code&state=state")!, pkce: pkce)

        #expect(LoginServerProtocol.requests() == ["PUT /logins/L1 code=new-code"])
        #expect(store.loadLogin() == login)
        #expect(await client.readsNotifications)
    }

    @Test func logsOutAndEndsTheLoginLaterWhenOurServerIsDown() async throws {
        let store = store()
        defer { store.clear() }
        store.saveLogin(login)
        LoginServerProtocol.reset(serverDown: true)
        let client = client(store)

        await client.logout()

        #expect(LoginServerProtocol.requests() == ["DELETE /logins/L1"])
        #expect(store.loadLogin() == nil)
        #expect(store.loadPendingLogouts() == [login])
    }

    private func store() -> TokenStore {
        TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
    }

    private func client(_ store: TokenStore, keepAlive: TraewellingClient.KeepAlive? = nil) -> TraewellingClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LoginServerProtocol.self]
        return TraewellingClient(config: TraewellingConfig(clientID: "public-client"),
                                 http: HTTPClient(session: URLSession(configuration: configuration)), store: store, keepAlive: keepAlive)
    }
}

/// Our login server (`betterbahn-push`) and Träwelling: hands over refresh tokens except "used-up", hands
/// out "fetched" for login L1, and answers Träwelling's user to every token but "refused".
private final class LoginServerProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var serverDown = false
        var loginEnded = false
        var requests: [String] = []
        var bearers: [String] = []
    }

    static let state = Mutex(State())

    static func reset(serverDown: Bool = false, loginEnded: Bool = false) {
        state.withLock { $0 = State(serverDown: serverDown, loginEnded: loginEnded) }
    }

    static func requests() -> [String] { state.withLock { $0.requests } }
    static func bearers() -> [String] { state.withLock { $0.bearers } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        guard request.url?.host == "betterbahn-push.betterbahn.workers.dev" else {
            let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Self.state.withLock { $0.bearers.append(bearer) }
            if bearer == "Bearer refused" { return finish(status: 401, json: "{}") }
            return finish(status: 200, json: #"{"data":{"id":1,"displayName":"Gertrud","username":"gertrud"}}"#)
        }
        let body = (try? JSONSerialization.jsonObject(with: Self.body(of: request))) as? [String: String] ?? [:]
        let detail = ["refreshToken", "code", "rejected"].compactMap { key in body[key].map { "\(key)=\($0)" } }
        let method = request.httpMethod ?? "GET"
        let state = Self.state.withLock { recorded in
            recorded.requests.append(([method, path] + detail).joined(separator: " "))
            return recorded
        }
        if state.serverDown { return finish(status: 503, json: #"{"error":"traewelling_unavailable"}"#) }
        if state.loginEnded { return finish(status: 404, json: #"{"error":"not_found"}"#) }
        let expires = Int(Date.now.timeIntervalSince1970) + 3600
        switch (method, path) {
        case ("POST", "/logins") where body["refreshToken"] == "used-up":
            finish(status: 400, json: #"{"error":"invalid_grant"}"#)
        case ("POST", "/logins"):
            // Slow enough for a second call to come in meanwhile.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.finish(status: 201, json: #"{"id":"L1","secret":"S1","accessToken":"handed","expiresAt":\#(expires),"readsNotifications":false}"#)
            }
        case ("PUT", "/logins/L1"), ("POST", "/logins/L1/token"):
            finish(status: 200, json: #"{"accessToken":"fetched","expiresAt":\#(expires),"readsNotifications":true}"#)
        case ("DELETE", "/logins/L1"):
            finish(status: 204, json: "")
        default:
            finish(status: 404, json: "{}")
        }
    }

    override func stopLoading() {}

    private func finish(status: Int, json: String) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func body(of request: URLRequest) -> Data {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        return body
    }
}

/// #289: Träwelling's departure board lists the next 50 departures by their live time, bundled from
/// every stop within 200 m. At Berlin-Spandau, with its bus stops, that's about ten minutes, so an
/// ICE running 20 minutes late wasn't on the board starting at its planned time and the checkin
/// offered a manual trip. A board of only long-distance trains spans hours there.
@Suite(.serialized) struct TraewellingLateTrainCheckinTests {
    @Test func findsALateTrainOnTheBoardOfItsKindOfTrain() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LateTrainCheckinProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        LateTrainCheckinProtocol.boards.withLock { $0 = [] }
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session), store: store)

        // The delay isn't known yet.
        let planned = try Date("2026-10-14T08:11:00Z", strategy: .iso8601)
        let leg = Leg(origin: station("de-DELFI_de:11000:900029101:3:55", "S Spandau Bhf (Berlin)", 52.5345, 13.1971, source: .transitous),
                      destination: station("de-DELFI_de:09162:6", "München Hbf", 48.1402, 11.5600, source: .transitous),
                      departure: TimeInfo(planned: planned, actual: nil),
                      arrival: TimeInfo(planned: planned.addingTimeInterval(6 * 3600), actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                      line: Line(name: "ICE 507", number: "507", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                      direction: "München Hbf", isWalking: false, cancelled: false,
                      stopovers: [], remarks: [], source: .transitous)

        let result = try await client.checkin(CheckinDraft(leg: leg))

        #expect(result.statusId == 5070)
        #expect(!result.isManualTrip)
        // All departures, and only long-distance trains, both from 2 minutes before the planned time.
        #expect(LateTrainCheckinProtocol.boards.withLock { $0.sorted() }
                == ["2026-10-14T08:09:00Z|", "2026-10-14T08:09:00Z|express"])
    }

    @Test func loadsTheBoardOfTheLegsKindOfTrain() {
        func leg(_ product: Product) -> Leg {
            Leg(origin: station("a", "A"), destination: station("b", "B"),
                departure: TimeInfo(planned: .now, actual: nil), arrival: TimeInfo(planned: .now, actual: nil),
                departurePlatform: nil, arrivalPlatform: nil, tripId: "t",
                line: Line(name: "X 1", number: "1", product: product, operatorName: nil),
                direction: nil, isWalking: false, cancelled: false, stopovers: [], remarks: [], source: .transitous)
        }
        #expect(TraewellingClient.boardTravelTypes(for: leg(.highSpeed), alsoUnfiltered: true) == [nil, "express"])
        #expect(TraewellingClient.boardTravelTypes(for: leg(.interregio), alsoUnfiltered: false) == ["express"])
        #expect(TraewellingClient.boardTravelTypes(for: leg(.regionalExpress), alsoUnfiltered: false) == ["regional"])
        #expect(TraewellingClient.boardTravelTypes(for: leg(.suburban), alsoUnfiltered: false) == ["suburban"])
        // Without a kind to filter by, only the full board.
        #expect(TraewellingClient.boardTravelTypes(for: leg(.other), alsoUnfiltered: true) == [nil])
        #expect(TraewellingClient.boardTravelTypes(for: leg(.other), alsoUnfiltered: false) == [nil])
    }

    /// The RE2 21:06 from Berlin-Spandau comes from VBB's feed: Träwelling lists it as "RE2" with the
    /// trip short name "03134", we as "RE2 (3134)". The checkin offered a manual trip.
    @Test func matchesATrainNumberWithLeadingZeros() throws {
        let planned = try Date("2026-10-20T19:06:00Z", strategy: .iso8601)
        let leg = Leg(origin: station("de-VBB_de:11000:900029101:3:55", "S Spandau Bhf (Berlin)", 52.5345, 13.1971, source: .transitous),
                      destination: station("de-VBB_de:11000:900007102", "S+U Gesundbrunnen Bhf (Berlin)", 52.5486, 13.3884, source: .transitous),
                      departure: TimeInfo(planned: planned, actual: nil),
                      arrival: TimeInfo(planned: planned.addingTimeInterval(12 * 60), actual: nil),
                      departurePlatform: nil, arrivalPlatform: nil, tripId: "t",
                      line: Line(name: "RE2 (3134)", number: "3134", product: .regionalExpress, operatorName: "ODEG",
                                 tripNumber: "3134"),
                      direction: "S Königs Wusterhausen Bhf", isWalking: false, cancelled: false,
                      stopovers: [], remarks: [], source: .transitous)
        func departure(_ trip: String, _ name: String, _ fahrtNr: String, minutes: Double) -> TraewellingDeparture {
            TraewellingDeparture(tripId: trip, plannedWhen: planned.addingTimeInterval(minutes * 60), when: nil,
                                 line: .init(name: name, fahrtNr: fahrtNr), direction: nil, station: nil)
        }
        let board = [departure("rb21", "RB21", "05912", minutes: 8), departure("re2", "RE2", "03134", minutes: 0)]
        #expect(TraewellingClient.bestMatch(board, for: leg, tolerance: 120)?.tripId == "re2")
        // Another RE2 run is still not this train.
        #expect(TraewellingClient.bestMatch([departure("other", "RE2", "03136", minutes: 1)], for: leg, tolerance: 120) == nil)
        // Nor is a missing trip short name.
        #expect(TraewellingClient.bestMatch([departure("none", "RE2", "", minutes: 0)], for: leg, tolerance: 120) == nil)
    }

    /// An RE 6 is line 6, not train 6: the S 6, RB 6, U6 or bus 6 leaving the same minute are other trains (#485).
    @Test func doesNotTakeAnotherProductWithTheSameLineNumber() throws {
        let planned = try Date("2026-10-30T08:12:00Z", strategy: .iso8601)
        func leg(_ line: Line) -> Leg {
            Leg(origin: station("koeln", "Köln Hbf", 50.9430, 6.9589, source: .transitous),
                destination: station("duesseldorf", "Düsseldorf Hbf", 51.2200, 6.7942, source: .transitous),
                departure: TimeInfo(planned: planned, actual: nil),
                arrival: TimeInfo(planned: planned.addingTimeInterval(30 * 60), actual: nil),
                departurePlatform: nil, arrivalPlatform: nil, tripId: "t", line: line,
                direction: "Minden (Westf)", isWalking: false, cancelled: false,
                stopovers: [], remarks: [], source: .transitous)
        }
        func departure(_ trip: String, _ name: String, _ fahrtNr: String?, minutes: Double = 0) -> TraewellingDeparture {
            TraewellingDeparture(tripId: trip, plannedWhen: planned.addingTimeInterval(minutes * 60), when: nil,
                                 line: .init(name: name, fahrtNr: fahrtNr), direction: nil, station: nil)
        }
        let others = [departure("s6", "S 6", "30642"), departure("rb6", "RB 6", "6"), departure("u6", "U6", nil),
                      departure("bus6", "Bus 6", nil), departure("str6", "STR 6", nil)]
        // With and without the run number.
        for line in [Line(name: "RE 6", number: "6", product: .regionalExpress, operatorName: "DB Regio NRW", tripNumber: "10620"),
                     Line(name: "RE 6", number: "6", product: .regionalExpress, operatorName: "DB Regio NRW")] {
            #expect(TraewellingClient.matches(others, for: leg(line), tolerance: 120).isEmpty, "\(line)")
            // The real RE 6 wins even when the board lists the S 6 first.
            let board = others + [departure("re6", "RE 6", "10620")]
            #expect(TraewellingClient.matches(board, for: leg(line), tolerance: 120).map(\.tripId) == ["re6"], "\(line)")
        }
        // A long-distance train under another brand is still the same train (ÖBB's RJ 177 is DB's ICE 177).
        let rj = leg(Line(name: "RJ 177", number: "177", product: .highSpeed, operatorName: "ÖBB"))
        #expect(TraewellingClient.bestMatch([departure("ice177", "ICE 177", nil)], for: rj, tolerance: 120)?.tripId == "ice177")
        #expect(TraewellingClient.bestMatch([departure("ice178", "ICE 178", nil)], for: rj, tolerance: 120) == nil)
        // A regional name with its run number still matches by run number.
        #expect(TraewellingClient.runNumber(of: Line(name: "RE6 (10620)", number: "10620", product: .regionalExpress, operatorName: nil)) == "10620")
    }
}

private final class LateTrainCheckinProtocol: URLProtocol, @unchecked Sendable {
    /// "<when>|<travelType>" of every departure board asked for.
    static let boards = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let when = query.first { $0.name == "when" }?.value ?? ""
        let travelType = query.first { $0.name == "travelType" }?.value
        let json: String
        switch true {
        case path.contains("autocomplete"):
            json = #"{"data":[{"id":30,"name":"Berlin-Spandau","latitude":52.5348,"longitude":13.1975}]}"#
        case path == "/api/v1/station/30/departures":
            Self.boards.withLock { $0.append("\(when)|\(travelType ?? "")") }
            // All departures, mostly buses from the stops around, cover only until 08:18; the ICE
            // (planned 08:11, leaving 08:31) is only on the board of long-distance trains.
            let bus = #"{"tripId":"bus","plannedWhen":"2026-10-14T08:12:00Z","when":"2026-10-14T08:12:00Z","line":{"name":"M32","fahrtNr":""},"station":{"id":32,"name":"S+U Rathaus Spandau (Berlin)"}}"#
            let ice = #"{"tripId":"ice-507","plannedWhen":"2026-10-14T08:11:00Z","when":"2026-10-14T08:31:00Z","line":{"name":"ICE 507","fahrtNr":"507"},"station":{"id":31,"name":"S Spandau Bhf (Berlin)"}}"#
            json = travelType == "express" ? #"{"data":[\#(ice)]}"# : #"{"data":[\#(bus)]}"#
        case path == "/api/v1/trains/trip":
            json = """
            {"data":{"id":1,"lineName":"ICE 507","stopovers":[
                {"id":31,"name":"S Spandau Bhf (Berlin)","station":{"id":31,"name":"S Spandau Bhf (Berlin)"},"departurePlanned":"2026-10-14T08:11:00Z"},
                {"id":40,"name":"München Hbf","station":{"id":40,"name":"München Hbf"},"arrivalPlanned":"2026-10-14T14:11:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/checkin":
            json = #"{"data":{"status":{"id":5070},"points":{"points":20},"alsoOnThisConnection":[]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Finding the train mustn't keep a checkin waiting (#289): it checks in as soon as the best station
/// has the train, and gives up on boards still loading once the search budget is spent.
@Suite(.serialized) struct TraewellingSearchBudgetTests {
    static let leg: Leg = {
        let planned = Date(timeIntervalSince1970: 1_791_965_460) // 2026-10-14T08:11:00Z
        return Leg(origin: station("de-DELFI_de:11000:900029101:3:55", "S Spandau Bhf (Berlin)", 52.5345, 13.1971, source: .transitous),
                   destination: station("de-DELFI_de:09162:6", "München Hbf", 48.1402, 11.5600, source: .transitous),
                   departure: TimeInfo(planned: planned, actual: nil),
                   arrival: TimeInfo(planned: planned.addingTimeInterval(6 * 3600), actual: nil),
                   departurePlatform: nil, arrivalPlatform: nil, tripId: "transitous-trip",
                   line: Line(name: "ICE 507", number: "507", product: .highSpeed, operatorName: "DB Fernverkehr AG"),
                   direction: "München Hbf", isWalking: false, cancelled: false,
                   stopovers: [], remarks: [], source: .transitous)
    }()

    static func client(budget: TraewellingSearchBudget = TraewellingSearchBudget()) -> (TraewellingClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowNeighboursProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = TokenStore(service: "BetterBahnKitTests.\(UUID().uuidString)")
        store.save(OAuthToken(accessToken: "test-token", refreshToken: nil, expiresAt: .distantFuture))
        let client = TraewellingClient(config: TraewellingConfig(clientID: "public-client"), http: HTTPClient(session: session),
                                       store: store, searchBudget: budget)
        return (client, session)
    }

    @Test func checksInWithoutWaitingForTheOtherStations() async throws {
        SlowNeighboursProtocol.reset(spandauHasTheTrain: true)
        let (client, session) = Self.client()
        defer { session.invalidateAndCancel() }

        let result = try await client.checkin(CheckinDraft(leg: Self.leg))

        #expect(result.statusId == 5070)
        #expect(!SlowNeighboursProtocol.slowBoardAnswered.withLock { $0 })
    }

    @Test func givesUpOnBoardsStillLoadingWhenTheTimeIsUp() async throws {
        SlowNeighboursProtocol.reset(spandauHasTheTrain: false)
        let (client, session) = Self.client(budget: TraewellingSearchBudget(fast: .seconds(5), slow: .seconds(5)))
        defer { session.invalidateAndCancel() }

        await #expect(throws: TraewellingError.tripNotFound("ICE 507")) { try await client.checkin(CheckinDraft(leg: Self.leg)) }
        #expect(!SlowNeighboursProtocol.slowBoardAnswered.withLock { $0 })
    }

    @Test func allowsMoreTimeWhenTheStationSearchWasSlow() {
        let budget = TraewellingSearchBudget()
        #expect(budget.time(afterStationSearchTook: nil) == .seconds(15))
        #expect(budget.time(afterStationSearchTook: .milliseconds(800)) == .seconds(15))
        #expect(budget.time(afterStationSearchTook: .seconds(5)) == .seconds(45))
    }
}

/// Berlin-Spandau answers at once; the two stops around it only after 8 s – within the 15 s a
/// checkin may take, so they are only left unanswered if the search stops waiting for them.
private final class SlowNeighboursProtocol: URLProtocol, @unchecked Sendable {
    static let spandauHasTheTrain = Mutex(false)
    static let slowBoardAnswered = Mutex(false)
    private let stopped = Mutex(false)

    static func reset(spandauHasTheTrain hasTrain: Bool) {
        spandauHasTheTrain.withLock { $0 = hasTrain }
        slowBoardAnswered.withLock { $0 = false }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let json: String
        switch true {
        case path.contains("autocomplete"):
            json = """
            {"data":[{"id":30,"name":"Berlin-Spandau","latitude":52.5348,"longitude":13.1975},
                     {"id":33,"name":"S+U Rathaus Spandau (Berlin)","latitude":52.5352,"longitude":13.1999},
                     {"id":34,"name":"Galenstr. (Berlin)","latitude":52.5357,"longitude":13.1946}]}
            """
        case path == "/api/v1/station/30/departures":
            let ice = #"{"tripId":"ice-507","plannedWhen":"2026-10-14T08:11:00Z","line":{"name":"ICE 507","fahrtNr":"507"},"station":{"id":31,"name":"S Spandau Bhf (Berlin)"}}"#
            let bus = #"{"tripId":"bus","plannedWhen":"2026-10-14T08:12:00Z","line":{"name":"M32","fahrtNr":""}}"#
            json = Self.spandauHasTheTrain.withLock { $0 } ? #"{"data":[\#(ice)]}"# : #"{"data":[\#(bus)]}"#
        case path.hasSuffix("/departures"):
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [self] in
                guard !stopped.withLock({ $0 }) else { return }
                Self.slowBoardAnswered.withLock { $0 = true }
                respond(#"{"data":[]}"#)
            }
            return
        case path == "/api/v1/trains/trip":
            json = """
            {"data":{"id":1,"lineName":"ICE 507","stopovers":[
                {"id":31,"name":"S Spandau Bhf (Berlin)","station":{"id":31,"name":"S Spandau Bhf (Berlin)"},"departurePlanned":"2026-10-14T08:11:00Z"},
                {"id":40,"name":"München Hbf","station":{"id":40,"name":"München Hbf"},"arrivalPlanned":"2026-10-14T14:11:00Z"}
            ]}}
            """
        case path == "/api/v1/trains/checkin":
            json = #"{"data":{"status":{"id":5070},"points":{"points":20},"alsoOnThisConnection":[]}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        respond(json)
    }

    private func respond(_ json: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped.withLock { $0 = true } }
}
