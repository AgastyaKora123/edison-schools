//
//  OtherDistrictTests.swift
//  EdisonParentTests
//
//  Runs other-districts.json, the cases about districts other than the one
//  collected in full. The website and the PowerShell engine run the same file.
//

import XCTest
@testable import EdisonParent

final class OtherDistrictTests: XCTestCase {

    private struct File: Decodable {
        struct Case: Decodable {
            var day: String?, want: String?, school: String
            var q: String?, today: String?, contains: [String]?, notContains: [String]?
        }
        struct District: Decodable { var name: String, pack: KnowledgePack, cases: [Case] }
        struct Feed: Decodable {
            struct Section: Decodable { var id: String, name: String }
            struct Want: Decodable { var school: String, day: String, want: String }
            var name: String, sections: [Section], calendars: [String: [[String]]?], want: [Want], readOn: String?
        }
        var feedsReadOn: String, districts: [District], feeds: [Feed]
    }

    private func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try XCTUnwrap(Bundle(for: OtherDistrictTests.self).url(forResource: name, withExtension: "json"))
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    func testOtherDistricts() throws {
        let rules = try load("intents", as: Rules.self)
        var ran = 0
        for d in try load("other-districts", as: File.self).districts {
            let engine = AnswerEngine(pack: d.pack, rules: rules)
            for c in d.cases {
                ran += 1
                if let day = c.day {
                    let date = try XCTUnwrap(engine.parsePackDate(day))
                    let got = engine.dayInfo(date, school: d.pack.schools.first { $0.id == c.school }).kind.rawValue
                    XCTAssertEqual(got, c.want, "\(d.name): \(day) \(c.school)")
                } else if let q = c.q {
                    let today = try XCTUnwrap(engine.parsePackDate(c.today ?? ""))
                    let text = engine.answer(q, today: today, defaultSchoolId: c.school).text
                    for n in c.contains ?? [] where !text.lowercased().contains(n.lowercased()) { XCTFail("\(d.name): \(q): missing '\(n)' in \(text)") }
                    for n in c.notContains ?? [] where text.lowercased().contains(n.lowercased()) { XCTFail("\(d.name): \(q): has '\(n)' in \(text)") }
                }
            }
        }
        XCTAssertGreaterThan(ran, 50, "The file looks truncated.")
    }

    func testReadingADistrictsCalendars() throws {
        let rules = try load("intents", as: Rules.self), file = try load("other-districts", as: File.self)
        for f in file.feeds {
            let sections = f.sections.map { DistrictBuilder.Section(id: $0.id, name: $0.name, slug: "") }
            let schools = sections.filter { !DistrictBuilder.isDistrictSection($0.name) && !DistrictBuilder.isNotSchool($0.name) && !DistrictBuilder.isGroup($0.name) }
                .map { School(id: DistrictBuilder.slug($0.name), name: $0.name, sectionId: $0.id) }
            let feeds = sections.map { s -> (section: DistrictBuilder.Section, text: String) in
                guard let events = f.calendars[s.id] ?? nil else { return (s, "") }
                return (s, "BEGIN:VCALENDAR\n" + events.map {
                    "BEGIN:VEVENT\nDTSTART;VALUE=DATE:\($0[0])\nDTEND;VALUE=DATE:\($0[1])\nSUMMARY:\($0[2])\nEND:VEVENT\n"
                }.joined() + "END:VCALENDAR")
            }
            let pack = DistrictBuilder.assemble(info: .init(orgId: 99901, name: "Riverdale School District", timeZone: "America/New_York"),
                                                rules: rules, schools: schools, feeds: feeds,
                                                now: try XCTUnwrap(ISO8601DateFormatter().date(from: f.readOn ?? file.feedsReadOn)))
            let engine = AnswerEngine(pack: pack, rules: rules)
            for w in f.want {
                let got = engine.dayInfo(try XCTUnwrap(engine.parsePackDate(w.day)), school: schools.first { $0.id == w.school }).kind.rawValue
                XCTAssertEqual(got, w.want, "\(f.name): \(w.day) at \(w.school.isEmpty ? "no school" : w.school)")
            }
        }
    }

    func testHalfACalendarIsNotACalendar() {
        XCTAssertTrue(DistrictBuilder.isWhole("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"))
        XCTAssertFalse(DistrictBuilder.isWhole("BEGIN:VCALENDAR\nBEGIN:VEVENT\nSUMMARY:No Sch"))
        XCTAssertFalse(DistrictBuilder.isWhole("<html>"))
    }

