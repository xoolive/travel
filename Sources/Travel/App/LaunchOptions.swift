import AppKit
import Datalink
import Foundation
import SwiftUI

extension ContentView {
    @MainActor private static var launchOptionsApplied = false

    /// Files passed at launch can also arrive as open-document events, which
    /// load them again: waits until the same recording has stayed loaded for 3 s.
    func waitForStableLoad() async {
        var stable = 0
        var last: UUID?
        while stable < 15 {
            try? await Task.sleep(for: .milliseconds(200))
            let current = state.loadProgress == nil ? state.dataset?.id : nil
            stable = current != nil && current == last ? stable + 1 : 0
            last = current
        }
    }

    /// Command-line options, mostly for testing:
    /// recordings, --live, --source redis://host:6379/a,b, --table,
    /// --zoom, --select <icao24 or mmsi>, --speed <factor>,
    /// --backfill <recording> (repeatable: read into the live view, so that it
    /// starts with the history recorded so far).
    func applyLaunchOptions() async {
        let options = CommandLine.arguments
        let backfill = options.indices.dropLast()
            .filter { options[$0] == "--backfill" }
            .map { URL(fileURLWithPath: (options[$0 + 1] as NSString).expandingTildeInPath) }
        let urls = options.dropFirst()
            .map { URL(fileURLWithPath: $0) }
            .filter { RecordingLoader.isSupported($0) || FlightPlan.isPlan($0) || RadioCapture.isCapture($0) }
            .filter { url in !backfill.contains { $0.path == url.path } }
        if !urls.isEmpty, !Self.launchOptionsApplied {
            state.add(urls)
            if urls.contains(where: { RecordingLoader.isSupported($0) && !Voracious.isOutput($0) }) { showSources = false }
        }
        // A reopened window must not replay the launch options.
        guard !Self.launchOptionsApplied else { return }
        Self.launchOptionsApplied = true
        if options.contains("--live"), let first = state.liveSources.first { state.start(first) }
        for (i, option) in options.enumerated() where option == "--source" && i + 1 < options.count {
            if let source = LiveSource(url: options[i + 1]) {
                // Not remembered across launches.
                state.save(source, persist: false)
                state.start(source)
            }
        }
        // --ils ESSA: the localizers of an airport. --ils-reading IDENT DDM
        // [SPREAD] [estimated|invalid] [@UNIX]: what one of them says, at
        // the end of a window of a second (repeatable).
        if let i = options.firstIndex(of: "--ils"), i + 1 < options.count {
            let airport = options[i + 1].uppercased()
            state.shownLocalizers = await Task.detached { Localizer.at(airport) }.value
            for (k, option) in options.enumerated() where option == "--ils-reading" && k + 2 < options.count {
                guard let localizer = state.shownLocalizers.first(where: { $0.ident == options[k + 1].uppercased() }),
                      let ddm = Double(options[k + 2]) else { continue }
                let rest = options.dropFirst(k + 3).prefix { !$0.hasPrefix("--") }
                let spread = rest.first.flatMap(Double.init)
                let time = rest.first { $0.hasPrefix("@") }.flatMap { Double($0.dropFirst()) } ?? 0
                let side: LocalizerReading.Side = abs(ddm) <= 0.015 ? .onCourse : ddm > 0 ? .left : .right
                state.localizerReadings[localizer.id, default: []].append(LocalizerReading(
                    time: time, ddm: ddm, side: rest.contains("invalid") ? .unknown : side, valid: !rest.contains("invalid"),
                    estimated: rest.contains("estimated"), ddmSpread: spread))
                state.localizerReadings[localizer.id]?.sort { $0.time < $1.time }
            }
        }
        // --runway LFBO 32L: as a click on its designator (its localizer).
        if let i = options.firstIndex(of: "--runway"), i + 2 < options.count {
            state.toggleLocalizer(airport: options[i + 1].uppercased(), runway: options[i + 2].uppercased())
        }
        // --start NAME: a saved source started (repeatable).
        for (i, option) in options.enumerated() where option == "--start" && i + 1 < options.count {
            if let source = state.liveSources.first(where: { $0.name == options[i + 1] }) { state.start(source) }
        }
        // --receiver NAME: its card opened once it is on the map.
        if let i = options.firstIndex(of: "--receiver"), i + 1 < options.count {
            let name = options[i + 1]
            Task { @MainActor in
                for _ in 0..<60 {
                    if let mark = state.receiverMarks.first(where: { $0.name == name }) {
                        state.selectedReceiver = mark.id
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        if !backfill.isEmpty { state.backfill(backfill) }
        if options.contains("--table") { state.showsTable = true }
        // --wind [hPa]: the wind layer on, at that level (250 by default).
        if let i = options.firstIndex(of: "--wind") {
            if i + 1 < options.count, let level = Int(options[i + 1]), GFS.levels.contains(where: { $0.hPa == level }) {
                state.windLevel = level
            }
            state.showsWind = true
        }
        // --shading temperature|contrails [hPa]: that shading on.
        if let i = options.firstIndex(of: "--shading"), i + 1 < options.count,
           let shading = AtmosphereShading(rawValue: options[i + 1]) {
            if i + 2 < options.count, let level = Int(options[i + 2]), GFS.levels.contains(where: { $0.hPa == level }) {
                state.windLevel = level
            }
            state.atmosphereShading = shading
        }
        // As File ▸ New Live Source… (⌘N); --edit-source <name>: as its
        // row's edit button.
        // --open-day 2026-12-31 [09:30]: the day's bar, 30 minutes from
        // that time (UTC) loaded.
        if let i = options.firstIndex(of: "--open-day"), i + 1 < options.count {
            state.scanParquetDays()
            for _ in 0 ..< 50 where state.parquetDays == nil { try? await Task.sleep(for: .milliseconds(200)) }
            if let day = state.parquetDays?.first(where: { $0.id == options[i + 1] }) {
                state.open(day)
                if i + 2 < options.count {
                    let parts = options[i + 2].split(separator: ":").compactMap { Double($0) }
                    if parts.count == 2 { state.loadDayWindow(at: day.start + parts[0] * 3600 + parts[1] * 60) }
                }
            }
        }
        // --new-source flightradar24: that kind picked.
        if let i = options.firstIndex(of: "--new-source") {
            try? await Task.sleep(for: .seconds(1))
            let kind = i + 1 < options.count ? LiveSource.Service(rawValue: options[i + 1]) : nil
            state.sourceDraft = kind.map { LiveSource(name: "", address: "", channels: "", service: $0) } ?? LiveSource.template
        }
        if let i = options.firstIndex(of: "--edit-source"), i + 1 < options.count,
           let source = state.liveSources.first(where: { $0.name == options[i + 1] }) {
            try? await Task.sleep(for: .seconds(1))
            state.sourceDraft = source
        }
        // As Go ▸ Go to… (⌘G) with this text: the first match.
        if let i = options.firstIndex(of: "--goto"), i + 1 < options.count,
           let airport = Airports.search(options[i + 1], limit: 1).first {
            try? await Task.sleep(for: .seconds(1))
            state.goTo(airport)
        }
        // --layers navaids,airports: the layers of the map shown.
        if let i = options.firstIndex(of: "--layers"), i + 1 < options.count {
            let layers = Set(options[i + 1].split(separator: ",").map(String.init))
            state.mapLayers = AppState.MapLayers(navaids: layers.contains("navaids"), airports: layers.contains("airports"))
        }
        // --look lat lon km: the camera over that place, the view that wide.
        if let i = options.firstIndex(of: "--look"), i + 3 < options.count,
           let latitude = Double(options[i + 1]), let longitude = Double(options[i + 2]), let km = Double(options[i + 3]) {
            try? await Task.sleep(for: .seconds(1))
            state.look(at: LatLon(latitude: latitude, longitude: longitude), extent: km * 1000)
        }
        // --navaid GAI: that station selected, its card open, the map on it.
        if let i = options.firstIndex(of: "--navaid"), i + 1 < options.count {
            let ident = options[i + 1].uppercased()
            let found = await Task.detached { Navaids.all().first { $0.ident == ident } }.value
            if let found { state.goTo(found) }
        }
        if options.contains("--zoom") {
            while state.dataset == nil { try? await Task.sleep(for: .milliseconds(200)) }
            zoomRequest += 1
        }
        if let i = options.firstIndex(of: "--speed"), i + 1 < options.count, let speed = Double(options[i + 1]) {
            state.speed = speed
        }
        if let i = options.firstIndex(of: "--select"), i + 1 < options.count {
            while state.dataset == nil { try? await Task.sleep(for: .milliseconds(200)) }
            state.selectedID = options[i + 1]
        }
        // --plan FILE: print the route of a flight plan, resolved against the AIRAC data.
        if let i = options.firstIndex(of: "--plan"), i + 1 < options.count {
            let url = URL(fileURLWithPath: (options[i + 1] as NSString).expandingTildeInPath)
            if let plan = FlightPlan.load(url) {
                let started = Date()
                let route = await Task.detached { plan.resolved() }.value
                let points = route.points
                print("\(plan.callsign) \(plan.departure)-\(plan.destination): \(points.count) points in \(Int(Date().timeIntervalSince(started))) s")
                if let sid = route.filedSID { print("SID \(plan.times.sid ?? "") replaces filed \(sid)") }
                if let star = route.filedSTAR { print("STAR \(plan.times.star ?? "") replaces filed \(star)") }
                for (n, replaced) in route.replaced.enumerated() {
                    print("replaced \(n): " + replaced.map(\.name).joined(separator: " "))
                }
                for point in points {
                    print(String(format: "%@\t%.5f\t%.5f%@", point.name, point.position.latitude, point.position.longitude, point.source == .airac ? "" : "\t\(point.source.rawValue)") + (point.resolved ? "" : "\tunresolved"))
                }
            } else {
                print("no flight plan in \(url.path)")
            }
            fflush(stdout)
        }
        // --datalink FILE: decode the Airframes.io rows of FILE (one JSON
        // payload per line) with datalink's library, print the lines.
        if let i = options.firstIndex(of: "--datalink"), i + 1 < options.count {
            let url = URL(fileURLWithPath: (options[i + 1] as NSString).expandingTildeInPath)
            print("datalink \(Datalink.version())")
            for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n") {
                do {
                    let decoded = try Datalink.airframesEvent(event: "message", payloadJson: String(line), sourceName: nil)
                    print(decoded)
                    // The CPDLC / ADS-C rendering, as the sidebar shows it.
                    if let object = try? JSONSerialization.jsonObject(with: Data(decoded.utf8)) as? NSDictionary,
                       let arinc = ((object["airframes"] as? NSDictionary)?["app"] as? NSDictionary)?["arinc622"] as? NSDictionary {
                        let src = ((object["airframes"] as? NSDictionary)?["src"] as? NSDictionary)?["addr_type"] as? String
                        for rendered in DatalinkText.lines(arinc, fromAircraft: src.map { $0 == "aircraft" }) {
                            print("  \(rendered.meta) | \(rendered.text)")
                        }
                    }
                } catch {
                    print("error: \(error)")
                }
            }
            fflush(stdout)
        }
        // --flights: print the user's flights read from Flighty, and the match now.
        if options.contains("--flights") {
            let flights = await Task.detached { Flighty.ownFlights() }.value
            print("\(flights.count) own flights read from Flighty")
            if !options.contains("--time") {
                let now = Date().timeIntervalSince1970
                let around = flights.filter { $0.departure <= now + AppState.upcomingHorizon && $0.arrival >= now - AppState.upcomingHorizon }
                for flight in around.sorted(by: { $0.departure < $1.departure }) {
                    print(flight.number, flight.origin, flight.destination, flight.tail ?? "-",
                          flight.tail.flatMap { state.database.address(ofRegistration: $0) } ?? "-")
                }
            }
            fflush(stdout)
        }
        // --upcoming: fetch the plans of own flights departing in the next
        // 24 hours now, and print what happened.
        if options.contains("--upcoming") {
            let flights = await state.fetchUpcomingPlans(force: true)
            print("\(flights.count) own flights departing in the next 24 hours")
            for flight in flights {
                let departure = Date(timeIntervalSince1970: flight.departure).formatted(.iso8601)
                let status = state.planStatus[flight.id]
                print(flight.number, flight.callsign ?? "-", flight.origin, flight.destination, departure,
                      status.map { "\($0.phase)" } ?? "-", status?.url?.lastPathComponent ?? "")
            }
            fflush(stdout)
        }
        // --interrogators: print how each interrogator code fits the catalogue.
        if options.contains("--interrogators") {
            await waitForStableLoad()
            if let dataset = state.dataset {
                var lines: [String] = []
                for (code, interrogator) in dataset.interrogators.sorted(by: { $0.key < $1.key }) {
                    let period = interrogator.period.map { String(format: "%.3f s", $0) } ?? "-"
                    var line = "\(code)\tperiod \(period)\tlocated \(interrogator.located)\tunexplained \(interrogator.unexplained)"
                    if interrogator.isShared { line += "\tshared code" }
                    for fit in interrogator.fits {
                        line += String(format: "\n\t%@ (%@): %d aircraft, median %.0f km, 90%% %.0f km, period %@, %@",
                                       fit.site.name, fit.site.basis, fit.aircraft, fit.medianDistance / 1000, fit.farDistance / 1000,
                                       fit.period.map { String(format: "%.3f s", $0) } ?? "-", fit.consistent ? "consistent" : "weak")
                    }
                    lines.append(line)
                }
                print(lines.joined(separator: "\n"))
                fflush(stdout)
            }
        }
        // --vor-live IDENT: receive that VOR (the one nearest the Mac) on the
        // first SDR plugged in, as its card's antenna menu does.
        if let i = options.firstIndex(of: "--vor-live"), i + 1 < options.count {
            let ident = options[i + 1].uppercased()
            let navaids = await Task.detached { Navaids.all() }.value
            let here = state.myPosition
            let candidates = navaids.filter { $0.ident == ident && $0.kind.hasVOR }
            let navaid = candidates.min { a, b in
                guard let here else { return false }
                return Geo.distance(a.position, here) < Geo.distance(b.position, here)
            }
            if let navaid, let sdr = state.sdrSources.first(where: \.plugged) {
                state.receiveVor(navaid, on: sdr.source.id)
            } else {
                print("--vor-live: no VOR \(ident) or no SDR plugged in")
            }
        }
        // --datalink-live acars|vdl2|both|uplink: receive on an SDR
        // plugged in, as its row's Receive menu does.
        if let i = options.firstIndex(of: "--datalink-live"), i + 1 < options.count {
            let task: SdrDatalinkReception.Task? = switch options[i + 1].lowercased() {
            case "acars": .acars
            case "vdl2": .vdl2
            case "both": .both
            case "uplink": .uplink
            default: nil
            }
            // The first SDR plugged in that offers it.
            if let task, let sdr = state.sdrSources.first(where: { sdr in
                sdr.plugged && state.driver(of: sdr.source).map(SdrDatalinkReception.Task.offered)?.contains(task) == true
            }) {
                state.receiveDatalink(task, on: sdr.source.id)
            } else {
                print("--datalink-live: acars, vdl2, both or uplink, and an SDR plugged in")
            }
        }
        // --vor-receive FILE MHz[,MHz…]: decode VORs from a recording through
        // the linked voracious receiver, printing the radials.
        if let i = options.firstIndex(of: "--vor-receive"), i + 2 < options.count {
            let frequencies = options[i + 2].split(separator: ",").compactMap { Double($0) }
            await VorReception.printRadials(of: (options[i + 1] as NSString).expandingTildeInPath, frequencies: frequencies)
        }
        // --navaids [IDENT,…]: print the navaids read (all counts, or these).
        if let i = options.firstIndex(of: "--navaids") {
            let started = Date()
            let navaids = await Task.detached { Navaids.all() }.value
            print("\(navaids.count) navaids in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            var counts: [String: Int] = [:]
            for navaid in navaids { counts["\(navaid.kind.rawValue) \(navaid.status)", default: 0] += 1 }
            for (key, count) in counts.sorted(by: { $0.key < $1.key }) { print("  \(count)\t\(key)") }
            let idents = i + 1 < options.count && !options[i + 1].hasPrefix("--") ? options[i + 1].split(separator: ",").map(String.init) : []
            for navaid in navaids where idents == ["*"] || idents.contains(navaid.ident) || idents.contains(navaid.airacIdent ?? "-") {
                print(navaid.ident, navaid.name, navaid.kind.rawValue, navaid.frequency.map { String(format: "%.2f", $0) } ?? "-",
                      navaid.channel ?? "-", navaid.range.map { "\(Int($0)) NM" } ?? "-", navaid.declination.map { "\($0)°" } ?? "-",
                      String(format: "%.4f %.4f", navaid.position.latitude, navaid.position.longitude),
                      "\(navaid.status)", navaid.airacIdent ?? "", navaid.sources.joined(separator: ", "))
            }
            fflush(stdout)
        }
        // --navaid-symbols FILE: draw every navaid symbol into a PNG sheet.
        if let i = options.firstIndex(of: "--navaid-symbols"), i + 1 < options.count {
            let base = Navaid(id: "x", ident: "ABC", name: "", kind: .vor, position: LatLon(latitude: 0, longitude: 0), frequency: 114.85)
            var variants: [Navaid] = []
            for kind in [Navaid.Kind.vor, .vorDME, .vortac, .dme, .tacan] {
                for status in [Navaid.Status.current, .vorWithdrawn(lastSeen: "1910"), .withdrawn(lastSeen: "1910")] {
                    var navaid = base
                    navaid.kind = kind
                    navaid.status = status
                    variants.append(navaid)
                }
            }
            let images = variants.map { NavaidSymbol.image(for: $0, label: true, selected: false) }
            let width = 3 * 140.0, height = 5 * 34.0
            let sheet = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
                NSColor(calibratedWhite: 0.15, alpha: 1).setFill()
                NSRect(x: 0, y: 0, width: width, height: height).fill()
                for (k, image) in images.enumerated() {
                    image.draw(at: NSPoint(x: Double(k % 3) * 140 + 10, y: Double(k / 3) * 34 + 6), from: .zero, operation: .sourceOver, fraction: 1)
                }
                return true
            }
            if let tiff = sheet.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: options[i + 1]))
            }
        }
        // --declination LAT,LON,YEAR: the WMM declination there and then.
        if let i = options.firstIndex(of: "--declination"), i + 1 < options.count {
            let v = options[i + 1].split(separator: ",").compactMap { Double($0) }
            if v.count == 3 {
                let time = (v[2] - 1970) * 365.25 * 86400
                print(String(format: "declination %.3f", Magnetic.declination(at: LatLon(latitude: v[0], longitude: v[1]), time: time)))
                fflush(stdout)
            }
        }
        // --history: print the History section, with what cannot be read.
        if options.contains("--history") {
            let years = await Task.detached { History.scan(flights: Flighty.ownFlights(manual: true)) }.value
            var problems: [String: Int] = [:]
            for year in years {
                print("\(year.year): \(year.entries.count)")
                for entry in year.entries {
                    let kinds = entry.files.map { $0.kind.rawValue + ($0.isReadable ? "" : "!") }
                    print("  \(Date(timeIntervalSince1970: entry.date).formatted(Date.FormatStyle(timeZone: entry.calendar.timeZone).year().month(.twoDigits).day(.twoDigits))) \(entry.displayTitle) "
                        + "\(entry.origin ?? "")-\(entry.destination ?? "") \(entry.fromFlighty ? "" : "[folder] ")"
                        + kinds.joined(separator: " "))
                    for file in entry.problems { problems[file.problem ?? "", default: 0] += 1 }
                }
            }
            print("unreadable files:")
            for (problem, count) in problems.sorted(by: { $0.value > $1.value }) { print("  \(count)\t\(problem)") }
            fflush(stdout)
        }
        // --trip "yyyyMMdd NUMBER": open that trip of the History section.
        if let i = options.firstIndex(of: "--trip"), i + 1 < options.count {
            let words = options[i + 1].split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            let years = await Task.detached { History.scan(flights: Flighty.ownFlights(manual: true)) }.value
            let entry = years.flatMap(\.entries).first { entry in
                let parts = entry.calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: entry.date))
                let date = String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
                return words.first == date && (words.count < 2 || entry.displayTitle == words[1] || entry.title == words[1])
            }
            if let entry {
                state.open(entry)
            } else {
                print("no trip \(options[i + 1]) in History")
            }
        }
        // --history-map QUERY: the trips the History filter finds, on the map
        // ("": all of them, around the Mac).
        if let i = options.firstIndex(of: "--history-map"), i + 1 < options.count {
            let years = await Task.detached { History.scan(flights: Flighty.ownFlights(manual: true)) }.value
            let query = options[i + 1]
            let count = History.filter(years, query).reduce(0) { $0 + $1.entries.count }
            print("history map: \(count) trips")
            fflush(stdout)
            state.showHistoryMap(years, query: query, aroundHere: query.trimmingCharacters(in: .whitespaces).isEmpty)
            await state.waitForHistoryMap()
            print("history map: \(state.historyMapStatus ?? "")")
            fflush(stdout)
            // --history-airport CODE: its statistics card.
            if let k = options.firstIndex(of: "--history-airport"), k + 1 < options.count {
                let code = AirportStats.key(options[k + 1])
                if state.selectedHistoryAirport != code { state.selectHistoryAirport(code) }
            }
        }
        // --time HH:MM[:SS]: pause at that UTC time on the recording's first day.
        if let i = options.firstIndex(of: "--time"), i + 1 < options.count {
            let parts = options[i + 1].split(separator: ":").compactMap { Double($0) }
            if parts.count >= 2 {
                await waitForStableLoad()
                let day = (state.rangeStart / 86400).rounded(.down) * 86400
                state.isPlaying = false
                var t = day + parts[0] * 3600 + parts[1] * 60 + (parts.count > 2 ? parts[2] : 0)
                // Before the start: the next day (a recording across midnight).
                if t < state.rangeStart { t += 86400 }
                state.seek(to: t)
            }
        }
        // --radar NAME: open the card of the first radar whose site name contains NAME.
        if let i = options.firstIndex(of: "--radar"), i + 1 < options.count {
            await waitForStableLoad()
            try? await Task.sleep(for: .seconds(1))
            let name = options[i + 1].lowercased()
            state.selectedRadar = state.radarMarks.first { $0.name.lowercased().contains(name) }?.id
        }
    }
}
