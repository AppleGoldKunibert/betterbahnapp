import BetterBahnKit
import SwiftUI

/// Re-plans a journey from a train you are riding: pick which train to leave (and where to get
/// off), adjust the vehicle types, via stops and the final destination, optionally pin a specific
/// train for the rest of the way, then search onwards. Applying keeps everything up to the new exit
/// and appends the chosen continuation – the same shape (and the same cards) as the alternative
/// search after a missed transfer.
struct JourneyReplanSheet: View {
    let journey: Journey
    /// The leg the user tapped. `nil` opens the sheet on the whole journey at the train being ridden
    /// (or the next one), where the train to leave can be picked instead – the exit stays as planned
    /// until it is changed by hand.
    let startLeg: Leg?
    let finalDestination: Station
    /// Options the journey was searched with, so they can be edited instead of set up again.
    var search: ConnectionSearch?
    /// The re-planned journey and the destination it now heads for (changed if the user picked a new one).
    let onApply: (Journey, Station) -> Void

    init(journey: Journey, startLeg: Leg? = nil, finalDestination: Station,
         search: ConnectionSearch? = nil, onApply: @escaping (Journey, Station) -> Void) {
        self.journey = journey
        self.startLeg = startLeg
        self.finalDestination = finalDestination
        self.search = search
        self.onApply = onApply
        _selectedLegID = State(initialValue: (startLeg ?? JourneyReplanner.currentTrain(of: journey))?.id)
        // Opened from a train: the exit is what this is about, so its stop list starts open.
        _showStops = State(initialValue: startLeg != nil)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appDesign) private var design

    @State private var selectedLegID: String?
    @State private var trip: Trip?
    @State private var tripError: Error?
    @State private var boardingID: String?
    @State private var exitID: String?
    @State private var showStops: Bool
    /// A stop added by hand where the train halted outside its timetable (#207), offered as exit.
    @State private var manualStop: Stopover?
    @State private var showManualStopSheet = false

    @State private var destination: Station?
    /// Every via, also the ones already passed (see `passedViaCount`).
    @State private var viaRows: [ViaRow] = []
    /// The rows taken from the search; only these can lie behind, one added here is always ahead.
    @State private var searchedViaIDs: Set<UUID> = []
    @State private var products = Set(Product.allCases)
    @State private var maxTransfers: Int?
    @State private var onlyValidTicket = false
    @State private var minTransferMinutes = defaultTransferMinutes
    @State private var showProductsPopover = false
    @State private var showBufferPopover = false
    @FocusState private var focused: Field?

    /// Trains the continuation has to use, in ride order (same idea as in the results view).
    @State private var requirements: [TrainRequirement] = []
    @State private var resolvedTrainNames: [UUID: String] = [:]
    @State private var breaksBoardingRules = false
    @State private var showTrainSheet = false

    /// A faster way to the goal that gets off somewhere else – offered as a note, never forced.
    @State private var fasterOption: ExitOption?
    @State private var isScanningExits = false

    @State private var results: [Journey] = []
    @State private var hasSearched = false
    @State private var isSearching = false
    @State private var error: Error?
    @State private var applyingID: String?

    /// Set once the new route was applied; the sheet then wraps up with the Träwelling step.
    @State private var appliedExit: Leg?
    @State private var appliedJourney: Journey?
    @State private var isLookingUpCheckin = false
    @State private var checkinToFix: TraewellingStatus?
    @State private var isFixingCheckin = false
    @State private var checkinFixed = false
    @State private var checkinError: Error?
    /// The check-in can't just end at the new exit, a stop Träwelling's trip doesn't have: it has to be
    /// replaced by a manual trip, which is asked first since likes and comments are lost.
    @State private var checkinNeedsManualTrip = false
    @State private var confirmManualTrip = false
    @State private var checkinReplaced = false

    enum Field: Hashable {
        case destination, via(UUID)
    }

    /// Up to this many intermediate stops can be added, matching the normal search.
    private static let maxViaPoints = 4

    /// Default buffer between getting off and the next departure. Anything longer is a break the
    /// user asked for, so the plan isn't argued against in that case.
    private static let defaultTransferMinutes = 5

    /// How much later than the original plan a re-planned arrival has to be before it's worth
    /// pointing out that staying on the train gets there sooner.
    private static let noticeableDelay: TimeInterval = 10 * 60

    /// The train the journey is re-planned from.
    private var leg: Leg {
        if let selectedLegID, let match = journey.legs.first(where: { $0.id == selectedLegID }) { return match }
        return startLeg ?? JourneyReplanner.currentTrain(of: journey) ?? journey.legs[0]
    }

    /// Where that leg sits in the current journey, `nil` once it is no longer part of it.
    private var legIndex: Int? { journey.legs.firstIndex { $0.id == leg.id } }

    // MARK: Derived state

    private var shownTrip: Trip? {
        guard let base = trip ?? legTrip else { return nil }
        guard let manualStop else { return base }
        return base.inserting(manualStop: manualStop, boardingAt: leg.origin, departingAround: leg.departure.planned) ?? base
    }

