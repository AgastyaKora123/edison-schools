//
//  ClosingNotifier.swift
//  School Answers
//
//  Local notifications for closings found in the district's live feed, and the
//  background task that looks for them.
//
//  What this is and is not:
//
//  These are LOCAL notifications. The phone finds the closing itself and tells
//  the person; nothing is pushed from a server. That is a deliberate trade:
//  real push (APNs) needs a server, an Apple Developer account and a device
//  token registry, and this app has no backend at all.
//
//  It works because Edison posts closings the afternoon before — 14:00 to
//  16:30 in every case on record. iOS typically runs a background refresh
//  task a handful of times a day, more often for apps people actually open,
//  so an announcement made at 3pm is usually surfaced well before bedtime.
//
//  It is NOT guaranteed. iOS decides when (or whether) to run the task — in
//  Low Power Mode or with Background App Refresh off, never. The app says so
//  in Settings rather than implying an alarm-clock guarantee, and the district
//  channels (ParentSquare, the website) remain the authority.
//

import Foundation
import UserNotifications

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

enum ClosingNotifier {

    /// Must also be listed under BGTaskSchedulerPermittedIdentifiers in
    /// Info.plist, or registration throws at launch.
    static let taskIdentifier = "io.github.agastyakora123.schoolanswers.checkClosings"

    // MARK: - Permission

    static func requestPermission() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    // MARK: - Notifying

    /// Posts one notification per newly found closing.
    ///
    /// De-duplicated on the alert's id, which is derived from the post id plus
    /// the kind and date — so re-reading the same post never notifies twice,
    /// even across launches. A post edited to say something else keeps its id,
    /// and is said again.
    static func notify(_ alerts: [ClosingAlert]) async {
        guard !alerts.isEmpty else { return }
        let center = UNUserNotificationCenter.current()

        guard await authorizationStatus() == .authorized else { return }

        var shown = Set(await center.pendingNotificationRequests().map(\.identifier))
        shown.formUnion(await center.deliveredNotifications().map(\.request.identifier))
        for req in await requests(for: alerts, shown: shown) { try? await center.add(req) }
    }

