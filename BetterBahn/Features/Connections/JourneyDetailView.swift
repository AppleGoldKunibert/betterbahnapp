import BetterBahnKit
import SwiftUI
import UIKit

struct JourneyDetailView: View {
    @State var journey: Journey
    let finalDestination: Station
    /// Old plans are shown without actions.
    var readOnly = false
    var title = String(localized: "Reiseplan")
    /// Options this journey was searched with, so a re-plan can pick them up.
    var search: ConnectionSearch?

    @Environment(AppModel.self) private var model
    @Environment(\.appDesign) private var design
    @State private var legToReplace: LegSelection?
    @State private var legToReplan: LegSelection?
    @State private var checkinLeg: Leg?
    @State private var shownCheckin: ShownCheckin?
    @State private var showAlternatives = false
    @State private var showJourneyMap = false
    @State private var showJourneyEditor = false
    /// Set once the live data asked for on opening is in (or took longer than `LoadingDeadline.liveData`),
    /// so a journey never loaded live before doesn't first show the timetable and then jump to the delays.
    /// One seen before shows its last live data at once and refreshes in the background.
    @State private var liveDataLoaded = false
    /// The destination picked when the journey was edited, so later edits and "Anderer Zug" route there
    /// instead of back to the one the journey was opened with.
    @State private var editedDestination: Station?
    /// Whether DB's dispatchers let a connecting train wait, keyed by the departing leg's id. Put onto the
    /// journey's legs, and again onto each refresh that was asked for before they came in.
    @State private var dispositions: [String: TransferDispositionUpdate] = [:]
    /// Transfers whose incoming train is often too late there (#316), keyed by the incoming leg's id.
    @State private var transferWarnings: [String: String] = [:]
    /// Where to board for a quick transfer or exit (#383), keyed by the leg to board.
    @State private var coachAdvice: [String: CoachAdvice] = [:]
    /// Lifts out of order where the journey needs one (#486).
    @State private var liftAlerts: [JourneyLiftAlert] = []
    /// The forecast on arrival and at long transfers (#385).
    @State private var weather = JourneyWeather()
    /// CO₂ compared with car and plane (#386), once the track geometry is in.
    @State private var co2: CO2Comparison?

    /// Where the journey is going now.
    private var goal: Station { editedDestination ?? finalDestination }

    struct LegSelection: Identifiable {
        let index: Int
        let leg: Leg
        /// Set when picking a train for a missed connection: only trains leaving then or later.
        var notBefore: Date?
        var id: String { leg.id }
    }

    var body: some View {
        ScrollView {
            if !liveDataLoaded, loadsLiveDataOnOpen {
                ProgressView("Lade Echtzeitdaten …")
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .containerRelativeFrame(.vertical)
            } else {
                // Exactly as wide as the scroll view offers, however wide a row inside gets: anything wider
                // would let the whole page be dragged sideways (#436). Not `containerRelativeFrame`, which
                // next to another column (iPad, iPhone Duo) also counts the part under it and cuts the cards
                // off (#465, #487).
                plan.frame(minWidth: 0, maxWidth: .infinity)
            }
        }
        .closesMenusOnScroll()
        .refreshable {
            await TimetablesClient.invalidateDelays()
            await refreshRealtime()
            await loadDispositions()
            await loadCoachAdvice()
            await loadLiftAlerts()
        }
        // A seat saved on the way changes where to walk before a transfer.
        .onChange(of: model.savedSeats) { Task { await loadCoachAdvice() } }
        // A like on one of this journey's check-ins was tapped (#447): show that check-in.
        .onChange(of: model.checkinToShow, initial: true) { _, id in
            guard let id, let leg = journey.legs.first(where: { model.checkinStatusIDs[$0.id] == id }) else { return }
            model.checkinToShow = nil
            shownCheckin = ShownCheckin(leg: leg, statusId: id)
        }
        .task {
            // An old journey gets the delays its day really had from the train statistics.
            guard readOnly, let entry = model.pastJourneys.first(where: { $0.journey == journey }) else { return }
            await model.fillDelaysFromStatistics(only: entry.id)
            if let filled = model.pastJourneys.first(where: { $0.id == entry.id }), filled.journey != journey {
                withAnimation { journey = filled.journey }
            }
        }
        .task {
            if !readOnly, model.savedEntry(for: journey) == nil, let seen = model.liveJourneys.value(for: journey.id) {
                journey = seen
            }
            await LoadingDeadline.run({ @MainActor in
                await refreshRecentlyFinished()
                await fillMissingPlatforms()
                // Live data right away on opening, instead of only after the first pull-to-refresh.
                await refreshRealtime()
            }, showingAfter: LoadingDeadline.liveData) { liveDataLoaded = true }
            liveDataLoaded = true
            await loadDispositions()
            await loadTransferWarnings()
            await loadCoachAdvice()
            await loadLiftAlerts()
            // Keep a saved journey's delays current while it's open.
            while !Task.isCancelled {
                try? await Task.sleep(for: AppModel.realtimeRefreshInterval)
                guard !Task.isCancelled else { return }
                if model.savedEntry(for: journey) != nil { await refreshRealtime() }
                await loadDispositions()
                await loadCoachAdvice()
                await loadLiftAlerts()
            }
        }
        .task(id: journey.transitLegs.map(\.id)) { await loadCO2() }
        .task(id: weatherPoints) {
            var loaded = JourneyWeather()
            if !weatherPoints.isEmpty { loaded = await WeatherClient.shared.weather(for: journey) }
            guard !Task.isCancelled, loaded != weather else { return }
            withAnimation { weather = loaded }
        }
        .tabBarSafePadding()
        .background { AppBackground() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $legToReplace) { selection in
            AlternativeTrainsSheet(leg: selection.leg, notBefore: selection.notBefore, nextLeg: nextTransitLeg(after: selection.index),
                                   rerouteTarget: rerouteTargetIndex(for: selection).map { journey.legs[$0].destination },
                                   rerouteNextLeg: nextTransitLeg(after: rerouteTargetIndex(for: selection))) { newLegs in
                try await model.trainPicker.replacing(legsIn: replacedRange(for: selection, by: newLegs), in: journey,
                                                      with: newLegs, finalDestination: goal)
            } onApply: { replacement, showAlternatives in
                let updated = replacement.journey
                withAnimation {
                    if let entry = model.savedEntry(for: journey) {
                        model.replaceSaved(id: entry.id, with: updated, reason: String(localized: "Anderer Zug gewählt"))
                    }
                    journey = updated
                }
                // A new item swaps the open sheet for the missed train's alternatives.
                if showAlternatives, let missed = replacement.missedConnection {
                    legToReplace = LegSelection(index: missed.legIndex, leg: missed.leg, notBefore: missed.earliestDeparture)
                }
            }
        }
        .sheet(item: $legToReplan) { selection in
            JourneyReplanSheet(journey: journey, startLeg: selection.leg, finalDestination: goal,
                               search: replanSearch) { updated, destination in
                editedDestination = destination
                withAnimation { journey = updated }
            }
        }
        .sheet(isPresented: $showJourneyEditor) {
            JourneyReplanSheet(journey: journey, finalDestination: goal,
                               search: replanSearch) { updated, destination in
                editedDestination = destination
                withAnimation { journey = updated }
            }
        }
        .sheet(item: $checkinLeg) { CheckinSheet(leg: $0) }
        .sheet(item: $shownCheckin) { CheckinDetailSheet(leg: $0.leg, statusId: $0.statusId) }
        .sheet(isPresented: $showAlternatives) {
            if let entry = model.savedEntry(for: journey) {
                AlternativeJourneySheet(entry: entry) { newJourney in
                    withAnimation { journey = newJourney }
                }
            }
        }
        .sheet(isPresented: $showJourneyMap) {
            JourneyMapView(journey: journey, finalDestination: goal)
        }
        .onChange(of: model.savedEntry(for: journey)?.journey) { _, refreshed in
            // Pick up realtime refreshes of this saved journey.
            if let refreshed, refreshed != journey { journey = refreshed }
        }
    }