    /// Where the leg is boarded in `trip`: the visit leaving at the leg's time, since ring lines
    /// (S41/S42) call at a station every lap.
    private func boardingIndex(in trip: Trip) -> Int? {
        trip.boardingIndex(at: leg.origin, departingAround: leg.departure.planned)
    }

    /// Stand-in built from the leg's own stops, so the exit can be picked before (or without) the
    /// full trip having loaded.
    private var legTrip: Trip? {
        guard leg.stopovers.count > 1 else { return nil }
        return Trip(id: leg.tripId ?? leg.id, line: leg.line, direction: leg.direction,
                    stopovers: leg.stopovers, cancelled: leg.cancelled, remarks: leg.remarks, messages: leg.messages,
                    source: leg.source, geometry: leg.geometry)
    }

    private var exitStop: Stopover? { shownTrip?.stopovers.first { $0.id == exitID } }
    private var exitStation: Station { exitStop?.station ?? leg.destination }
    private var exitArrival: Date { exitStop?.arrival?.best ?? leg.arrival.best }
    private var exitChanged: Bool { !exitStation.isSamePlace(as: leg.destination) }

    /// The ride as it would be with the new exit.
    private var exitLeg: Leg? {
        guard exitChanged else { return leg }
        guard let trip = shownTrip, let board = boardingIndex(in: trip),
              let exit = trip.stopovers.indices.dropFirst(board + 1).first(where: { trip.stopovers[$0].id == exitID })
                  ?? trip.exitIndex(at: exitStation, after: board, arrivingAround: exitArrival) else { return nil }
        return trip.leg(fromIndex: board, toIndex: exit)
    }

    private var target: Station { destination ?? finalDestination }

    /// How many via rows the trip up to the exit has already reached. They stay in `viaRows`, since
    /// another train picked above may still come before them, but are neither shown nor searched with.
    private var passedViaCount: Int {
        guard let legIndex else { return 0 }
        let searched = viaRows.prefix { searchedViaIDs.contains($0.id) && $0.station != nil }.compactMap(\.station)
        return JourneyReplanner.passedViaCount(searched, in: journey, leavingLegAt: legIndex, after: exitLeg ?? leg)
    }

    /// The vias still ahead: the ones shown and searched with.
    private var viasAhead: [ViaRow] { Array(viaRows.dropFirst(passedViaCount)) }

    /// Whether the user asked to spend time somewhere – then a later arrival is the point, not a problem.
    private var wantsToLinger: Bool {
        minTransferMinutes > Self.defaultTransferMinutes || viasAhead.contains { $0.minStayMinutes > 0 }
    }

    /// How much later than the current plan the best option on screen reaches the goal, if that is
    /// worth mentioning. Only applies while the goal itself is unchanged – with a new goal there is
    /// nothing to compare against.
    private var timeLostVersusPlan: TimeInterval? {
        guard target.isSamePlace(as: finalDestination), !wantsToLinger,
              journey.legs.last?.destination.isSamePlace(as: finalDestination) == true,
              let planned = journey.arrival?.best else { return nil }
        let arrivals = results.compactMap { $0.arrival?.best } + [fasterOption?.arrival].compactMap { $0 }
        guard let best = arrivals.min() else { return nil }
        let lost = best.timeIntervalSince(planned)
        return lost >= Self.noticeableDelay ? lost : nil
    }

