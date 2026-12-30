//
//  KnowledgeStore.swift
//  Edison Parent
//
//  Owns the knowledge pack: loads the copy bundled with the app, and can
//  replace it with a newer one fetched from a URL.
//
//  The app ships with a working pack so it answers on first launch, offline,
//  with no server to stand up. Refresh is optional and additive: host
//  knowledge-pack.json anywhere static (GitHub Pages, S3, the district's own
//  web space) and set `refreshURL`.
//

import Foundation

@MainActor
final class KnowledgeStore: ObservableObject {

    @Published private(set) var pack: KnowledgePack?
    @Published private(set) var rules: Rules?
    @Published private(set) var loadError: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshNote: String?

    /// Where to look for a newer pack. Leave nil to ship bundle-only.
    /// Example: URL(string: "https://example.org/edison/knowledge-pack.json")
    var refreshURL: URL? {
        guard let s = UserDefaults.standard.string(forKey: "refreshURL"), !s.isEmpty else { return nil }
        return URL(string: s)
    }

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("knowledge-pack.json")
    }

    /// Closings read from the live feed, merged over whatever the pack shipped
    /// with. Kept on the phone: the evening a closing is posted there is a
    /// signal; at 6:45 the next morning there may not be, and forgetting it
    /// then would mean answering "open" about a day the app had already said
    /// was closed.
    @Published private(set) var liveAlerts: [ClosingAlert] = []
    /// The last time every feed was read. Survives a restart, like the closings.
    @Published private(set) var lastAlertCheck: Date?

    enum AlertCheck { case idle, ok, partial, failed }
    @Published private(set) var alertCheck = AlertCheck.idle

    private var checksSent = 0, checkSettled = 0
    private var feedTaken: [String: Int] = [:]

    /// The last thing checkAlerts handed back about each day, for the school
    /// picked at the time, since the app started. Only the last: "one hour
    /// late" that became three hours and then one again is news both times.
    private var reported: [String: String] = [:]

    /// Who works at the saved schools, read from each school's own published
    /// directory. Not in the file on disk - see StaffDirectory for why.
    @Published private(set) var liveStaff: [StaffMember] = []

    /// The pack the engine actually answers from: the bundled one with live
    /// alerts folded in, so a snow closing beats the published calendar, and
    /// the staff list folded in the same way.
    var effectivePack: KnowledgePack? {
        guard var p = pack else { return nil }
        p.alerts = AlertParser.merge(packAlerts + liveAlerts)
        p.staff = (p.staff ?? []) + liveStaff
        p.announcements = (p.announcements ?? []) + liveNews
        return p
    }

    /// The closings that came with the information file, until the feed they
    /// were read from has been read again since. After that the feed is the one
    /// to believe: a closing the district has corrected would come back
    /// otherwise.
    private var packAlerts: [ClosingAlert] {
        guard let pack, let all = pack.alerts, !all.isEmpty else { return [] }
        let mine = UserDefaults.standard.string(forKey: "defaultSchoolId") ?? ""
        let newer = lastAlertCheck.map { $0 > pack.generatedDate ?? .distantPast } ?? false
        return all.filter { a in
            let sid = a.schoolId ?? ""
            return feedTaken[closingsKey + "|" + sid] == nil && !(newer && (sid.isEmpty || sid == mine))
        }
    }

    /// The rest of the announcement feed: everything that was not a closing.
    /// Comes out of the same fetch the alerts do - see checkAlerts.
    @Published private(set) var liveNews: [Announcement] = []

    /// Loads the staff list for each saved school.
    ///
    /// Whatever is already on the phone is adopted first, so a question asked
    /// a second after opening the app is answered from the roster rather than
    /// told to wait. Only then does it go to the network, and only for a
    /// school whose copy is missing or more than a week old.
    ///
    /// Nothing depends on this: a staff question that arrives before the first
    /// load finishes says so plainly, and the one after it works. The
    /// calendar, the hours and the closings never touch this path.
    @MainActor
    func refreshStaff() async {
        guard let p = pack else { return }
        if p.handMade == true { forgetStaff(); return }       // no directory to read
        // The district's own number is not on the pack's district record -
        // Swift never decoded that field - but the picker saves it, which is
        // the only place it is needed: a district built in the app, whose
        // schools have no org ids of their own.
        let districtOrgId = chosenDistrictOrgId
        let saved = UserDefaults.standard.string(forKey: "defaultSchoolId") ?? ""
        let schools = saved.isEmpty ? [] : p.schools.filter { $0.id == saved }
        staffAsked += 1
        let mine = staffAsked
        guard !schools.isEmpty || districtOrgId != 0 else { liveStaff = []; return }

        // Whatever is on the phone for this school, and nothing left over from
        // the one before it.
        let onPhone = StaffDirectory.cached(for: schools)
        if !onPhone.isEmpty || staffSchool != saved { liveStaff = onPhone }
        staffSchool = saved

        let rows = await readStaff(schools, districtOrgId)
        // Not over the list of a school picked since.
        if !rows.isEmpty, mine == staffAsked { liveStaff = rows }
    }

    /// Another district's teachers. A list still on its way is theirs as well.
    private func forgetStaff() {
        staffAsked += 1
        staffSchool = nil
        liveStaff = []
    }

    private var staffAsked = 0
    private var staffSchool: String?

    /// For when a school is picked in Settings: its staff list and its own
    /// closings are read now, not the next time the app starts.
    @discardableResult
    func schoolChanged() async -> [ClosingAlert] {
        async let staff: Void = refreshStaff()
        let new = await checkAlerts()
        await staff
        return new
    }

    var engine: AnswerEngine? {
        guard let p = effectivePack, let rules else { return nil }
        return AnswerEngine(pack: p, rules: rules, others: carried, places: DistrictDirectory.places)
    }

    /// The districts the app has in full besides the one in use. A question
    /// that names one of their schools is answered from their calendar. The
    /// district the app came with is among them only for one that knows it as
    /// a neighbour.
    private var carried: [KnowledgePack] {
        HandPacks.all + (pack?.neighbours?.isEmpty == false ? [bundled].compactMap { $0 } : [])
    }
    private lazy var bundled = loadBundledPack()

    /// Alerts that still matter: today or later. Dates are ISO yyyy-MM-dd, so
    /// a string comparison is a date comparison.
    var activeAlerts: [ClosingAlert] {
        let today = districtToday
        let mine = UserDefaults.standard.string(forKey: "defaultSchoolId") ?? ""
        var read = Set<String>()
        return (effectivePack?.alerts ?? [])
            .filter { $0.date >= today && $0.isNews }
            .filter { ($0.schoolId ?? "").isEmpty || $0.schoolId == mine }
            .sorted { $0.date < $1.date }
            // A post with no day in it is held against two days. Show it once.
            .filter { $0.kind != "check" || read.insert($0.text).inserted }
    }

    // MARK: - Closings kept on the phone

    private struct SavedClosings: Codable {
        var at: Date?
        var alerts: [ClosingAlert]
    }

    /// Per district: one district's snow day says nothing about another's.
    /// Goes by the calendar in use, which is the built-in one when a chosen
    /// district's file cannot be read.
    private var closingsKey: String { "closings-\(packWasBuiltInApp || pack?.handMade == true ? chosenDistrictOrgId : 0)" }

    func loadClosings() {
        let saved = UserDefaults.standard.data(forKey: closingsKey)
            .flatMap { try? JSONDecoder().decode(SavedClosings.self, from: $0) }
        liveAlerts = saved?.alerts ?? []
        lastAlertCheck = saved?.at
        alertCheck = .idle
    }

    private func saveClosings() {
        let today = districtToday
        let saved = SavedClosings(at: lastAlertCheck, alerts: liveAlerts.filter { $0.date >= today })
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: closingsKey)
        }
    }

    /// Where the district is. "Today" is its today, not New York's.
    var districtZone: TimeZone {
        pack.flatMap { TimeZone(identifier: $0.district.timeZone) } ?? TimeZone(identifier: "America/New_York")!
    }

    /// yyyy-MM-dd, where the district is.
    var districtToday: String { AnswerEngine.iso(now(), in: districtZone) }

    /// "Today" and "Tomorrow" are worked out when a screen is drawn. Coming back
    /// the next morning has to draw it again.
    @Published private(set) var dayLooked = Date()
    func noteTheDay() { dayLooked = now() }

    // The clock and the network, so a test can hold a reply back and let a
    // later one overtake it.
    var now: () -> Date = { Date() }
    var fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    var readDistrict: (DistrictBuilder.Info, Rules?, @escaping (String) -> Void) async throws -> KnowledgePack = {
        try await DistrictBuilder.build(info: $0, rules: $1, onStep: $2)
    }

    var readStaff: ([School], Int) async -> [StaffMember] = { schools, districtOrgId in
        guard schools.contains(where: { $0.orgId != 0 }) else {
            return await StaffDirectory.loadDistrictWide(orgId: districtOrgId)
        }
        var rows: [StaffMember] = []
        for s in schools { rows += await StaffDirectory.load(school: s) }
        return rows
    }
    func adopt(_ pack: KnowledgePack, rules: Rules) { self.pack = pack; self.rules = rules }

    // MARK: - Loading

    func load() {
        defer { loadClosings() }
        let decoder = JSONDecoder()

        // Rules only ever come from the bundle - they pair with this build's
        // engine code, so a downloaded pack must not be able to change them.
        do {
            guard let url = Bundle.main.url(forResource: "intents", withExtension: "json") else {
                loadError = "intents.json is missing from the app bundle."
                return
            }
            rules = try decoder.decode(Rules.self, from: Data(contentsOf: url))
        } catch {
            loadError = "Could not read intents.json: \(error.localizedDescription)"
            return
        }

        // One typed in by hand came with the app, and an update to the app
        // brings the newer copy.
        if let hand = HandPacks.pack(chosenDistrictOrgId) {
            pack = hand
            return
        }

        // A district the parent chose beats everything else, including the
        // one the app shipped with. It was chosen on purpose.
        if chosenDistrictOrgId != 0,
           let saved = try? Data(contentsOf: districtCacheURL),
           var p = try? decoder.decode(KnowledgePack.self, from: saved),
           (p.district.orgId ?? chosenDistrictOrgId) == chosenDistrictOrgId {
            // Saved with what each date meant to the version that saved it.
            // Read the titles again, or a rule fixed in an update would never
            // reach the calendar already on this phone.
            p.calendar = DistrictBuilder.read(again: p.calendar, rules)
            pack = p
            return
        }

        // Prefer a downloaded pack, but only if it parses and is newer.
        if let cached = try? Data(contentsOf: cacheURL),
           let p = try? decoder.decode(KnowledgePack.self, from: cached),
           let bundled = loadBundledPack() {
            pack = (p.generatedDate ?? .distantPast) >= (bundled.generatedDate ?? .distantPast) ? p : bundled
            return
        }

        if let bundled = loadBundledPack() {
            pack = bundled
        } else {
            loadError = "knowledge-pack.json is missing from the app bundle."
        }
    }

    private func loadBundledPack() -> KnowledgePack? {
        guard let url = Bundle.main.url(forResource: "knowledge-pack", withExtension: "json") else { return nil }
        do {
            return try JSONDecoder().decode(KnowledgePack.self, from: Data(contentsOf: url))
        } catch {
            loadError = "Could not read the bundled knowledge pack: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - Choosing a district

    /// Only ever one district's calendar is kept. A parent has one set of
    /// children at one set of schools, and keeping every district they ever
    /// looked at would be a few megabytes of somebody else's calendar.
    private var districtCacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("district-pack.json")
    }

    var chosenDistrictOrgId: Int {
        UserDefaults.standard.integer(forKey: "districtOrgId")
    }

    var chosenDistrictName: String {
        UserDefaults.standard.string(forKey: "districtName") ?? ""
    }

    /// True when this pack was read off the district's own calendar rather
    /// than prepared on a desktop, so the screens that show bell times and
    /// office numbers can say they are not available instead of showing
    /// nothing and looking broken.
    var packWasBuiltInApp: Bool { pack?.builtInApp == true }

    @Published private(set) var buildStep: String?
    @Published private(set) var isBuildingDistrict = false

    /// Reads a district's published calendar and answers from it from now on.
    ///
    /// Reading one takes a few seconds, and they may pick another before it is
    /// done. Only the last one they picked is saved.
    @discardableResult
    func useDistrict(_ ref: DistrictRef) async -> String? {
        if let hand = HandPacks.pack(ref.o) { use(hand); return nil }
        districtAsked += 1
        let mine = districtAsked
        isBuildingDistrict = true
        buildStep = "Starting"
        defer { if mine == districtAsked { isBuildingDistrict = false; buildStep = nil } }

        let info = DistrictBuilder.Info(orgId: ref.o,
                                        name: ref.name,
                                        shortName: "",
                                        url: ref.siteURL,
                                        timeZone: "")
        do {
            var built = try await readDistrict(info, rules) { [weak self] step in
                Task { @MainActor in if self?.districtAsked == mine { self?.buildStep = step } }
            }
            guard mine == districtAsked else { return nil }
            // The same one again: what the copy here knows still counts.
            if chosenDistrictOrgId == ref.o, packWasBuiltInApp {
                built = DistrictBuilder.renew(pack, with: built, today: districtToday, rules: rules)
            }

            // Written before it is adopted, so a crash here cannot leave the
            // app pointing at a district whose calendar it never saved.
            let data = try JSONEncoder().encode(built)
            try data.write(to: districtCacheURL, options: .atomic)

            let sameDistrict = chosenDistrictOrgId == ref.o
            UserDefaults.standard.set(ref.o, forKey: "districtOrgId")
            UserDefaults.standard.set(ref.name, forKey: "districtName")
            // The old district's school is meaningless here. Picking the same
            // district again keeps the school.
            if !built.schools.contains(where: { $0.id == UserDefaults.standard.string(forKey: "defaultSchoolId") })
                || !sameDistrict {
                UserDefaults.standard.removeObject(forKey: "defaultSchoolId")
            }

            if !sameDistrict {              // the last district's, and its teachers
                liveNews = []
                forgetStaff()
            }
            pack = built
            loadClosings()
            loadError = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A district typed in by hand: nothing to read, and nothing to wait for.
    private func use(_ hand: KnowledgePack) {
        districtAsked += 1                    // one still being read is not wanted now
        isBuildingDistrict = false
        buildStep = nil
        if chosenDistrictOrgId != hand.district.orgId {
            UserDefaults.standard.removeObject(forKey: "defaultSchoolId")
        }
        UserDefaults.standard.set(hand.district.orgId ?? 0, forKey: "districtOrgId")
        UserDefaults.standard.set(hand.district.name, forKey: "districtName")
        try? FileManager.default.removeItem(at: districtCacheURL)
        liveNews = []
        forgetStaff()
        pack = hand
        loadClosings()
        loadError = nil
    }

    private var districtAsked = 0
    private var districtTried: (orgId: Int, at: Date)?

    /// Read again after a week, since days off do change, and said to be old
    /// after a month.
    nonisolated static let districtMaxAgeDays = 7.0
    nonisolated static let districtOldDays = 30.0

    /// When this copy was read, if it is old enough to be worth saying.
    var oldDistrictCopy: Date? {
        guard packWasBuiltInApp, let read = pack?.generatedDate,
              now().timeIntervalSince(read) > Self.districtOldDays * 86_400 else { return nil }
        return read
    }

    /// Reads the chosen district again once the copy on this phone is a month
    /// old, without making anybody wait. When that cannot be done the old one
    /// stays, and the home screen says how old it is: an old calendar is right
    /// about nearly every day.
    ///
    /// The same for a copy an older version of the app made, or one that is
    /// missing a school's calendar.
    ///
    /// Returns closings nobody has been told of yet, as checkAlerts does.
    @discardableResult
    func refreshDistrictIfOld() async -> [ClosingAlert] {
        // Typed in by hand: there is nothing to read again.
        if HandPacks.pack(chosenDistrictOrgId) != nil { return [] }
        // Not at every look at the app: a calendar that will not answer is
        // asked again an hour later.
        if let tried = districtTried, tried.orgId == chosenDistrictOrgId, now().timeIntervalSince(tried.at) < 3600 { return [] }
        let orgId = chosenDistrictOrgId, asked = districtAsked
        let worn = (pack?.generatedDate).map { now().timeIntervalSince($0) > Self.districtMaxAgeDays * 86_400 } == true || !packWasBuiltInApp || pack?.reader != DistrictBuilder.reader
            || pack?.unread?.isEmpty == false || pack?.retry == true
        guard orgId != 0, !isBuildingDistrict, worn,
              let ref = DistrictDirectory.all.first(where: { $0.o == orgId }) else { return [] }
        districtTried = (orgId, now())
        let info = DistrictBuilder.Info(orgId: ref.o, name: ref.name, shortName: "",
                                        url: ref.siteURL, timeZone: "")
        guard var built = try? await readDistrict(info, rules, { _ in }) else { return [] }
        // Half a reply is not a newer copy, and they may have moved on. Only
        // one district is kept, so saving this one would throw away the new
        // one's.
        guard !built.calendar.isEmpty || pack?.calendar.isEmpty != false,
              chosenDistrictOrgId == orgId, asked == districtAsked, !isBuildingDistrict else { return [] }
        if packWasBuiltInApp { built = DistrictBuilder.renew(pack, with: built, today: districtToday, rules: rules) }
        guard let data = try? JSONEncoder().encode(built) else { return [] }
        try? data.write(to: districtCacheURL, options: .atomic)
        let was = closingsKey
        pack = built
        // The copy here could not be read, and the app's own district stood in
        // for it. Its closings are not this district's.
        guard closingsKey != was else { return [] }
        liveNews = []
        loadClosings()
        return await checkAlerts()
    }

    /// Back to the district the app shipped with.
    func clearDistrict() {
        districtAsked += 1
        isBuildingDistrict = false
        buildStep = nil
        UserDefaults.standard.removeObject(forKey: "districtOrgId")
        UserDefaults.standard.removeObject(forKey: "districtName")
        UserDefaults.standard.removeObject(forKey: "defaultSchoolId")
        try? FileManager.default.removeItem(at: districtCacheURL)
        liveNews = []
        forgetStaff()
        load()
    }

    // MARK: - Refresh

    func refresh() async {
        guard let url = refreshURL else {
            lastRefreshNote = "No refresh URL is set, so the app is using the pack it shipped with."
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: req)

            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                lastRefreshNote = "Update failed (HTTP \(http.statusCode)). Still using the previous pack."
                return
            }

            // Parse before replacing: a truncated or wrong-shaped download
            // must never leave the app with no data.
            let fresh = try JSONDecoder().decode(KnowledgePack.self, from: data)
            guard fresh.schemaVersion == 1 else {
                lastRefreshNote = "That pack is schema v\(fresh.schemaVersion); this app reads v1. Update the app."
                return
            }
            guard !fresh.schools.isEmpty, !fresh.calendar.isEmpty else {
                lastRefreshNote = "The downloaded pack looked empty, so it was ignored."
                return
            }

            guard chosenDistrictOrgId == 0, (fresh.generatedDate ?? .distantPast) >= (pack?.generatedDate ?? .distantPast) else {
                lastRefreshNote = "The app already has newer information, so nothing changed."
                return
            }

            try data.write(to: cacheURL, options: .atomic)
            pack = fresh
            lastRefreshNote = "Updated. Pack built \(fresh.generatedAt)."
        } catch {
            lastRefreshNote = "Update failed: \(error.localizedDescription). Still using the previous pack."
        }
    }

    // MARK: - Closing alerts

    /// Reads the district's public live feed and merges any closings found.
    /// Cheap: one request, ~40 KB, no auth. Safe to call on every launch, on
    /// pull-to-refresh and from a background task.
    ///
    /// Returns the alerts not yet returned since the app started, so the caller
    /// can decide whether to notify. ClosingNotifier remembers across launches
    /// which ones it has already said.
    @discardableResult
    func checkAlerts() async -> [ClosingAlert] {
        guard let rules, let pack else { return [] }
        let parser = AlertParser(rules: rules, timeZone: pack.district.timeZone, of: pack)

        // The district feed always; the saved school's own feed too, because a
        // single-building closure only ever appears there. Two small requests.
        var sources: [(url: URL, schoolId: String)] = []
        if let s = pack.alertFeedUrl, let u = URL(string: s) {
            sources.append((u, ""))
        }
        if let id = UserDefaults.standard.string(forKey: "defaultSchoolId"), !id.isEmpty,
           let s = pack.schoolFeedUrls?[id], let u = URL(string: s) {
            sources.append((u, id))
        }
        guard !sources.isEmpty else { return [] }

        // Two checks can be on their way at once: one from opening the app,
        // one from coming back to it. Each takes a number as it sets out, and
        // a feed that comes in after a later reading of the same feed is
        // thrown away. Feed by feed: a later check that could not reach the
        // district has not replaced what an earlier one was told.
        checksSent += 1
        let mine = checksSent, district = closingsKey

        var read: [(schoolId: String, data: Data?)] = []
        for source in sources {
            var req = URLRequest(url: source.url)
            req.timeoutInterval = 20
            req.cachePolicy = .reloadIgnoringLocalCacheData
            // One feed failing is not fatal: the other may still carry the
            // closing, and the calendar still answers everything else.
            var data: Data?
            if let got = try? await fetch(req),
               (200..<300).contains((got.1 as? HTTPURLResponse)?.statusCode ?? 200),
               AlertParser.posts(inFeed: got.0) != nil { data = got.0 }
            read.append((source.schoolId, data))
        }
        guard district == closingsKey else { return [] }   // the district changed meanwhile
        // How the checking is going is for the latest check to say.
        let anyMissed = read.contains { $0.data == nil }, anyRead = read.contains { $0.data != nil }
        if mine >= checkSettled {
            checkSettled = mine
            alertCheck = !anyRead ? .failed : anyMissed ? .partial : .ok
            if !anyMissed { lastAlertCheck = now() }
        }
        guard anyRead else { return [] }

        // Put together only now, over what the screen shows now. What it
        // showed when this check set out may be a closing short.
        let saved = liveAlerts, before = liveNews
        let known = saved + packAlerts.filter { a in !saved.contains { $0.id == a.id } }
        func from(_ schoolId: String) -> [ClosingAlert] { known.filter { ($0.schoolId ?? "") == schoolId } }

        // A school picked since this check set out has been read by a later
        // one, and this one has nothing to say about it.
        let picked = UserDefaults.standard.string(forKey: "defaultSchoolId") ?? ""
        let unasked = !picked.isEmpty && !read.contains { $0.schoolId == picked }
        // Another school's closing stands until that school's feed is read
        // again: with two children, they may come back to it in a minute.
        var fresh = saved.filter { a in !(a.schoolId ?? "").isEmpty && !read.contains { $0.schoolId == a.schoolId } }
        var freshNews = unasked ? before.filter { $0.schoolId == picked } : []
        for (schoolId, data) in read {
            // One that cannot be reached, or has been read since, keeps what
            // it gave last time.
            let feed = district + "|" + schoolId
            guard let data, mine >= feedTaken[feed] ?? 0 else {
                fresh += from(schoolId)
                freshNews += before.filter { $0.schoolId == schoolId }
                continue
            }
            feedTaken[feed] = mine
            // The same response answers both questions, so the feed is read
            // once. Closings come out as alerts; everything else - the board
            // meeting that moved, the concert, the deadline - comes out as an
            // announcement, minus whatever became an alert.
            var got = parser.alerts(inFeed: data, schoolId: schoolId, now: now())
            // The closing's own post now says open, or it was taken down for
            // one that does. Whoever saw the closing should see that.
            for i in got.indices where got[i].kind == "open" && got[i].was == nil {
                let old = from(schoolId).filter { $0.date == got[i].date }
                if let same = old.first(where: { $0.kind == "open" && $0.was != nil }) {
                    got[i].was = same.was
                    got[i].wasText = same.wasText
                } else if let shut = old.filter({ $0.kind != "open" && $0.kind != "check" }).max(by: { $0.rank < $1.rank }) {
                    got[i].was = shut.kind
                    got[i].wasText = shut.text
                }
            }
            fresh += got + AlertParser.stillStanding(from(schoolId), inFeed: data, now: now())
            // An alert id is the post id, then the kind, then the date. A post
            // that only says school is on as usual stays with the
            // announcements.
            let fromPosts = got.filter(\.isNews).map { String($0.id.split(separator: "-").first ?? "") }
            freshNews += parser.announcements(inFeed: data, schoolId: schoolId, alertPostIds: fromPosts)
        }
        liveNews = freshNews
        liveAlerts = fresh
        saveClosings()

        // Another school's closing is kept, and is not this one's news. It has
        // not been said either, and will be if they come back to that school.
        //
        // Only announce things still ahead of us.
        let today = districtToday
        let new = AlertParser.merge(fresh).filter {
            $0.isNews && $0.date >= today && (($0.schoolId ?? "").isEmpty || $0.schoolId == picked)
        }
        let school = pack.schools.first { $0.id == UserDefaults.standard.string(forKey: "defaultSchoolId") }
        let engine = self.engine
        let handed = new.compactMap { a -> ClosingAlert? in
            // Say what the screen says: nothing about a delay that became a
            // closing, and "check" for a delay posted after a closing that
            // nobody took back.
            guard let engine, let day = engine.parsePackDate(a.date),
                  var deciding = engine.alert(on: day, school: school), deciding.id == a.id else { return nil }
            // Whose it is, now. By the time it is said another school may have
            // been picked, and that one is open.
            let only = deciding.schoolId ?? ""
            deciding.whose = .init(school: only.isEmpty ? school?.name : pack.schools.first { $0.id == only }?.name ?? "Your school",
                                   district: pack.district.name, timeZone: pack.district.timeZone, picked: picked)
            return deciding
        }.filter { reported[ClosingNotifier.dayKey($0, $0.whose?.district)] != Self.said($0) }
        for a in handed { reported[ClosingNotifier.dayKey(a, a.whose?.district)] = Self.said(a) }
        return handed
    }

    /// An alert, and what it says. A post keeps its id when the district edits
    /// "one hour late" into "three hours late", and that is news.
    private static func said(_ a: ClosingAlert) -> String { "\(a.id)|\(a.kind)|\(a.missing != nil)|\(ClosingNotifier.news(a))" }

    /// The reminders are rebuilt one at a time. Two at once, for the school
    /// before and the one just picked, would leave some of each.
    var remindersRun: Task<Int, Never>?
}
