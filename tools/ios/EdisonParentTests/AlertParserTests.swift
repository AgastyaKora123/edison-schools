//
//  AlertParserTests.swift
//  EdisonParentTests
//
//  Replays tests/alerts.jsonl — the same fixtures the PowerShell reference
//  parser is tested against: posts from the district's public live feed,
//  false positives included, then made-up ones in other districts' wording,
//  then several posts read in order. Also tests/calendar-titles.jsonl, what a
//  calendar entry's title means.
//
//  A failure here means AlertMonitor.swift and engine/Alerts.ps1 have
//  diverged.
//

import XCTest
@testable import EdisonParent

final class AlertParserTests: XCTestCase {

    private func loadRules() throws -> Rules {
        let b = Bundle(for: AlertParserTests.self)
        guard let url = b.url(forResource: "intents", withExtension: "json") else {
            throw XCTSkip("intents.json is not in the test bundle's resources.")
        }
        return try JSONDecoder().decode(Rules.self, from: Data(contentsOf: url))
    }

    private func loadPack() throws -> KnowledgePack {
        let b = Bundle(for: AlertParserTests.self)
        guard let url = b.url(forResource: "knowledge-pack", withExtension: "json") else {
            throw XCTSkip("knowledge-pack.json is not in the test bundle's resources.")
        }
        return try JSONDecoder().decode(KnowledgePack.self, from: Data(contentsOf: url))
    }

    struct Fixture {
        var name: String
        var postedAt: Date
        var status: String
        var schoolId: String
        var expect: [String]      // "kind@yyyy-MM-dd"
    }

    private func loadLines(_ name: String) throws -> [[String: Any]] {
        let b = Bundle(for: AlertParserTests.self)
        guard let url = b.url(forResource: name, withExtension: "jsonl") else {
            throw XCTSkip("\(name).jsonl is not in the test bundle's resources.")
        }
        return try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("{") }
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    private func loadFixtures() throws -> [Fixture] {
        var out: [Fixture] = []
        for obj in try loadLines("alerts") {
            guard let status = obj["status"] as? String,
                  let postedRaw = obj["postedAt"] as? String,
                  let posted = AlertParser.parseFeedDate(postedRaw) else { continue }

            let expect = ((obj["expect"] as? [[String: Any]]) ?? []).compactMap { e -> String? in
                guard let k = e["kind"] as? String, let d = e["date"] as? String else { return nil }
                return "\(k)@\(d)"
            }
            out.append(Fixture(name: obj["name"] as? String ?? "(unnamed)",
                               postedAt: posted, status: status,
                               schoolId: obj["schoolId"] as? String ?? "", expect: expect))
        }
        return out
    }

    // MARK: - The contract

    func testAlertFixtures() throws {
        let rules = try loadRules()
        let parser = AlertParser(rules: rules)
        let fixtures = try loadFixtures()
        XCTAssertGreaterThan(fixtures.count, 80, "The alert contract file looks truncated.")

        var failures: [String] = []
        for f in fixtures {
            let got = Set(parser.alerts(inStatus: f.status, postedAt: f.postedAt, schoolId: f.schoolId)
                            .map { "\($0.kind)@\(AnswerEngine.iso($0.date))" })
            let want = Set(f.expect)

            let missing = want.subtracting(got)
            let extra = got.subtracting(want)
            if !missing.isEmpty || !extra.isEmpty {
                var msg = "\(f.name):"
                if !missing.isEmpty { msg += "\n  missing: \(missing.sorted().joined(separator: ", "))" }
                if !extra.isEmpty   { msg += "\n  extra:   \(extra.sorted().joined(separator: ", "))" }
                failures.append(msg)
            }
        }
        if !failures.isEmpty {
            XCTFail("\(failures.count) of \(fixtures.count) alert fixtures failed:\n\n"
                    + failures.joined(separator: "\n\n"))
        }
    }