    /// The notifications to post for these, which are then remembered as said.
    /// Read, decided and written down in one go: two checks finishing together
    /// must not both go by what was said before either.
    @MainActor
    static func requests(for alerts: [ClosingAlert], shown: Set<String>, now: Date = Date()) -> [UNNotificationRequest] {
        let remembered = UserDefaults.standard.stringArray(forKey: "notifiedAlertIds") ?? []
        let told = (UserDefaults.standard.dictionary(forKey: "notifiedDays") as? [String: String]) ?? [:]
        let plan = Self.plan(alerts, sent: shown.union(remembered), told: told)
        // Keep the tail bounded, oldest out first; ids are never reused.
        let again = Set(plan.sent)
        UserDefaults.standard.set(Array((remembered.filter { !again.contains($0) } + plan.sent).suffix(200)), forKey: "notifiedAlertIds")
        // The date is at the front, so the oldest go first.
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: plan.told.sorted { $0.key < $1.key }.suffix(120).map { ($0.key, $0.value) }), forKey: "notifiedDays")

        return plan.notices.map { n in
            let content = UNMutableNotificationContent()
            content.title = (n.changed ? "Update: " : "") + n.alert.headline
            content.body = Self.body(for: n.alert, schoolName: n.alert.whose?.school, districtName: n.alert.whose?.district,
                                     timeZone: n.alert.whose?.timeZone, moreDays: n.moreDays, now: now)
            content.sound = .default
            content.interruptionLevel = n.alert.kind == "closed" ? .timeSensitive : .active

            // Fire immediately: the news is already late by the time we see
            // it. One with the same identifier takes the old one's place.
            return UNNotificationRequest(identifier: n.id, content: content, trigger: nil)
        }
    }

    struct Notice {
        var id: String
        var alert: ClosingAlert
        var moreDays: Int
        /// Something else was said about that day before.
        var changed: Bool
    }

    /// Which of them to say, given the ids already sent and what was last said
    /// about each day.
    static func plan(_ alerts: [ClosingAlert], sent before: Set<String>, told last: [String: String]) -> (notices: [Notice], sent: [String], told: [String: String]) {
        var sent = before, told = last, notices: [Notice] = [], justSent: [String] = []
        // What was last said about its day at the school they have picked. When
        // they have only just picked it, what was said to every school.
        func forAll(_ a: ClosingAlert) -> String { "\(a.date)|\(a.whose?.district ?? "")|" }
        func lastSaid(_ a: ClosingAlert) -> String? { told[dayKey(a, a.whose?.district)] ?? ((a.schoolId ?? "").isEmpty ? told[forAll(a)] : nil) }
        func say(_ a: ClosingAlert) {
            if (a.schoolId ?? "").isEmpty {
                // The other schools were told the last one with this one.
                let was = told[forAll(a)]
                for (k, v) in told where k.hasPrefix(forAll(a)) && v == was { told[k] = news(a) }
                told[forAll(a)] = news(a)
            }
            told[dayKey(a, a.whose?.district)] = news(a)
        }
        // "One hour late", and the same post an hour later: "three hours".
        // The id is the same and the news is not. An id from before the app
        // kept what it said has nothing to be held against.
        func edited(_ a: ClosingAlert) -> Bool { lastSaid(a) != nil && !saidBefore(a, lastSaid(a)) }
        // One the page has stopped showing was notified when it was news,
        // unless something else came first that day and has gone since.
        for group in perPost(alerts.filter { $0.missing == nil || edited($0) }) {
            // "SCHOOLS CLOSED" with no day in it is held against two days, but
            // it is one post and gets one notification: drop the "-yyyy-MM-dd".
            let ids = group.map { $0.kind == "check" ? String($0.id.dropLast(11)) : $0.id }
            guard let i = group.indices.first(where: { !sent.contains(ids[$0]) || edited(group[$0]) }) else { continue }
            // "Closed tomorrow", and at six the next morning "reminder: closed
            // today". It is the same news.
            if group.allSatisfy({ saidBefore($0, lastSaid($0)) }) {
                sent.formUnion(ids)
                justSent += ids
                continue
            }
            let a = group[i]
            notices.append(Notice(id: ids[i], alert: a, moreDays: a.kind == "check" ? 0 : group.count - i - 1, changed: lastSaid(a) != nil))
            sent.formUnion(ids)
            justSent += ids
            group.forEach(say)
        }
        return (notices, justSent, told)
    }

    /// What was last said about a day, so that a second post saying the same
    /// is not said again. A delay of another length is news, and so is a post
    /// the app could not be sure of.
    ///
    /// Kept for the school that was picked. A closing at one school, and then
    /// the district's delay after all, are both about that school's day.
    static func dayKey(_ a: ClosingAlert, _ district: String?) -> String {
        let one = a.schoolId ?? ""
        return "\(a.date)|\(district ?? "")|\(one.isEmpty ? a.whose?.picked ?? "" : one)"
    }
    static func news(_ a: ClosingAlert) -> String {
        guard a.kind == "delayed_opening" || a.kind == "early_dismissal" else { return a.kind == "check" ? a.id : a.kind }
        return "\(a.kind) \(AnswerEngine.delayMinutes(a.text, early: a.kind == "early_dismissal")) \(clockTimes(a.text).joined(separator: ","))"
    }

    /// Whether this says no more than what was last said about its day. "All
    /// schools will dismiss at 1:00", and then "will now dismiss at 11:00", is
    /// news. "Reminder: two-hour delay today" after "two-hour delay tomorrow"
    /// is not, and nor is the same delay with its times.
    static func saidBefore(_ a: ClosingAlert, _ last: String?) -> Bool {
        let new = news(a)
        guard let last, last != new else { return last != nil }
        let was = last.components(separatedBy: " "), now = new.components(separatedBy: " ")
        guard was.count > 1, now.count > 1, was[0] == now[0] else { return false }
        if now[1] != "0", now[1] != was[1] { return false }
        if now[1] != "0" { return true }
        let times = now.count > 2 ? now[2].split(separator: ",") : [], before = was.count > 2 ? was[2].split(separator: ",") : []
        return times.allSatisfy(before.contains)
    }

    /// The times of day in a post, "11:00" for "11 AM" and for "11:00 a.m."
    private static func clockTimes(_ text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(?:a\.?m\b|p\.?m\b)|\b(1[0-2]|0?[1-9]):([0-5]\d)\b|\bat (1[0-2]|[1-9])\b(?![:/\d])|\bnoon\b"#, options: .caseInsensitive) else { return [] }
        let s = text as NSString
        var out = Set<String>()
        for m in re.matches(in: text, range: NSRange(location: 0, length: s.length)) {
            func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : s.substring(with: m.range(at: i)) }
            out.insert("\(Int(g(1) ?? g(3) ?? g(5) ?? "12") ?? 12):\(g(2) ?? g(4) ?? "00")")
        }
        return out.sorted()
    }

    /// One post closing school for a week is one notification, not seven, and
    /// says nothing about the weekend. In order of date.
    static func perPost(_ alerts: [ClosingAlert]) -> [[ClosingAlert]] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        func weekend(_ a: ClosingAlert) -> Bool {
            let p = a.date.split(separator: "-").compactMap { Int($0) }
            guard p.count == 3, let d = utc.date(from: DateComponents(year: p[0], month: p[1], day: p[2])) else { return false }
            return utc.isDateInWeekend(d)
        }
        var order: [String] = [], groups: [String: [ClosingAlert]] = [:]
        for a in alerts.sorted(by: { $0.date < $1.date }) where !weekend(a) {
            let key = (a.schoolId ?? "") + "|" + String(a.id.dropLast(11))      // the post and the kind
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(a)
        }
        return order.compactMap { groups[$0] }
    }

    /// What to call the schools when the parent has not named one. The
    /// chosen district's name is saved alongside its calendar, so a
    /// notification arriving at 6am says whose schools are shut.
    static func districtLabel(_ name: String? = nil) -> String {
        let saved = name ?? UserDefaults.standard.string(forKey: "districtName") ?? ""
        let short = AnswerEngine.shortDistrictName(saved)
        return short.isEmpty ? "Schools" : "\(short) schools"
    }

    /// `timeZone` is the district's. A phone in another one, or the clock of
    /// the district this app started with, would call its tomorrow "today".
    ///
    /// The date is always there: "tomorrow", read at 6:30 the next morning, is
    /// the wrong day.
    static func body(for alert: ClosingAlert, schoolName: String?, districtName: String? = nil, timeZone: String?,
                     moreDays: Int = 0, now: Date = Date()) -> String {
        let when = Self.friendlyDay(alert.date, timeZone: timeZone, now: now, dated: true)
            + (moreDays > 0 ? ", and \(moreDays) more school day\(moreDays == 1 ? "" : "s")" : "")
        let who = schoolName ?? districtLabel(districtName), one = schoolName != nil
        switch alert.kind {
        case "closed":
            return "\(who) \(one ? "is" : "are") closed \(when). Tap for details."
        case "delayed_opening":
            // As long as the district says it is. Not every delay is two hours.
            let long = AnswerEngine.delayMinutes(alert.text)
            return "\(who) \(one ? "opens" : "open") late \(when)"
                + (long > 0 ? " — \(AnswerEngine.delayWords(long)) delayed opening" : "") + ". Tap for details."
        case "early_dismissal":
            return "Early dismissal at \(who) \(when). Tap for dismissal times."
        case "open":
            return "\(who) \(one ? "is" : "are") open after all \(when), the district says. Tap for details."
        default:
            return "\(who): \(alert.text)"
        }
    }

    /// "today" / "tomorrow" / "on Thursday, December 10", where the district is.
    /// With `dated`, "tomorrow, Tuesday, January 12".
    static func friendlyDay(_ iso: String, timeZone: String?, now: Date = Date(), dated: Bool = false) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone.flatMap { TimeZone(identifier: $0) } ?? TimeZone(identifier: "America/New_York") ?? .current

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = cal.timeZone
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: iso) else { return "soon" }

        let today = cal.startOfDay(for: now)
        let days = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: d)).day ?? 0
        let near = days == 0 ? "today" : days == 1 ? "tomorrow" : ""
        if !near.isEmpty && !dated { return near }

        let long = DateFormatter()
        long.locale = Locale(identifier: "en_US")
        long.timeZone = cal.timeZone
        long.dateFormat = "EEEE, MMMM d"
        return near.isEmpty ? "on \(long.string(from: d))" : "\(near), \(long.string(from: d))"
    }

    // MARK: - Background refresh

    #if canImport(BackgroundTasks)

    /// Call once, before the app finishes launching.
    static func registerBackgroundTask(store: @escaping () -> KnowledgeStore?) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { return }
            handle(refresh, store: store)
        }
    }

    static func scheduleNextCheck(after seconds: TimeInterval = 4 * 3600) {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: seconds)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Simulator and Low Power Mode both refuse; not worth surfacing.
        }
    }

    private static func handle(_ task: BGAppRefreshTask, store: @escaping () -> KnowledgeStore?) {
        // Always queue the next one first: if this run is killed, the chain
        // continues.
        scheduleNextCheck()

        let work = Task { @MainActor in
            // Woken in the background after iOS has ended the app, there may be
            // no screen, and so nobody has made a store yet.
            let s = store() ?? KnowledgeStore()
            if s.pack == nil { s.load() }
            let new = await s.checkAlerts()
            await notify(new)
            // The same run tops up the night-before reminders, so they keep
            // going for someone who has not opened the app in a fortnight.
            await s.rescheduleDayBeforeReminders()
            // Another district's calendar, once the copy here is old, or the
            // reminders would go on from it for ever.
            let made = s.pack?.generatedAt
            let late = await s.refreshDistrictIfOld()
            await notify(late)
            if s.pack?.generatedAt != made { await s.rescheduleDayBeforeReminders() }
        }

        task.expirationHandler = { work.cancel() }
        Task {
            _ = await work.result
            task.setTaskCompleted(success: true)
        }
    }

    #endif
}

extension String {
    var capitalizingFirst: String {
        guard let f = first else { return self }
        return f.uppercased() + dropFirst()
    }
}