    private var plan: some View {
        VStack(spacing: 16) {
            summaryCard
            if let entry = model.savedEntry(for: journey), let claim = model.passengerRightsClaim(for: entry) {
                PassengerRightsCard(entry: entry, claim: claim)
            }
            if !readOnly { issuesCard }
            ForEach(Array(journey.legs.enumerated()), id: \.element.id) { index, leg in
                if !leg.isWalking {
                    LegCard(
                        leg: leg,
                        transferBroken: !journey.isOver()
                            && journey.brokenTransferIndices.contains(journey.transitLegs.firstIndex(of: leg) ?? -1),
                        onReplace: readOnly || !model.settings.trainChoiceEnabled ? nil
                            : { legToReplace = LegSelection(index: index, leg: leg) },
                        onReplan: readOnly || !model.settings.editJourneyEnabled ? nil
                            : { legToReplan = LegSelection(index: index, leg: leg) },
                        onCheckin: readOnly || !model.settings.traewellingEnabled ? nil : { checkinLeg = leg },
                        // Viewing a check-in is no change to the plan, so old plans offer it too.
                        onShowCheckin: model.settings.traewellingEnabled
                            ? model.checkinStatusIDs[leg.id].map { id -> () -> Void in { shownCheckin = ShownCheckin(leg: leg, statusId: id) } }
                            : nil,
                        reservation: model.reservation(for: leg, in: journey),
                        komfortCheckin: model.komfortCheckin(for: leg, in: journey),
                        savesSeat: !readOnly,
                        coachAdvice: coachAdvice[leg.id],
                        // Next to the transfer when there is one.
                        showsCoachAdvice: transferInfo(after: leg) == nil,
                        arrivalWeather: weather.arrival(of: leg, in: journey),
                        liftWarnings: liftAlerts.filter { $0.place != .transfer && $0.legID == leg.id }
                            .map { "\($0.station): \($0.alert.text)" }
                    )
                    if let info = transferInfo(after: leg) {
                        TransferRow(from: leg, to: info.next, walk: info.walk, isPast: journey.isOver(),
                                    disposition: info.next.disposition(waitingFor: leg), warning: transferWarnings[leg.id],
                                    coachAdvice: coachAdvice[leg.id],
                                    liftWarnings: liftAlerts.filter { $0.place == .transfer && $0.legID == leg.id }.map(\.alert.text),
                                    caught: journey.isMarkedCaught(after: leg))
                    }
                }
            }
            if let co2, co2.savedComparedToCar >= 0.1 { CO2SavingButton(comparison: co2) }
            if !readOnly { historySection }
        }
        .padding(.horizontal)
        .padding(.bottom, 32)
        .readableWidth()
        .environment(\.bikeMode, model.settings.bike(searchingWithBike: replanSearch?.withBike ?? model.settings.searchWithBike))
    }

    /// Where to board for each tight transfer and the exit (#383); not for old plans or a journey that is over.
    private func loadCoachAdvice() async {
        guard !readOnly, !journey.isOver() else { return }
        let advice = await model.coachAdvice(for: journey)
        guard advice != coachAdvice else { return }
        withAnimation { coachAdvice = advice }
    }

    /// Lifts out of order at the start, the transfers and the destination (#486); not for a journey that is over.
    private func loadLiftAlerts() async {
        guard !journey.isOver() else { return }
        let alerts = await model.liftAlerts(for: journey)
        guard alerts != liftAlerts else { return }
        withAnimation { liftAlerts = alerts }
    }

    /// Which tight transfers the incoming train usually misses (#316); not for a journey that is over.
    private func loadTransferWarnings() async {
        guard !journey.isOver() else { return }
        transferWarnings = await TrainStatisticsModel.transferWarnings(for: journey, upTo: 15, here: true, bahnDe: model.provider.bahnDe)
    }

    /// Measures the legs along their tracks (cached, like the journey map) for the CO₂ comparison.
    private func loadCO2() async {
        let legs = journey.transitLegs, model = model
        let geometries = await withTaskGroup(of: (String, [Coordinate]?).self) { group in
            for leg in legs { group.addTask { await (leg.id, model.geometry(for: leg)) } }
            var found: [String: [Coordinate]] = [:]
            for await (id, geometry) in group { found[id] = geometry }
            return found
        }
        guard !Task.isCancelled else { return }
        co2 = CO2Comparison(legs: legs, geometries: geometries)
    }

    /// Where the weather is looked up; reloads when a delay moves an arrival (the forecasts stay cached).
    /// None for old plans or with the setting off.
    private var weatherPoints: [WeatherPoint] {
        readOnly || !model.settings.showWeather ? [] : journey.weatherPoints
    }

    /// Whether opening waits for live data (see the `.task` above): only for a journey not seen live yet.
    private var loadsLiveDataOnOpen: Bool { !readOnly && !model.hasLiveData(for: journey) }

    /// The options to start a re-plan from: this view's own, else whatever was saved with the journey.
    private var replanSearch: ConnectionSearch? { search ?? model.savedEntry(for: journey)?.search }

    private func nextTransitLeg(after index: Int?) -> Leg? {
        index.flatMap { journey.nextTransitLegIndex(after: $0) }.map { journey.legs[$0] }
    }

    /// The leg ending at the next via or the destination, for "Andere Routenführung" from `selection`.
    private func rerouteTargetIndex(for selection: LegSelection) -> Int? {
        journey.rerouteTargetIndex(from: selection.index, vias: replanSearch?.via.map(\.station) ?? [], finalDestination: goal)
    }

    /// The legs `newLegs` replace: just the picked one, or up to the next via for an "Andere Routenführung".
    private func replacedRange(for selection: LegSelection, by newLegs: [Leg]) -> ClosedRange<Int> {
        guard let end = newLegs.last?.destination, !end.isSamePlace(as: selection.leg.destination),
              let target = rerouteTargetIndex(for: selection), end.isSamePlace(as: journey.legs[target].destination)
        else { return selection.index...selection.index }
        return selection.index...target
    }

    /// Pull-to-refresh: re-fetches realtime data (delays, platforms, cancellations) for every leg.
    private func refreshRealtime() async {
        guard !readOnly else { return }
        let refreshed = await model.journeyRefresher.refresh(journey).applying(Array(dispositions.values))
            .keepingCaughtMarks(of: journey)
        if model.savedEntry(for: journey) == nil { model.rememberLive(refreshed) }
        guard refreshed != journey else { return }
        if let entry = model.savedEntry(for: journey) {
            model.updateSavedJourneyData(id: entry.id, journey: refreshed)
        }
        withAnimation { journey = refreshed }
    }

    /// Asks bahn.expert whether the connecting trains wait (see `BahnExpertClient.dispositions(in:now:)`).
    /// A failed lookup keeps what was known.
    private func loadDispositions() async {
        guard !readOnly, let bahnExpert = model.provider.bahnExpert else { return }
        let updates = await bahnExpert.dispositions(in: journey)
        guard !updates.isEmpty else { return }
        for update in updates { dispositions[update.departing.id] = update }
        let decided = journey.applying(updates)
        guard decided != journey else { return }
        if let entry = model.savedEntry(for: journey) {
            model.updateSavedJourneyData(id: entry.id, journey: decided)
        }
        withAnimation { journey = decided }
    }

    /// A saved journey is only refreshed until 10 minutes after it arrives, so its end keeps whatever
    /// delay DB reported last, often before the train got there. Opened within 24 hours of arriving,
    /// it's refreshed once more and stored, so it shows the real arrival like the trip view does.
    /// Once neither source has live data any more, the refresh keeps the delays it already had.
    private func refreshRecentlyFinished() async {
        guard let entry = recentlyFinishedEntry else { return }
        let refreshed = await model.journeyRefresher.refresh(journey).keepingCaughtMarks(of: journey)
        guard refreshed != journey else { return }
        model.updateSavedJourneyData(id: entry.id, journey: refreshed)
        withAnimation { journey = refreshed }
        await model.notifyPassengerRights(for: entry.id)
    }

    private var recentlyFinishedEntry: SavedJourney? {
        guard readOnly, let entry = model.pastJourneys.first(where: { $0.journey == journey }),
              let arrival = journey.arrival?.planned, arrival.addingTimeInterval(SavedJourney.liveDataLifetime) > .now else { return nil }
        return entry
    }