    /// No continuation is needed when the new exit is already the destination.
    private var endsAtExit: Bool { exitStation.isSamePlace(as: target) && viasAhead.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        if let appliedJourney, let appliedExit {
                            appliedContent(appliedJourney, exit: appliedExit)
                        } else {
                            configureContent
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 32)
                }
                // The stop list opens at the current exit, not at the train's first stop (#225).
                .task(id: stopListKey) {
                    guard stopListKey != nil, let target = exitID ?? boardingID else { return }
                    try? await Task.sleep(for: .milliseconds(200))
                    withAnimation(.snappy) { proxy.scrollTo(target, anchor: .center) }
                }
            }
            .background { AppBackground() }
            .scrollDismissesKeyboard(.interactively)
            .closesStationSearchOnOutsideTap($focused)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: appliedJourney == nil ? .cancellationAction : .confirmationAction) {
                    if appliedJourney == nil {
                        Button("Abbrechen", systemImage: "xmark", role: .cancel) { dismiss() }
                    } else {
                        Button("Fertig", systemImage: "checkmark") { dismiss() }
                    }
                }
            }
            .task { await setUp() }
            .task(id: selectedLegID) { await loadSelectedLeg() }
            .sheet(isPresented: $showManualStopSheet) {
                ManualStopSheet(earliest: leg.departure.best) { station, time in addManualStop(station, time: time) }
            }
            .sheet(isPresented: $showTrainSheet) {
                TrainNumberSheet(search: continuationSearch, suggestions: trainSuggestions,
                                 defaultBoarding: requirements.last?.exit ?? exitStation,
                                 stations: [exitStation] + results.prefix(4).flatMap { $0.transitLegs.map(\.origin) },
                                 date: exitArrival,
                                 reached: results.prefix(4).flatMap(\.transitLegs).map { ($0.origin, $0.departure.planned) }) { requirement in
                    requirements.append(requirement)
                    Task { await runSearch() }
                }
            }
        }
    }

    /// Changes when the stop list opens or its stops change (the full trip loaded), to scroll to the exit.
    private var stopListKey: String? {
        guard showStops, let shownTrip else { return nil }
        return shownTrip.id + "|\(shownTrip.stopovers.count)"
    }

    /// The journey's last train: a new exit there often means the journey ends there now.
    private var isLastTrain: Bool { journey.transitLegs.last?.id == leg.id }

    /// A new exit on the last train while the goal is still the old one: whether to end the journey
    /// there or go on is asked right below the exit, instead of having to change the goal further up.
    private var asksEndOrContinue: Bool {
        isLastTrain && exitChanged && !endsAtExit && target.isSamePlace(as: finalDestination) && viasAhead.isEmpty
            && !hasSearched && !isSearching && applyingID == nil
    }

    private var navigationTitle: String {
        if appliedJourney != nil { return String(localized: "Route geändert") }
        return startLeg == nil ? String(localized: "Reise bearbeiten") : String(localized: "Ausstieg wechseln")
    }

    /// The remaining route as a normal search, for the sheets that take one.
    private var continuationSearch: ConnectionSearch {
        ConnectionSearch(from: exitStation, to: target, via: viasAhead.waypoints(), date: exitArrival,
                         isArrival: false, onlyValidTicket: onlyValidTicket, products: products, maxTransfers: maxTransfers,
                         withBike: search?.withBike ?? model.settings.searchWithBike)
    }

    // MARK: Configure

    @ViewBuilder
    private var configureContent: some View {
        if journey.transitLegs.count > 1 { legPicker }
        exitCard
        if asksEndOrContinue { endOrContinueCard }
        routeCard
        optionsCard
        if model.settings.trainChoiceEnabled { trainBar }
        if !requirements.isEmpty {
            requirementList
            if breaksBoardingRules {
                warningBanner(String(localized: "An einem gewählten Halt ist Ein- oder Aussteigen laut Fahrplan nicht erlaubt."))
            }
        }
        if let error { ErrorBanner(error: error) }
        searchOrApplyButton
        if isSearching {
            HStack(spacing: 10) {
                ProgressView()
                Text("Suche Verbindungen ab \(exitStation.displayName) …")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        }
        if isScanningExits, !isSearching {
            HStack(spacing: 10) {
                ProgressView()
                Text("Suche einen schnelleren Weg …").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        }
        if let timeLostVersusPlan { stayOnTrainNote(lost: timeLostVersusPlan) }
        if let fasterOption { fasterNote(fasterOption) }
        if !results.isEmpty {
            SectionHeader(title: String(localized: "Weiterfahrt ab \(exitStation.displayName)"), systemImage: "arrow.triangle.branch")
                .padding(.top, 4)
            ForEach(results) { option in
                Button {
                    apply(continuation: option)
                } label: {
                    JourneyCard(journey: option)
                        .opacity(applyingID == nil || applyingID == option.id ? 1 : 0.5)
                }
                .buttonStyle(.plain)
                .disabled(applyingID != nil)
            }
            Text("Deinen alten Plan findest du weiter unter „Frühere Reisepläne“.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        } else if hasSearched, !isSearching, error == nil {
            ContentUnavailableView("Keine Weiterfahrt gefunden", systemImage: "tram.fill",
                                   description: Text("Ab \(exitStation.displayName) haben wir nichts gefunden. Versuch es mit weniger Filtern."))
        }
    }

    /// Which train of the journey to leave – everything before it stays untouched.
    private var legPicker: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                OptionLabel(title: String(localized: "Ab welchem Zug?"), subtitle: String(localized: "Alles davor bleibt gleich"), icon: "tram.fill")
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(journey.transitLegs) { option in
                                let isOn = option.id == leg.id
                                Button {
                                    withAnimation(.snappy) { selectedLegID = option.id }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.line?.name ?? String(localized: "Zug")).font(.caption.weight(.bold))
                                        Text("\(option.origin.displayName) → \(option.destination.displayName)")
                                            .font(.caption2)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .foregroundStyle(isOn ? Color.onBrand : Color.primary)
                                    .background(isOn ? Color.brand : Color.secondary.opacity(0.15),
                                                in: .rect(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .id(option.id)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    // On a day trip the current train is often far to the right.
                    .task {
                        try? await Task.sleep(for: .milliseconds(200))
                        proxy.scrollTo(leg.id, anchor: .center)
                    }
                }
            }
        }
    }

    /// Pin a specific train for the rest of the way, exactly like the connection search does.
    private var trainBar: some View {
        HStack(spacing: 10) {
            Button {
                showTrainSheet = true
            } label: {
                Label(requirements.isEmpty ? "Bestimmten Zug wählen" : "Weiteren Zug vorgeben", systemImage: "number")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .pageButtonStyle()
            .controlSize(.large)

            if !requirements.isEmpty {
                Button {
                    withAnimation(.snappy) { resetRequirements() }
                } label: {
                    Label("Zurücksetzen", systemImage: "arrow.counterclockwise")
                        .font(.subheadline.weight(.semibold))
                        .labelStyle(.iconOnly)
                        // As tall as the button beside it: the flat circle adds less padding than the glass one.
                        .frame(width: design == .minimal ? 32 : 22, height: design == .minimal ? 32 : 22)
                }
                .pageButtonStyle(.circle)
                .controlSize(.large)
                .accessibilityLabel("Zugvorgaben zurücksetzen")
            }
        }
    }

    private var requirementList: some View {
        VStack(spacing: 8) {
            ForEach(requirements) { requirement in
                HStack(spacing: 10) {
                    IconTile(systemImage: "pin.fill", color: .brand, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(resolvedTrainNames[requirement.id] ?? requirement.trainName.uppercased())
                            .font(.subheadline.weight(.semibold))
                            .journeyRoundedType()
                        Text(requirement.exit.map { String(localized: "ab \(requirement.boarding.displayName) → \($0.displayName)") }
                             ?? String(localized: "ab \(requirement.boarding.displayName) → schnellster Weg"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        withAnimation(.snappy) { remove(requirement) }
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Zugvorgabe entfernen")
                }
                .padding(12)
                .background(Color.card, in: .rect(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.hairline, lineWidth: design == .fahrkarte ? 1 : 0.5)
                }
            }
        }
    }

    private func warningBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title3).foregroundStyle(Color.slightDelay)
            Text(text).font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.slightDelay.opacity(0.1), in: .rect(cornerRadius: 14, style: .continuous))
    }

    /// Trains from the current results, as quick picks in the train sheet.
    private var trainSuggestions: [String] {
        var names: [String] = []
        for option in results.flatMap(\.transitLegs) where option.line?.product.isTrain == true {
            if let name = option.line?.name, !names.contains(name) { names.append(name) }
        }
        return Array(names.prefix(12))
    }

    private func remove(_ requirement: TrainRequirement) {
        requirements.removeAll { $0.id == requirement.id }
        results = []
        hasSearched = false
        if !requirements.isEmpty { Task { await runSearch() } }
    }

    private func resetRequirements() {
        requirements = []
        resolvedTrainNames = [:]
        breaksBoardingRules = false
        results = []
        hasSearched = false
        fasterOption = nil
    }

    /// A hint that the journey as planned is simply quicker – shown only while the goal is
    /// unchanged and no extra waiting time was asked for, since a break is a reason of its own.
    private func stayOnTrainNote(lost: TimeInterval) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    IconTile(systemImage: "tram.fill", color: .slightDelay, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mit dem geplanten Zug bist du früher da").font(.headline).lineLimit(2).journeyRoundedType()
                        Text(stayOnTrainSubtitle(lost: lost)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                Button {
                    dismiss()
                } label: {
                    Label("Reiseplan behalten", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .pageButtonStyle()
                .controlSize(.large)
                Text("Du kannst trotzdem umplanen.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func stayOnTrainSubtitle(lost: TimeInterval) -> String {
        let minutes = Int(lost / 60)
        guard let planned = journey.arrival?.best else { return String(localized: "Umplanen kostet \(minutes) Min.") }
        return String(localized: "Bleibst du im Zug, bist du um \(planned.timeString) in \(finalDestination.displayName) – \(minutes) Min. früher.")
    }

    /// A hint that staying on (or leaving earlier) reaches the goal sooner than the chosen exit.
    /// Purely a suggestion – the user's own results stay listed below it.
    private func fasterNote(_ option: ExitOption) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    IconTile(systemImage: "bolt.fill", color: .punctual, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.exit.station.isSamePlace(as: leg.destination)
                             ? "Im Zug bleiben bis \(option.exit.station.displayName)"
                             : "Schneller: Ausstieg in \(option.exit.station.displayName)")
                            .font(.headline)
                            .lineLimit(2)
                            .journeyRoundedType()
                        Text(fasterSubtitle(option))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                if let continuation = option.continuation {
                    JourneyCard(journey: continuation)
                } else {
                    Text("Dort bist du schon am Ziel.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    apply(continuation: option.continuation, exit: option.ride)
                } label: {
                    Label("Diesen Weg nehmen", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                // Only a suggestion: it doesn't compete with the search, the page's main action.
                .pageButtonStyle()
                .controlSize(.large)
                .disabled(applyingID != nil)
                Text("Nur ein Vorschlag.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func fasterSubtitle(_ option: ExitOption) -> String {
        let arrival = String(localized: "an \(option.arrival.timeString) in \(target.displayName)")
        guard let mine = results.compactMap({ $0.arrival?.best }).min() else { return arrival }
        let saved = Int(mine.timeIntervalSince(option.arrival) / 60)
        return saved > 0 ? String(localized: "\(arrival) · \(saved) Min. früher") : arrival
    }

    /// The train with its stop list – tapping a stop moves the exit.
    private var exitCard: some View {
        VStack(spacing: 12) {
            Card {
                HStack(spacing: 12) {
                    IconTile(systemImage: "arrow.down.right.circle.fill", color: .brand, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        if design == .fahrkarte {
                            // The ticket's small label over the big value.
                            JourneyTicketCaption(text: String(localized: "Ausstieg"))
                            Text(exitStation.displayName)
                                .font(.title3.weight(.bold))
                                .fontDesign(.rounded)
                                .lineLimit(2)
                        } else {
                            Text("Ausstieg: \(exitStation.displayName)")
                                .font(.headline)
                                .lineLimit(2)
                        }
                        Text(exitChanged
                             ? "statt \(leg.destination.displayName) · an \(exitArrival.timeString)"
                             : "wie geplant · an \(exitArrival.timeString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button {
                        withAnimation(.snappy) { showStops.toggle() }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.subheadline.weight(.semibold))
                            .rotationEffect(.degrees(showStops ? 180 : 0))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .roundActionBackground()
                    .accessibilityLabel(showStops ? "Halteliste ausblenden" : "Anderen Halt wählen")
                }
            }

            if showStops {
                if let shownTrip {
                    VStack(spacing: 12) {
                        TripContent(trip: shownTrip, highlight: leg.origin,
                                    boardingID: $boardingID, exitID: $exitID, exitOnly: true,
                                    onSelectStop: { _ in exitPicked() })
                        manualStopButton
                    }
                    .transition(.fold)
                } else if let tripError {
                    ErrorBanner(error: tripError)
                } else {
                    ProgressView("Lade Fahrtverlauf …")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                }
            }
        }
    }

    /// Asked after picking a new exit on the last train: end the journey there, or go on to the goal.
    private var endOrContinueCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                OptionLabel(title: String(localized: "Und dann?"), subtitle: String(localized: "Ausstieg in \(exitStation.displayName) um \(exitArrival.timeString)"),
                            icon: "arrow.triangle.branch")
                Button {
                    endJourneyAtExit()
                } label: {
                    Label("Reise in \(exitStation.displayName) beenden", systemImage: "flag.checkered")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        // Liquid Glass would draw it white whatever the accent; the flat button does this itself.
                        .foregroundStyle(Color.onBrand)
                }
                .pageButtonStyle(.prominent)
                .tint(.brand)
                .controlSize(.large)
                .disabled(exitLeg == nil || legIndex == nil)
                Button {
                    searchOnwards()
                } label: {
                    Label("Weiter nach \(finalDestination.displayName)", systemImage: "arrow.right.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .pageButtonStyle()
                .controlSize(.large)
                .disabled(products.isEmpty || destination == nil)
            }
        }
        .transition(.fold)
    }

    /// For a halt that isn't in the timetable, e.g. doors opened at a station during a disruption.
    private var manualStopButton: some View {
        VStack(spacing: 8) {
            Button {
                showManualStopSheet = true
            } label: {
                Label("Halt hinzufügen", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .pageButtonStyle()
            .controlSize(.large)
            Text("Hält der Zug außerplanmäßig, z. B. bei einer Störung? Trag den Halt ein, um dort auszusteigen.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    /// Where the journey should go from the new exit, with the via points of the original search
    /// still editable – those not passed yet.
    private var routeCard: some View {
        let passed = Set(viaRows.prefix(passedViaCount).map(\.id))
        return Card(padding: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    IconTile(systemImage: "smallcircle.filled.circle", color: .secondary, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        if design == .fahrkarte {
                            JourneyTicketCaption(text: String(localized: "Weiter ab"))
                            Text(exitStation.displayName).font(.title2.weight(.bold)).fontDesign(.rounded).lineLimit(1)
                        } else {
                            Text("Weiter ab").font(.caption).foregroundStyle(.secondary)
                            Text(exitStation.displayName).font(.subheadline.weight(.semibold)).lineLimit(1)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider().padding(.leading, 54)

                ForEach($viaRows) { $row in
                    if !passed.contains(row.id) {
                        ViaRowView(row: $row, focus: $focused, focusValue: .via(row.id)) {
                            withAnimation(.snappy) { viaRows.removeAll { $0.id == row.id } }
                        }
                        Divider().padding(.leading, 54)
                    }
                }

                StationInput(label: String(localized: "Ziel"), placeholder: String(localized: "Wohin?"), systemImage: "mappin.circle.fill",
                             station: $destination, focus: $focused, focusValue: .destination)

                if viaRows.count - passed.count < Self.maxViaPoints {
                    Divider().padding(.leading, 54)
                    Button {
                        withAnimation(.snappy) { viaRows.append(ViaRow()) }
                    } label: {
                        Label("Zwischenhalt hinzufügen", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            // On the ticket the goal and the stops read like "Von" and "Nach": a small label over a big name.
            .environment(\.ticketStationFields, design == .fahrkarte)
            .clipShape(.rect(cornerRadius: 22, style: .continuous))
        }
    }

    private var optionsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 16) {
                Button {
                    showBufferPopover = true
                } label: {
                    HStack {
                        OptionLabel(title: String(localized: "Zeit zum Umsteigen"), subtitle: String(localized: "\(minTransferMinutes) Min."),
                                    icon: "clock.badge.checkmark")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showBufferPopover) {
                    MinimumStayPopover(minutes: $minTransferMinutes, stationName: exitStation.displayName,
                                       isPresented: $showBufferPopover)
                }

                Divider()

                Toggle(isOn: $onlyValidTicket) {
                    let ticket = model.settings.ticketType
                    OptionLabel(title: ticket.filterTitle, subtitle: ticket.filterSubtitle, icon: ticket.symbolName)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    OptionLabel(title: String(localized: "Max. Umstiege"), subtitle: String(localized: "Weniger Umsteigen, evtl. länger unterwegs"),
                                icon: "arrow.triangle.swap")
                    MaxTransfersPicker(maxTransfers: $maxTransfers)
                }

                productsButton
            }
        }
    }

    private var productsButton: some View {
        Button {
            showProductsPopover = true
        } label: {
            HStack {
                OptionLabel(title: String(localized: "Verkehrsmittel"), subtitle: productSummary(products),
                            icon: "train.side.front.car")
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showProductsPopover) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Verkehrsmittel").font(.subheadline.weight(.semibold))
                ProductChips(products: $products)
                Button {
                    showProductsPopover = false
                } label: {
                    Text("Fertig").foregroundStyle(Color.onBrand)
                }
                    .pageButtonStyle(.prominent)
                    .tint(.brand)
                    .frame(maxWidth: .infinity)
            }
            .padding()
            .frame(minWidth: 340)
            .presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder
    private var searchOrApplyButton: some View {
        if endsAtExit {
            VStack(spacing: 8) {
                Button {
                    apply(continuation: nil)
                } label: {
                    Group {
                        if applyingID != nil {
                            ProgressView()
                        } else {
                            Label("Reise hier beenden", systemImage: "flag.checkered")
                        }
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, design == .minimal ? 0 : 6)
                    // Liquid Glass would draw it white whatever the accent; the flat button does this itself.
                    .foregroundStyle(Color.onBrand)
                }
                .pageButtonStyle(.prominent)
                .tint(.brand)
                .controlSize(.large)
                .disabled(applyingID != nil || exitLeg == nil || legIndex == nil)
                Text("\(exitStation.displayName) ist schon dein Ziel.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Button {
                searchOnwards()
            } label: {
                Label("Verbindungen suchen", systemImage: "magnifyingglass")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, design == .minimal ? 0 : 6)
                    // Liquid Glass would draw it white whatever the accent; the flat button does this itself.
                    .foregroundStyle(Color.onBrand)
            }
            .pageButtonStyle(.prominent)
            .tint(.brand)
            .controlSize(.large)
            .disabled(isSearching || products.isEmpty || destination == nil
                      || viasAhead.contains { $0.station == nil })
        }
    }

    // MARK: Applied

    @ViewBuilder
    private func appliedContent(_ updated: Journey, exit: Leg) -> some View {
        Card {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(Color.punctual.gradient)
                Text("Reiseplan aktualisiert").font(.headline).journeyRoundedType()
                Text("Ausstieg in \(exit.destination.displayName) um \(exit.arrival.best.timeString).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }

        JourneyCard(journey: updated)

        if isLookingUpCheckin {
            HStack(spacing: 10) {
                ProgressView()
                Text("Prüfe deinen Check-in …").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if let checkinError { ErrorBanner(error: checkinError) }

        if checkinFixed {
            Card {
                HStack(spacing: 12) {
                    IconTile(systemImage: "checkmark.seal.fill", color: .punctual, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Check-in angepasst").font(.headline).journeyRoundedType()
                        Text(checkinReplaced
                             ? "Neu angelegt als manuelle Fahrt bis \(exit.destination.displayName)."
                             : "Dein Check-in endet jetzt in \(exit.destination.displayName).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        } else if let status = checkinToFix {
            checkinSuggestion(status, exit: exit)
        }
    }

    private func checkinSuggestion(_ status: TraewellingStatus, exit: Leg) -> some View {
        let asManualTrip = needsManualTrip(exit)
        let exitName = exit.destination.displayName
        return Card {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    IconTile(systemImage: "checkmark.seal.fill", color: .brand, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Träwelling-Check-in anpassen?").font(.headline).journeyRoundedType()
                        Text(asManualTrip
                             ? "Du bist bis \(checkedInDestinationName(status)) eingecheckt. \(exitName) ist auf Träwelling kein Halt dieser Fahrt, darum wird dein Check-in als manuelle Fahrt bis \(exitName) neu angelegt."
                             : "Du bist bis \(checkedInDestinationName(status)) eingecheckt, steigst jetzt aber in \(exitName) aus.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                Button {
                    if asManualTrip {
                        confirmManualTrip = true
                    } else {
                        fixCheckin(status, exit: exit)
                    }
                } label: {
                    Group {
                        if isFixingCheckin {
                            ProgressView()
                        } else if asManualTrip {
                            Label("Als manuelle Fahrt bis \(exitName) einchecken", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("Ausstieg auf \(exitName) ändern", systemImage: "arrow.down.right.circle.fill")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    // Liquid Glass would draw it white whatever the accent; the flat button does this itself.
                    .foregroundStyle(Color.onBrand)
                }
                .pageButtonStyle(.prominent)
                .tint(.brand)
                .controlSize(.large)
                .disabled(isFixingCheckin)
                .confirmationDialog("Check-in ersetzen?", isPresented: $confirmManualTrip, titleVisibility: .visible) {
                    Button("Check-in ersetzen", role: .destructive) { replaceCheckin(status, exit: exit) }
                } message: {
                    Text("Dein Check-in wird neu angelegt. Likes und Kommentare gehen dabei verloren.")
                }
            }
        }
    }

    /// Whether the check-in has to become a manual trip to end at `exit`: a stop added by hand is never
    /// on Träwelling's trip, and moving the exit may have just found that out for another one.
    private func needsManualTrip(_ exit: Leg) -> Bool {
        checkinNeedsManualTrip || exit.stopovers.last?.isManual == true
    }

    private func checkedInDestinationName(_ status: TraewellingStatus) -> String {
        if let station = status.journey(geometry: nil)?.legs.first?.destination { return station.displayName }
        let stop = status.checkin.destination
        return stop.station?.name ?? stop.name ?? "?"
    }

    /// Makes a stop added by hand the exit. One the train stops at anyway after boarding is simply picked.
    private func addManualStop(_ station: Station, time: Date) {
        let stop = Stopover.manual(at: station, time: time)
        guard let base = trip ?? legTrip else { return }
        if base.inserting(manualStop: stop, boardingAt: leg.origin, departingAround: leg.departure.planned) != nil {
            manualStop = stop
            exitID = stop.id
        } else if let boarding = boardingIndex(in: base),
                  let existing = base.stopovers[(boarding + 1)...].first(where: { $0.station.isSamePlace(as: station) }) {
            manualStop = nil
            exitID = existing.id
        } else {
            return
        }
        exitPicked()
    }

    /// A hand-picked exit invalidates results found for the previous one. The new ones are searched
    /// right away, unless the journey may end there (last train, asked first) or already does.
    private func exitPicked() {
        withAnimation(.snappy) {
            showStops = false
            results = []
            hasSearched = false
            fasterOption = nil
        }
        guard !asksEndOrContinue, !endsAtExit, exitChanged else { return }
        searchOnwards()
    }

    private func searchOnwards() {
        guard destination != nil, !products.isEmpty, !viasAhead.contains(where: { $0.station == nil }) else { return }
        Task {
            await runSearch()
            await scanForFasterExit()
        }
    }

    /// The new exit becomes the goal and the journey ends there.
    private func endJourneyAtExit() {
        destination = exitStation
        apply(continuation: nil)
    }

    // MARK: Actions

    private func setUp() async {
        destination = finalDestination
        viaRows = (search?.via ?? []).map(ViaRow.init)
        searchedViaIDs = Set(viaRows.map(\.id))
        products = search?.products ?? Set(Product.allCases)
        maxTransfers = search?.maxTransfers
        onlyValidTicket = search?.onlyValidTicket ?? model.settings.ticketFilterByDefault
    }

    /// Starts over for the train that is now selected.
    private func loadSelectedLeg() async {
        trip = nil
        tripError = nil
        exitID = nil
        manualStop = nil
        results = []
        hasSearched = false
        fasterOption = nil
        resetRequirements()
        seedStops(in: legTrip)
        await loadTrip()
    }

    /// Picks the boarding and exit stop of the current plan in `trip`'s stop list.
    private func seedStops(in trip: Trip?) {
        guard let trip else { return }
        guard let board = boardingIndex(in: trip) else { return }
        boardingID = trip.stopovers[board].id
        if exitID == nil || !trip.stopovers.contains(where: { $0.id == exitID }) {
            exitID = trip.exitIndex(at: leg.destination, after: board, arrivingAround: leg.arrival.planned)
                .map { trip.stopovers[$0].id }
        }
    }

    private func loadTrip() async {
        guard leg.tripId != nil else { return }
        do {
            let loaded = try await model.provider.trip(for: leg)
            var fresh = loaded
            if let timetables = model.timetablesClient {
                fresh = await timetables.tripWithRealtime(loaded)
            }
            // The full trip has different stop IDs than the leg's own stops – re-seed against it.
            let keptExit = exitStation
            let keptArrival = exitStop?.arrival?.planned ?? leg.arrival.planned
            trip = fresh
            // Through `shownTrip`, so a stop added by hand meanwhile stays the exit.
            if let shown = shownTrip, let board = boardingIndex(in: shown) {
                boardingID = shown.stopovers[board].id
                exitID = shown.exitIndex(at: keptExit, after: board, arrivingAround: keptArrival).map { shown.stopovers[$0].id }
            } else {
                boardingID = nil
                exitID = nil
            }
            tripError = nil
        } catch is CancellationError {
        } catch {
            tripError = error
        }
    }

    private func runSearch() async {
        guard let destination else { return }
        isSearching = true
        defer { isSearching = false }
        do {
            var found: [Journey]
            if requirements.isEmpty {
                let options = ReplanOptions(destination: destination, via: viasAhead.waypoints(),
                                            products: products, maxTransfers: maxTransfers,
                                            minTransferMinutes: minTransferMinutes)
                found = try await model.journeyReplanner.continuations(
                    from: exitStation, arriving: exitArrival, options: options)
                if onlyValidTicket { found = found.filter(model.ticketFilter.isValid) }
            } else {
                // A pinned train decides the route; via stops and vehicle filters don't apply to it.
                let departAfter = exitArrival.addingTimeInterval(TimeInterval(minTransferMinutes * 60))
                let plan = try await model.trainRoutePlanner.plan(
                    requirements, from: exitStation, to: destination, date: departAfter)
                resolvedTrainNames = plan.resolvedNames
                breaksBoardingRules = plan.breaksBoardingRules
                found = await model.journeyReplanner.withRealtime(plan.journeys).filter { journey in
                    (journey.departure?.best ?? .distantPast) >= exitArrival
                        && !journey.connectionIssues().contains(where: \.isBlocking)
                }
                if onlyValidTicket {
                    // Don't leave the user with nothing if the pinned train itself isn't valid with the ticket.
                    let valid = found.filter(model.ticketFilter.isValid)
                    if !valid.isEmpty { found = valid }
                }
            }
            withAnimation(.snappy) {
                results = found
                hasSearched = true
            }
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error
            hasSearched = true
        }
    }

    /// Looks for a stop that reaches the goal sooner than the one the user picked – e.g. a new goal
    /// that lies before the planned exit, where riding on and coming back costs time. Only stops the
    /// train hasn't passed yet are considered, so a station already left is never proposed.
    private func scanForFasterExit() async {
        fasterOption = nil
        guard requirements.isEmpty, let destination, let trip = shownTrip else { return }
        isScanningExits = true
        defer { isScanningExits = false }
        let options = ReplanOptions(destination: destination, via: viasAhead.waypoints(),
                                    products: products, maxTransfers: maxTransfers,
                                    minTransferMinutes: minTransferMinutes)
        let found = await model.journeyReplanner.exitOptions(
            on: trip, boardingAt: leg.origin, departingAround: leg.departure.planned, notBefore: .now, options: options)
        guard let best = found.first(where: { !$0.exit.station.isSamePlace(as: exitStation) }) else { return }
        // With results of their own, only a noticeably earlier arrival is worth interrupting for.
        if let mine = results.compactMap({ $0.arrival?.best }).min(),
           best.arrival > mine.addingTimeInterval(-JourneyReplanner.worthMentioning) { return }
        withAnimation(.snappy) { fasterOption = best }
    }

    private func apply(continuation: Journey?, exit overrideExit: Leg? = nil) {
        guard let exit = overrideExit ?? exitLeg, let index = legIndex else {
            error = TransitError.notFound(String(localized: "Diese Teilstrecke im Reiseplan"))
            return
        }
        applyingID = continuation?.id ?? "end"
        let updated = JourneyReplanner.rebuild(journey, replacingLegAt: index, with: exit,
                                               continuation: continuation)
        let reason = exitChanged ? String(localized: "Ausstieg in \(exit.destination.displayName)") : String(localized: "Route neu geplant")
        if let entry = model.savedEntry(for: journey) {
            model.replaceSaved(id: entry.id, with: updated, reason: reason, search: updatedSearch)
        }
        onApply(updated, target)
        applyingID = nil
        withAnimation(.snappy) {
            appliedExit = exit
            appliedJourney = updated
        }
        Task { await lookUpCheckin(exit: exit) }
    }

    /// The search options as they now stand, stored with the journey for the next re-plan.
    private var updatedSearch: ConnectionSearch? {
        guard let destination, var updated = search else { return nil }
        updated.to = destination
        // Passed vias too: a later re-plan from an earlier train still needs them.
        updated.via = viaRows.waypoints()
        updated.products = products
        updated.maxTransfers = maxTransfers
        updated.onlyValidTicket = onlyValidTicket
        return updated
    }

    /// Checks whether a Träwelling check-in on this train now ends somewhere the user isn't going.
    private func lookUpCheckin(exit: Leg) async {
        guard model.settings.traewellingEnabled, await model.traewelling.isLoggedIn, !exit.destination.isSamePlace(as: leg.destination) else { return }
        isLookingUpCheckin = true
        defer { isLookingUpCheckin = false }
        guard let status = try? await model.traewelling.checkin(matching: leg),
              let checkedIn = status.journey(geometry: nil)?.legs.first,
              !checkedIn.destination.isSamePlace(as: exit.destination) else { return }
        withAnimation(.snappy) { checkinToFix = status }
    }

    private func fixCheckin(_ status: TraewellingStatus, exit: Leg) {
        isFixingCheckin = true
        Task {
            defer { isFixingCheckin = false }
            do {
                try await model.traewelling.changeDestination(of: status, to: exit.destination,
                                                              arrival: exit.arrival.planned)
                model.updateTrackedCheckin(statusId: status.id, leg: exit)
                withAnimation(.bouncy) {
                    checkinFixed = true
                    checkinToFix = nil
                }
                checkinError = nil
            } catch TraewellingError.stopNotOnTrip {
                // Träwelling's trip doesn't stop there (e.g. a Zusatzhalt): offer the manual trip instead.
                withAnimation(.snappy) { checkinNeedsManualTrip = true }
                checkinError = nil
            } catch {
                checkinError = error
            }
        }
    }

    private func replaceCheckin(_ status: TraewellingStatus, exit: Leg) {
        isFixingCheckin = true
        Task {
            defer { isFixingCheckin = false }
            do {
                try await model.replaceCheckinWithManualTrip(status, leg: exit)
                withAnimation(.bouncy) {
                    checkinReplaced = true
                    checkinFixed = true
                    checkinToFix = nil
                }
                checkinError = nil
            } catch {
                checkinError = error
            }
        }
    }
}
