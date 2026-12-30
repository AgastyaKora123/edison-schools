//
//  CalendarView.swift
//  Schoolo
//
//  A month at a glance.
//
//  Asking is better when you have a question. Browsing is better when you
//  don't - when you want to see where the days off fall before booking
//  something, or just to know what sort of month it is. The two are not
//  competing; they answer different moods.
//
//  Only days that are not a normal full day are marked. A calendar where
//  every square is coloured tells you nothing.
//

import SwiftUI

struct CalendarView: View {

    @EnvironmentObject private var store: KnowledgeStore
    @AppStorage("defaultSchoolId") private var defaultSchoolId = ""

    @State private var month: Date = Date()
    @State private var selected: Date?

    private var engine: AnswerEngine? { store.engine }

    private var school: School? {
        guard !defaultSchoolId.isEmpty else { return nil }
        return store.pack?.schools.first { $0.id == defaultSchoolId }
    }

    /// The district's own time zone, so a parent looking at this in another
    /// state still sees the district's month rather than their own.
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        if let name = store.pack?.district.timeZone, let tz = TimeZone(identifier: name) {
            c.timeZone = tz
        }
        return c
    }

    var body: some View {
        Group {
            if engine == nil {
                ContentUnavailableView("No calendar yet",
                                       systemImage: "calendar",
                                       description: Text("The app is still loading its information."))
            } else if engine?.publishesSchoolSchedule == false {
                noSchedule
            } else {
                calendar
            }
        }
        .navigationTitle("Calendar")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - When the district publishes nothing

    private var noSchedule: some View {
        ContentUnavailableView {
            Label("Nothing published", systemImage: "calendar.badge.exclamationmark")
        } description: {
            Text("\(engine?.districtShort ?? "This district") publishes events to its calendar but not its school-day schedule, so there are no closings or breaks to show.\n\nThey are usually on the district's own calendar page.")
        } actions: {
            if let s = engine?.links.calendar, let u = URL(string: s), !s.isEmpty {
                Link("Open the district's calendar", destination: u)
            }
        }
    }

    // MARK: - The month

    private var calendar: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text(school?.name ?? "The days that are the same at every school")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                monthHeader
                weekdayHeader
                grid
                if let selected { dayDetail(selected) }
                legend
            }
            .padding(.horizontal)
            .padding(.bottom, 32)
        }
    }

    private var monthHeader: some View {
        HStack {
            Button {
                shiftMonth(-1)
            } label: {
                Image(systemName: "chevron.left").padding(8)
            }
            .accessibilityLabel("Previous month")

            Spacer()
            Text(monthTitle)
                .font(.system(.title3, design: .serif).weight(.semibold))
                .monospacedDigit()
            Spacer()

            Button {
                shiftMonth(1)
            } label: {
                Image(systemName: "chevron.right").padding(8)
            }
            .accessibilityLabel("Next month")
        }
        .padding(.top, 8)
    }

    private var weekdayHeader: some View {
        HStack(spacing: 4) {
            ForEach(Array(["S", "M", "T", "W", "T", "F", "S"].enumerated()), id: \.offset) { _, d in
                Text(d)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var grid: some View {
        let days = monthDays()
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7),
                         spacing: 4) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                if let day {
                    dayCell(day)
                } else {
                    Color.clear.frame(height: 46)
                }
            }
        }
    }

    private func dayCell(_ day: Date) -> some View {
        let info = engine?.dayInfo(day, school: school)
        let kind = info?.kind ?? .unknown
        let isToday = cal.isDateInToday(day)
        let isSelected = selected.map { cal.isDate($0, inSameDayAs: day) } ?? false

        // A marked day is filled rather than dotted. A six-pixel dot is the
        // sort of thing you have to lean in for, and the whole point of a
        // month view is reading it at arm's length.
        let marked = colour(of: info) != .clear

        return Button {
            selected = isSelected ? nil : day
        } label: {
            Text("\(cal.component(.day, from: day))")
                .font(.system(.callout, design: .rounded)
                        .weight(marked || isToday ? .semibold : .regular))
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(marked ? colour(of: info) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(isSelected ? Color.primary.opacity(0.55)
                                : isToday ? Color.accentColor : .clear,
                                lineWidth: isSelected ? 2 : 1.6)
                )
                .foregroundStyle(marked ? Color.white
                                 : kind == .weekend ? Color.secondary : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText(day, kind: kind, info: info))
    }

    /// Only the days that are not a normal full day get a dot. A calendar
    /// where everything is coloured says nothing.
    private func colour(for kind: DayKind) -> Color {
        switch kind {
        case .closed:         return Color(red: 0.631, green: 0.192, blue: 0.161)
        case .earlyDismissal: return Color(red: 0.698, green: 0.412, blue: 0.086)
        case .delayedOpening: return Color(red: 0.627, green: 0.498, blue: 0.075)
        case .check:          return Color(red: 0.388, green: 0.298, blue: 0.494)
        default:              return .clear
        }
    }

    /// A day with school on it is not coloured like one that may be off.
    private func colour(of info: AnswerEngine.DayInfo?) -> Color {
        info?.inSession == true ? colour(for: .earlyDismissal) : colour(for: info?.kind ?? .unknown)
    }

    /// The words are the engine's own, so that this page and the answers say
    /// the same thing about a day.
    private func label(_ info: AnswerEngine.DayInfo?) -> String {
        info?.label ?? label(for: .unknown)
    }

    private func label(for kind: DayKind) -> String {
        AnswerEngine.DayInfo(kind: kind, reason: "", entry: nil).label
    }

    private func accessibilityText(_ day: Date, kind: DayKind, info: AnswerEngine.DayInfo?) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = "EEEE, MMMM d"
        var s = f.string(from: day) + ", " + label(info)
        if let info, info.inSession, let say = info.entry?.say { s += ", " + say }
        else if let reason = info?.reason, !reason.isEmpty { s += ", " + reason }
        return s
    }

    // MARK: - The day you tapped

    private func dayDetail(_ day: Date) -> some View {
        let info = engine?.dayInfo(day, school: school)
        let entries = engine?.entries(on: day, school: school) ?? []
        let some = school == nil && info?.kind == .regular
            ? engine?.notEverySchool(on: day) ?? "" : ""
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = "EEEE, MMMM d, yyyy"

        return VStack(alignment: .leading, spacing: 8) {
            Text(f.string(from: day)).font(.subheadline.weight(.semibold))
            Text(label(info))
                .font(.caption)
                .foregroundStyle(colour(of: info) == .clear ? Color.secondary : colour(of: info))
            if let info, info.kind == .unknown {
                Text(info.reason.capitalizingFirst + ".").font(.footnote).foregroundStyle(.secondary)
                if let s = engine?.links.calendar, let u = URL(string: s), !s.isEmpty {
                    Link("Check the district's calendar", destination: u).font(.footnote)
                }
            } else if let info, info.alert == nil, let say = info.entry?.say {
                Text(say).font(.footnote).foregroundStyle(.secondary)
            } else if let info, !info.elsewhere.isEmpty {
                Text(info.elsewhereLine).font(.footnote).foregroundStyle(.secondary)
            } else if info?.alert != nil {
                // A closing that was announced is not on the calendar, and is why.
                Text(info?.reason.isEmpty == false ? info!.reason : "From an announcement.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !some.isEmpty {
                Text(some).font(.footnote).foregroundStyle(.secondary)
            } else if entries.isEmpty {
                Text("Nothing on the calendar for this day.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !entries.isEmpty {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
                    Text("• " + e.title).font(.footnote)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.09)))
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach([DayKind.closed, .earlyDismissal, .delayedOpening, .check], id: \.self) { k in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(colour(for: k))
                        .frame(width: 11, height: 11)
                    Text(label(for: k)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    // MARK: - Dates

    private var monthTitle: String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = "MMMM yyyy"
        return f.string(from: month)
    }

    private func shiftMonth(_ by: Int) {
        if let d = cal.date(byAdding: .month, value: by, to: month) {
            month = d
            selected = nil
        }
    }

    /// The month's days, padded with blanks so the first lands on its weekday.
    private func monthDays() -> [Date?] {
        guard let range = cal.range(of: .day, in: .month, for: month),
              let first = cal.date(from: cal.dateComponents([.year, .month], from: month))
        else { return [] }

        let leading = cal.component(.weekday, from: first) - 1   // Sunday = 0
        var out: [Date?] = Array(repeating: nil, count: leading)
        for d in range {
            if let day = cal.date(byAdding: .day, value: d - 1, to: first) { out.append(day) }
        }
        return out
    }
}