    /// The feed drops a day once it has passed, and one school's calendar may
    /// not have answered. Neither is the district taking a day off back.
    func testANewCopyKeepsWhatTheFeedHasOnlyDropped() {
        func row(_ date: String, _ title: String, _ kind: String, _ ids: [String] = []) -> CalendarEntry {
            CalendarEntry(date: date, endDate: date, title: title, rawTitle: title, kind: kind,
                          scope: ids.isEmpty ? "district" : "school", schoolIds: ids, allDay: true, startTime: nil, url: "")
        }
        var old = AlertParser.emptyPack
        old.builtInApp = true; old.reader = DistrictBuilder.reader; old.perSchool = false; old.unread = []
        old.schools = [School(id: "north", name: "North"), School(id: "west", name: "West")]
        var fresh = old
        old.calendar = [row("2026-11-26", "Thanksgiving", "break"), row("2027-02-12", "District Day", "closed"),
                        row("2027-03-15", "Training Day", "closed", ["north"]), row("2027-03-16", "Training Day", "closed", ["west"])]
        fresh.unread = ["west"]
        fresh.calendar = [row("2027-01-18", "MLK", "closed"), row("2027-05-03", "Concert", "event", ["north"])]
        let got = DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")
        XCTAssertEqual(got.calendar.map { $0.date + ($0.schoolIds.first ?? "") }, ["2026-11-26", "2027-01-18", "2027-03-16west", "2027-05-03north"])
        XCTAssertEqual(got.unread, [])
    }