    /// Saved or imported journeys may still lack a Gleis Transitous didn't have; DB's schedule fills it,
    /// the Czech timetable those in Czechia, and stops a train's feed left out come from another feed.
    /// Before the live refresh, which also waits for bahn.de and can take a while: both lookups are
    /// usually cached from the search already.
    private func fillMissingPlatforms() async {
        guard !readOnly else { return }
        var filled = await model.provider.completingStopsAndPlatforms(of: journey, deadline: .seconds(3))
        if let timetables = model.timetablesClient {
            filled = await timetables.fillMissingPlatforms(in: filled)
        }
        guard filled != journey else { return }
        if let entry = model.savedEntry(for: journey) {
            model.updateSavedJourneyData(id: entry.id, journey: filled)
        }
        journey = filled
    }

    /// The next transit leg after `leg`, plus the walking leg between them, if any.
    private func transferInfo(after leg: Leg) -> (next: Leg, walk: Leg?)? {
        guard let index = journey.legs.firstIndex(of: leg) else { return nil }
        let rest = journey.legs[(index + 1)...]
        guard let next = rest.first(where: { !$0.isWalking }) else { return nil }
        return (next, rest.prefix(while: \.isWalking).first)
    }

    /// "Doch geschafft": the transfer worked after all, so its warning goes away.
    private func markCaught(_ issue: ConnectionIssue) {
        guard let marked = model.markCaught(issue, in: journey) else { return }
        withAnimation(.snappy) { journey = marked }
    }

    @ViewBuilder
    private var issuesCard: some View {
        let issues = journey.currentIssues()
        if !issues.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(issues) { issue in
                        HStack(alignment: .top, spacing: 12) {
                            let symbol = issue.isBlocking ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark.fill"
                            let tint: Color = issue.isBlocking ? .heavyDelay : .slightDelay
                            if isTicket {
                                // The warning keeps its color on the ticket, where tiles are grey.
                                Image(systemName: symbol)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(tint)
                                    .frame(width: 34, height: 34)
                            } else {
                                IconTile(systemImage: symbol, color: tint, size: 34)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.title).font(.headline).fontDesign(isTicket ? .rounded : nil)
                                Text(issue.message).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if issues.contains(where: \.isBlocking) {
                        Button {
                            if !model.isSaved(journey) { model.save(journey) }
                            showAlternatives = true
                        } label: {
                            Label("Alternative suchen", systemImage: "arrow.triangle.branch")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                // Liquid Glass would draw it white whatever the accent; the flat button does this itself.
                                .foregroundStyle(Color.onBrand)
                        }
                        .pageButtonStyle(.prominent)
                        .tint(.brand)
                        .controlSize(.large)
                    }
                    // The first missed transfer: the one the user is at.
                    if let missed = issues.first(where: { if case .transferMissed = $0 { true } else { false } }) {
                        Button {
                            markCaught(missed)
                        } label: {
                            Label("Doch geschafft", systemImage: "checkmark.circle")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .pageButtonStyle()
                        .controlSize(.large)
                    }
                }
            }
            .overlay {
                // Like a saved journey's ticket, a blocking problem frames the card in red.
                if isTicket, issues.contains(where: \.isBlocking) {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.heavyDelay, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if let versions = model.savedEntry(for: journey)?.previousVersions, !versions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: String(localized: "Frühere Reisepläne"), systemImage: "clock.arrow.circlepath")
                ForEach(versions) { version in
                    NavigationLink(value: ConnectionsRoute.journey(JourneyRoute(
                        journey: version.journey, finalDestination: finalDestination, readOnly: true,
                        title: String(localized: "Früherer Reiseplan")))) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Ersetzt \(version.replacedAt.formatted(date: .abbreviated, time: .shortened)) · \(version.reason)",
                                  systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .padding(.horizontal, 6)
                            JourneyCard(journey: version.journey).opacity(0.75)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 8)
        }
    }

    /// Minimal: a card with the times, the stations and the actions. Fahrkarte: the same as a ticket, the
    /// day and "Von / Nach" above the times, the actions below a perforation.
    @ViewBuilder
    private var summaryCard: some View {
        if isTicket {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 16) {
                    if let day = dayLabel { JourneyTicketCaption(text: day) }
                    summaryEnds
                    JourneySegmentBar(journey: journey)
                    summaryFacts
                }
                .padding(16)
                TicketPerforation()
                summaryActions
                    .padding(16)
            }
            .fontDesign(.rounded)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ticketBackground()
        } else {
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    summaryEnds
                    JourneySegmentBar(journey: journey)
                    summaryFacts
                    summaryActions
                }
            }
        }
    }

    /// The Fahrkarte design draws the summary as a ticket.
    private var isTicket: Bool { design == .fahrkarte }

    /// "Heute", "Morgen" or "Sa., 31. Okt." for the ticket's top line.
    private var dayLabel: String? {
        guard let date = journey.departure?.planned else { return nil }
        if Calendar.current.isDateInToday(date) { return String(localized: "Heute") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "Morgen") }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    /// Departure and arrival with their stations; on the ticket labelled "Von" and "Nach".
    private var summaryEnds: some View {
        HStack(alignment: .top) {
            if let departure = journey.departure, let first = journey.legs.first {
                VStack(alignment: .leading, spacing: 4) {
                    if isTicket { JourneyTicketCaption(text: String(localized: "Von")) }
                    TimeStack(time: departure, font: .largeTitle.weight(.bold))
                    Text(first.origin.displayName).font(.subheadline.weight(.semibold)).lineLimit(2)
                }
            }
            Spacer(minLength: 16)
            if let arrival = journey.arrival, let last = journey.legs.last {
                VStack(alignment: .trailing, spacing: 4) {
                    if isTicket { JourneyTicketCaption(text: String(localized: "Nach")) }
                    TimeStack(time: arrival, alignment: .trailing, font: .largeTitle.weight(.bold))
                    Text(last.destination.displayName).font(.subheadline.weight(.semibold)).lineLimit(2)
                        .multilineTextAlignment(.trailing)
                    if let forecast = weather.destination {
                        WeatherLabel(forecast: forecast, context: String(localized: "bei Ankunft"), station: last.destination.displayName)
                            .transition(.fold)
                    }
                }
            }
        }
    }

    /// Duration, transfers, the ticket it's valid with, and the map.
    private var summaryFacts: some View {
        HStack(spacing: 8) {
            if let duration = journey.duration {
                InfoChip(text: duration.durationString, systemImage: "clock.fill")
            }
            InfoChip(text: journey.transfers == 0 ? String(localized: "Direkt")
                     : journey.transfers == 1 ? String(localized: "1 Umstieg") : String(localized: "\(journey.transfers) Umstiege"),
                     systemImage: "arrow.triangle.swap")
            if model.ticketFilter.isValid(journey) {
                let ticket = model.settings.ticketType
                InfoChip(text: ticket.shortName, systemImage: ticket.symbolName, tint: .punctual)
            }
            Spacer(minLength: 0)
            if !readOnly {
                Button {
                    showJourneyMap = true
                } label: {
                    Image(systemName: "map.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .roundActionBackground()
                .accessibilityLabel("Reise auf Karte anzeigen")
            }
        }
    }

    @ViewBuilder
    private var summaryActions: some View {
        if !readOnly {
            liveActivityButton
        } else {
            Label("Alter Plan", systemImage: "archivebox.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private var shareTitle: String {
        guard let origin = journey.legs.first?.origin.displayName,
              let destination = journey.legs.last?.destination.displayName else { return String(localized: "Reiseplan") }
        return "\(origin) → \(destination)"
    }

    private var liveActivityButton: some View {
        VStack(alignment: .leading, spacing: 12) {
            SaveActionsLayout(spacing: 8) {
                SaveJourneyButton(journey: journey, search: search, shortLabel: true)
                HStack(spacing: 8) {
                    if !model.tickets(for: journey).isEmpty {
                        TicketButton(tickets: model.tickets(for: journey), journey: journey)
                    }
                    JourneyShareButton(journey: journey, title: shareTitle,
                                       onCheckin: readOnly || !model.settings.traewellingEnabled ? nil : { checkinLeg = $0 })
                    if !readOnly, let entry = model.savedEntry(for: journey) {
                        CalendarButton(entry: entry)
                        RegularTripButton(journey: journey)
                    }
                    if model.settings.editJourneyEnabled {
                        Button {
                            showJourneyEditor = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 40, height: 40)
                        }
                        .buttonStyle(.plain)
                        .roundActionBackground()
                        .accessibilityLabel("Reise bearbeiten")
                    }
                }
            }
            if model.isSaved(journey), model.settings.liveActivitiesEnabled {
                if LiveActivityManager.isSupported {
                    Label(model.liveActivities.isActive(journey)
                          ? "Läuft als Live-Aktivität"
                          : "Startet 30 Min. vor Abfahrt als Live-Aktivität",
                          systemImage: "bolt.badge.clock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                if let entry = model.savedEntry(for: journey),
                   model.isLiveActivityEligible(journey) || model.dismissedLiveActivityJourneyIDs.contains(entry.id) {
                    Toggle(isOn: Binding(
                        get: { !model.dismissedLiveActivityJourneyIDs.contains(entry.id)
                            && (model.manualLiveActivityJourneyID == entry.id || model.liveActivities.isActive(journey)) },
                        set: { model.setLiveActivity($0, for: entry.id) }
                    )) {
                        SummaryToggleLabel(title: LiveActivityManager.isSupported ? String(localized: "Als Widget und Live-Aktivität zeigen") : String(localized: "Als Widget zeigen"),
                                           systemImage: "arrow.left.arrow.right.circle.fill")
                    }
                }
            }
            if model.settings.exitReminders, let entry = model.savedEntry(for: journey), !entry.isFinished {
                Toggle(isOn: Binding(
                    get: { entry.exitRemindersOff != true },
                    set: { model.setExitReminders($0, for: entry.id) }
                )) {
                    SummaryToggleLabel(title: String(localized: "Ans Aussteigen erinnern (\(model.settings.exitReminderLead.displayName))"),
                                       systemImage: "bell.badge.fill")
                }
            }
        }
    }
}

/// A switch's label in the journey's summary: the text with a grey symbol.
private struct SummaryToggleLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }
}

/// A small label in capitals over a big value on the ticket ("VON", "NACH", the day).
struct JourneyTicketCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
    }
}

