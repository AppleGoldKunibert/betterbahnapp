# BetterBahn – codebase guide

Map of the code. Don't read it whole: grep for the feature or type you change and read that part, then open
only the files you change. Keep it current when structure changes. Build, test and branch rules:
`.claude/CLAUDE.md`.

## Layout

| Path | Contents |
| --- | --- |
| `BetterBahn/` | App target (UI + app state). Default isolation **MainActor** (hence `nonisolated` on some types). `PrivacyInfo.xcprivacy` declares required-reason APIs (UserDefaults); keep it current. |
| `BetterBahnWidgets/` | `TripLiveActivity` (Lock Screen / Dynamic Island); `JourneyOverviewWidget` ("Reiseübersicht", small/medium, timer target via `JourneyWidgetIntent`); `CurrentTrainWidget` ("Aktueller Zug": next stops, delays, exit). `LiveTrainWidgets.swift`: "Live-Geschwindigkeit" (home + lock screen) and "Live-Position" (`MKMapSnapshotter`) fetch the ridden train (`JourneyWidgetState.ridingLeg`) from bahn.jetzt (not our positions Worker: no App Attest in extensions), fall back to the app's stored position (often RIS::Maps), else next stop + timer; `RefreshLiveWidgetIntent` reloads, tap opens `TrainMapLink`; on tinted/clear Home Screens (`widgetRenderingMode != .fullColor`) the position widget draws `RouteSketch` (track + train from `MapRoute`) instead of the map tiles, which flatten to a blot there. `StationBoardWidget.swift` ("Abfahrten", #314, small/medium/large + lock screen): the next departures of a station picked in the widget's settings (`StationBoardWidgetIntent`: `StationEntity` from the favourites, `onlyToDestination` toggle + `RouteDestinationEntity` for a commuter route – then the next connections there with arrival and changes; the toggle because the widget editor can't clear a picked station –, `BoardWidgetProducts` filter; rows per family via `ViewThatFits`); fetches Transitous itself (`StationBoardProvider`, no bahn.de: no Worker auth in the extension), timeline entries at each departure (Kit `BoardWidgetRows`), reload after 20 min; tap opens `BoardWidgetLink` (the board, or the route in the search). All read the `WidgetSnapshot` (and `WidgetStations`) from App Group `group.de.goldkunibert.BetterBahn` (Info.plist key `BetterBahnAppGroup`). |
| `BetterBahnShare/` | `ShareViewController`: shared DB text/URL → `betterbahn://import?...`. |
| `Packages/BetterBahnKit/` | Models, networking, logic (iOS 26 + macOS 26, all `Sendable`) and tests. |
| `Config/` | xcconfigs, Info.plists, entitlements. `Signing.xcconfig` holds the team ID; gitignored `Local.xcconfig` overrides it. |
| `Cloudflare/` | Worker `betterbahn` (`wrangler.toml`): Träwelling OAuth bounce to `betterbahn://oauth`, privacy policy `/datenschutz`, support page `/support`, short links (`/share`, `/s/<id>`, `apple-app-site-association`, KV 30 days, App Attest + rate limit); without the app `/s/<id>` shows the whole journey as a web page (`journeypage.mjs` decodes the stored payload, `node --test Cloudflare/journeypage.test.mjs`) that refreshes every minute while open: `/share/<id>/live` puts DB's live times into each train not yet arrived (`journeylive.mjs` on top of `arrival.mjs`' `liveTrain`: IRIS, else bahn.de; answer cached 55 s per link, nothing runs without a reader; `node --test Cloudflare/journeylive.test.mjs`). "Ankunft teilen" (#317, `arrival.mjs`): with the last train attached, `/s/<id>` is a pickup page (arrival, delay, platform, stops), live from IRIS per stop, else bahn.de's `fahrt` via `Server/bahnde-proxy` (refusals logged as `arrival upstream`), refreshing via `/share/<id>/live`; such links expire 2 h after the arrival. |
| `Cloudflare/bahnde-proxy/` | Worker `betterbahn2`: DB Timetables (`/timetables/v1/…`, API key as secret), DB FaSta's lifts out of order (`/fasta/v2/facilities`, always the whole list, 5 min, #486) and App Attest tokens (`/auth/…`). No bahn.de paths: bahn.de refuses Workers since October 2026. `TimetablesClient.baseURL`, `WorkerAuth.baseURL`; `BahnDeClient.baseURL` is only the template `BahnDeProxy` rewrites to the server. |
| `Server/bahnde-proxy/` | Docker server (Python, curl_cffi) asking bahn.de with a browser's TLS fingerprint, which Akamai demands and Workers can't make (#342): bahn.de's `/web/api/…` paths with the Worker's App Attest tokens, cache, rate limit, requests to bahn.de spaced `MIN_INTERVAL` apart, pause after a block (a new session; requests running on the old one finish there, #411). The app's only way to bahn.de (`BahnDeProxy.baseURL`; game-server host behind Tailscale Funnel, `panel_boot.py`; bahn.de refuses Oracle Cloud). Also the seat picker's `gsd/gsd_v3` (seats that can be reserved per train and class, `data` = JSON with stops, planned times, train number, class and a `correlationID` of any value, no `zugfahrtKey`; answer as HTML with the JSON in `ssr_data`, `status` 0 not bookable, 1 free, 2 suggested; 409 `WEB_RES_KEIN_PLATZ_VERFUEGBAR` when booked out) and `gsd/api/wagentypen/<type>` (a coach's seat plan, unused by the app, which has DB's drawings offline). The seat map shows `gsd_v3`'s free seats (`SeatAvailability`). `python3 -m unittest Server/bahnde-proxy/proxy_test.py`. |
| `Cloudflare/positions/` | Worker `betterbahn-positions`: `GET /journeys`, DB RIS::Maps' live positions of every running DB Fernverkehr/DB Regio train (`ADMIN_IDS`, else `DEFAULT_ADMIN_IDS`) in a compact list, API key as secret, cached 15 s, App Attest always required (token from `betterbahn2`). `node --test Cloudflare/positions/worker.test.mjs`. App side `RISMapsClient`. |
| `Cloudflare/pass-signer/` | Worker `betterbahn-pass`: signs Wallet passes for DB tickets (Pass Type ID certificate as secrets). Needs App Attest, only UIC `#UT` barcodes whose issuer signature verifies (`uicsignature.mjs`). `npm install && npm test`. |
| `Cloudflare/stats/` | Worker `betterbahn-stats` (D1) answering `POST /train-stats` (#316): per train number and stop the delays, cancellations and platform moves of 30 days, one row per train and day (`schema.sql`, `train_days`). `long_distance_days` keeps the ICE/IC/EC … runs for ~400 days, so a request with a `day` gets that day's run with its stops' real delays (`run`). Filled daily by `importer.py` from piebro/deutsche-bahn-data (CC BY 4.0; Action `train-stats-import.yml`), so nothing asks bahn.de and the app reports nothing (#336). `node --test Cloudflare/stats/worker.test.mjs`, `python3 -m unittest Cloudflare/stats/importer_test.py`. |
| `Cloudflare/checkin-push/` | Worker `betterbahn-push` (D1, cron every minute): keeps the app's Träwelling login (#452, `logins.mjs`, table `logins`, AES-GCM): `POST /logins` (code + PKCE verifier, or an old refresh token handed over), `POST /logins/<id>/token` (renews below 15 min left, one request at a time via `renewing`), `PUT` signs in again in place, `DELETE` logs out; the cron renews logins idle for 20 days and ends those unused for 180; old D1 needs `migrations/0002_…`. Notifications read with that login (`login_id`; sign-ups from before have their own), per `kinds` (#447) checks the dashboard (`followed`) and Träwelling's notifications (`likes`: `StatusLiked`, `companions`: `UserJoinedConnection`) every 2 min, sends APNs pushes (`followedStatusID`, `ownStatusID`, `companionStatusID`); likes/fellow travellers also right away via Träwelling's webhook (`/traewelling/webhook`, made with the app's login when `/login-options` offers it while `TRAEWELLING_WEBHOOKS` is "true"; pushes to every sign-up on the login); old D1 needs `migrations/0001_…` before deploying, and `migrations/0003_…` for the app's notification language (#479). Also regular trips (#397, `commute.mjs`, table `commutes`): `PUT /commutes/<id>` with the day's trains (category + number, EVA + planned times), found in IRIS' `plan`, then `fchg` every 2 min from 2 h before departure → cancellation, delay from the threshold (again +5), platform change, tight transfer (`commuteJourneyID`); never bahn.de. APNs in `apns.mjs`. `node --test Cloudflare/checkin-push/*.test.mjs`. |
| `Cloudflare/live-activity/` | Worker `betterbahn-live` (D1, cron every minute): keeps the Live Activity current while the app is closed (#315). The app hands over the activity's push token and the journey (Kit `LiveActivityPushJourney`) when it goes to the background (`PUT /activities/<id>`) and takes it back when opened (`DELETE`). On `LiveActivityRefreshSchedule`'s times it asks DB's keyless IRIS about the current train (`../shared/iris.mjs`: `plan` once per stop, then `fchg`), works out the state like `ContentState.from` (`state.mjs`, checked against the Kit fixture `live-activity-push.json`) and pushes it when it changed; ends the activity after the arrival. `node --test Cloudflare/live-activity/worker.test.mjs`. |
| `Cloudflare/shared/` | `appattest.mjs`: App Attest verification and the `X-BetterBahn-Token` the Workers check. `node --test Cloudflare/shared/appattest.test.mjs`. `apns.mjs`: APNs with the provider token (`betterbahn-push`, `betterbahn-live`). |
| `.github/workflows/` | `pr-build.yml` (macOS: Kit tests + unsigned app build on code PRs), `pr-secrets.yml` (gitleaks + guard against `DefaultCredentials.swift`), `bump-version.yml` (before a PR merges into indevelopment, which takes changes only through reviewed PRs: on every PR event and push to indevelopment each open, ready PR's branch gets indevelopment's version +0.1 per fixed `enhancement` issue, +0.0.1 per `bug` issue, one bump per "Feature without Issue"/"Bug without Issue" line in the PR body (only lines starting with the phrase count), the PR's own label only when none of those counted that kind; build number +1; indevelopment merged in when its version moved; committed with the PR's author, pushed with the review bot App's token so "Build & test" runs (needs Contents and Workflows write, else the GITHUB_TOKEN); a PR merged before its bump fails the `check` job), `train-stats-import.yml` (daily, into D1), `monthly-data-update.yml` (1st of the month: rebuilds the three station lists and `Platforms.json`, PR into prod on `monthlyupdate-<MM>/<YY>`; `scripts/check-data-update.py` stops it when a list is empty or 10 % smaller; the PR gets no CI by itself, push an empty commit), `review-bot.yml` (a PR comment `@<app> approve [note]` or `@<app> request changes <reason>` from someone with write access, e.g. the review Routine as goldkunibert, makes the GitHub App submit that review on the head commit; App ID in the variable `REVIEW_BOT_APP_ID`, key in the secret `REVIEW_BOT_PRIVATE_KEY`, App permission "Pull requests: Read and write"; runs only from prod). |
| `scripts/` | `make-station-hints.py` (offline search hints; picks DB's name per station, drops railway-internal points, keeps last run's stations missing now and each country's busyness level (country from DHID or UIC number in the stop ID)), `keep-previous-data.py` (after a rebuild: puts back German stations, names abroad, tracks, lifts and shared platforms the new `StationNames.json`/`Platforms.json` lost), `make-ril100.py` (`Ril100.swift`, also DB's XLSX for codes abroad, needs `openpyxl`), `make-station-names.py` (`StationNames.swift` from OpenStation NeTEx, DB RIS names via bahn.expert and Transitous; run after `make-ril100.py`; `--refresh` re-asks bahn.expert, ~1 h), `make-big-stations.py` (`Models/BigStations.swift`: price class 1 and 2 from OpenStation NeTEx, run after `make-station-names.py`), `check-data-update.py`, `make-exit-sides.py` (#394: `ExitSides.json`, which side of the track each platform is on, from OpenStreetMap: `--pbf germany-latest.osm.pbf` reads Geofabrik's extract with pyosmium in four passes, else Overpass tile by tile with a cache, which often answers 502; run on a Mac, both are blocked from cloud sessions. A platform edge takes the track it touches on its level, a platform the track numbered like it or the only one next to it; S-Bahn tracks are `light_rail`; tests `python3 scripts/make-exit-sides-test.py`), `make-platforms.py` (`Platforms.json` for the coach advice, #383: tracks sharing a platform and lifts from OpenStation, platform edges/areas (also multipolygons), stairs, lifts, sector signs, buffer stops and tracks above ground (termini: no track runs on past the buffer stops) from OSM's Germany extract via pyosmium, `pip install osmium`, ~7 min; ODbL), `make-seat-maps.py` (ICE seat maps from DB's Wagenreihungspläne via bahn.expert `/WRSheets/<sheet>.pdf`: images in `Assets.xcassets/SeatMaps/`, seat positions in `SeatMaps.json`; needs poppler, Pillow, numpy). `ausfallskript.py` (`scripts/ausfallskript 21.10 3 [-fullonly]`, `scripts/ausfallskript 12.10-14.10 -perday 2`: cancelled long-distance trains of a day or range from the same dataset as the statistics, each with its whole run in `ICE7842110.txt`: plan times for a total cancellation, plan and real times for a partial one; German stops only, a day is a ~400 MB download; tests `python3 -m unittest scripts/ausfallskript_test.py`, needs pyarrow). `searchsim/`: Linux package (`./sync.sh`, `swift test`; `swift run SearchSim scenarios.txt` runs ~1150 live station-search scenarios, rerun after changing search ranking). |
| `docs/` | `transit-providers.md` (data sources), `app-review-notes.md` (App Store checklist and review notes). |

Targets: `BetterBahn`, `BetterBahnWidgetsExtension`, `BetterBahnShareExtension`, `BetterBahnKit`. Bundle IDs
`de.goldkunibert.BetterBahn[.Widgets|.Share]`, URL scheme `betterbahn://`. The app folders are synchronized folders
in `project.pbxproj`: new files join their target automatically.

## App target (`BetterBahn/`)

- `App/BetterBahnApp.swift` – `@main`, `AppDelegate` (BG tasks for ending Live Activities and for followed
  check-ins; tapped check-in notification → `AppModel.openFollowedCheckin`), `RootView` with 4 tabs: Verbindungen
  (`ConnectionsView`), Karte (`TravelMapView`), Abfahrten (`StationBoardView`), Einstellungen (`SettingsView`).
  `onOpenURL`: `DBShare.text(fromAppURL:)` → `ImportedJourneyView`; `JourneyShareLink` → `SharedJourneyPreviewView`
  (short links via `ShortShareLinkClient`, also Universal Links); `LiveActivityLink` (Live Activity, journey widget) →
  saved journey via `AppModel.journeyToOpen`; `TrainMapLink` → `LiveTrainMapView`; `BoardWidgetLink` → the Abfahrten
  tab (`AppModel.boardStationToOpen`) or the route search on Verbindungen (`AppModel.searchToOpen`). All links go
  through `RootView.open(_:)`, also Spotlight results (`CSSearchableItemActionType`, `AppModel.linkToOpen`). Scene-phase
  refresh start/stop.
- iPad and Mac ("Designed for iPad", #425): `TARGETED_DEVICE_FAMILY = 1,2`, all orientations on the iPad, tabs
  `.sidebarAdaptable` on the iPad, `.tabBarOnly` on the Mac (switching back from the sidebar left the tab bar over
  the sidebar's old place there). The iPhone's Info.plist allows every orientation, else the iPhone Duo shows the
  app in a narrow compatibility window (#487); `AppDelegate`'s `supportedInterfaceOrientationsFor` keeps phones in
  portrait unless Kit `ScreenRotation.turnsFreely` (screen ratio below 1.6, the Duo folded and unfolded). There
  iOS itself shows the tabs as a vertical bar at the screen's side, but only in builds from Xcode 27.2 or later
  (iOS 27.2 SDK); the Duo simulator needs the iOS 27.2 runtime.
  Unfolded, the Duo gets the iPad's columns (#464): iOS calls an upright phone compact, so
  `phoneColumnsWhenUnfolded` (`Shared/SplitNavigation.swift`, on the `WindowGroup`'s root) measures the window and,
  while Kit `PhoneColumns.fit` (short side at least 600 pt; folded about 466), sets the window scene's
  `traitOverrides.horizontalSizeClass` to `.regular`, removed again when folded.
  In regular width "Verbindungen suchen" sits in a `safeAreaBar` at the bottom of the search column (hard scroll
  edge), since next to a journey the column is often shorter than the form (#487).
  `JourneyDetailView`'s page is `frame(minWidth: 0, maxWidth: .infinity)`: exactly as wide as the scroll view offers,
  so nothing drags it sideways (#436), and not `containerRelativeFrame`, which next to another column also counts
  the part under it and cut the cards off (#465).
  `Shared/SplitNavigation.swift`: `SplitNavigationStack` (Verbindungen, Abfahrten) is a
  `NavigationSplitView` in regular width with the tab's first page in its own stack on the left (no sidebar toggle);
  its links are `RouteLink`s, which there set the right column's path (`openSplitRoute`) and elsewhere are
  `NavigationLink(value:)`. `SplitNavigationView` (settings) is a `NavigationSplitView`
  with view links; both are a plain `NavigationStack` on the iPhone. `readableWidth()` caps detail pages at 720 pt.
  Live Activity settings are hidden off the iPhone (`LiveActivityManager.isSupported`).
- `App/AppModel.swift` – the single `@Observable` app state (`.environment(model)`). Owns `CombinedProvider`,
  `TraewellingClient`, `TrainPicker`, `JourneyReplanner`, `DBShareImporter`, `TrainRoutePlanner`, `TicketFilter`,
  `TimetablesClient`, `JourneyRefresher`; persisted lists (favorites, recents, `savedJourneys`, `traewellingTrips`,
  tracked manual check-ins); refresh loops: journeys every 300 s, the Live Activity's journey per
  `LiveActivityRefreshSchedule` (2 min, 1 min around arrivals and while transferring), train positions only while
  a map shows (Kit `TrainPositionRefresh`: 15 s, 60 s on mobile data/Low Data Mode, "Aus" loads once); delay
  notifications, geometry/heatmap caches, Live Activity selection. Defines `SavedJourney`, `PlanVersion`,
  `ImportedTrip`, `RecentSearch`, `Storage`, `AppSettings`, `ConnectionNotifier`. `SavedJourney.formations` keeps
  the Tz/Taufname seen per leg (`Leg.formationKey`, `rememberFormation`, used by `TrainFormationLabel`/`TrainSeriesTag`). "Wendet aus ICE 567" at a train's first stop and "Wendet zu ICE 1501" at its last (#501, `TrainTurnaroundLinks`, each train opens `TzTurnaround`'s neighbour via `TzTrainRunView`): in the train view (`TripView`) always, in a journey's `LegCard` only where the leg starts at the train's first stop or ends at its last (`TzTurnaround.startsWith`/`endsWith`, from the train's own start the server sends and the next train's start station). `View.trainTurnaround` loads it via `AppModel.turnaround` (only within 36 h of the ride, cached per train and day, a failure waits 5 min): Kit `TzLogClient.turnaround(for:on:)` asks our server's Tz log (#502), which refreshes the trainset's journeys at most every 30 min and only when asked; the view asks again every 30 min while on screen.
- **Persistence:** `Storage.save/load(key:)` → `Application Support/BetterBahn/<key>.json` (migrates old
  UserDefaults); `AppSettings` uses UserDefaults. Saved data must stay decodable across versions (e.g.
  `DataSource.dbRest` kept only for decoding).
- `App/CloudSync.swift` – iCloud KV mirror: favorites, recents and regular trips per item via `CloudList` (Kit
  `SyncedList`: newest change per item wins, removals kept as dates); `AppSettings` as one snapshot, newer wins.
- `App/JourneyCloudSync.swift` (#427) – saved journeys through CloudKit (`CKSyncEngine`, private database, zone
  `SavedJourneys`, one `SavedJourney` record per journey: lzfse JSON in `journey`, `changedAt`); the KV store's 1 MB
  was outgrown. Kit `RecordSync`: local diff → saves/deletes, the later `changedAt` wins (`serverRecordChanged` too).
  Engine state, dates and record system fields in `Storage` (`cloudKit-journey*`); first start uploads all; fetched on
  foreground and by silent push (`remote-notification`). Container `iCloud.<bundle ID>`: deploy the schema in the
  CloudKit Console before a release.
  Träwelling login (#452): our server keeps and renews it (Kit `TraewellingLoginServer`); iCloud Keychain syncs only
  its `ServerLogin` (id + secret, `TokenStore`), each device fetches access tokens (kept device-only, the next one
  ahead in the last 10 min and on opening, `prepareAccessToken`; a 401 asks again with `rejected`). A token from
  before is handed over once (`serverLogin()`, in a background task: `App/BackgroundTime.swift`,
  `TraewellingClient.KeepAlive`). Logout ends the login there (offline: later, `pendingLogouts`).
- `App/TicketStore.swift` – `SavedTicket` (`DBTicket` + its `SavedJourney.id`), only on this device in
  `Application Support/BetterBahn/Tickets/` (list + PDFs, file protection, **not** synced). `importTickets` matches
  a saved journey or imports the booking via `DBShareImporter.journey(from:)`. Also keeps the lookup's last name
  (`SavedTicket.lastName`) and the BahnCard number (`TicketStore.bahnCardNumber`, `bahncard.txt`) for the
  Komfort-Check-in (#605): `komfortCheckin(for:in:)` (LegCard), `komfortCheckins(forTicket:)` (TicketView),
  `updateKomfortCheckin`.
- `App/LiveActivityManager.swift` – ActivityKit wrapper; attributes in Kit `TripActivityAttributes`; `alert` lights up the running activity (only the
  `ActivityAttributes` conformance is iOS-only, so Kit tests cover `ContentState.from`). With Settings → Mitteilungen
  "Live-Aktivität über Server aktualisieren" (`AppSettings.liveActivityServerUpdates`, on by default) activities start
  with a push token; `AppModel.handOverLiveActivity()` gives it and the journey to `Cloudflare/live-activity` when the
  app goes to the background and after the background refresh, `takeBackLiveActivity()` ends that when it is active (#315).
- `App/ExitReminders.swift` – exit reminders (#313, Settings → Mitteilungen, per journey `exitRemindersOff`): Kit `Journey.exitReminders` → time-sensitive notifications `exit|<entry>|<leg>`, rescheduled after every refresh, one per stop (per-device log `exitReminderDates`); while the Live Activity runs, its alert instead. The text names the exit side ("Fulda, Ausstieg links", `ExitSides.side(leaving:)`, #394) when known.
- Same file: check-in reminders (#519, Settings → Mitteilungen, only with a Träwelling login, per-device `checkinReminders`): Kit `Journey.checkinReminders` → notifications `checkin|<entry>|<leg>` 5 min after each train's live departure, dropped once `checkinStatusIDs` has the leg (its `didSet` runs the sync). "Einchecken" is also in `JourneyShareButton`'s menu (asks which train when there are several).
- `App/CalendarEvents.swift` – calendar events of saved journeys (#382): `CalendarButton` (`Features/Trips/`, next to
  the share button in `JourneyDetailView`) adds one from Kit `JourneyCalendarEvent`, tapped again deletes it
  (`removeFromCalendar`, full access only); the first time it asks for
  `AppSettings.calendarAccess` (per device, Settings → Kalender). `.full`: `scheduleCalendarSync` (after every
  `savedJourneys` change and on becoming active) updates the events, removes those of deleted journeys and forgets
  ones deleted in the calendar. `.addOnly` (iOS write-only access) writes once. Event IDs are kept per device either
  way (`calendarEventIDs`, `CalendarEventLog`), so switching to full access later keeps the earlier events current.
  The event's link opens the journey by `SavedJourney.id`. With full access `CalendarChoiceRow` (Settings → Kalender) picks
  the calendar for new events (`AppSettings.calendarID`, per device, nil = default); events already added stay put.
  "Automatisch" (`AppSettings.calendarAutoAdd`, Kit `CalendarAutoAdd`: off by default, at departure or on
  saving, per device) adds due journeys in the sync, each once (`CalendarAutoAddLog`, also set by a manual add), so an
  event deleted in the calendar doesn't come back; access is only asked when the setting is switched on.
- `App/WidgetSync.swift` – `updateWidgets()` (from `syncLiveActivity`, on position changes, forced on background)
  writes the `WidgetSnapshot` for `widgetJourney` (`liveJourneyCandidate`, else the next saved journey not switched
  off) and reloads the journey widgets (`WidgetStore.journeyWidgetKinds`) only on change. `updateWidgetStations()` (on
  every change of favourites/recent searches) writes `WidgetStations` for the board widget's settings.
- `App/SpotlightSync.swift` – favourite stations and saved journeys in the iOS search (#387): Kit `SpotlightEntry`
  builds title, subtitle, keywords (RIL100 codes, train numbers), expiry (journey's end) and the deep link, which is
  also the item's ID (`BoardWidgetLink` board, `LiveActivityLink` journey). `scheduleSpotlightSync()` (on every
  change of the favourites or saved journeys, also from iCloud, and when the app comes to the foreground) indexes
  them with their App Intents entities (`FavoriteStationEntity`, `SavedJourneyEntity`, `IndexedEntity`, queries via
  `AppDependencyManager`) and removes what's gone (IDs in UserDefaults `spotlightIDs`). Tapping opens the link via
  the entity's `OpenIntent` (`AppModel.linkToOpen`) or the `CSSearchableItemActionType` activity.
- `Features/Connections/` – `ConnectionsView` (#504, two layouts by `\.appDesign`: Minimal has the route card and
  one card with the time and a foldable "Optionen" row naming what differs from the defaults; Fahrkarte has route and time on one ticket with `\.ticketStationFields`
  station fields, the options in their own card below; saved journeys as small tickets with live lines (Kit
  `JourneyLiveStatus`: departure, ridden train or transfer, from 10 min before arriving the change after it) and the
  series of the trains ahead (`AppModel.trainSeries(of:)`); "Zuletzt gesucht" folds (`recentSearchesExpanded`); in
  `ConnectionsTicketViews.swift`, `.ticketBackground()` notches the ticket at each `TicketPerforation`), `ConnectionSearch`, `RouteOptionsEditor` (vias, products, max
  transfers), `JourneyResultsView` + `JourneyCard` (#504: Minimal a card, Fahrkarte a small ticket with "Abfahrt"/"Ankunft" above the perforation; the results' header is a "Von"/"Nach" ticket there; `TicketCaption`/`TicketValueField` for a ticket's small upper-case labels), `TrainNumberSheet` ("Bestimmten Zug wählen", #225: trains fitting
  the input via Kit `TrainCandidateFinder`; picking one shows its stops in `TripContent` with boarding/exit preselected
  and pins that run; "Ein- und Ausstieg selbst angeben"), `JourneyDetailView` (+ `LegCard`, `TransferRow`,
  alternatives sheets; #504: Minimal has the summary card, Fahrkarte draws it as a ticket with the day and
  `JourneyTicketCaption` "Von"/"Nach" over the times and the actions below a `TicketPerforation`; `.journeyRoundedType()`
  gives titles SF Rounded on the ticket, the round actions use `.roundActionBackground()` (flat disc in Minimal, glass in Fahrkarte);
  the map's lines and markers, chips and symbols use `Color.brandText`, the glass buttons' labels `Color.onBrand`; below the legs `CO2SavingButton` "−42 kg CO₂" → `CO2Sheet`, #386, from Kit `CO2Comparison`
  with the legs' cached track geometry; `WeatherLabel` "☀ 18° bei Ankunft" under the destination (summary card and the
  last train's card, also when a walk follows, #541) and "beim Umstieg" under a transfer station with more than 15 min to the next train
  (`JourneyWeather.arrival(of:in:)`), tap → `WeatherDetails` popover with rain, wind and
  the Open-Meteo credit, #385, `WeatherViews.swift`, off with `AppSettings.showWeather`), `JourneyMapView`, `JourneyReplanSheet` (replan mid-journey; keeps all vias of the search but shows and searches only those
  ahead of the picked train's exit, #430; "Halt hinzufügen" via
  `ManualStopSheet` adds an off-timetable exit, a check-in then becomes a manual trip via
  `AppModel.replaceCheckinWithManualTrip`; a new exit on the last train asks "Reise … beenden" / "Weiter nach …").
- Alternative destination (#516), in `Features/Connections/`: only with Settings → Extra-Features → Alternatives Ziel
  (`AppSettings.extraAlternativeDestination`, off by default, synced, not in the quick setup); "Alternatives Ziel" below Ziel sets `ConnectionSearch.alternativeTo` (not remembered); the
  results view searches and pages both destinations on their own and shows them as one list via Kit
  `AlternativeDestination.merging`: each destination keeps all its connections (a train serving both shows once per
  destination); sorted by planned departure, then arrival, changes, the destination itself first; the list ends at the shorter list's last departure while that one
  can still page (`Results.coveredUntil`: the pages' own reach, not the expert option's extra trains), and "Spätere Verbindungen" pages only the list(s) behind (`loadsLater`); cards to the alternative say "Nach …" and open with `towardsAlternative`; train
  requirements only plan to the destination.
- `Features/Departures/` – two layouts by `\.appDesign` (#504): Minimal has the station and the time in one card; Fahrkarte
  puts them on a ticket under its own headline, with "Zeit / Nach / Gleis" over the board (`BoardColumnLabels`), and draws
  `TripContent`'s header as a ticket with "Von" and "Nach" below its perforation. `StationBoardView`/`BoardRow`, `TripView` (and `LegTripSheet`, the read-only run of a journey's
  leg): `plainTrip` with the board's line and lap, then `AppModel.liveRun` with the shown or remembered trip (and the
  saved leg) as baseline, painted as the sources answer, remembered via `rememberLive`. `DelayTimeText` shows a delay
  in planned-time mode only with a live time (no "0" for a plain timetable). `CoachSequenceView.swift`: the Wagenreihung
  unfolds in place, no sheet. `CoachSequenceDisclosure` (row in `LegCard` and `TripContent`'s header) uses bahn.de's
  sequence, else vagonweb's plan, opens by itself 30 min before to 15 min after departure
  (`CoachSequence.unfoldsByItself`) or by tap; tapping a stop's platform in `TripContent` unfolds that stop's. A leg's
  shows the stop the train just left until it would close (`CoachSequence.shownAfterDeparture`, 15 min), then the next
  one, on the last stretch to a terminus the last one it left, until the arrival; where bahn.de has none, one of the two
  stops before (asked again after `formationMaxAge`), so the marked coaches stay (`BahnDeClient.formationRequests(for:)`).
  `CoachSequencePanel`: notes (debug builds only: grey "bahn.de: …" line from `BahnDeClient.coachSequenceNote(for:)`,
  for the server's pause also `BahnDeGate.blockDescription`), one `TrainCard` per series (`TrainFormation.partsBySeries`,
  "2× ICE 4") with "BR …", each Tz with Taufname and the series' side view `Assets.xcassets/Trains/Train-<BR>` (401,
  402, 403, 407, 408, 411, 412; © DB AG, "Quelle: Deutsche Bahn", picked by Kit `TrainDrawing`).
  `CoachSequenceDiagram`: horizontal platform opening at the train's front, sector bar, part labels sticking to the
  visible edge (`onScrollGeometryChange`), `CoachTile`s to scale, "← Richtung". Drawn as seen standing on the platform
  facing the train (#474): with the platform on the train's right it leaves to the right, else to the left
  (`ExitSides.side(departing:platform:run:)`, `CoachSequence.asSeenFromPlatform(side:)` turns bahn.de's positions round);
  without the side, from the start of bahn.de's platform as before.
  Tapping an ICE coach (bahn.de's sequence only) opens `SeatMapSheet` (`SeatMapView.swift`, #365): the coaches from
  above in the diagram's order, each turned round when its trainset stands with the higher numbers on the left
  (`SeatMap.isTurned`), seat numbers drawn on top and the pictograms (`SeatMap.icons`) drawn again from the unturned
  drawing, so both stay upright; the leg's reserved seat highlighted. Opened from a journey's leg, the seats still free on
  the ride in Settings' class are green and each coach's title says how many ("12 frei"), with a note above
  (`AppModel.seatAvailability(for:)`, Kit `SeatAvailability`); nothing for coaches of the other class or a coupled train. Coach advice (#383): `CoachTile.suggested`
  (dashed frame) for `CoachSequence.coachIDs(for:)`, `CoachAdvice.legend` below (not for the exit, `notesCoachAdvice`,
  as the card says it right below); `CoachAdviceLabel` in `TransferRow`
  (its own full-width line, without the station) and, for the exit, in the last `LegCard` (`JourneyDetailView.loadCoachAdvice`, `AppModel.coachAdvice(for:)`).
  Saving your own seat (#410): `SaveSeatButton` at the end of the "Wagenreihung" row (`CoachSequenceDisclosure(savesSeat:)`,
  only without a reservation, from 15 min before the departure until the arrival) opens a sheet with the coaches
  (`CoachSequence.seatCoachNumbers`) and an optional seat; the saved seat is passed on like a reservation
  (`SeatReservation(_: SavedSeat)`: coach highlighted, seat in the seat map) and counts as one for the coach advice.
- `Features/TrainSearch/` – `TrainSearchOverlay` (#183): Spotlight-style bar over every tab
  (`AppModel.showsTrainSearch`, from the train button on Verbindungen and the map's search button), searches while
  typing, day behind a calendar button, filtered by `AppSettings.trainSearchKinds` (all but "Sonstiges" by default)
  and `trainSearchCountries` (Germany), both synced. `TrainSearchResultView`: "Zugdetails anzeigen" (`TripView`),
  Wagenreihung (next stop; `CoachSequenceByStop` unfolds a list of the other stops, `BahnDeClient.formationStops(of:)`;
  a train not running starts at its first stop), "Auf Karte zeigen" (only while a live position is known).
  Trainsets (#502): a Tz number ("Tz 8043", "8043") or part of a Taufname or livery ("Hamburg" finds "Freie und Hansestadt Hamburg", Kit `TzSearch`: every typed word must start a word of the name, from four letters inside one; accents and case don't matter) show as rows above the trains, which open `TzRunsView` ("Alle") in a sheet.
- `Features/Map/` – `TravelMapView` heatmap of past trips (`TravelMapHeatmap`; `RailwayTileOverlay`: OpenRailwayMap,
  512 px, disk cache 7 days, 10-min pause after 403/429). A ride both saved and checked in is drawn from the check-in
  (`RideMatch.uncovered`). `YearReviewView` (#319, "Jahresrückblick", only via `YearReviewBanner` on Verbindungen in
  December and January; in debug builds all year with `-showYearReview YES`): swipeable 9:16 cards from Kit `YearReview` (`AppModel.yearReview(for:)`, same
  `TravelMapSelection` and cached heatmap, km from cached geometry, series from `rememberedFormation`), shared as an
  image (`ImageRenderer`, heatmap card via `Canvas`). `LiveTrainMapView`: one train live on its track
  (`AppModel.geometry(for:)`, never straight lines), opened from `LiveTrainIconTile`; `JourneyMapView` shows running
  trains too. Both designs (#504): `.mapPanel(in:)` draws what floats on a map (Minimal: card surface with shadow,
  Fahrkarte: Liquid Glass); on Fahrkarte the travel map's range and numbers and the live map's status are tickets
  with `MapTicketLabel` fields. The year review's cards are accent-colored stories on black (Minimal) or tickets on
  `Color.canvas` (Fahrkarte), in the shared image too. Accent marks use `Color.brandText`/`.onBrandText`; the
  review's white-text stories darken the accent with `RGBColor.readable(on:)`. trains too. `LiveTrainsLayer.swift` (#505, all three maps): moves the own trains along their track every 5 s (Kit `LiveMarkerPacing`, #609: up to 20 markers glide there, more or Low Power Mode jump, so the map doesn't redraw every frame)
  (Kit `LiveTrainMotion`, `OwnTrain` from the leg) and, with `AppSettings.showOtherTrains` (off by default; the "Andere Züge" button on all three maps, `OtherTrainsButton`, switches it and the next map starts the same way, `followsOtherTrainsSetting` reacts at once), shows every other train
  around (Kit `LiveTrainField`, at most 150, nearest the middle; `OtherTrainsAnnotator` for the MKMapView maps,
  `OtherTrainMarkerView` for the SwiftUI one). The position list (`TrainPositionClient.runningTrains`) comes at the position interval; Transitous' tracks
  only for the visible area up to 2.5° × 4° (`LiveTrainCoverage`, 10 min back and 15 min ahead, so trains running late are still on their stretch; reloaded on leaving the area; a train still behind its loaded stretches gets its whole trip from `v5/trip`, `LiveTrainField.tripsToComplete`, at most 6 per rebuild, once each), never
  in Low Data Mode, on mobile data only with `otherTrainsOnMobileData`. Jumps on new data are blended over 3 s
  (`LiveTrainSmoother`); markers animate linearly between the seconds. Own trains show their speed (`ownSpeeds`; in
  the MKMapView maps in the marker's title), legs saved without a track get it via `AppModel.geometry(for:)`. A
  tapped other train (callout button; on the live map a tap shows name and next stop, a second tap opens it) opens
  `LiveTrainTripSheet`: `TripView` at the stop it runs to next (Kit `BoardEntry.liveTrain`). Every train opens
  (`LiveTrainMarker.opening`): Transitous' trip, else (no trip matched, e.g. running later than Transitous thinks,
  so its last stretch is no longer loaded) the position list's run (`RunningTrain.journey`, RIS' journey ID =
  bahn.expert's) through `TrainNumberSearch.run(of:)`; such trains show their destination as the next stop.
- `Features/Collection/` – `CollectionView` (#384, "Sammlung", `CollectionButton` next to "Vergangene Fahrten" on
  Verbindungen): progress per category, `CollectionCategoryView` grid (not collected greyed out), sheet with the first and
  all rides. Triebzüge (#521): `CollectionTrainsetsView` list to expand by series, then length (ICE 4 7-/12-/13-teilig),
  then Tz to its rides, sorted per series (`TrainsetOrder`: Tz, most rides, last ridden, collected first); a ride
  opens its journey (`AppModel.collectionRoute(for:)`: the saved journey, also one a check-in replaced, else the
  check-in). Category pages are pushed by value (`ConnectionsRoute.collectionCategory`, data from
  `AppModel.collectionSnapshot`): a view-based link mixed with the path put the page back on top of the journey. Kit `TravelCollection` from the travel map's rides (`AppModel.travelCollection()`); trains only from
  `rememberedFormations` (Kit `RideMatch.rememberedFormation`: a Träwelling check-in gets the Tz remembered for the
  saved leg of the same train it replaced), so other check-ins count only for stations. Series also count a planned
  series (`TrainSeriesTag` remembers it until a Tz is seen); liveries and trainsets need the Tz. "Neu" badges: IDs collected since the last
  visit (`newCollectionIDs`, UserDefaults `collectionSeenIDs`, the first computation is the starting point).
  Fahrkarte (#504) shows the categories as small tickets and items as round stamps, dashed until collected.
  Trips of a Tz (#502, `TzRunsView` in `TzListView.swift`): a Tz row (opened or not ridden yet) and a Tz/livery item's sheet
  ("Fahrten" on top) open "Meine" (own rides, which open their journey) and "Alle" (`TzLogClient.history(of:)`: today,
  then each day of the last year, from the server's Tz log); a run opens its Zuglauf (`TzTrainRunView`: found by number on that day like in the train search, shown as `TrainSearchResultView`; days DB no longer has say so).
- `Features/Tickets/` – `TicketLookupView` (bahn.de's "Auftragssuche" in a hidden SwiftUI `WebView`:
  `DBOrderPage.fillScript` fills the form (`WebPage.submitOrderSearch`), `fetchScript` fetches order + PDFs inside the page; shown only when bahn.de
  asks for more, e.g. a captcha), `TicketView` (full-brightness barcode, PDF, `AddToWalletButton`, "Zugbindung
  aufgehoben"), `TicketButton` (in `JourneyDetailView` once the journey has tickets), `AddTicketButton`,
  `TicketsListView` (Settings → Ticket & Reise → Gespeicherte Tickets; "Zeitkarten" like the Deutschland-Ticket from a screenshot via
  `PhotosPicker`, `TravelPassView`), `SeatReservationViews` (`ReservationRow` in `LegCard`;
  `AppModel.reservations(for:)`, only on the leg whose train matches; `SaveSeatButton`/`SaveSeatSheet`, #410).
  `KomfortCheckinViews` (#605): `KomfortCheckinRow` in `LegCard` and `TicketView` while the train's check-in is open
  ("Einchecken", then "Eingecheckt: Wagen …" and "Umchecken"); `KomfortCheckinView` opens the order like
  `TicketLookupView` (hidden `WebView`, page shown for a captcha) and sends `DBOrderPage.checkinScript` from it.
  `TicketFace` (#504) lays out `TicketView` and `TravelPassView` in both designs: Minimal barcode plus a details
  `Card`; Fahrkarte one ticket (`ticketBackground()`) with the barcode between two `TicketPerforation`s and the
  `TicketDetail`s as `TicketFieldLabel` capitals over their values.
- `Features/Trips/TripsView.swift` – upcoming/past journeys (`PastTripsView` under a header per month; #504
  Fahrkarte draws them as `PastTripTicket`, like the search page's `TripTicket`), `SaveJourneyButton` (warns "Zug ist
  reservierungspflichtig", in bike mode also "Fahrradreservierung nötig" / "Keine Fahrradmitnahme", via
  `AppModel.saveWarnings`; ticket/reservation imports never warn).
- Bike mode (#398): Settings → Ticket & Reise → Fahrrad (`AppSettings.bikeOption`: Ausblenden (default), Klapprad, Fahrrad; synced). Unless
  hidden, the search options get "Mit Klapprad"/"Mit Fahrrad" (`AppSettings.searchWithBike`, carried as
  `ConnectionSearch.withBike`; results aren't filtered); `AppSettings.bike(searchingWithBike:)` gives the bike in effect.
  `JourneyDetailView` sets the environment value `bikeMode`: `LegCard` shows `BikeTransportRow`
  (`Features/Connections/BikeTransportViews.swift`, `AppModel.bikeTransport(for:bike:)`: title, ticket, note); for a normal
  bike the Wagenreihung frames the coaches with bike spaces in green and tints their sectors (Kit `CoachSequence.bikeCoaches`,
  `bikeSectors`, `bikeCoachSummary`). Kit `BikeTransport` (`Transit/BikeTransport.swift`): a folding bike rides as luggage
  everywhere (`.luggage`); a normal bike: DB's notices 91/92, no bike spaces (`hasBikeSpaces`: ICE 1/2/3/Velaro by series,
  an ICE whose bahn.de Wagenreihung has none, e.g. ICE T BR 415), bahn.de's bike attributes (`BahnDeClient.bikeTransport(for:)`:
  "FR" reservierungspflichtig, "FB" begrenzt, others by wording; narrowed to the leg's section), else the rules: long-distance
  trains with the Fahrradkarte Fernverkehr and a reservation, regional trains and S-Bahns per `BikeTariff`
  (`Transit/BikeTariffs.swift`, researched 2026-10-19: the Verbund both ends lie in, found by district via
  `StationNames.district(of:)` (AGS code in the DHID), else the state's rule, else DB's Fahrradtageskarte Nahverkehr; tickets
  that only apply Mo–Fr at some hours and S-Bahn Sperrzeiten (HVV, VGN) by the leg's departure, holidays not known).
  Transitous' `bikesAllowed` is no use: DELFI sends `false` for every German train.
- `Features/Traewelling/` – `CheckinSheet` (`MenuPickerRow` with constant width; keyboard hides on submit and only
  returns on `TraewellingError.isInvalidInput`; `.collision` offers "Trotzdem einchecken", `CheckinDraft.force`),
  `TraewellingLoginButton`, `CustomEmojiViews` (`EmojiMessageField`, `EmojiText`), `CheckinDetailSheet` ("Check-in
  ansehen" for check-ins made in the app, `AppModel.checkinStatusIDs`: edit text/visibility/trip type/tags, delete,
  "Mitreisende"), `CheckoutPrompt` (removing a journey with check-ins: check out at the last stop reached via
  `TraewellingClient.earlyExit`, delete them, or keep them). `CheckinTicket` (#504): Minimal a `Card`, Fahrkarte a
  `ticketBackground()` ticket with the line above a perforation; small buttons in cards use `.compactActionStyle()`.
  `FollowedCheckinsSection` (#196): who the user follows is checked in now, above "Deine Reisen"
  (`AppModel.followedCheckins`, every 2 min while Verbindungen shows, `keepFollowedCheckinsFresh`; one entry per person
  via `TraewellingClient.grouped`). Detail: train (`LegTripSheet`, hidden for manual trips), map with live position
  (tap → `LiveTrainMapView`), Träwelling link, like button (`likes_enabled` and `isLikable`). Track/train cached per
  status (`AppModel.followedTracks`/`followedTrains`); custom emojis of the author's instance
  (`User.mastodonServer`, else zug.network) via `AppModel.emojis(forTextOf:)`/`followedEmojis`.
  Push for new followed check-ins (#266) and the user's own (#447: likes, fellow travellers), Settings → Träwelling →
  "Mitteilungen" (`Features/Settings/CheckinNotificationsView.swift`, one toggle per Kit `CheckinPushKind`, per
  device, off by default, only logged in): `AppModel.setCheckinPush` follows Kit `FollowedCheckinPush.step` — the
  Worker reads with the app's login at our server (#452); likes/fellow travellers on a login without
  `readsNotifications` (handed over from before #452) ask to confirm and sign in again in place (`.signIn`, with `loginParameters()` for the webhook). The
  first kind signs up with the APNs token (`didRegisterForPush`), other changes are a PUT with the kinds, all off
  signs off. `FollowedCheckinPushSubscription` is kept current by `syncFollowedCheckinPush()` at start (404 → all
  off, `followedCheckinPushEnded`; one with its own login from before #452, `usesAppLogin` false, is moved to the
  app's), ended on logout. A tap opens `followedCheckinToOpen`; a like
  `openOwnCheckin` (its saved journey + `checkinToShow` → "Check-in ansehen", else traewelling.de), a fellow
  traveller `openCompanionCheckin` (followed list, else traewelling.de).
- `Features/PassengerRights/PassengerRightsViews.swift` – Fahrgastrechte (#311): `PassengerRightsBadge` in the lists,
  `PassengerRightsCard` in details ("Anspruch auf 25/50 % Entschädigung", "Antrag vorbereiten" →
  `PassengerRightsRequestSheet` with DB's form fields, copy buttons, link). `AppModel.passengerRightsClaim(for:)` feeds
  Kit `PassengerRights` (journey, earlier plans, tickets, BahnCard 100 setting); `notifyPassengerRights` notifies once
  per level after arrival and keeps the worst claim in `SavedJourney.recordedClaim`. Never shows amounts. Fahrkarte
  (#504) draws the card as a small ticket with the percentage large.
- `Features/Sharing/` – shared-journey and DB-share previews; `JourneyShareButton` (menu: "Reise teilen" short link,
  falls back to the long one, `UIActivityViewController`; "Ankunft teilen" #317 adds an `ArrivalShare`, until 2 h after the arrival).
  `.roundActionBackground()` draws its and `CalendarButton`'s 40 pt circle in either design.
- `Features/Commute/` – regular trips (#397): `RegularTripButton` (↻ next to "Gespeichert") → `RegularTripEditor` (weekdays,
  question 15–60 min before, delay threshold, "Pausieren bis"); Settings → Ticket & Reise → `RegularTripsView`. `CommuteModel.swift`:
  `AppModel.regularTrips` (synced, `CloudList` key `regularTrips`), `scheduleCommuteQuestions()` (one-shot "Fährst du heute?" for
  14 days, max 40, actions "Ja, ich fahre"/"Heute nicht"), `confirmCommute` (Kit `RegularTripPlanner` → `SavedJourney` with
  `commute: CommuteDay`, ID per trip and day), `syncCommutePush()` (`commutePushWatched`: journeys the Worker reports on). A tap
  asks in the app (`commuteQuestionAlert`), a Worker push opens its journey. `AppModel.refresh` keeps them quiet: delays only from
  the threshold (`CommuteAlerts`), delay reasons only then, cancellations/platforms/transfers left to the Worker when it watches.
- `Features/Settings/` – settings (#547): the main page is the quick setup row, Design and menus (`SettingsPages.swift`:
  Ticket & Reise, Mitteilungen, Kalender, Suche & Karten, Zusatzinfos, Träwelling, Für Profis), then Datenquellen,
  Datenschutz (privacy link, "not affiliated with DB") and Suchverlauf löschen, and at the very bottom Extra-Features
  (features off by default that the quick setup never asks about). `SettingsSections.swift`: the sections
  shared by the menus and the quick setup, each with its side effects (asking for notifications, rescheduling
  reminders), so add a setting there when the quick setup should offer it. `QuickSetupView` (Kit `QuickSetupStep`:
  ticket, travel, notifications, calendar, design; one page each, choices apply at once) opens from Settings and once on
  the first start (`RootView`, Kit `QuickSetup.opensOnLaunch`: not after an update from a version without it,
  `AppSettings.quickSetupSeen` per device; DEBUG launch argument `-forceFirstStart YES`: every start acts like the first one).
  `DataSourcesView` (every source with its attribution/license; keep current when adding one), `BC100RulesView`, quick tags. `SettingsDesign.swift` (#504):
  `.designedForm()` (forms and lists on `AppBackground`), `FormHeader` (section titles, rounded in Fahrkarte),
  `Color.settingsIcon` (grey symbol tiles; the accent only on Design and Mein Ticket), `TicketFieldLabel`.
  `DesignSettingsView` (#504): the design (Kit `AppDesign`) with a miniature of each drawn with the real components,
  the accent color (Kit `AccentChoice`: ten `AccentPreset`s or a color of one's own) and `AppLogoView`. Each preset
  has an alternate app icon (`AppIcon-<Name>` in the asset catalog, listed in `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`);
  a custom color gets the nearest preset's; `Theme.applyAppIcon()` switches it when the page closes.
- `Shared/DesignSystem.swift` – `Card`, `SectionHeader`, `LineBadge`, `TimeStack`, `DelayPill`, `PlatformBadge`,
  `InfoChip`, `OperatorLabel`, `Color.brand`, `.transition(.fold)` …; reuse these instead of new styling.
  `Shared/Theme.swift` holds the picked design and accent (per device); `Color.brand`, `.brandDeep` and `.ticket` read
  the accent there, so views redraw when it changes, and `.appTheme()` at the root sets `\.appDesign` and the tint.
  Never hard-code the red: use `Color.brand` or derive from it. Accent as text, chips or small symbols: `Color.brandText`
  (moved just far enough towards black/white to read 4.5:1 on the card in light and dark mode, Kit `RGBColor.readable(on:)`);
  on an accent fill `Color.onBrand` (white, black where white wouldn't read, `readableForeground`); a small fill that must
  show even with a very light accent uses `brandText` with `onBrandText`. `Card`, `AppBackground`, `SectionHeader`, `IconTile`
  and `.pageButtonStyle(.regular/.circle/.prominent)` draw either design: Minimal has the classic cards with light
  shadows, a faint glow, sentence-case titles with a grey icon, softly tinted icon tiles and flat buttons (the main
  action filled with `Color.brand`); Fahrkarte has flat outlined cards on `Color.canvas`, bold rounded titles, grey
  symbols and Liquid Glass buttons. Branch on `@Environment(\.appDesign)` in a page only where the layout differs.
- `Shared/ClosesMenusOnScroll.swift` – `.closesMenusOnScroll()` on scroll views with a `Menu` or menu `Picker` in their
  content (journey details, Settings, check-in): an open menu otherwise slides along while the content scrolls.
  Only for a scroll that starts at rest (a menu can only be open then), not when the page is grabbed again while it
  glides, which stuttered; only the shown views of the scenes on screen are searched.
  `.resetsWhenMenusCloseOnScroll()` rebuilds a glass menu button (`JourneyShareButton`) that stayed where its menu was.
- `Shared/StationPicker.swift` (`StationInput`, `TimeSelector`), `LocationService`, `PreviewData`, `VagonwebBrowser`.
  `Shared/DebugScreens.swift` (DEBUG): `-debugScreen <name>`, `-seedDemoTrips YES`, `-seedStressTrips <count>`, `-seedSeatMapTrips YES` (two made-up ICEs leaving in 20 min with a reservation and a made-up Wagenreihung, `CoachSequence.seatMapDemo`: ICE 1 turned round, Wagen 12 Platz 43; ICE 3neo Wagen 24 Platz 78), `-seedCoachAdviceTrips YES` (coach advice, #383: ICE 9911 → Hannover Hbf Gleis 12 with ICE 9912 6 min later on Gleis 11, again as ICE 9921/9922 with a seat in the front coach; ICE 9913 ending at Frankfurt(Main)Hbf Gleis 13, leaving a minute after seeding and 20 min long; ICE 9931/9932 like 9911/9912 but left 10 min ago, for saving a seat, #410).

## BetterBahnKit (`Packages/BetterBahnKit/Sources/BetterBahnKit/`)

### Models

- `Journey` → `Leg` → `Stopover`, `Line`, `Product`, `TimeInfo` (planned/actual), `PlatformInfo`, `Trip`,
  `JourneyPage`, `Station` (+ `DataSource`, `Coordinate`), `BoardEntry`, `TrainMessage` (DB delay reasons/notices),
  `RideMatch`, `YearReview` (km, hours, punctuality < 6 min, series, stations, routes, countries from EVA/IFOPT, CO₂),
  `CO2Comparison` (#386: km × Umweltbundesamt g/Pkm per product, reference year 2024; car and domestic flight over the
  same km; walks, ferries and unknown products left out).
- `TravelCollection` (#384) – collected special liveries (`TrainsetLiveries`, per Tz), series (`TravelCollection.series`,
  unit model via `seriesName(of:)`: "ICE 3neo Redesign" → "ICE 3neo"), trainsets (#521: every Tz of `TrainsetFleet`, DB
  Fernverkehr's active fleet per series and ICE 4 length from Wikipedia, plus ridden ones outside it that are long-distance
  or named in `TrainsetNames`; `trainsetSeries` groups them; unnamed ones collected before the update aren't "Neu"; a
  number longer than 4 digits is an IC 1 coach set remembered by older versions and counts for nothing) and
  `BigStations` (DB price class 1 and 2, shown as "Großer"/"Mittlerer Bahnhof", by DHID via `StationNames.dhid(for:)`; boarding, alighting, changing; arriving
  and leaving within 3 h is one visit). Only arrived, not cancelled legs; IC 1 coach sets don't count.
- `StationNames` (#205) – `Station.displayName`: DB's name for German stations, the national railway's with accents
  abroad, from `Resources/StationNames.json` (OpenStation with DHID/EVA, names from DB RIS::Stations by EVA
  number, via DB Streckenagent's copy). Matched by the DHID in the stop ID ("de:08135:0620" = "de:08135:620", Transitous' grouped "…_G" too), EVA, `aliases` (non-German
  feeds' train stops within 300 m, matched within 150 m; German feeds get none, those can be trams), same name within
  600 m (`nameWords`: "…bahnhof"/"…bf" stem), brackets-only difference within 300 m unless they name a mode or border
  point, a part of it within 150 m; abroad `StationNames.folded` within 3 km. Only the shown name changes: `id`/`name`
  stay the feed's. Headsigns: `MPlace.displayName(ofHeadsign:)`, else `StationNames.displayName(forName:)`.
  `Station.displayName(for:)` shortens "hlavní nádraží"/"hlavná stanica". `StationNames.preload()` at launch.
  `StationNames.evaNumber(for:)` (stations with a single EVA only) is used by `BahnDeClient.evaNumber(for:)` before
  bahn.de's search, so statistics, Timetables and Wagenreihung don't ask bahn.de per stop. Timetables also takes
  `mainEvaNumber(for:)` of a station with several levels (Leipzig Hbf, Berlin Südkreuz, #411).
- `OperatorBrand` (#166) – feed agency → EVU logo (`Assets.xcassets/Operators/Operator-<brand>`, `OperatorLabel`,
  light plate in dark mode if `needsPlateInDarkMode`; named DB S-Bahns show the "S", other "DB Regio AG …" the DB Regio
  logo), `OperatorBrand.displayName` ("ODEG", "Transdev"). International trains: `BahnDeClient.trainOperators(for:)`
  → `[TrainOperator]` from each stop's `adminID` (UIC code), shown by `TrainOperatorsLabel` (`OperatorLogo`) and at
  handover stops (`operatorStops(for:)`); the feed only names one.
- `TransitLogo` (#350) – product + feed agency → S-Bahn/U-Bahn logo (`Assets.xcassets/TransitLogos/Logo-<case>`, vector
  PDFs from Wikimedia Commons). Replaces the whole train tile (`IconTile(logo:)`, `LiveTrainIconTile`): DB's "S" for
  German S-Bahns (ÖBB/Salzburg: Austrian "S", SBB/DSB/… none), city "U" logos (Berlin, Hamburg, München, Nürnberg,
  Frankfurt, Wien, Stadtbahn Stuttgart), else the plain "U". Badges keep the SF symbols `s.circle.fill`/`u.square.fill`.
- `Models/TripLap.swift` – `Trip.lap(at:near:arriving:)`: Transitous' trip for a ring line (S41/S42) is the vehicle's
  whole day (S42: 490 stops), so stops looked up by station hit the first lap. Cuts out one lap (needs a station
  visited ≥ 3 times); applied in `TripView.load()`, `CombinedProvider.trip(for:)` and "Zug vorgeben"
  (`TrainCandidateFinder.candidate`, `TrainCandidate.addingLaps`; `TrainRoutePlanner` rides the visit at
  `TrainRequirement.departure`, #355). `extraBefore`/`extraAfter`, `Trip.hasPreviousLap`/`hasNextLap` → "Vorherige /
  Nächste Runde laden". `Support/LoadedLaps.swift` (`AppModel.loadedLaps`, `loadedLaps.json`, forgotten after 15 min
  unless saved). `coveringUntil` adds laps until a leg's destination; `JourneyRefresher.apply` never snaps a
  destination to a visit before the leg's own stops.

### Transit

- `Transit/TransitProvider.swift` – `TransitProvider` (`searchStations`, `journeys`, `board`, `trip`), `JourneyQuery`.
- `Transit/CombinedProvider.swift` – what the app uses: DB first, Transitous only where DB has no data: journeys from `RISRoutingProvider` (`dbJourneys`), boards from `DBBoardProvider` (`dbBoards`), stations from bahn.de's search (`stationsFromDB`, `dbStations(_:near:)`: not for one or two letters, RIL100 codes or a lone "Hbf"; a station once, without its other levels or the stops bahn.de bundles at it, `mergingStationParts`; "b"/"t" by bahn.de's products, "l" sorted on the device); `TransitousProvider` (`primary`) answers when DB finds nothing, fails or has no EVA; `RISRoutingProvider` is also the fallback; cooldown
  health check, `BahnDeClient`, `VagonwebClient`, `BahnExpertClient`, `TrainPositionClient`.
- `Transit/DBBoards/DBBoardProvider.swift` – boards from DB: trains from DB Timetables (`TimetablesClient.boardStops`:
  plan + fchg at every level – `knownLevels`, incl. the offline list's `StationNames.levels(of:)`: Berlin's S-Bahn
  stations like "Berlin Gesundbrunnen(S)" (8089015), which `/station` doesn't name –, trains only in fchg,
  `ppth`/`cpth` for the other end), buses/trams/subways from RIS::Boards through our server (`RISBoardsClient`,
  `includeStationGroup`); a stop IRIS doesn't know gets everything from RIS::Boards. The other end reads like the
  app's other names (`StationNames.displayName(ofDBStop:)`: DB's station by DHID, EVA or name without its level,
  "Hermannstr.(S+U), Berlin" → "Berlin Hermannstraße"; a local stop without its lines and the board's own town,
  "Leopoldplatz (U), Berlin" → "Leopoldplatz"; `Station.displayName(for:)` reads bahn.de's "<stop> (U), <town>"
  like VBB's names and drops "(S)"/"(S-Bahn)"). Source `.bahnDe`; trip IDs are RIS journey IDs or `IRISTripReference` ("iris|ICE|23|eva|epoch|d"),
  opened by `RISRoutingProvider.trip(id:)` from RIS::Journeys (`RISJourneysClient.trip`), else bahn.de.
- `Transit/RISRouting/RISRoutingProvider.swift` – journeys from DB's own routing first, as in the DB Navigator
  (RIS::Routing, `verkehrslage.db.info/api/routing/multimodal`, no key, undocumented). Stops by EVA number
  (own, offline list incl. a multi-level station's main one, else a bahn.de hit with the very same name; never the
  nearest: a bus stop's would be a railway station nearby), source `.bahnDe`: its journey IDs are bahn.de's, so `trip(id:)` reads bahn.de's
  journey details through our server. Lines named like Transitous ("RE2 (29542)", "S5"). No board.
- `Transit/StationSearch.swift` (#90) – shortcuts "b" (bus), "t" (tram), "l" (nearest first) as a separate word.
  Without "b", bus-only stops are left out of the picker unless nothing else matches;
  `TransitousProvider.searchStations(_:near:)` passes modes to the geocoder and filters after
  `mergingNearbyDuplicates`. Plain `searchStations(String)` (share import etc.) keeps every stop.
- `Transit/ExitSides.swift` (#394) – which side of the train the platform is on where the user gets off, from `Resources/ExitSides.json` (built by `scripts/make-exit-sides.py` from OpenStreetMap: per station and track the side for a compass `heading`, `terminal` for a dead-end track) merged with the hand-made `Resources/ExitSideOverrides.json` (same format, its tracks win, `merging`). `side(leaving: Leg)` / `side(leaving: Trip, at:)`: the station by EVA, Ril100 code or name within 1.5 km (`candidates`), the track by number (`normalizedTrack`: "7 D-G" → "7"), the train's direction from the route geometry's last 250 m, else the bearing from the previous stop (`arrivalHeading`); within 60° of the track's heading the stored side, the other way round the opposite, else nothing. `side(departing:platform:run:)` (#474, the Wagenreihung): the side as the train leaves a stop of
  its `Run` (stops, geometry, product from a leg or trip), heading along the geometry's first 250 m after the stop
  (`departureHeading`), else to the next stop, else from the previous one; a dead-end track is left against its heading. Trains only (`Product.isTrain`: "2 (U5)" at Berlin Hbf is the U-Bahn's), entries of an S-Bahn/Stadtbahn station node (`light`) for S-Bahn trains only. Shown only at the user's own exit: `ExitSideArrow` under the platform badge of the arrival in `LegCard` and of the exit in `TripContent` (an arrow; tapping it says "Ausstieg in Fahrtrichtung links" in a popover), and in the exit reminder. Nothing leaves the device.
- `Transit/Ril100.swift` (#165) – codes from `Resources/Ril100.json` (DB InfraGO "Betriebsstellen", Mobilithek, CC BY
  4.0). A typed code ("ff") puts its station first (`searchStations(_ search:near:)`) and drops duplicates; matched by
  position and name (`matches`), shortest code shown, option `AppSettings.ril100Enabled`. Abroad (X + country letter,
  Z for eastern Europe, from DB's XLSX) entries have no positions (`Entry.isAbroad`): matched by `exactNameKey`, or
  `looseNameKey` inside `countryBounds`; position beats name. `Ril100.preload()` and `Ril100.codes(for:)` run off the
  main thread (#301). A typed code's plain search gets `extraQueryDeadline` (an init parameter, 1.8 s by default; mocked tests that expect every hit pass a generous one), so it can't hit `CombinedProvider`'s 2.5 s.
- `Transit/Transitous/` – MOTIS client + `M*` DTOs, station-name cleanup, board dedup. Departures add arrivals going
  on as "Nur Ausstieg" (`continuingWithoutBoarding`, #105). A train drops a bus bay as its track (`MPlace.isBusBay`:
  "Steig F" at Hanau, at a German stop any track without a number, "A" at Koblenz Hbf #460) and a stop's own number (`hasStopNumberAsTrack`: 70–99 and not among the numbers `description` names; VRS "85" at
  Köln Hbf #445, OWL "94" at Bielefeld #458), so DB Timetables fills the real one; DB's live track over it stays,
  not as a change. Every `PlatformInfo` drops a "Gl." in front of the number (`cleaned`; DELFI around Dresden, #451),
  also in saved journeys; trains also Paderborn's "G4" (`MPlace.trainTrack`). Search ranking `searchRank`: text match vs. nearness/size;
  also asks "<nearby town> <query>" (`NearbyTowns`, offline, so coordinates never leave the device), nearby stations
  from `StationHints` (`Resources/StationHints.json`), aliases ("ber" → Flughafen BER), German names abroad
  (`germanNames`; "prag" places CZPTT's station first via `namedStations`/`placingNamedStation`). Bus stops' exact
  names only count nearby; far stops abroad only as train stations in the typed place. `isLocalName` ("süd" in Essen),
  `joiningWords` ("an der"/"am"); extra "<q> Hbf"/"<q> Bahnhof" queries for short input; `withMainStationName`;
  DELFI border points ("Kehl(Gr)") dropped.
  Coupled trains (ICE 940 / 950) show as one: `Line.coupledTrains`, `displayName`; same number under another brand is
  one train (`Line.isSameTrain(as:)`, `Leg.directionDescription`). Boards: `combiningCoupledTrains`; legs:
  `coupledTrains(for:)` (3 s in `CombinedProvider.journeys`, again in `JourneyRefresher.refresh`). Wagenreihung covers
  both (`FormationRequest.coupledNumbers`); check-in asks which train (`Leg.riding(_:)`); `CoupledTrain.tripId` and
  `Line.runs(ownDirection:ownTripId:)` switch between the trains' stops.
- `Transit/Transitous/CzechPlatforms.swift` – planned Czech platforms for feeds without any there (DELFI's ICE/IC
  Berlin–Praha, alex, copies): the first Czech stop (`isCzechStop`) as CZPTT's station via `v1/map/stops`, the train by
  number ±5 min, tracks via `v5/trip`, cached 12 h. Only where missing, `PlatformInfo.source == .czechTimetable` →
  info dot, `PlannedPlatformNote`. Applied in `CombinedProvider.journeys`, `CombinedProvider.trip(for:)` and, last
  of all, in `LiveRun`.
- `Transit/Transitous/TwinTrainStops.swift` – stops/platforms a long-distance train's own feed leaves out (ÖBB's RJ
  177; `mayLackStops`): taken from the same train in another feed on the leg's start board (`insertingMissingStops`,
  cached 12 h), shared stops take DB's names. Runs before the Czech platforms; journey view does both first
  (`completingStopsAndPlatforms`), then the live refresh. First step of `LiveRun` (`fillingMissingStops(in: trip)`).
- `Transit/Transitous/TripContinuation.swift` – a DB trip (DELFI) ending at a foreign stop (`mayEndAtBorder`; ICE 171
  Hamburg-Altona → Děčín) gets the trip carrying on there under the same number (the Czech "RJ 171", found on the
  departures within 10 min) joined to it (`joining`): one border stop, the continuation's name when it is a long-distance
  brand ("RJ 171", the first as `alternateName`). `CombinedProvider.completing(_:)` does it (3 s deadline) and fills a
  trip's Czech stops: CZPTT's planned platforms (`fillingCzechPlatforms`) and bahn.expert's live times
  (`fillingCzechLiveTimes`; Transitous has none there). `trip(id:source:)` completes; `TripView` and `LegTripSheet` load
  `plainTrip(id:source:)`, and `LiveRun` completes it after the first paint, since it takes a few requests the
  first time. Journeys do the same with legs (`mergeThroughTrainLegs`). A Träwelling check-in on such a run is still two
  statuses (`segments(for:)`). `TrainNumberSearch.named(after:)` gives a run found by number DB's name from the search result.
- `Transit/BahnDe/` – bahn.de web API only via `Server/bahnde-proxy` (`BahnDeProxy`, #342; URLs built on the Worker's
  `baseURL` and mapped onto it; endpoints as Travel::Status::DE::DBRIS): station-search fallback, `TrainModel`,
  `TrainsetNames`, `CoachSequence` (coaches, classes, amenities, sectors, direction; RE/RB via `sequenceReference`),
  Zusatzhalte (`inserting`, `nextRegularStop`), `fillingMissingPlatforms` (e.g. Hamburg Hbf), `correctingTrainNames`
  ("RJ 171" Transitous calls "ICE 171"; names bahn.de gave are kept 6 weeks on the device, `TrainNameMemory`, and
  used before asking; a late answer renames the results, `JourneyResultsView.correctLateTrainNames`). Live times (`ezZeit`; `correctingFromBoard`, `applyingLiveTimes`,
  `applyingLiveTimes(from:to:)`) beat DELFI's forecasts, but not a delay/early time DB Timetables set (`keepingDelays`),
  and never turn 2+ min early into on time (`turnsEarlyIntoOnTime`). The journey details (`journeyCourse`) are asked
  only by `LiveRun`, for legs and trip views alike: for a run underway or leaving within 12 h (`isRunningSoon`,
  `journeyStopsMaxAge`), hourly for one up to a week ahead that lacks a platform (`needsPlatforms`), platforms only for
  other railways' night trains (`takesOnlyPlatforms`). Responses cached; journey IDs (one departure
  board each) kept on the device for 12 h, a run bahn.de doesn't list remembered for 10 min (`JourneyIdStore`, #411).
  A hiccup (`isHiccup`: 5xx but the server's own 503 "paused", a dropped connection) is tried up to 3 times
  (`BahnDeProxy.attempts`), a timeout twice (`isTimeout`, `timeoutAttempts`); a request timing out again throws
  `timeout` without pausing the others. On failure the server is left alone (`BahnDeProxy.gate`: 10 min after 403/429/452, 2 min
  when down; a shorter pause never cuts a longer one short) and requests throw `rateLimited`, shown as
  "Plan-Wagenreihung · Aktuelle nicht verfügbar" / "Aktuelle Wagenreihung nicht verfügbar"; `CoachSequenceDisclosure`
  asks again once the pause is over (`pausedUntil()`). A 401 (the server refused the app's token) throws `unauthorized`
  (shown the same) without that pause: requests are held back only for `BahnDeGate.refusalPause` (30 s) (#472). No other way to bahn.de:
  the Worker and the phone's hidden browser were refused. `requiresReservation(for:)` (attribute `RP`, also other
  railways via `lookupReference`; shares the `journeyCourse` cache) and `bikeTransport(for:)` (bike attributes, same cache).
- `Transit/BahnDe/Occupancy.swift` – DB's occupancy forecast (#399): the journey details' `auslastungsmeldungen` per stop
  (`JourneyStop.occupancy`, per `TravelClass`; a stop's level is for the train leaving it, level 0 = none) →
  `OccupancyForecast` (highest level from boarding up to the exit). Levels and texts as bahn.de's own `auslastungstexte`:
  1 gering, 2 mittel, 3 hoch, 4/99 außergewöhnlich hoch (`OccupancyLevel`). `occupancy(for: leg)` / `(for: trip, boarding:exit:)`
  share the `journeyCourse` cache (30 min old is fine); `cachedOccupancy(for:)` never asks bahn.de (search results).
  Shown for the class in Settings → Ticket & Reise → Reiseklasse (`AppSettings.travelClass`, default 2nd, synced): `OccupancyButton`
  (icon, tap → words) by the train name in `LegCard` and `TripContent`, `OccupancyDetails` in `LegCard` "Mehr",
  `OccupancyIcon` in `JourneyCard`. DEBUG builds log the raw field per stop (category `occupancy`).
- `Transit/BahnDe/SeatMap.swift` – DB's seat map per ICE coach (#365, `Resources/SeatMaps.json`): coach numbers, type,
  each seat number's box as fractions of the drawing (lower coach numbers on the left on every sheet).
  `CoachSequence.Group.seatMapSheet` per trainset from its UIC numbers (`TrainModel.detectSubtype`) and coach count
  (`SeatMap.sheet`: ICE 1 with 12 or, modernised, 9 middle coaches; ICE 4 with 7, 12 or 13; all BR 403 on the Redesign
  sheet); `CoachSequence.seatMap(for:)` by coach number. Misprints on DB's sheets are fixed in the
  script's `CORRECTIONS` (408 Wagen 24: 76–78 printed as 75–77; 401.LDV Wagen 6: 42 printed as 43).
- `Transit/BahnDe/SeatAvailability.swift` – free seats from bahn.de's seat picker (`gsd/gsd_v3` through our server):
  `BahnDeClient.seatRequest(for:travelClass:)` from the next stop the train leaves (the leg's origin until it has left) to the
  leg's end, long-distance trains only; `seatAvailability(_:)` sends the booking's `data` JSON (planned times in German local
  time, `quellSystem` SIMA, `inventarsystem` RIFF, one person), reads the seats from the page's `ssr_data` (`status` 0
  not to be had, 1 free, 2 the one bahn.de would pick), 409 = `bookedOutAnswer`; a 422 is asked again at Berlin Hbf's other
  level; cached a minute. Its `correlationID` is a hash of the ride (`stableHash`), so the same ride gives the same URL and our server's cache answers it. Debug builds: `-seedSeatMapTrips` trains get made-up free seats (`debugSeatAvailability`).
- `Transit/BahnDe/CoachAdvice.swift`, `StationPlatforms.swift` – where to board (#383). `StationPlatforms.at(eva:)` from
  `Resources/Platforms.json` (`scripts/make-platforms.py`): tracks sharing a platform, per track the OSM platform
  edge (ends, length), stairs/lifts/terminus exit and sector signs in metres along it. `CoachAdvice.plan(for:…)` per
  journey (tight transfers up to 15 min, longer ones to another platform only the stairs, the exit at the end; with a seat reservation on the arriving train the
  coaches to walk to before arriving, `walkBeforeArrival`, when that saves 30 m, else `alreadyThere` („Du sitzt schon im
  richtigen Wagen, …", only when another coach would be wrong), for the exit only at a terminus; where the journey ends at
  a terminus only its exit counts (`toExit`, `Track.ways(out:)`: the front of the train, not the underpasses along the
  platform): from a seat walking there through any class (`otherClass`, „In Wagen 21 (2. Klasse) wechseln"), without
  one, where your class stops 60 m short of it, its nearest coach („… möglichst nah am Ausgang", `nearestOfClass`)
  and from `approachTime` (15 min) before arriving the front in any class (`pickOut`); the connecting
  train's reservation is the target; class from a seat's coach, else the ticket, else Settings → Ticket & Reise → Reiseklasse,
  `TravelClass.number`; a seat saved on the train, `AppModel.savedSeats`, counts like a reservation; said only when some
  coach of the train stands 60 m worse than the best of your class, so also when all of your class fit): the arriving train's Wagenreihung at the transfer
  station (its departure there, from its run) against the connecting train's at the same platform
  (`transfer(arriving:…)`, positions of the other track by shared sector names), else the stairs
  (`exit(sequence:…)`: OSM positions onto bahn.de's by the sector signs, else by the way the train runs, at a terminus it
  goes on from, reversing, away from the buffer stops, Stralsund Hbf); a
  connecting train without a Wagenreihung (S-Bahn, bus) still counts by its platform. Tracks match by section
  ("3a/b" → "3a" → "3", `StationPlatforms.trackKeys`). A train
  ending at a terminus has no Wagenreihung there: laid out from the buffer stops in its order at the stop before
  (`transfer(endingAt:…)`, `exit(endingAt:…)`). `CoachSequence.eva` is the EVA number it was asked for. At most
  two coaches per place and two places (`groups`, stairs at both of Köln Hbf's underpasses): „In Wagen 22–23 oder
  31–32 einsteigen, um … auszusteigen", on the train „In Wagen … wechseln", with a seat „Vor der Ankunft in …". From a
  seat, or on the train without one from the middle coach of the class (`aboard`, `middle(of:)`), only the nearest place.
- `Transit/BahnDe/SavedSeat.swift` – a seat saved without a reservation (#410): by ride (train, first stop, planned
  departure; the feed's trip ID can change), `trainName` as reservations name it ("RE 3307" for a regional line's
  run), `offered(on:)` from 15 min before the departure until the arrival, `saving(_:for:in:)` keeps one per ride
  and drops those 6 h past their arrival. `AppModel.savedSeats` (`savedSeats.json`, this device only).
- `Transit/TzLog/TzLogClient.swift` (#502) – reads our server's Tz log (`BahnDeProxy.baseURL` + `/tz/list`, `/tz/history?tz=`,
  App Attest token like the bahn.de requests): `TzUnit` (Tz, group name "ICE8043"/"ICD4886", vehicle construction types
  → `series` via `BahnDeClient.model`, Taufname, livery, trains of the latest day) and `TzTurnaround` (`turnaround(category:number:day:)`, the trains just before and after a train's trainset, refreshed by the server when a trip is looked at, at most every 30 min per trainset) and `TzRun` (day in Germany,
  train, destination, `changedFromPlan` when bahn.de's `sequenceStatus` is `DIFFERS_FROM_SCHEDULE`).
- `Transit/Vagonweb/` – vagonweb.cz (with permission, #95): planned compositions for the timetable year from the train's
  HTML (`VagonwebComposition.scheduled`, fixtures `vagonweb-ice*.html`), used when bahn.de has none: `AppModel.trainType`
  and "Plan-Wagenreihung" (`CoachSequence.source == .vagonweb`). Cloudflare bot check → hidden `WebPage`
  (`VagonwebBrowser`, `browserLoader`); first-visit gate (`VagonwebClient.isGate`) → `plannedCompositionsRequest`. Cached
  per train and year, logs under `vagonweb`. Turned round at `reversalStations`/`terminusStations` (along
  `FormationRequest.stopsBefore`). "Abweichende Wagenreihung" from `CoachSequence.deviations(fromPlan:)` (bahn.de's
  `sequenceStatus` is set for nearly every train). Country per railway (`VagonwebClient.countries(for:)`, ÖBB first
  for NJ/EN); a composition from a later country only counts when its `train` (from `info_vlak`) is the one asked for
  (#470: ICE 2506, a replacement train without a DB plan, got an SBB train 2506). `NJ`, `EN`, `IR` (`plannedCategories`, `BahnDeClient.plannedOnlyCategories`) are never asked of bahn.de (an
  unknown category's 403 pauses everything). Sections where the composition changes: `Section.covers`,
  `composition(…route:)`, `restricted(to:)`, `startsReversed`; trains running together ("RJX 184") left out. Parser
  reads vagonweb's HTML and a browser's serialized DOM. Coach notes like "runs on ⑥, ⑦ until 13.6. and from 17.10., on 24., 25.12. …"
  are read when the whole note fits (`DayRestriction`), and `VagonwebComposition.operating(on:)` drops the coach on other
  days (a stop before 4:00 counts for the day before); any other wording is no restriction. Those trains' legs get
  only platforms from bahn.de (`BahnDeClient.takesOnlyPlatforms`).
- `Transit/BahnExpert/` – train type fallback (`TrainTypeLookup`, `DB-plan`) when bahn.de and vagonweb have none;
  bahn.de is only asked within `BahnDeClient.formationLookahead` (24 h). Needs `Referer` + non-curl UA (else empty
  206). Platforms bahn.de and Transitous lack (`ExpertPlatforms.swift`, `BahnExpertClient.fillingMissingPlatforms`):
  SBB/ÖBB stations of their EC/RJ(X), Nightjet, Euronight, InterRegio, on legs and trips (step 4 of `LiveRun`),
  cached 30 min; for NJ/EN/IR they replace the feed's (`overwriting`). `TransferDisposition` ("Anschluss wartet
  (nicht)" in `TransferRow`) via `disposition(from:to:)`/`dispositions(in:now:)` (`dispositionStatus`, 15 min ago to
  3 h ahead, notifies once per `notificationID`). `ExpertTimes` (`liveTimes(category:number:day:)`, `ExpertTimesCache`
  2 min) referees bahn.de vs. DB Timetables in `applyingLiveTimes(…referee:)` (closer value wins, tie → Timetables).
- `Transit/BahnExpert/RISJourneysClient.swift` – DB's RIS::Journeys through our server (`/db/apis/ris-journeys/v2/`,
  the server adds the Marketplace key): `BahnExpertClient.call` asks it first for `journey/find` and
  `journey/detailsByJourneyId` (same journey and stop IDs as bahn.expert) and hands the answer over in bahn.expert's
  shape; bahn.expert only answers when it fails (then RIS pauses 2 min). `find` is asked without category (RIS takes it
  strictly) and with `limit=1000` (20 by default), keeps the asked day's runs and puts the category, then trains first.
  `coachSequence/departureSequence` and `connections/connections` stay on bahn.expert.
- `Transit/TrainNumberSearch.swift` (#183) – bahn.expert's `journey/find` lists a number's runs (`TrainNumberQuery`,
  `ranked` by `TrainSearchFilter`/`TrainSearchCountry`), `detailsByJourneyId` their stops; `run(of:)` finds the run on
  a stop's board so the trip comes from Transitous.
- `Transit/TrainChoice.swift` (#225) – `TrainNameQuery` ("ICE 423", "RE 3 (3300)"; `score`; regional only by category
  or full run number), `TrainCandidateFinder` (actor): `numberTrains` (one bahn.expert request), `routeFit`, `ranked`,
  `candidate(for:)`; lines from up to 4 route boards (`routeCandidates`, `departuresForTrainLookup`, `prefetch`,
  failures not cached, `boardExtras`). `catchable`: trains leaving at most 2 min before the traveller is there, plus
  the 2 latest of the previous 30 min at the origin (`TrainRoutePlanner.plan(pickedEarlier:)`). Picked run pinned in
  `TrainRequirement.tripId`.
- `Transit/TrainPositions/TrainPositionClient.swift` – the app's live positions (`CombinedProvider.trainPositions`,
  `AppModel.followTrainPositions()` while a map shows): `RISMapsClient` (our Worker `Cloudflare/positions`, DB RIS::Maps,
  App Attest) first, `BahnJetztClient` when the Worker fails (then left alone 60 s, `Health`) or doesn't have the train;
  `runningTrains()` is the Worker's list, else bahn.jetzt's. `TrainPosition.source` "RIS::Maps"/"bahn.jetzt", `fixTime`
  when the fix was taken (RIS::Maps only).
- `Transit/RISMaps/RISMapsClient.swift` – the Worker's `/journeys` mapped onto `BahnJetztClient.Journey`, so both lists
  share the matching; own `State` (cache 10 s, cooldown after 403/429); no request without an App Attest token.
- `Transit/BahnJetzt/` – bahn.jetzt's `/api/journeys` (fallback; the widgets ask it directly) and the shared matching:
  long-distance by number, regional/S-Bahn by `Line.tripNumber` (`match`, `isPlausible`, `position(of:…in:)`).
  `runningTrains()`: the whole list (other trains, #505).
- `Transit/LiveTrains/` (#505) – `TrackPath` (meters along a polyline, `locate`), `LiveTrainSegment` + `MapArea` and
  `TransitousProvider.liveTrainSegments(in:zoom:from:to:)` (`v1/map/trips`: each train's stretch between two stops with
  track (polyline precision 5) and real-time times; trains only, S-Bahns filed as `METRO` too, night buses named
  "20N" dropped, "RB58 (4761)" split into line and run number). `LiveTrainField`: per trip the bahn.jetzt fix
  (long-distance by name, regional by run number, else line name nearest the timetable), runs on at its speed for
  90 s at most and never past the next stop, else by timetable; S-Bahns (`isSuburban`, too frequent to tell apart)
  never by timetable, only with a fix within 4 km of their timetable spot; own trains left out by name within 3 km;
  unmatched bahn.jetzt trains stay put. `LiveTrainMotion` (own train on its leg's track, waits at its stops; while that track still loads the app's `LiveTrainsLayer` holds the own train back up to 3 s (`trackWait`) so it doesn't appear at its last fix and slide onto the track; without bahn.jetzt speed it works one out
  from the last two different fixes, standing after a minute unmoved), `LiveTrainSmoother`,
  `LiveTrainCoverage` (when to load which area).
- `Transit/Lifts/` – lifts out of order (#486). `FacilityClient.brokenLifts()`: DB FaSta's whole list through `betterbahn2`
  (never a station; cached 5 min). FaSta numbers stations its own way, so `LiftCheck.alerts(at:)` goes by position: within
  60 m of a platform edge in `StationPlatforms`, else 300 m (150 m with platforms) of the station. Tracks from the
  description ("zu Gleis 4/5", "1-3"), else the OSM lift on a platform within 30 m; every track along that platform counts.
  `Journey.liftAlerts(among:)`: start, transfers to another platform (not `sharePlatform`), destination, only ahead and
  with a known track. App (`App/LiftAlerts.swift`): banner on `StationBoardView`, `TransferRow`/`LegCard` in
  `JourneyDetailView`; with Settings → Ticket & Reise → Stufenfrei reisen (`AppSettings.stepFree`, synced) also `JourneyCard`, a
  notification per lift and place (`notifiedIssues`) and the exit reminder's text. DEBUG: `-debugBrokenLifts YES`.
- `Transit/Timetables/` – DB Timetables XML through `betterbahn2` (holds the key; only where App Attest works). Other
  station levels via `/station` `meta`; no requests for trains over 4 h ago (`changesMemory`); without live data no
  `actual` (no "+0"). Boards: `applyingRealtime(to:at:)` after bahn.de/Transitous (nothing changes without `fchg`).
  The Worker asks IRIS first, the API Marketplace only on failure (60/min). `infersOnTime` only within 2 h;
  `JourneyRefresher.droppingInferredOnTime` cleans older saves. `realtime(for:)` gives a leg's ends
  (`JourneyRefresher.refreshEnds`); a run's stops get `liveTrip` (`tripWithRealtime` + `fillMissingPlatforms`) through
  `LiveRun`, legs and trip views alike.

### Logic

- `Transit/LiveRun.swift` – the one way a train run gets its live data, for a saved journey's leg
  (`JourneyRefresher.refresh`, the part between origin and destination as a `Trip` via `run(of:)`/`applying(_:to:)`,
  `syncingEnds`) and the trip views (`AppModel.liveRun`, the whole run) alike, so the journey card and the run opened
  from it agree (before, ICE 279 showed +3/+18 on the card and "0" at every stop of the run). Fixed order: Transitous'
  twin stops, DB Timetables (`liveTrip`, within `knowsChanges`), `CombinedProvider.completing` (whole runs only),
  bahn.de's `journeyCourse` (Zusatzhalte, `applyingLiveTimes(keepingDelays:referee:)`, platforms, sleeping cars; the
  12-h/one-week rules above), bahn.expert platforms, Czech platforms. A `baseline` (the remembered trip,
  `AppModel.liveTrips`; the saved leg, `Leg.savedTrip`) fills what the fresh answers lack (`keepingKnown`: live time,
  platform, Zusatzhalt, night-train mark), matched by station and planned time (`isSameVisit`: another lap takes
  nothing), never overriding fresh data; its inferred "on time" is dropped hours ahead. `progress` paints the screen as
  the sources answer (the timetable after `LoadingDeadline.liveData` if DB is slow, bahn.de before and after the
  referee), each version with the baseline.
- `JourneyReplanner` (`continuations`, `fastestFirst`; `currentTrain`: the train "Reise bearbeiten" starts on, the one ridden or
  the next; `passedViaCount`: vias behind the exit, matched in order along all stops so a round trip's late via stays ahead), `ConnectionCheck` (`ConnectionIssue`, `JourneyRefresher`: `refreshEnds`
  for every result on screen, `refresh` through `LiveRun`), `ExitReminder`, `PlatformChange` (push,
  ignores sectors/bus bays), `TrainRoutePlanner`, `ViaRoutePlanner` (vias without stay keep a through train as one
  leg), `TrainPicker` ("Anderer Zug": `replacing` + `MissedConnection` #226, `reroutes` "Andere Routenführung",
  `journeysIgnoringBoardingRules`, `journeysContinuingFromRestrictedTrains`, both added in `JourneyResultsView`),
  `StationCalls` (hides routes doubling back through origin/destination; not for vias), `TicketFilter`/`BC100Rules`,
  `BoardFilter`, `ManualStop` (`Stopover.manual`, `isManual` survives refreshes unlike `isAdditional`;
  `Trip.inserting(manualStop:boardingAt:)`).

- `Commute/` (#397) – `RegularTrip` (template without live data, ISO weekdays, `questionLead`, `delayThreshold`, `pausedUntil`;
  German days, `questions(from:)`, `journeyID(forDay:)`, `plannedJourney(on:)` keeps the wall-clock time across DST),
  `RegularTripPlanner` (each train from its boarding board at the planned time ±3 min, same run number first, else same name;
  not found → planned times), `CommuteAlerts` (threshold, again +5 min), `CommutePush`/`CommuteWatch` (`/commutes` client).

### Träwelling, Mastodon

- `Traewelling/` – OAuth PKCE (`TraewellingAuth`, `TokenStore`), `TraewellingClient`, `QuickTag`. Finding the train
  asks the nearest stations' boards in parallel and caches autocomplete/departures (retries and
  `checkinAsManualTrip` don't search again, #106); checks in as soon as found, gives up after
  `TraewellingSearchBudget` (15 s, 45 s when the station search took > 3 s), then offers the manual trip (#289).
  Träwelling's board is MOTIS' next 50 departures within 200 m, so it also loads only the leg's kind
  (`travelType`, `boardTravelTypes`/`travelType(for:)`). The same train can be on the board twice at the same time (Austrian and
  German data, #449): `matches` lists every candidate and `segments(for:departures:)` takes the first trip with both stops.
  A candidate has the leg's name or run number (`runNumber(of:)`; "RE 6" alone is a line number, not a run); another
  brand with the same number (ÖBB's RJ 177 = ICE 177) only counts for long-distance trains (#485).
  `replaceWithManualTrip` (creates the trip, deletes, re-checks in).
  `TraewellingCheckinEdit`: `status(id:)`, `updateStatus`, `deleteStatus`, `tags`, `applyTagChanges`/`StatusTagChanges`,
  exit moves, `earlyExit`, `fellowTravellers(of:)` (`trips/{id}/statuses`). `FollowedCheckinPush`
  (`subscribe`/`update`/`unsubscribe`, App Attest). `TraewellingFollowed`: `followedCheckins()` (dashboard back 12 h,
  rides under way or leaving within 20 min, `checkedIn`), `like`/`unlike` (scope `write-likes`, 403 →
  `TraewellingError.likeNotAllowed`), `CombinedProvider.leg(forCheckin:)` (`hafasId` = Transitous trip ID, else the
  origin's board; `nil` for manual trips with a UUID). Token refreshes send no `scope`, so new scopes never break logins.
- `Mastodon/CustomEmoji.swift` (#168) – `CustomEmojiClient` (`/api/v1/custom_emojis` of the user's `mastodonUrl`, else
  zug.network, cached a day), `CustomEmojiText` (completion, ranking, splitting).

### Tickets, sharing, widgets, geometry

- `Tickets/` – `DBOrder` (order JSON → one `DBTicket` per "Leistungsbündel", partner tickets only noted,
  `isReservationOnly`), `DBOrderPage`, `SeatReservation` (matched to a leg by train), `TicketBarcodeReader` (PDFKit +
  Vision; take the Aztec's original bytes from the PDF, Vision's `payloadData` is the internal encoding),
  `WalletPassPayload` + `WalletPassClient`, `UICBarcode` (FCB 3 via a minimal unaligned-PER reader; signer answers 422
  → `WalletPassError.unverifiedBarcode`), `TravelPass` (Zeitkarte, only barcode bytes kept, `passes.json`). No direct
  order API client: bahn.de blocks it outside its page. `KomfortCheckin` (#605): `DBTicket.komfortCheckin` from the
  order's `verbindung.tripUUID` and each section's `checkinStatus` (`idx` = `legIdx`); `Leg.isOpen(at:)` (from
  `kciMoeglichAb` until arrival), `request(for:…)` builds `POST /web/api/ticket/kci` (`mitSitzplatzwechsel` when
  already checked in or not on the reserved seat; `bahncardNumber` only for BahnCard bookings,
  `needsBahnCardForCheckin`), sent by `DBOrderPage.checkinScript`, answer read by `checkinStatus(from:)`.
- `Tickets/PassengerRights.swift` (#311) – `PassengerRights.claim(for:earlierPlans:hasTicket:hasBahnCard100:)`: delay
  at the last train's arrival (a final walk has no live times, #565) against the first booked plan (`previousVersions`), 25 % from 60 min, 50 % from 120; only with a
  ticket, BahnCard 100 or a long-distance train; `requestFields` for DB's form (day, departure and trains of the
  booked plan, `bookedPlan`; after a replan also "Gefahrene Züge").
- `Sharing/` – `JourneyShareLink` (encoding, payload limits, short IDs; the shared copy, `Journey.forSharing`, gets every station's EVA number from `StationNames` (the share page's live times ask IRIS by it) and DB's names (`Station.displayName`, also for the direction)), `ShortShareLinkClient` (long link as
  fallback; `arrivalURL`), `ArrivalShare` (#317: last train from boarding to exit, bahn.de journey ID via
  `BahnDeClient.journeyId(for:)`, EVA numbers), `DBShare` + `DBShareImporter` (DB Navigator/bahn.de shared text).
- `Widgets/` – `WidgetSnapshot` + `WidgetStore` (App Group JSON), `JourneyWidgetState` (phase, next stop and delay,
  transfer, countdown; `changeDates`), `WidgetTimer` (> 12 h reads "2d 3h 49m"), `TrainMapLink` (`betterbahn://map`),
  `WidgetStations` (favourites + recent routes for the board widget's picker), `BoardWidgetLink` (`betterbahn://board`,
  the stations travel in the link as base64url JSON, also the widget entities' IDs), `BoardWidgetRows` (board widget
  rows from a board or from journeys, which are still ahead at a time with a 60 s grace, `changeDates`).
- `Calendar/JourneyCalendarEvent.swift` (#382) – title ("ICE 597 → München", with changes "Köln → München"; "Hbf" dropped only from 100 km straight-line distance, else "Bonn Hbf"),
  times, departure station with coordinate, notes (platforms, each change with transfer minutes, reserved
  seats, link) from a journey's latest data; `CalendarAccessMode`, `CalendarAutoAdd.isDue`. Not in `scripts/searchsim` (needs `Tickets/`).
- `Geometry/` – polyline decode, `RouteGeometryService`, `SegmentHeatmap`.
- `Weather/WeatherForecast.swift` (#385) – `WeatherClient` asks Open-Meteo's `/v1/forecast` (no key, CC BY 4.0) for a
  station's hourly forecast (temperature, rain chance/amount, wind, WMO code → `WeatherCondition`: German name + SF
  Symbol); only the station's position, rounded to 2 decimals, goes out. Kept per place for an hour, so reopening a
  journey asks nothing. `covers`: arrivals still ahead, up to 10 days. `Journey.weatherPoints`: the destination plus
  transfers with more than `weatherTransferWait` (15 min) to the next train, by live times; `weather(for:)` →
  `JourneyWeather`.

### Statistics, support

- `Statistics/TrainStatistics.swift` (#316) – `TrainStatistics` (30 days per stop: delays, cancellations, platform
  moves), `TrainStatisticsClient`, `TrainStatisticsStore` (cache per train and day, kept until the day is over, also in
  `Caches/TrainStatistics.json`; state behind a `Mutex`, so `cachedLookup` answers synchronously and
  `TrainStatisticsModel.showCached` fills a reopened screen in `onAppear`; off with `AppSettings.showTrainStatistics`,
  which also deletes the file; EVA via `BahnDeClient.evaNumber(for:)`, a failed one retried after `retryAfter`). Shown
  from `minimumRuns` (5); launch arg `-debugstats` enables `TrainStatistics.testMode` for that launch only
  (`enableTestModeIfRequested`: from 1 run, plus debug rows). Views in `TrainStatisticsViews.swift`: "Erfahrungswerte"
  (`TrainStatisticsSection` in `LegCard` "Mehr"; in `TripContent` folded into one line, `TrainStatisticsDisclosure`
  with `TrainStatisticsRows.headline`, so the stops don't jump when the figures arrive), tight transfer warning
  (`Journey.tightTransfers`, `TrainStatistics.Stop.transferOutlook`) in `TransferRow` and `JourneyCard`.
- `Statistics/TrainStatisticsRun.swift` – the delays a train really had on one day, for past journeys whose live data is
  gone (`SavedJourney.liveDataLifetime`, after which `AppModel.pastJourneys` shows planned times): `TrainStatistics.Run`
  (the Worker's `run` for a request with a `day`: stops with delays, cancelled/additional, platform),
  `TrainStatisticsClient.runs(for:)` (a day per train, batches of 8, answers in the order asked), `Leg.statisticsRunQuery`
  (only DB trains the statistics know, a leg past `runMinimumAge`, no real time yet, regional ones for 29 days,
  long-distance ones for 360) and `Leg.applying(_:)`/`Journey.applying(_:)` (planned + delay on the leg and its stops,
  lower levels of big stations folded into the main station, cancelled stops/runs marked; a leg with any real time
  is never touched). `AppModel.fillDelaysFromStatistics(only:)` (from `PastTripsView` and an opened past
  `JourneyDetailView`, off with "Zugstatistik anzeigen") asks up to 24 legs in batches 1 s apart, keeps the answer in
  `SavedJourney.statisticsRuns` by `Leg.id` (a leg without a run isn't asked again once a server that knows days said so (`run: null`, `LegStatistics.confirmed`; an answer without the `run` key is an older Worker, `RunError.dayNotSupported`, nothing is remembered), except for the last 3 days, when
  the server may not have the day yet; a failed request is tried again next time), and `pastJourneys` applies them.
- `Support/HTTPClient.swift` – shared HTTP, `TransitError`, `JSONDecoding`; every request sends `identifyingUserAgent`
  (only `BahnDeClient` sends browser agents). `ProductStyle`: `Line.color` = product color, or `Line.lineColorHex`
  (S-/U-Bahn Berlin tables, #206), else `Line.feedColorHex` (Transitous `routeColor` if white text stays readable,
  #291); widgets/Live Activity use the product color. Night trains (`Line.isNightTrain`: `nightRail`, NJ/EN/UEx, night
  operators, `JourneyDetails.hasSleepingCars`, #241) get a bed (`Line.symbolName`, `isNightTrain` in widgets). Filter
  groups (`ProductChips`, board filter): `.highSpeed`, `.longDistance`, `.nightTrain`, `.interregio`; the last two are
  filter-only (`Line.product` stays `.longDistance`, filters compare `Line.filterProduct`); old searches upgraded via
  `Product.upgradingLegacySelection` (`hasProductGroups`).
- `Support/LoadingDeadline.swift` – waits up to 4 s for live data on a journey/run never loaded live, so it doesn't
  jump from timetable to delays (`LiveRun` for runs). `Support/LiveDataCache.swift` – `AppModel.liveJourneys`/`liveTrips`
  (12 h, 50 each) show at once and refresh in the background, as the baseline of `LiveRun` for a trip; `AppModel.prepareLiveData`
  for the first search result.
- `Support/WorkerAuth.swift` – App Attest for own Workers: attests once, hourly `X-BetterBahn-Token`,
  `HTTPClient.sendRaw(_:auth:)` retries once after a 401; only on the real `URLSession.shared` (mocked tests get none).
  A failed attempt waits 5 min before the next one, 30 s when the network failed (`offlineRetryDelay`, #472).

## Tests and conventions

- Kit tests use Swift Testing with HTTP mocked by a `URLProtocol` subclass + `Tests/.../Fixtures/*.json`. Use
  `swift-test.sh` (temp `--scratch-path`): plain `swift test` can fail codesigning on `.build` attributes.
- Content folding in or out uses `.transition(.fold)`, never `.move(edge: .top)` (slides over the text above).
- `DateComparison.swift` (Kit, its tests, `BetterBahn/Shared`, widgets, share): our own `Date` `<=`/`>=`, identical copies.
  The iOS 27.2 SDK calls the system's from 27.2 on, which early 27.2 betas lack (crash at launch); keep them, keep them
  in sync, and check `nm -m <binary> | grep 'DateV2[gl]eoiy'` finds nothing after SDK updates.
- DB-style station names ("Frankfurt (Oder)", "Bernau (bei Berlin)").
- Languages (#479): German is the base language, English follows the device language. Every UI text lives in
  a String Catalog keyed by the German text: `BetterBahn/Localizable.xcstrings` (+ `InfoPlist.xcstrings`),
  `BetterBahnWidgets/…`, `BetterBahnShare/…` and Kit's `Resources/Localizable.xcstrings`. In the app targets
  SwiftUI literals are looked up by themselves; a text typed `String` needs `String(localized: "…")`. Kit
  texts use `String(kit: "Gleis %@", platform)` (`Support/KitLocalization.swift`; manual catalog entries,
  placeholders filled in order). Kit tests and tools always get German (`KitLocalization.isGerman`), so tests
  keep asserting German; dates and numbers in Kit texts use `KitLocalization.locale`. Texts from DB (messages,
  station names) stay as delivered. The app sends `betterbahn-push` its language
  (`KitLocalization.notificationLanguage`, `language` on sign-up/update, columns from `migrations/0003_…`), and
  the Worker writes the notification in it (`shared/apns.mjs`, `TRANSLATIONS`, the same texts as the app catalog,
  checked by a test): iOS translates `loc-key`s only in the device's language, not in one set for the app alone.
  Apps before that get German with `loc-key`s (manual entries in the app catalog). The Live
  Activity's server-written `warning` is translated by `ContentState.localizedWarning`.
- Commit titles: short imperative sentence ("Show …", "Stop …", "Keep …").