    /// Several posts: what is the day once they are all in?
    func testPostsReadInOrder() throws {
        let rules = try loadRules()
        let parser = AlertParser(rules: rules)
        let school = School(id: "les", name: "Lincoln Elementary School", shortName: "Lincoln", level: "elementary")
        func entry(_ date: String, _ title: String, _ kind: String) -> CalendarEntry {
            CalendarEntry(date: date, endDate: date, title: title, rawTitle: title, kind: kind,
                          scope: "district", schoolIds: [], allDay: true, startTime: nil, url: "")
        }
        var pack = AlertParser.emptyPack
        pack.schools = [school]
        pack.calendar = [entry("2027-01-18", "Schools Closed", "closed"),
                         entry("2027-06-16", "Last Day of School", "last_day")]

        var ran = 0
        for c in try loadLines("alerts") {
            guard let posts = c["posts"] as? [[String: Any]],
                  let day = c["day"] as? String, let want = c["want"] as? String else { continue }
            var found: [ClosingAlert] = []
            for (n, p) in posts.enumerated() {
                let at = p["at"] as? String ?? ""
                let feed: [String: Any] = ["live_feeds": [["id": n, "status": p["status"] as? String ?? "",
                                                           "publishing_at": at] as [String: Any]]]
                let now = try XCTUnwrap(AlertParser.parseFeedDate(at))
                found += parser.alerts(inFeed: try JSONSerialization.data(withJSONObject: feed),
                                       schoolId: p["schoolId"] as? String ?? "", now: now)
            }
            pack.alerts = AlertParser.merge(found)
            let engine = AnswerEngine(pack: pack, rules: rules)
            let date = try XCTUnwrap(engine.parsePackDate(day))
            let got = engine.dayInfo(date, school: c["school"] == nil ? nil : school).kind.rawValue
            XCTAssertEqual(got, want, c["name"] as? String ?? "(unnamed)")
            ran += 1
        }
        XCTAssertGreaterThan(ran, 8, "The alert contract file looks truncated.")
    }

    /// What a calendar title means, by the rules file and by the copy the app
    /// falls back on.
    func testCalendarTitles() throws {
        let rules = try loadRules()
        var ran = 0
        for c in try loadLines("calendar-titles") {
            guard let title = c["title"] as? String, let kind = c["kind"] as? String else { continue }
            XCTAssertEqual(DistrictBuilder.eventKind(rules, title), kind, title)
            XCTAssertEqual(DistrictBuilder.eventKind(nil, title), kind, "built-in copy: \(title)")
            ran += 1
        }
        XCTAssertGreaterThan(ran, 100, "The titles file looks truncated.")
    }

    /// Every pattern must compile here too, or it is silently never matched.
    func testEveryPatternCompiles() throws {
        let rules = try loadRules()
        let a = try XCTUnwrap(rules.alerts)
        var all: [String] = Array(a.kinds.values.joined())
        for list in [a.strip, a.things, a.notClosed, a.open, a.calledOff] { all += list }
        all += [a.resumes, a.thingAt, a.maybe, a.someSchools, a.forSome, a.oneSchool, a.undated]
        all += (rules.eventKinds ?? []).map(\.pattern)
        all += DistrictBuilder.defaultKinds.map(\.pattern)
        for raw in all {
            var p = raw
            for _ in 0..<4 { for (name, text) in a.parts { p = p.replacingOccurrences(of: "<\(name)>", with: text) } }
            XCTAssertNoThrow(try NSRegularExpression(pattern: p), p)
        }
    }

    // MARK: - A day that may be off

    /// "Yes, open" is the answer that sends a child to a locked building, so
    /// a title nobody can place must not get it.
    func testUnplaceableDaySaysCheck() throws {
        let rules = try loadRules()
        var pack = try loadPack()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!
        pack.alerts = []
        pack.calendar.append(CalendarEntry(date: "2026-12-10", endDate: "2026-12-10", title: "Comp Day",
                                           rawTitle: "Comp Day", kind: "check", scope: "district",
                                           schoolIds: [], allDay: true, startTime: nil, url: ""))
        let a = AnswerEngine(pack: pack, rules: rules).answer("is there school tomorrow", today: today)
        XCTAssertEqual(a.kind, "check")
        XCTAssertTrue(a.text.contains("Comp Day"), a.text)
        XCTAssertFalse(a.text.hasPrefix("Yes"), a.text)
    }