extension View {
    /// SF Rounded in the Fahrkarte design, the system font in Minimal: for titles and names on the
    /// journey's pages and sheets.
    func journeyRoundedType() -> some View {
        modifier(JourneyRoundedType())
    }
}

private struct JourneyRoundedType: ViewModifier {
    @Environment(\.appDesign) private var design

    func body(content: Content) -> some View {
        content.fontDesign(design == .fahrkarte ? .rounded : nil)
    }
}

/// The save button with the round actions beside it while its label fits in full; otherwise (a saved
/// journey with a ticket on a smaller iPhone, large text) the actions go below it instead of pushing
/// the row wider than the screen. A layout rather than `ViewThatFits`, so the buttons and their
/// sheets and alerts stay the same views when the row wraps.
private struct SaveActionsLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat = 8

    private func sizes(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (save: CGSize, actions: CGSize, beside: Bool) {
        let actions = subviews[1].sizeThatFits(.unspecified)
        guard let width = proposal.width else { return (subviews[0].sizeThatFits(.unspecified), actions, true) }
        let idealSave = subviews[0].sizeThatFits(.unspecified)
        if idealSave.width + spacing + actions.width <= width {
            let save = subviews[0].sizeThatFits(ProposedViewSize(width: width - spacing - actions.width, height: nil))
            return (save, actions, true)
        }
        return (subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil)), actions, false)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        let (save, actions, beside) = sizes(proposal, subviews)
        return beside
            ? CGSize(width: save.width + spacing + actions.width, height: max(save.height, actions.height))
            : CGSize(width: max(save.width, actions.width), height: save.height + lineSpacing + actions.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
            return
        }
        let (save, actions, beside) = sizes(ProposedViewSize(width: bounds.width, height: nil), subviews)
        if beside {
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(save))
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(actions))
        } else {
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), proposal: ProposedViewSize(save))
            subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.minY + save.height + lineSpacing), anchor: .top,
                              proposal: ProposedViewSize(actions))
        }
    }
}

/// Shows the transfer between two transit legs: how much time there is (color-coded by comfort),
/// the platform change, and the walking time if the connection requires walking.
struct TransferRow: View {
    let from: Leg
    let to: Leg
    var walk: Leg?
    /// The journey is over: a transfer that looks missed only lacks a train's last delay (see
    /// `Journey.currentIssues`), so it isn't flagged.
    var isPast = false
    /// Whether DB's dispatchers let the connecting train wait (from bahn.expert), if decided.
    var disposition: TransferDisposition?
    /// Says the incoming train is often too late for this transfer, from past runs (#316).
    var warning: String?
    /// Where to board the incoming train to be quick here (#383).
    var coachAdvice: CoachAdvice?
    /// Lifts out of order on the way from one platform to the other (#486).
    var liftWarnings: [String] = []
    /// The user said they made it ("Doch geschafft").
    var caught = false
    @Environment(\.appDesign) private var design

