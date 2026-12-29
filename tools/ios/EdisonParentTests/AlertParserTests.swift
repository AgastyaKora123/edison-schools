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

    static let newYork = TimeZone(identifier: "America/New_York")!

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
        var edison = false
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
                               schoolId: obj["schoolId"] as? String ?? "", expect: expect, edison: obj["edison"] as? Bool ?? false))
        }
        return out
    }

    // MARK: - The contract

    func testAlertFixtures() throws {
        let rules = try loadRules()
        let parser = AlertParser(rules: rules)
        let fixtures = try loadFixtures()
        XCTAssertGreaterThan(fixtures.count, 80, "The alert contract file looks truncated.")

        // Edison's own feed is read by somebody who knows its schools' names.
        let edison = AlertParser(rules: rules, of: try loadPack())
        var failures: [String] = []
        for f in fixtures {
            let got = Set((f.edison ? edison : parser).alerts(inStatus: f.status, postedAt: f.postedAt, schoolId: f.schoolId)
                            .map { "\($0.kind)@\(AnswerEngine.iso($0.date, in: Self.newYork))" })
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

        let whole = try loadPack(), edison = AlertParser(rules: rules, of: whole)
        var ran = 0
        for c in try loadLines("alerts") {
            guard let posts = c["posts"] as? [[String: Any]], let day = c["day"] as? String else { continue }
            let mine = c["edison"] as? Bool ?? false
            var found: [ClosingAlert] = []
            // As the app reads them: one feed at a time, with all its posts.
            var feeds: [String: [[String: Any]]] = [:], latest = Date.distantPast
            for (n, p) in posts.enumerated() {
                let at = p["at"] as? String ?? ""
                latest = max(latest, try XCTUnwrap(AlertParser.parseFeedDate(at)))
                feeds[p["schoolId"] as? String ?? "", default: []].append(["id": n, "status": p["status"] as? String ?? "", "publishing_at": at])
            }
            for (sid, list) in feeds {
                found += (mine ? edison : parser).alerts(inFeed: try JSONSerialization.data(withJSONObject: ["live_feeds": list]), schoolId: sid, now: latest)
            }
            var on = mine ? whole : pack
            on.alerts = AlertParser.merge(found)
            let engine = AnswerEngine(pack: on, rules: rules), name = c["name"] as? String ?? "(unnamed)"
            let date = try XCTUnwrap(engine.parsePackDate(day))
            if let ask = c["ask"] as? String {
                let said = engine.answer(ask, today: date, defaultSchoolId: c["school"] as? String ?? "").text
                for x in c["contains"] as? [String] ?? [] { XCTAssertTrue(said.contains(x), "\(name) - missing \(x): \(said)") }
                for x in c["not"] as? [String] ?? [] { XCTAssertFalse(said.contains(x), "\(name) - should not say \(x): \(said)") }
                ran += 1
                continue
            }
            let at = mine ? on.schools.first { $0.id == c["school"] as? String } : c["school"] == nil ? nil : school
            XCTAssertEqual(engine.dayInfo(date, school: at).kind.rawValue, c["want"] as? String ?? "", name)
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
    /// should be there and is not is to be checked.
    func testClosingsSurviveAFreshRead() {
        func closing(_ posted: String) -> ClosingAlert {
            ClosingAlert(id: posted, kind: "closed", date: "2026-12-10", postedAt: posted, text: "schools closed",
                         author: "", scope: "district", schoolId: nil)
        }
        let old = closing("2026-12-01T15:00:00Z"), gone = closing("2026-12-09T15:00:00Z")
        func feed(_ at: String...) -> Data {
            Data(("{\"live_feeds\":[" + at.enumerated().map { "{\"id\":\($0.offset),\"status\":\"hello\",\"publishing_at\":\"\($0.element)\"}" }
                .joined(separator: ",") + "]}").utf8)
        }
        // Something posted since is on the page, and the closing is not.
        let since = feed("2026-12-09T20:00:00Z", "2026-12-05T15:00:00Z")
        XCTAssertEqual(AlertParser.stillStanding([old, gone], inFeed: since).map(\.kind), ["closed", "check"])
        XCTAssertEqual(AlertParser.stillStanding([old, gone], inFeed: Data("not json".utf8)), [old, gone])

        // One old post pinned to the page does not show that it was, either.
        let pinned = feed("2026-09-01T12:00:00Z", "2026-12-20T12:00:00Z", "2026-12-20T13:00:00Z", "2026-12-20T14:00:00Z", "2026-12-20T15:00:00Z",
                          "2026-12-20T16:00:00Z", "2026-12-20T17:00:00Z", "2026-12-20T18:00:00Z", "2026-12-20T19:00:00Z")
        XCTAssertEqual(AlertParser.stillStanding([gone], inFeed: pinned, now: ISO8601DateFormatter().date(from: "2026-12-20T20:00:00Z")!).map(\.kind), ["closed"])

        // A read older than the closing cannot say that it was taken down.
        let older = feed("2026-12-05T15:00:00Z"), at = ISO8601DateFormatter().date(from: "2026-12-09T15:05:00Z")!
        var now = AlertParser.stillStanding([gone], inFeed: older, now: at)
        XCTAssertEqual(now.map(\.kind), ["closed"])
        now = AlertParser.stillStanding(now, inFeed: older, now: at.addingTimeInterval(600))
        XCTAssertEqual(now.map(\.kind), ["closed"])
        now = AlertParser.stillStanding(now, inFeed: older, now: at.addingTimeInterval(2400))
        XCTAssertEqual(now.map(\.kind), ["check"])
        XCTAssertTrue(now.first?.text.contains("no longer shows it") ?? false)
        XCTAssertEqual(AlertParser.stillStanding(now, inFeed: since, now: at.addingTimeInterval(3000)).map(\.kind), ["check"])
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
            date: AnswerEngine.iso(target, in: Self.newYork),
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
        func day(_ iso: String, _ zone: String?, _ now: String) -> String {
            ClosingNotifier.friendlyDay(iso, timeZone: zone, now: ISO8601DateFormatter().date(from: now)!)
        }
        XCTAssertEqual(day("2027-01-12", "America/New_York", "2027-01-12T15:00:00Z"), "today")
        XCTAssertEqual(day("2027-01-13", "America/New_York", "2027-01-12T15:00:00Z"), "tomorrow")
        XCTAssertEqual(day("2027-01-15", "America/New_York", "2027-01-12T15:00:00Z"), "on Friday, January 15")
        // Ten at night in Los Angeles is one in the morning in New York.
        let ten = "2027-01-12T06:00:00Z"
        XCTAssertEqual(day("2027-01-12", "America/Los_Angeles", ten), "tomorrow")
        XCTAssertEqual(day("2027-01-11", "America/Los_Angeles", ten), "today")
        XCTAssertEqual(day("2027-01-12", "Pacific/Honolulu", "2027-01-12T09:00:00Z"), "tomorrow")
        XCTAssertEqual(day("2027-01-12", nil, ten), "today")
    }

    /// Not every delay is two hours.
    func testNotificationSaysHowLongTheDelayIs() {
        func body(_ kind: String, _ text: String, _ school: String? = nil) -> String {
            ClosingNotifier.body(for: ClosingAlert(id: "7-x-2027-01-12", kind: kind, date: "2027-01-12", postedAt: "", text: text,
                                                   author: "", scope: "district", schoolId: nil),
                                 schoolName: school, timeZone: "America/New_York",
                                 now: ISO8601DateFormatter().date(from: "2027-01-11T20:00:00Z")!)
        }
        for (text, want) in [("Schools will have a 90-minute delay tomorrow", "90-minute"), ("one hour delayed opening", "one-hour"),
                             ("1 1/2 hour delay tomorrow", "90-minute"), ("two-hour delayed opening tomorrow", "two-hour"), ("opening three hours late", "three-hour")] {
            XCTAssertTrue(body("delayed_opening", text).contains("late tomorrow, Tuesday, January 12 — \(want) delayed opening"), body("delayed_opening", text))
        }
        let unsaid = body("delayed_opening", "Delayed opening tomorrow.")
        XCTAssertFalse(unsaid.contains("hour"), unsaid)
        let two = body("delayed_opening", "Changed from a 2-hour delay to a 3-hour delay tomorrow")
        XCTAssertFalse(two.contains("hour"), two)
        // "Tomorrow", read the next morning, is the wrong day without a date.
        XCTAssertTrue(body("closed", "Closed", "Lincoln School").hasPrefix("Lincoln School is closed tomorrow, Tuesday, January 12."))
    }

    /// "Closed tomorrow", and at six the next morning "reminder: closed today".
    func testTheSameNewsIsNotSaidTwice() {
        func alert(_ id: String, _ kind: String, _ text: String) -> ClosingAlert {
            ClosingAlert(id: "\(id)-\(kind)-2027-01-12", kind: kind, date: "2027-01-12", postedAt: "", text: text, author: "", scope: "district", schoolId: nil)
        }
        let first = alert("1", "closed", "Closed tomorrow."), again = alert("2", "closed", "Reminder: closed today.")
        XCTAssertEqual(ClosingNotifier.dayKey(first, "Edison"), ClosingNotifier.dayKey(again, "Edison"))
        XCTAssertNotEqual(ClosingNotifier.dayKey(first, "Edison"), ClosingNotifier.dayKey(first, "Riverdale"))
        XCTAssertEqual(ClosingNotifier.news(first), ClosingNotifier.news(again))
        XCTAssertNotEqual(ClosingNotifier.news(alert("1", "delayed_opening", "A 90-minute delay")), ClosingNotifier.news(alert("2", "delayed_opening", "A two-hour delay")))
        // Another time of day is news, and a reminder without one is not.
        func told(_ kind: String, _ first: String, _ second: String) -> Bool { ClosingNotifier.saidBefore(alert("2", kind, second), ClosingNotifier.news(alert("1", kind, first))) }
        XCTAssertFalse(told("early_dismissal", "All schools will dismiss at 1:00 PM today", "UPDATE: all schools will now dismiss at 11:00 AM today"))
        XCTAssertFalse(told("delayed_opening", "Schools will open at 10:00 AM tomorrow", "Schools will now open at 11:00 AM"))
        XCTAssertFalse(told("early_dismissal", "Dismissing two hours early today", "Now dismissing three hours early"))
        XCTAssertFalse(told("delayed_opening", "A 90-minute delay tomorrow", "Now a two-hour delay"))
        XCTAssertTrue(told("early_dismissal", "All schools will dismiss at 1:00 PM today", "Reminder: early dismissal today at 1 p.m."))
        XCTAssertTrue(told("delayed_opening", "Two-hour delay tomorrow", "Reminder: two-hour delay today. Elementary schools open at 10:55 AM."))
        XCTAssertTrue(told("closed", "Closed tomorrow", "Closed today"))
        XCTAssertFalse(ClosingNotifier.saidBefore(alert("1", "closed", "Closed tomorrow"), nil))
        XCTAssertNotEqual(ClosingNotifier.news(alert("1", "check", "a")), ClosingNotifier.news(alert("2", "check", "b")))
        XCTAssertNotEqual(ClosingNotifier.news(first), ClosingNotifier.news(alert("2", "open", "Open after all")))
    }

    /// What gets a notification, given what has been said already.
    func testOnlyNewsIsSaid() {
        func alert(_ id: String, _ kind: String, _ text: String, _ date: String = "2027-01-12") -> ClosingAlert {
            ClosingAlert(id: "\(id)-\(kind)-\(date)", kind: kind, date: date, postedAt: "2027-01-11T20:00:00Z", text: text, author: "", scope: "district", schoolId: nil)
        }
        var sent = Set<String>(), told: [String: String] = [:]
        func say(_ alerts: ClosingAlert...) -> [String] {
            let p = ClosingNotifier.plan(alerts, sent: sent, told: told)
            sent.formUnion(p.sent)
            told = p.told
            return p.notices.map { "\($0.changed ? "again " : "")\($0.alert.kind) \($0.alert.date.suffix(2)) +\($0.moreDays)" }
        }
        let one = alert("9", "delayed_opening", "A one-hour delay tomorrow"), three = alert("9", "delayed_opening", "A three-hour delay tomorrow")
        XCTAssertEqual(say(one), ["delayed_opening 12 +0"])
        XCTAssertEqual(say(one), [])
        XCTAssertEqual(say(three), ["again delayed_opening 12 +0"])
        XCTAssertEqual(say(three), [])
        XCTAssertEqual(say(alert("10", "delayed_opening", "Reminder: three-hour delay today")), [])
        // The same post, now a closing, and then a delay after all.
        XCTAssertEqual(say(alert("9", "closed", "Closed tomorrow")), ["again closed 12 +0"])
        XCTAssertEqual(say(three), ["again delayed_opening 12 +0"])
        XCTAssertEqual(say(alert("9", "closed", "Closed tomorrow")), ["again closed 12 +0"])
        XCTAssertEqual(say(alert("9", "closed", "Closed tomorrow")), [])

        // Two days, and then the second of them changes.
        XCTAssertEqual(say(alert("20", "early_dismissal", "Dismissal at 1:00 PM", "2027-02-02"), alert("20", "early_dismissal", "Dismissal at 1:00 PM", "2027-02-03")), ["early_dismissal 02 +1"])
        XCTAssertEqual(say(alert("20", "early_dismissal", "Dismissal at 1:00 PM", "2027-02-02"), alert("20", "early_dismissal", "Dismissal at 11:00 AM", "2027-02-03")), ["again early_dismissal 03 +0"])

        // Sent by a version that did not keep what it said.
        sent = [one.id]
        told = [:]
        XCTAssertEqual(say(one), [])
    }

    /// A winter break is one notification, not nine, with no Saturday in it.
    func testOnePostIsOneNotification() {
        let days = (24...31).map { "2026-12-\($0)" } + ["2027-01-01"]
        let alerts = days.reversed().map { d in
            ClosingAlert(id: "7-closed-\(d)", kind: "closed", date: d, postedAt: "", text: "Closed December 24 through January 1",
                         author: "", scope: "district", schoolId: nil)
        }
        let groups = ClosingNotifier.perPost(alerts)
        XCTAssertEqual(groups.map { $0.map(\.date) }, [["2026-12-24", "2026-12-25", "2026-12-28", "2026-12-29", "2026-12-30", "2026-12-31", "2027-01-01"]])
        let text = ClosingNotifier.body(for: groups[0][0], schoolName: nil, districtName: "Riverdale School District", timeZone: "America/New_York",
                                        moreDays: groups[0].count - 1, now: ISO8601DateFormatter().date(from: "2026-12-23T20:00:00Z")!)
        XCTAssertEqual(text, "Riverdale schools are closed tomorrow, Thursday, December 24, and 6 more school days. Tap for details.")
    }

    func testDelayLengths() {
        let want = ["two-hour delayed opening": 120, "2 hour delay": 120, "2-hr. delay": 120, "a one-hour delay tomorrow": 60,
                    "90-minute delay": 90, "ninety minute delay": 90, "schools open 90 minutes late": 90,
                    "an hour and a half delay": 90, "delayed by 3 hours": 180, "three-hour delayed opening": 180,
                    "open one hour later than usual": 60, "delayed opening tomorrow": 0, "Schools closed": 0,
                    "delayed opening. Doors open 30 minutes before.": 0,
                    "1 1/2 hour delay": 90, "1-1/2 hour delayed opening": 90, "1½ hour delay": 90, "1/2 hour delay": 30,
                    "half-hour delay": 30, "half an hour late": 30, "1 hour and 30 minute delay": 90, "one hour, 30 minutes late": 90,
                    "a delay of 2 hours": 120, "delayed two (2) hours": 120,
                    "Buses may run 30 minutes late and all schools will have a two-hour delayed opening": 120,
                    "from a 2-hour delay to a 3-hour delay": -1, "opening 90 minutes late, not two hours late": -1]
        for (text, minutes) in want { XCTAssertEqual(AnswerEngine.delayMinutes(text), minutes, text) }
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