    func testAnUnreadSchoolKeepsDaysThatOthersListToo() throws {
        func row(_ from: String, _ to: String, _ title: String, _ kind: String, _ ids: [String] = []) -> CalendarEntry {
            CalendarEntry(date: from, endDate: to, title: title, rawTitle: title, kind: kind,
                          scope: ids.isEmpty ? "district" : "school", schoolIds: ids, allDay: true, startTime: nil, url: "")
        }
        let north = School(id: "north", name: "North"), west = School(id: "west", name: "West")
        var old = AlertParser.emptyPack
        old.builtInApp = true; old.reader = DistrictBuilder.reader; old.perSchool = true; old.unread = []
        old.generatedAt = "2026-09-01T12:00:00Z"
        old.schools = [north, west]
        var fresh = old
        // Every school listed the break, so it was kept as the district's.
        old.calendar = [row("2027-03-22", "2027-03-26", "Spring Break", "break"), row("2027-04-14", "2027-04-14", "Early Dismissal", "early_dismissal", ["west"]),
                        row("2027-04-30", "2027-04-30", "No School", "closed", ["north", "west"]), row("2027-06-11", "2027-06-11", "Last Day of School", "last_day")]
        fresh.unread = ["west"]
        fresh.calendar = [row("2027-03-22", "2027-03-26", "Spring Break", "break", ["north"]), row("2027-04-30", "2027-04-30", "No School", "closed", ["north"]),
                          row("2027-06-11", "2027-06-11", "Last Day of School", "last_day", ["north"])]
        let got = DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")
        XCTAssertEqual(got.unread, [])
        let url = try XCTUnwrap(Bundle(for: OtherDistrictTests.self).url(forResource: "intents", withExtension: "json"))
        let engine = AnswerEngine(pack: got, rules: try JSONDecoder().decode(Rules.self, from: Data(contentsOf: url)))
        for s in [north, west] {
            for (day, want) in [("2027-03-24", "closed"), ("2027-04-30", "closed"), ("2027-04-29", "regular"), ("2027-06-14", "unknown")] {
                XCTAssertEqual(engine.dayInfo(try XCTUnwrap(engine.parsePackDate(day)), school: s).kind.rawValue, want, "\(s.id) \(day)")
            }
        }
        XCTAssertEqual(engine.dayInfo(try XCTUnwrap(engine.parsePackDate("2027-04-14")), school: west).kind, .earlyDismissal)

        // A school the old copy never had is still not known.
        fresh.unread = ["east"]
        fresh.schools.append(School(id: "east", name: "East"))
        XCTAssertEqual(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10").unread, ["east"])
    }

    private func row(_ from: String, _ to: String, _ title: String, _ kind: String) -> CalendarEntry {
        CalendarEntry(date: from, endDate: to, title: title, rawTitle: title, kind: kind, scope: "district", schoolIds: [], allDay: true, startTime: nil, url: "")
    }

    /// A break that began last week, a calendar that comes back with nothing in
    /// it, and a day the district really did take back.
    func testANewCopyOfACalendarBeingWorkedOn() {
        var old = AlertParser.emptyPack
        old.builtInApp = true; old.reader = DistrictBuilder.reader; old.perSchool = false; old.unread = []
        old.schools = [School(id: "north", name: "North")]
        var fresh = old
        let winter = row("2026-12-21", "2027-01-01", "Winter Break", "break"), mlk = row("2027-01-18", "2027-01-18", "MLK Day - No School", "closed")
        let spring = row("2027-03-22", "2027-03-26", "Spring Break", "break"), last = row("2027-06-11", "2027-06-11", "Last Day of School", "last_day")
        old.calendar = [winter, mlk, spring, last]

        fresh.calendar = [mlk, spring, last]
        XCTAssertEqual(DistrictBuilder.renew(old, with: fresh, today: "2026-12-29").calendar.map(\.date), ["2026-12-21", "2027-01-18", "2027-03-22", "2027-06-11"])

        fresh.calendar = []
        fresh.perSchool = true                      // nothing in it is the district's
        let empty = DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")
        XCTAssertEqual(empty.calendar.count, 4)
        XCTAssertEqual(empty.perSchool, false)
        XCTAssertEqual(empty.retry, true)

        fresh.perSchool = false
        fresh.calendar = [spring, last]
        XCTAssertEqual(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10").calendar.map(\.date), ["2026-12-21", "2027-03-22", "2027-06-11"], "taken back")

        // Taken back on the day itself, by a feed that still lists today.
        fresh.calendar = [row("2027-01-18", "2027-01-18", "Board Meeting", "event"), spring, last]
        XCTAssertFalse(DistrictBuilder.renew(old, with: fresh, today: "2027-01-18").calendar.contains { $0.rawTitle == mlk.rawTitle })
        fresh.calendar = [spring, last]
        XCTAssertTrue(DistrictBuilder.renew(old, with: fresh, today: "2027-01-18").calendar.contains { $0.rawTitle == mlk.rawTitle })
    }

    /// Several days off gone at once, and one day left of a break.
    func testSeveralDaysOffThatGoAtOnce() {
        var old = AlertParser.emptyPack
        old.builtInApp = true; old.reader = DistrictBuilder.reader; old.perSchool = false; old.unread = []
        old.schools = [School(id: "north", name: "North")]
        let feb = row("2027-02-12", "2027-02-12", "No School", "closed"), pres = row("2027-02-15", "2027-02-15", "Presidents Day - No School", "closed")
        let spring = row("2027-03-22", "2027-03-26", "Spring Break", "break"), good = row("2027-04-02", "2027-04-02", "No School", "closed")
        let last = row("2027-06-11", "2027-06-11", "Last Day of School", "last_day")
        var fresh = old
        old.calendar = [feb, pres, spring, good, last]
        func days(_ p: KnowledgePack) -> String {
            ["2027-02-12", "2027-02-15", "2027-03-22", "2027-03-24", "2027-03-26", "2027-04-02"].map { d in
                p.calendar.filter { $0.date <= d && $0.endDate >= d }.map(\.kind).first ?? "-"
            }.joined(separator: " ")
        }
        fresh.calendar = [good, last]
        var got = DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")
        XCTAssertEqual(days(got), "closed closed break break break closed")
        XCTAssertEqual(got.retry, true)
        got = DistrictBuilder.renew(got, with: fresh, today: "2027-01-14")
        XCTAssertEqual(days(got), "check check check check check closed", "not sure any more, and not open")
        fresh.calendar = old.calendar
        got = DistrictBuilder.renew(got, with: fresh, today: "2027-01-15")
        XCTAssertEqual(days(got), "closed closed break break break closed")
        XCTAssertEqual(got.retry, false)
        fresh.calendar = [feb, pres, row("2027-03-22", "2027-03-22", "Spring Break", "break"), good, last]
        XCTAssertEqual(days(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")), "closed closed break break break closed")
        // With the app's own guess at the rest of the week.
        var guess = row("2027-03-23", "2027-03-26", "Spring Break", "check")
        guess.guess = true; guess.fixed = true
        for until in ["2027-03-26", "2027-03-30"] {
            guess.endDate = until
            fresh.calendar = [feb, pres, row("2027-03-22", "2027-03-22", "Spring Break", "break"), guess, good, last]
            XCTAssertEqual(days(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")), "closed closed break break break closed", until)
        }
        fresh.calendar = [row("2027-02-19", "2027-02-19", "No School", "closed"), spring, good, last]
        XCTAssertEqual(days(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")), "- - break break break closed", "theirs to change")
        // Two days off that the district now says are school days.
        let open = "School in Session - Make-Up Day"
        fresh.calendar = [feb, row("2027-02-15", "2027-02-15", open, "event"), spring, row("2027-04-02", "2027-04-02", open, "event"), last]
        let rules = try? load("intents", as: Rules.self)
        XCTAssertEqual(days(DistrictBuilder.renew(old, with: fresh, today: "2027-02-10", rules: rules)), "closed event break break break event")
    }

    /// Part of a break goes, school by school or day by day.
    func testPartOfABreakThatGoes() {
        var old = AlertParser.emptyPack
        old.builtInApp = true; old.reader = DistrictBuilder.reader; old.perSchool = true; old.unread = []
        old.schools = [School(id: "north", name: "North"), School(id: "west", name: "West")]
        let spring = row("2027-03-22", "2027-03-26", "Spring Break", "break"), good = row("2027-04-02", "2027-04-02", "Good Friday - No School", "closed")
        let mem = row("2027-05-31", "2027-05-31", "Memorial Day - No School", "closed"), last = row("2027-06-11", "2027-06-11", "Last Day of School", "last_day")
        func kind(_ p: KnowledgePack, _ d: String, _ school: String) -> String {
            p.calendar.first { $0.date <= d && $0.endDate >= d && ($0.scope == "district" || $0.schoolIds.contains(school)) }?.kind ?? "-"
        }
        var fresh = old
        old.calendar = [spring, good, mem, last]
        fresh.calendar = [mem, last]
        var got = DistrictBuilder.renew(old, with: fresh, today: "2027-01-10")
        for s in ["north", "west"] {
            XCTAssertEqual(kind(got, "2027-03-24", s), "break")
            XCTAssertEqual(kind(got, "2027-04-02", s), "closed")
        }
        XCTAssertEqual(got.retry, true)
        got = DistrictBuilder.renew(got, with: fresh, today: "2027-01-14")
        XCTAssertEqual(kind(got, "2027-03-24", "west"), "check", "not sure any more, and not open")
        fresh.calendar = [spring, mem, last]
        XCTAssertEqual(kind(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10"), "2027-04-02", "north"), "-", "theirs to take back")
        // Five entries of one day each, and only the first and the last come
        // back.
        old.perSchool = false; fresh.perSchool = false
        let days = (22...26).map { row("2027-03-\($0)", "2027-03-\($0)", "No School - Spring Break", "closed") }
        old.calendar = days + [last]
        fresh.calendar = [days[0], days[4], last]
        XCTAssertEqual(kind(DistrictBuilder.renew(old, with: fresh, today: "2027-01-10"), "2027-03-24", "north"), "closed")
    }

    /// Eight in the evening in New Jersey is the next day in UTC.
    func testTimesInUtcAreTheDistrictsDay() {
        func one(_ from: String, _ to: String, _ zone: String) -> String {
            let e = DistrictBuilder.parseIcs("BEGIN:VEVENT\nDTSTART:\(from)\nDTEND:\(to)\nSUMMARY:X\nEND:VEVENT", timeZone: zone)[0]
            return e.date + "/" + e.endDate
        }
        XCTAssertEqual(one("20270126T010000Z", "20270126T020000Z", "America/New_York"), "2027-01-25/2027-01-25")
        XCTAssertEqual(one("20270118T050000Z", "20270119T050000Z", "America/New_York"), "2027-01-18/2027-01-18")
        XCTAssertEqual(one("20270118T060000Z", "20270119T060000Z", "America/Chicago"), "2027-01-18/2027-01-18")
        XCTAssertEqual(one("20270118T190000", "20270119T000000", "America/Chicago"), "2027-01-18/2027-01-18")
    }
}