    /// A closing that has slid off the end of the feed still stands; one that
    /// should be there and is not was taken down.
    func testClosingsSurviveAFreshRead() {
        func closing(_ posted: String) -> ClosingAlert {
            ClosingAlert(id: posted, kind: "closed", date: "2026-12-10", postedAt: posted, text: "schools closed",
                         author: "", scope: "district", schoolId: nil)
        }
        let old = closing("2026-12-01T15:00:00Z"), deleted = closing("2026-12-09T15:00:00Z")
        let feed = Data(#"{"live_feeds":[{"id":1,"status":"hello","publishing_at":"2026-12-05T15:00:00Z"}]}"#.utf8)
        XCTAssertEqual(AlertParser.stillStanding([old, deleted], inFeed: feed), [old])
        XCTAssertEqual(AlertParser.stillStanding([old, deleted], inFeed: Data("not json".utf8)), [old, deleted])
    }

    // MARK: - The point of the whole layer

    /// On a snow day the published calendar says "normal full day" and is
    /// wrong. A live alert has to win.
    func testAlertOverridesCalendar() throws {
        let rules = try loadRules()
        var pack = try loadPack()

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let target = cal.date(from: DateComponents(year: 2026, month: 12, day: 10))!   // a clear Thursday
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!

        pack.alerts = []
        let before = AnswerEngine(pack: pack, rules: rules)
            .answer("is there school tomorrow", today: today)
        XCTAssertTrue(before.text.contains("open"),
                      "baseline should be open, got: \(before.text)")

        pack.alerts = [ClosingAlert(
            id: "999-closed-2026-12-10",
            kind: "closed",
            date: AnswerEngine.iso(target),
            postedAt: "2026-12-09T15:02:00-05:00",
            text: "Due to inclement weather, Edison Township Public Schools will be closed tomorrow, Thursday, December 10.",
            author: "District",
            scope: "district", schoolId: nil
        )]
        let after = AnswerEngine(pack: pack, rules: rules)
            .answer("is there school tomorrow", today: today)

        XCTAssertTrue(after.text.hasPrefix("No"), "expected a No, got: \(after.text)")
        XCTAssertTrue(after.text.contains("closed"))
        XCTAssertTrue(after.text.contains("announcement posted"),
                      "the answer should say it came from an announcement")
        XCTAssertTrue(after.sources.contains { $0.contains("live-feed") })
        XCTAssertFalse(after.text.contains(".."), "doubled period in: \(after.text)")
    }

    /// A delayed opening has to move the reported start times, not just the
    /// wording.
    func testDelayedOpeningShiftsBellTimes() throws {
        let rules = try loadRules()
        var pack = try loadPack()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!

        pack.alerts = [ClosingAlert(
            id: "998-delayed-2026-12-10", kind: "delayed_opening", date: "2026-12-10",
            postedAt: "2026-12-09T15:02:00-05:00",
            text: "two-hour delayed opening tomorrow", author: "District", scope: "district", schoolId: nil
        )]
        let a = AnswerEngine(pack: pack, rules: rules)
            .answer("what time does middle school start tomorrow", today: today)
        XCTAssertTrue(a.text.contains("10:25 AM"),
                      "middle school should open at 10:25 on a delay, got: \(a.text)")
    }

    /// A single-building closure must not close the district. This is the
    /// failure mode that would matter most: a Woodbrook parent keeping their
    /// kid home because Lincoln lost heat.
    func testSchoolAlertDoesNotCloseOtherSchools() throws {
        let rules = try loadRules()
        var pack = try loadPack()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!

        pack.alerts = [ClosingAlert(
            id: "997-closed-2026-12-10", kind: "closed", date: "2026-12-10",
            postedAt: "2026-12-09T15:02:00-05:00",
            text: "Lincoln Elementary School will be closed tomorrow due to a water main break.",
            author: "Lincoln", scope: "school", schoolId: "les"
        )]
        let engine = AnswerEngine(pack: pack, rules: rules)

        let atLincoln = engine.answer("is there school tomorrow at Lincoln", today: today)
        XCTAssertTrue(atLincoln.text.contains("closed"), "Lincoln should be closed: \(atLincoln.text)")

        let atWoodbrook = engine.answer("is there school tomorrow at Woodbrook", today: today)
        XCTAssertTrue(atWoodbrook.text.contains("open"),
                      "Woodbrook must stay open: \(atWoodbrook.text)")

        let unnamed = engine.answer("is there school tomorrow", today: today)
        XCTAssertTrue(unnamed.text.contains("open"),
                      "with no school named, a one-school closure must not apply: \(unnamed.text)")
    }

    /// A school republishing the district's own closing must not double up.
    func testSchoolEchoOfDistrictAlertIsDropped() {
        let district = ClosingAlert(id: "d", kind: "closed", date: "2026-12-10",
                                    postedAt: "2026-12-09T15:00:00-05:00", text: "district closed",
                                    author: "", scope: "district", schoolId: nil)
        let echo = ClosingAlert(id: "s", kind: "closed", date: "2026-12-10",
                                postedAt: "2026-12-09T15:30:00-05:00", text: "district closed",
                                author: "", scope: "school", schoolId: "les")
        let merged = AlertParser.merge([district, echo])
        XCTAssertEqual(merged.count, 1)
        XCTAssertNil(merged.first?.schoolId, "the district copy should survive, not the echo")
    }

    /// Closure outranks a delay when both are posted for the same day.
    func testClosureOutranksDelay() throws {
        let rules = try loadRules()
        var pack = try loadPack()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 9))!