    private var minutes: Int { from.transferMinutes(to: to) }
    /// The connecting train waits for this one: the transfer works, however late the arrival looks.
    private var held: Bool { (disposition == .waiting || caught) && !isPast }
    private var broken: Bool { minutes < 0 && !isPast && !held }
    private var color: Color {
        if held { return .punctual }
        return isPast && minutes < 0 ? .secondary : transferColor(minutes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            summary
            // Its own line across the row, below the platforms, so it doesn't wrap into a narrow column.
            if let coachAdvice, !isPast, !broken {
                CoachAdviceLabel(advice: coachAdvice, boarded: from.departure.best < .now, namesStation: false)
                    .padding(.leading, 40)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .fontDesign(design == .fahrkarte ? .rounded : nil)
    }

    private var summary: some View {
        // Centered, so a taller platform badge doesn't push the transfer text off the middle.
        HStack(spacing: 10) {
            Image(systemName: walk != nil ? "figure.walk" : "arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background {
                    // Minimal: a softly tinted disc. Fahrkarte: an outlined one on the page, like the ticket's stops.
                    if design == .fahrkarte {
                        Circle().fill(Color.card).overlay(Circle().strokeBorder(color.opacity(0.5), lineWidth: 1.5))
                    } else {
                        Circle().fill(color.opacity(0.15))
                    }
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(broken ? "Umstieg nicht erreichbar" : minutes < 0 ? "Umstieg" : "Umstieg · \(minutes) min")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(color)
                if let disposition, !isPast {
                    Label(disposition.title, systemImage: disposition == .waiting ? "hourglass" : "xmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(disposition == .waiting ? Color.punctual : Color.heavyDelay)
                }
                if let warning, !isPast, !broken {
                    TransferWarning(text: warning)
                }
                if !isPast, !broken {
                    ForEach(liftWarnings, id: \.self) { LiftWarning(text: $0) }
                }
                if let walk {
                    Text("\(Int((walk.arrival.best.timeIntervalSince(walk.departure.best) / 60).rounded())) min Fußweg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if from.arrivalPlatform?.best != nil || to.departurePlatform?.best != nil {
                HStack(spacing: 6) {
                    endpoint(platform: from.arrivalPlatform, of: from)
                    Image(systemName: "arrow.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                    endpoint(platform: to.departurePlatform, of: to)
                }
                // The badges get their full width first; the transfer text wraps instead.
                .layoutPriority(1)
            }
        }
    }

    /// The platform, or the line (e.g. "Bus 825") when that leg has none, so the arrow never points at nothing.
    @ViewBuilder
    private func endpoint(platform: PlatformInfo?, of leg: Leg) -> some View {
        if platform?.best != nil {
            PlatformBadge(platform: platform)
        } else {
            LineBadge(line: leg.line, size: .small)
        }
    }
}

/// A leg's remembered Träwelling check-in, for `CheckinDetailSheet`.
struct ShownCheckin: Identifiable {
    let leg: Leg
    let statusId: Int
    var id: Int { statusId }
}

struct LegCard: View {
    /// Shared with the trip view: show scheduled instead of live times at intermediate stops.
    @AppStorage("showPlannedTimes") private var showPlannedTimes = false
    let leg: Leg
    var transferBroken = false
    var onReplace: (() -> Void)?
    var onReplan: (() -> Void)?
    var onCheckin: (() -> Void)?
    /// Set once this leg was checked in from the app; replaces the check-in tile with "Check-in ansehen".
    var onShowCheckin: (() -> Void)?
    /// The seat reserved on this train (from the journey's ticket), if any.
    var reservation: SeatReservation?
    /// The Komfort-Check-in on this train from the journey's ticket (#605), shown while it's open.
    var komfortCheckin: KomfortCheckinTarget?
    /// Offers saving your own seat on the way when there's no reservation (#410).
    var savesSeat = false
    /// Where to board for a quick transfer or exit (#383): its coaches are marked in the Wagenreihung.
    var coachAdvice: CoachAdvice?
    /// Whether the card says it too (getting off at the end); a transfer's row says it otherwise.
    var showsCoachAdvice = false
    /// The forecast where this leg arrives: at the destination, or at a transfer with more than 15 minutes
    /// until the next train (#385).
    var arrivalWeather: LegArrivalWeather?
    /// Lifts out of order where this leg starts or ends the journey (#486), with the station.
    var liftWarnings: [String] = []

    @State private var showStops = false
    @State private var showDetails = false
    @State private var showFullTrip = false
    /// What past runs of this train say (#316), shown in the details.
    @State private var statistics = TrainStatisticsModel()
    /// DB's occupancy forecast for this ride (#399): an icon by the name, the words in the details.
    @State private var occupancy: OccupancyForecast?
    /// Which side the platform is on where this leg ends (#394), if the offline list knows.
    @State private var exitSide: ExitSide?
    /// The trains this train's trainset ran as before and runs as after it (#501): shown where the leg starts at the
    /// train's first stop or ends at its last.
    @State private var turnaround: TzTurnaround?
    @Environment(AppModel.self) private var model
    @Environment(\.bikeMode) private var bikeMode
    @Environment(\.appDesign) private var design

    private var color: Color { leg.line?.color ?? .gray }
    private var statisticsStops: [StatisticsStop] {
        [StatisticsStop(station: leg.origin, role: .departure, platform: leg.departurePlatform?.planned),
         StatisticsStop(station: leg.destination, role: .arrival, platform: leg.arrivalPlatform?.planned)]
    }

    /// Likely platform changes at the stops still ahead (#316), shown below the Wagenreihung.
    private var platformChangeHints: [(station: String, hint: PlatformChangeHint)] {
        guard !leg.cancelled else { return [] }
        let now = Date()
        return statisticsStops.compactMap { stop in
            let time = stop.role == .departure ? leg.departure : leg.arrival
            guard time.best > now, let hint = statistics.platformChange(at: stop.station, planned: stop.platform) else { return nil }
            return (stop.station.displayName, hint)
        }
    }
    private var intermediate: [Stopover] { Array(BahnDeClient.droppingOutlyingZusatzhalte(from: leg.stopovers).dropFirst().dropLast()) }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 16) {
                // A tap gesture rather than a Button, so the warning triangle inside can be its own button.
                HStack(spacing: 10) {
                    LiveTrainIconTile(route: LiveTrainRoute(leg: leg), systemImage: leg.line?.symbolName ?? "tram.fill",
                                      color: color, size: 38, logo: leg.line?.transitLogo)
                    VStack(alignment: .leading, spacing: 2) {
                        // Coupled trains have a long name; their series tag goes below it rather than being cut off.
                        TrainNameRow(name: leg.line?.displayName ?? String(localized: "Zug")) {
                            TrainSeriesTag(leg: leg)
                        }
                        if let direction = leg.directionDescription {
                            Text("Richtung \(direction)").font(.caption).foregroundStyle(.secondary).fullTextPopup(String(localized: "Richtung \(direction)"))
                        }
                        TrainFormationLabel(leg: leg)
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        // Side by side while they fit; otherwise the occupancy icon goes below the delay
                        // rather than the delay wrapping over several lines.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                occupancyButton
                                TrainMessagesButton(messages: leg.messages)
                                status
                            }
                            VStack(alignment: .trailing, spacing: 4) {
                                HStack(spacing: 10) {
                                    TrainMessagesButton(messages: leg.messages)
                                    status
                                }
                                occupancyButton
                            }
                        }
                        if leg.tripId != nil {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .contentShape(.rect)
                .onTapGesture { if leg.tripId != nil { showFullTrip = true } }
                .accessibilityAddTraits(leg.tripId != nil ? .isButton : [])

                VStack(spacing: 0) {
                    TimelineNode(kind: .major, color: color, lineBelow: color) {
                        VStack(alignment: .leading, spacing: 6) {
                            stationRow(time: leg.departure, name: leg.origin.displayName, platform: leg.departurePlatform)
                            if let turnaround, turnaround.startsWith(leg) {
                                TrainTurnaroundLinks(trains: turnaround.previous, side: .from).padding(.leading, 64)
                            }
                        }
                    }

                    if !intermediate.isEmpty {
                        TimelineNode(kind: .minor, color: color, lineAbove: color, lineBelow: color) {
                            Button {
                                withAnimation(.snappy) { showStops.toggle() }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(intermediate.count == 1 ? "1 Zwischenhalt" : "\(intermediate.count) Zwischenhalte")
                                    Text("· \(leg.arrival.best.timeIntervalSince(leg.departure.best).durationString)")
                                    Image(systemName: "chevron.down")
                                        .rotationEffect(.degrees(showStops ? 180 : 0))
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if showStops {
                            ForEach(intermediate) { stop in
                                TimelineNode(kind: .minor, color: color, lineAbove: color, lineBelow: color) {
                                    HStack {
                                        Text(stop.station.displayName).font(.caption).expandsOnTap()
                                        if stop.isAdditional {
                                            InfoChip(text: String(localized: "Zusatzhalt"), systemImage: "plus.circle.fill", tint: .brandText)
                                        }
                                        Spacer()
                                        if let time = stop.departure ?? stop.arrival {
                                            Button {
                                                withAnimation(.snappy) { showPlannedTimes.toggle() }
                                            } label: {
                                                HStack(spacing: 4) {
                                                    Text((showPlannedTimes ? time.planned : time.best).timeString)
                                                        .font(.caption.monospacedDigit())
                                                    // Always shown once live data exists, so an on-time (or early)
                                                    // stop is visibly live. Bracketed while the shown time already
                                                    // includes it; plain next to the scheduled time.
                                                    if let minutes = time.delayMinutes {
                                                        let text = minutes >= 0 ? "+\(minutes)" : "\(minutes)"
                                                        Text(showPlannedTimes ? text : "(\(text))")
                                                            .font(.caption2.weight(.bold).monospacedDigit())
                                                    }
                                                }
                                                .foregroundStyle(delayColor(time.delayMinutes))
                                                .contentShape(.rect)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .strikethrough(stop.cancelled)
                                }
                                .transition(.fold)
                            }
                        }
                    }

                    TimelineNode(kind: .major, color: color, lineAbove: color) {
                        VStack(alignment: .leading, spacing: 6) {
                            stationRow(time: leg.arrival, name: leg.destination.displayName, platform: leg.arrivalPlatform,
                                       weather: arrivalWeather, exitSide: exitSide)
                            if let turnaround, turnaround.endsWith(leg) {
                                TrainTurnaroundLinks(trains: turnaround.next, side: .to).padding(.leading, 64)
                            }
                        }
                    }

                    // Between the stops and "Mehr"; unfolds by itself around the departure.
                    CoachSequenceDisclosure(leg: leg, reservation: reservation ?? model.savedSeat(for: leg).map(SeatReservation.init),
                                            savesSeat: savesSeat && reservation == nil, coachAdvice: coachAdvice,
                                            // Said right below for getting off at the end.
                                            notesCoachAdvice: !showsCoachAdvice, spacing: 16)

                    if showsCoachAdvice, let coachAdvice {
                        CoachAdviceLabel(advice: coachAdvice, boarded: leg.departure.best < .now)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 16)
                    }

                    let platformChanges = platformChangeHints
                    if !platformChanges.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(platformChanges.enumerated()), id: \.offset) { _, change in
                                PlatformChangeLabel(hint: change.hint, station: change.station)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 16)
                    }
                }

                if transferBroken {
                    RemarkRow(text: String(localized: "Wegen Verspätung klappt dieser Umstieg nicht mehr."))
                }
                ForEach(liftWarnings, id: \.self) { warning in
                    LiftWarning(text: warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(leg.remarks, id: \.self) { RemarkRow(text: $0) }

                if let reservation {
                    ReservationRow(reservation: reservation, request: BahnDeClient.formationRequest(for: leg))
                }
                if let komfortCheckin {
                    KomfortCheckinRow(target: komfortCheckin)
                }

                if let bikeMode, !leg.cancelled {
                    BikeTransportRow(leg: leg, bike: bikeMode)
                }

                if leg.line?.operatorName != nil || occupancy != nil || statistics.rows != nil || onReplace != nil || onReplan != nil || onCheckin != nil || onShowCheckin != nil {
                    Button {
                        withAnimation(.snappy) { showDetails.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showDetails ? "Weniger" : "Mehr")
                            Image(systemName: "chevron.down")
                                .rotationEffect(.degrees(showDetails ? 180 : 0))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if showDetails {
                        if leg.line?.operatorName != nil {
                            TrainOperatorsLabel(source: .leg(leg))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let occupancy, !leg.cancelled {
                            OccupancyDetails(forecast: occupancy, travelClass: model.settings.travelClass)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.fold)
                        }

                        if let rows = statistics.rows {
                            TrainStatisticsSection(content: rows)
                                .transition(.fold)
                        }

                        if onReplace != nil || onReplan != nil || onCheckin != nil || onShowCheckin != nil {
                            // Quiet grey tiles: the accent stays for the page's main actions.
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                                      spacing: 8) {
                                if let onReplace {
                                    ActionTileButton(title: String(localized: "Anderer Zug"), systemImage: "arrow.left.arrow.right", tint: .primary, action: onReplace)
                                }
                                if let onReplan {
                                    ActionTileButton(title: String(localized: "Ausstieg wechseln"), systemImage: "arrow.down.right.circle.fill", tint: .primary, action: onReplan)
                                }
                                if let onShowCheckin {
                                    ActionTileButton(title: String(localized: "Check-in ansehen"), systemImage: "text.bubble.fill", tint: .primary, action: onShowCheckin)
                                } else if let onCheckin {
                                    ActionTileButton(title: "Träwelling", systemImage: "checkmark.seal.fill", tint: .primary, action: onCheckin)
                                }
                            }
                            .transition(.fold)
                        }
                    }
                }
            }
            // The ticket's rounded type for the train, the stations and the times.
            .fontDesign(design == .fahrkarte ? .rounded : nil)
        }
        .trainTurnaround(line: leg.line, date: leg.departure.planned, into: $turnaround)
        .sheet(isPresented: $showFullTrip) {
            LegTripSheet(leg: leg)
        }
        .onAppear { statistics.showCached(line: leg.line, stops: statisticsStops, date: leg.departure.planned) }
        .task(id: leg.id) {
            await statistics.load(line: leg.line, stops: statisticsStops, date: leg.departure.planned, bahnDe: model.provider.bahnDe)
        }
        .task(id: leg.id) {
            // Shares bahn.de's journey details with the live refresh and the operators; over once arrived.
            guard leg.arrival.best > .now, let bahnDe = model.provider.bahnDe,
                  let found = try? await bahnDe.occupancy(for: leg) else { return }
            occupancy = found
        }
        .task(id: [leg.id, leg.arrivalPlatform?.best ?? ""]) {
            // The list loads and the lookup runs off the main thread.
            let leg = leg
            exitSide = await Task.detached(priority: .userInitiated) { ExitSides.side(leaving: leg) }.value
        }
    }

    @ViewBuilder private var occupancyButton: some View {
        if !leg.cancelled {
            OccupancyButton(forecast: occupancy, travelClass: model.settings.travelClass)
        }
    }

    /// "Fällt aus" or the departure delay, always on one line.
    @ViewBuilder private var status: some View {
        if leg.cancelled {
            InfoChip(text: String(localized: "Fällt aus"), systemImage: "xmark.octagon.fill", tint: .heavyDelay).fixedSize()
        } else {
            DelayPill(minutes: leg.departure.delayMinutes).fixedSize()
        }
    }

    private func stationRow(time: TimeInfo, name: String, platform: PlatformInfo?, weather: LegArrivalWeather? = nil,
                            exitSide: ExitSide? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            TimeStack(time: time, cancelled: leg.cancelled, font: .headline)
                .frame(width: 54, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.headline)
                    .fullTextPopup(name, lines: 2)
                if let weather {
                    WeatherLabel(forecast: weather.forecast, context: weather.atDestination ? String(localized: "bei Ankunft") : String(localized: "beim Umstieg"),
                                 station: name)
                        .transition(.fold)
                }
            }
            Spacer()
            VStack(spacing: 2) {
                PlatformBadge(platform: platform)
                if let exitSide {
                    ExitSideArrow(side: exitSide)
                        .transition(.fold)
                }
            }
        }
    }
}

struct AlternativeTrainsSheet: View {
    let leg: Leg
    /// Only trains leaving then or later (picking one for a missed connection).
    var notBefore: Date?
    /// The planned train after `leg`, to mark alternatives that arrive too late for it.
    var nextLeg: Leg?
    /// The next via or the destination when `leg` ends at a mere transfer point: connections straight
    /// there are offered too, as "Andere Routenführung".
    var rerouteTarget: Station?
    /// The planned train after `rerouteTarget`, like `nextLeg`.
    var rerouteNextLeg: Leg?
    /// Builds the new plan from the legs replacing `leg`: one for a direct train, several for a connection with transfers.
    let onSelect: ([Leg]) async throws -> LegReplacement
    /// Applies the new plan; `true` when the user wants other trains for the connection it misses
    /// (the caller then shows those instead of this sheet).
    let onApply: (LegReplacement, _ showAlternatives: Bool) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appDesign) private var design
    @State private var alternatives: [Leg] = []
    @State private var connections: [Journey] = []
    @State private var reroutes: [Journey] = []
    @State private var isLoading = true
    @State private var applyingID: String?
    @State private var onlyValidTicket = false
    @State private var error: Error?
    /// A picked train that misses the next planned one, waiting for the user's choice.
    @State private var pending: LegReplacement?
    @State private var showTrainSheet = false
    /// Routes riding the train the user named under "Zug vorgeben", fastest first.
    @State private var pinnedRoutes: [Journey] = []
    @State private var pinnedName: String?
    @State private var isPlanning = false

    /// The current train's departure: a differing live time follows the struck-through planned one, colored
    /// by delay; a live time on schedule turns the planned one green.
    private var departureText: Text {
        let time = leg.departure
        let planned = Text(time.planned.timeString).monospacedDigit()
        guard let actual = time.actual, let delay = time.delayMinutes else { return planned }
        guard delay != 0 else { return planned.foregroundStyle(delayColor(0)) }
        let live = Text(actual.timeString).monospacedDigit().fontWeight(.semibold).foregroundStyle(delayColor(delay))
        return Text("\(planned.strikethrough()) \(live)")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 12) {
                                IconTile(systemImage: "arrow.left.arrow.right", color: .brand, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(leg.origin.displayName) → \(leg.destination.displayName)")
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                    Text("Aktuell: \(leg.line?.name ?? String(localized: "Zug")) um \(departureText)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let notBefore {
                                        Text("Anschluss verpasst · Züge ab \(notBefore.timeString)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.heavyDelay)
                                    }
                                }
                            }
                            Divider()
                            Toggle(isOn: $onlyValidTicket) {
                                Label {
                                    Text(model.settings.ticketType.filterTitle)
                                } icon: {
                                    Image(systemName: model.settings.ticketType.symbolName).foregroundStyle(.secondary)
                                }
                                .font(.subheadline.weight(.medium))
                            }
                        }
                        .fontDesign(design == .fahrkarte ? .rounded : nil)
                    }

                    trainButton

                    if let error {
                        ErrorBanner(error: error)
                    }

                    if isPlanning {
                        ProgressView("Plane mit diesem Zug …").frame(maxWidth: .infinity).padding(.vertical, 8)
                    } else if let pinnedName, !pinnedRoutes.isEmpty {
                        SectionHeader(title: String(localized: "Mit \(pinnedName)"), systemImage: "pin.fill")
                        ForEach(pinnedRoutes) { route in
                            optionButton(journey: route, legs: route.legs, id: "pinned|" + route.id,
                                         note: route.transitLegs.count > 1 ? String(localized: "Mit Umstieg") : String(localized: "Direkt"),
                                         symbolName: route.transitLegs.count > 1 ? "arrow.triangle.swap" : "arrow.right",
                                         next: nextLeg)
                        }
                    }

                    if !options.isEmpty {
                        SectionHeader(title: String(localized: "Andere Züge"), systemImage: "tram.fill",
                                      trailing: notBefore == nil ? String(localized: "30 Min. vorher bis 3 Std. nachher") : String(localized: "3 Std. ab Ankunft"))
                    }

                    // One list by arrival; a note on each says how it gets there.
                    ForEach(options) { option in
                        optionButton(journey: option.journey, legs: option.legs, id: option.id, note: option.note,
                                     symbolName: option.symbolName, next: option.isReroute ? rerouteNextLeg : nextLeg)
                    }
                }
                .padding()
            }
            .background { AppBackground() }
            .overlay {
                if isLoading {
                    ProgressView("Suche Züge …")
                } else if alternatives.isEmpty, connections.isEmpty, reroutes.isEmpty, pinnedRoutes.isEmpty,
                          !isPlanning, error == nil {
                    ContentUnavailableView("Keine anderen Züge", systemImage: "tram.fill",
                                           description: Text("Gerade fährt kein anderer Zug von \(leg.origin.displayName) nach \(leg.destination.displayName)."))
                }
            }
            .navigationTitle("Anderen Zug wählen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .task(id: onlyValidTicket) { await load() }
            .onAppear { onlyValidTicket = model.settings.ticketFilterByDefault }
            .sheet(isPresented: $showTrainSheet) {
                TrainNumberSheet(search: trainSearch, suggestions: trainSuggestions, defaultBoarding: leg.origin,
                                 date: trainSearch.date, allowsEarlier: notBefore == nil) { requirement in
                    Task { await plan(requirement) }
                }
            }
            .alert("Anschluss nicht erreichbar", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { replacement in
                Button("Alternativen zeigen") { onApply(replacement, true) }
                Button("Ignorieren") {
                    onApply(replacement, false)
                    dismiss()
                }
                Button("Abbrechen", role: .cancel) {}
            } message: { replacement in
                if let missed = replacement.missedConnection {
                    Text("""
                        \(missed.arriving.line?.name ?? String(localized: "Der Zug")) kommt um \(missed.arriving.arrival.best.timeString) in \
                        \(missed.leg.origin.displayName) an, \(missed.leg.line?.name ?? String(localized: "dein Anschluss")) fährt dort \
                        schon um \(missed.leg.departure.best.timeString). Andere Züge dafür anzeigen oder den Plan so lassen?
                        """)
                }
            }
        }
    }

    /// Names one train for this stretch, like "Zug vorgeben" in the connection search.
    private var trainButton: some View {
        HStack(spacing: 10) {
            Button {
                showTrainSheet = true
            } label: {
                Label(pinnedName == nil ? "Zug vorgeben" : "Anderen Zug vorgeben", systemImage: "number")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .pageButtonStyle()
            .controlSize(.large)

            if pinnedName != nil {
                Button {
                    withAnimation(.snappy) {
                        pinnedName = nil
                        pinnedRoutes = []
                    }
                } label: {
                    Label("Zurücksetzen", systemImage: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .labelStyle(.iconOnly)
                        // As tall as the button beside it: the flat circle adds less padding than the glass one.
                        .frame(width: design == .minimal ? 32 : 22, height: design == .minimal ? 32 : 22)
                }
                .pageButtonStyle(.circle)
                .controlSize(.large)
                .accessibilityLabel("Zugvorgabe entfernen")
            }
        }
        .disabled(applyingID != nil || isPlanning)
    }

    /// One entry of the list, direct trains too as a connection card, so all options look alike.
    private func optionButton(journey: Journey, legs: [Leg], id: String, note: String, symbolName: String,
                              next: Leg?) -> some View {
        Button {
            apply(legs, id: id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                JourneyCard(journey: journey)
                    .overlay(alignment: .topTrailing) {
                        if applyingID == id { ProgressView().padding(14) }
                    }
                RouteNote(text: note, systemImage: symbolName).padding(.horizontal, 14)
                if let next, let last = legs.last, !last.catches(next) {
                    MissedConnectionHint(next: next).padding(.horizontal, 14)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(applyingID != nil)
    }

    /// The stretch of `leg`, from when the list starts.
    private var trainSearch: ConnectionSearch {
        ConnectionSearch(from: leg.origin, to: leg.destination, date: notBefore ?? leg.departure.planned,
                         isArrival: false, onlyValidTicket: onlyValidTicket)
    }

    private var trainSuggestions: [String] {
        var names: [String] = []
        for option in options.flatMap(\.legs) where option.line?.product.isTrain == true {
            if let name = option.line?.name, !names.contains(name) { names.append(name) }
        }
        return Array(names.prefix(12))
    }

    /// Plans the stretch with the named train; the routes show above the other trains.
    private func plan(_ requirement: TrainRequirement) async {
        isPlanning = true
        defer { isPlanning = false }
        do {
            let search = trainSearch
            let result = try await model.trainRoutePlanner.plan(
                [requirement], from: search.from, to: search.to, date: search.date,
                pickedEarlier: notBefore == nil ? TrainCandidateFinder.earlierWindow : 0)
            var routes = await model.journeyReplanner.withRealtime(result.journeys).filter { route in
                notBefore.map { (route.departure?.best ?? .distantPast) >= $0 } ?? true
            }
            if onlyValidTicket {
                // Don't leave the user with nothing if the named train itself isn't valid with the ticket.
                let valid = routes.filter(model.ticketFilter.isValid)
                if !valid.isEmpty { routes = valid }
            }
            withAnimation(.snappy) {
                pinnedName = result.resolvedNames[requirement.id] ?? requirement.trainName.uppercased()
                pinnedRoutes = routes
                error = routes.isEmpty ? TransitError.invalidInput(String(localized: "Mit diesem Zug gibt es keine passende Verbindung.")) : nil
            }
        } catch is CancellationError {
        } catch {
            withAnimation(.snappy) {
                pinnedName = nil
                pinnedRoutes = []
                self.error = error
            }
        }
    }

    private func load() async {
        isLoading = true
        // A cancelled load has already been replaced by a new one (the ticket toggle, also set by
        // `onAppear` right after the first load starts): only that one may end the loading state,
        // or "Keine anderen Züge" shows while it is still searching (#279).
        defer { if !Task.isCancelled { isLoading = false } }
        let filter = onlyValidTicket ? model.ticketFilter : nil
        let picker = model.trainPicker, leg = leg, notBefore = notBefore, target = rerouteTarget
        // The lists load together; one failing still shows the others.
        async let direct = picker.alternatives(for: leg, notBefore: notBefore, ticketFilter: filter)
        async let withTransfers = picker.connections(for: leg, notBefore: notBefore, ticketFilter: filter)
        async let rerouted = Self.reroutes(picker, for: leg, to: target, notBefore: notBefore, ticketFilter: filter)
        var failure: Error?
        var foundDirect: [Leg] = [], foundWithTransfers: [Journey] = [], foundReroutes: [Journey] = []
        do { foundDirect = try await direct } catch { failure = error }
        do { foundWithTransfers = try await withTransfers } catch { failure = failure ?? error }
        do { foundReroutes = try await rerouted } catch { failure = failure ?? error }
        guard !Task.isCancelled else { return }
        alternatives = foundDirect
        connections = foundWithTransfers
        reroutes = foundReroutes
        // A cancellation the sheet didn't cause (it is still open) is a failed search, not "no trains".
        let shown = failure is CancellationError ? TransitError.timeout : failure
        error = foundDirect.isEmpty && foundWithTransfers.isEmpty && foundReroutes.isEmpty ? shown : nil
    }

    /// An entry of the list: a direct train, a connection with transfers, or one straight on to the
    /// next via or destination ("Andere Routenführung").
    private enum Option: Identifiable {
        case direct(Leg), withTransfer(Journey), reroute(Journey)

        var id: String {
            switch self {
            case .direct(let leg): "direct|" + leg.id
            case .withTransfer(let route): "transfer|" + route.id
            case .reroute(let route): "reroute|" + route.id
            }
        }
        var legs: [Leg] {
            switch self {
            case .direct(let leg): [leg]
            case .withTransfer(let route), .reroute(let route): route.legs
            }
        }
        var journey: Journey {
            switch self {
            case .direct(let leg): Journey(legs: [leg], source: leg.source)
            case .withTransfer(let route), .reroute(let route): route
            }
        }
        var isReroute: Bool { if case .reroute = self { true } else { false } }
        var note: String {
            switch self {
            case .direct: String(localized: "Direkt")
            case .withTransfer: String(localized: "Mit Umstieg")
            case .reroute: String(localized: "Andere Routenführung")
            }
        }
        var symbolName: String {
            switch self {
            case .direct: "arrow.right"
            case .withTransfer: "arrow.triangle.swap"
            case .reroute: "arrow.triangle.branch"
            }
        }
    }

    /// By arrival (live time), so a 3-minute train comes before a slower bus leaving at the same time;
    /// on a tie the later departure first.
    private var options: [Option] {
        (alternatives.map(Option.direct) + connections.map(Option.withTransfer) + reroutes.map(Option.reroute))
            .sorted { a, b in
                let arrivalA = a.legs.last?.arrival.best ?? .distantFuture, arrivalB = b.legs.last?.arrival.best ?? .distantFuture
                if arrivalA != arrivalB { return arrivalA < arrivalB }
                return (a.legs.first?.departure.best ?? .distantPast) > (b.legs.first?.departure.best ?? .distantPast)
            }
    }

    private static func reroutes(_ picker: TrainPicker, for leg: Leg, to target: Station?, notBefore: Date?,
                                 ticketFilter: TicketFilter?) async throws -> [Journey] {
        guard let target else { return [] }
        return try await picker.reroutes(for: leg, to: target, notBefore: notBefore, ticketFilter: ticketFilter)
    }

    private func apply(_ legs: [Leg], id: String) {
        applyingID = id
        Task {
            defer { applyingID = nil }
            do {
                let replacement = try await onSelect(legs)
                if replacement.missedConnection != nil {
                    pending = replacement
                } else {
                    onApply(replacement, false)
                    dismiss()
                }
            } catch {
                self.error = error
            }
        }
    }
}

struct AlternativeRow: View {
    let leg: Leg
    let current: Leg
    /// The planned train after `current`, flagged when `leg` arrives too late for it.
    var nextLeg: Leg?
    /// How it gets there ("Direkt"), under the times.
    var note: String?
    var isApplying = false

    var body: some View {
        let duration = leg.arrival.best.timeIntervalSince(leg.departure.best)
        let difference = Int((duration - current.arrival.best.timeIntervalSince(current.departure.best)) / 60)
        Card(padding: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    LineBadge(line: leg.line)
                    HStack(spacing: 8) {
                        TimeStack(time: leg.departure, font: .headline)
                        Image(systemName: "arrow.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                        TimeStack(time: leg.arrival, font: .headline)
                    }
                    if let note { RouteNote(text: note, systemImage: "arrow.right") }
                    if let nextLeg, !leg.catches(nextLeg) {
                        MissedConnectionHint(next: nextLeg)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Text(duration.compactDuration).font(.subheadline.weight(.semibold))
                    if difference != 0 {
                        Text(difference > 0 ? "+\(difference) min" : "\(difference) min")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(difference > 0 ? Color.slightDelay : Color.punctual)
                    }
                }
                if isApplying {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// Says how an alternative gets there: "Direkt", "Mit Umstieg" or "Andere Routenführung".
struct RouteNote: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// Marks an alternative that arrives too late for the planned train after it.
struct MissedConnectionHint: View {
    let next: Leg

    var body: some View {
        Label("Anschluss \(next.line?.name ?? String(localized: "Zug")) um \(next.departure.best.timeString) nicht erreichbar",
              systemImage: "exclamationmark.triangle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.heavyDelay)
    }
}

/// Both dispatching decisions, without having to find a train that is actually waited for.
#Preview("Anschluss wartet / wartet nicht") {
    VStack(spacing: 16) {
        TransferRow(from: PreviewData.firstLeg, to: PreviewData.secondLeg, disposition: .waiting)
        TransferRow(from: PreviewData.firstLeg, to: PreviewData.secondLeg, walk: PreviewData.walk, disposition: .notWaiting)
    }
    .padding()
    .background { AppBackground() }
}

#Preview("Reiseplan-Teilstrecke") {
    ScrollView {
        VStack(spacing: 16) {
            LegCard(leg: PreviewData.firstLeg, onReplace: {}, onReplan: {}, onCheckin: {})
            TransferRow(from: PreviewData.firstLeg, to: PreviewData.secondLeg, walk: PreviewData.walk)
            LegCard(leg: PreviewData.secondLeg, onReplace: {}, onCheckin: {})
            AlternativeRow(leg: PreviewData.secondLeg, current: PreviewData.firstLeg)
        }
        .padding()
    }
    .background { AppBackground() }
    .environment(AppModel())
}

/// Finds a new way to the destination after a missed transfer or cancellation.
struct AlternativeJourneySheet: View {
    let entry: SavedJourney
    let onApply: (Journey) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appDesign) private var design
    @State private var alternatives: [Journey] = []
    @State private var isLoading = true
    @State private var error: Error?

    /// Legs that still work, and where/when to continue from.
    private var restart: (keep: [Leg], from: Station, date: Date, reason: String)? {
        let legs = entry.journey.legs
        for issue in entry.journey.connectionIssues() where issue.isBlocking {
            guard let leg = entry.journey.leg(for: issue), let index = legs.firstIndex(of: leg) else { continue }
            switch issue {
            case .transferMissed:
                return (Array(legs[...index]), leg.destination, leg.arrival.best, issue.title)
            case .legCancelled:
                return (Array(legs[..<index]), leg.origin, leg.departure.planned, issue.title)
            case .transferAtRisk:
                continue
            }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let restart, let destination = entry.journey.legs.last?.destination {
                        Card {
                            HStack(spacing: 12) {
                                IconTile(systemImage: "arrow.triangle.branch", color: .brand, size: 38)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Ab \(restart.from.displayName)").font(.headline)
                                        .fontDesign(design == .fahrkarte ? .rounded : nil)
                                    Text("nach \(destination.displayName), frühestens \(restart.date.timeString)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let error { ErrorBanner(error: error) }
                    ForEach(alternatives) { alternative in
                        Button {
                            apply(alternative)
                        } label: {
                            JourneyCard(journey: alternative)
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Deinen alten Plan findest du weiter unter „Frühere Reisepläne“.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                }
                .padding()
            }
            .background { AppBackground() }
            .overlay {
                if isLoading {
                    ProgressView("Suche Alternativen …")
                } else if alternatives.isEmpty, error == nil {
                    ContentUnavailableView("Keine Alternativen gefunden", systemImage: "tram.fill")
                }
            }
            .navigationTitle("Alternative")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        defer { isLoading = false }
        guard let restart, let destination = entry.journey.legs.last?.destination else {
            error = TransitError.notFound(String(localized: "Problemstelle"))
            return
        }
        do {
            let page = try await model.provider.journeys(JourneyQuery(
                from: restart.from, to: destination, date: restart.date.addingTimeInterval(2 * 60)))
            var results = page.journeys.filter { !$0.connectionIssues().contains(where: \.isBlocking) }
            if model.settings.ticketFilterByDefault { results = results.filter(model.ticketFilter.isValid) }
            alternatives = results
        } catch {
            self.error = error
        }
    }

    private func apply(_ alternative: Journey) {
        guard let restart else { return }
        let combined = Journey(legs: restart.keep + alternative.legs, source: entry.journey.source)
        model.replaceSaved(id: entry.id, with: combined, reason: restart.reason)
        onApply(combined)
        dismiss()
    }
}