        pack.alerts = [
            ClosingAlert(id: "a", kind: "delayed_opening", date: "2026-12-10",
                         postedAt: "2026-12-09T15:00:00-05:00", text: "delayed opening",
                         author: "", scope: "district", schoolId: nil),
            ClosingAlert(id: "b", kind: "closed", date: "2026-12-10",
                         postedAt: "2026-12-09T20:00:00-05:00", text: "schools closed",
                         author: "", scope: "district", schoolId: nil)
        ]
        let a = AnswerEngine(pack: pack, rules: rules)
            .answer("is there school tomorrow", today: today)
        XCTAssertTrue(a.text.contains("closed"), "closure should win, got: \(a.text)")
    }

    func testMergeKeepsNewestPerKindAndDate() {
        let older = ClosingAlert(id: "x", kind: "closed", date: "2026-12-10",
                                 postedAt: "2026-12-09T10:00:00-05:00", text: "first wording",
                                 author: "", scope: "district", schoolId: nil)
        let newer = ClosingAlert(id: "y", kind: "closed", date: "2026-12-10",
                                 postedAt: "2026-12-09T16:00:00-05:00", text: "updated wording",
                                 author: "", scope: "district", schoolId: nil)
        let merged = AlertParser.merge([older, newer])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.text, "updated wording")
    }

    func testFriendlyDayWording() {
        let cal = Calendar(identifier: .gregorian)
        let today = AnswerEngine.iso(Date())
        XCTAssertEqual(ClosingNotifier.friendlyDay(today), "today")
        let tomorrow = AnswerEngine.iso(cal.date(byAdding: .day, value: 1, to: Date())!)
        XCTAssertEqual(ClosingNotifier.friendlyDay(tomorrow), "tomorrow")
    }

    func testMalformedFeedIsIgnored() throws {
        let rules = try loadRules()
        let parser = AlertParser(rules: rules)
        for bad in ["", "{}", "[]", "not json", "{\"live_feeds\":null}", "{\"live_feeds\":[{}]}"] {
            let out = parser.alerts(inFeed: Data(bad.utf8))
            XCTAssertTrue(out.isEmpty, "expected nothing from \(bad)")
        }
    }

    /// "Mr." and "Dec." do not end the first sentence of a post.
    func testAnnouncementTitlesSurviveAbbreviations() {
        XCTAssertEqual(AlertParser.announcementTitle("Congratulations to JPS, Mr. Lee and the band. They won."),
                       "Congratulations to JPS, Mr. Lee and the band.")
        XCTAssertEqual(AlertParser.announcementTitle("The concert is on Thursday, Dec. 17 at 7 p.m. in the gym. All welcome!"),
                       "The concert is on Thursday, Dec. 17 at 7 p.m. in the gym.")
        XCTAssertEqual(AlertParser.announcementTitle("Great news. School pictures are Monday."),
                       "Great news. School pictures are Monday.")
    }
}
