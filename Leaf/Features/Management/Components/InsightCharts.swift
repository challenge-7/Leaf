//
//  InsightCharts.swift
//  Leaf
//
//  Created by Lucas on 29/12/26.
//

import SwiftUI
import Charts
import CloudKit

/// Completion history of the last 4 weeks.
struct CompletionInsights {
    struct Week: Identifiable {
        let start: Date
        let count: Int
        var id: Date { start }
    }

    struct Weekday: Identifiable {
        let name: String
        let count: Int
        var id: String { name }
    }

    let weeks: [Week]
    /// Completions per day of the week, from Monday to Sunday.
    let weekdays: [Weekday]

    static func load(context: HouseholdContext, timeZone: TimeZone) async throws -> CompletionInsights {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone

        guard let current = calendar.dateInterval(of: .weekOfYear, for: .now) else {
            throw CloudKitError.invalidDayInterval
        }
        let starts = (-3...0).compactMap {
            calendar.date(byAdding: .weekOfYear, value: $0, to: current.start)
        }

        let completions = try await fetch(
            CKQuery(
                recordType: "Completion",
                predicate: NSPredicate(
                    format: "completedAt >= %@ AND completedAt < %@",
                    starts[0] as NSDate,
                    current.end as NSDate
                )
            ),
            keys: ["completedAt"],
            context: context
        )
        var perWeek: [Date: Int] = [:]
        var perWeekday: [Int: Int] = [:]

        for completion in completions {
            guard let date = completion["completedAt"] as? Date,
                  let week = calendar.dateInterval(of: .weekOfYear, for: date) else { continue }
            perWeek[week.start, default: 0] += 1
            perWeekday[calendar.component(.weekday, from: date), default: 0] += 1
        }

        // In Calendar, 1 is Sunday and 2 is Monday.
        let order = [(2, "seg"), (3, "ter"), (4, "qua"), (5, "qui"), (6, "sex"), (7, "sáb"), (1, "dom")]

        return CompletionInsights(
            weeks: starts.map { Week(start: $0, count: perWeek[$0] ?? 0) },
            weekdays: order.map { Weekday(name: $0.1, count: perWeekday[$0.0] ?? 0) }
        )
    }

    /// Runs a query in the household zone and reads all of its pages.
    private static func fetch(_ query: CKQuery, keys: [String], context: HouseholdContext) async throws -> [CKRecord] {
        var page = try await context.database.records(
            matching: query,
            inZoneWith: context.zoneID,
            desiredKeys: keys
        )
        var records = page.matchResults.compactMap { try? $0.1.get() }

        while let cursor = page.queryCursor {
            page = try await context.database.records(continuingMatchFrom: cursor, desiredKeys: keys)
            records += page.matchResults.compactMap { try? $0.1.get() }
        }
        return records
    }
}

// MARK: - Cards

private struct InsightCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(AppFont.bodyEmphasized)
            content
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// How much of the week's work is done.
struct WeeklyProgressRing: View {
    let completed: Int
    let total: Int
    let color: Color

    var body: some View {
        InsightCard(title: "Progresso da semana") {
            if total == 0 {
                Text("Nenhuma tarefa nesta semana.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ZStack {
                    Circle()
                        .stroke(color.opacity(0.25), lineWidth: 24)
                    Circle()
                        .trim(from: 0, to: Double(completed) / Double(total))
                        .stroke(color, style: StrokeStyle(lineWidth: 24, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 2) {
                        Text("\(completed) de \(total)")
                            .font(AppFont.title2Emphasized)
                        Text("concluídas")
                            .font(AppFont.caption1)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(height: 220)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Completions in each of the last 4 weeks.
struct WeeklyEvolutionChart: View {
    let weeks: [CompletionInsights.Week]
    let color: Color
    let timeZone: TimeZone

    var body: some View {
        InsightCard(title: "Últimas 4 semanas") {
            Chart(weeks) { week in
                LineMark(
                    x: .value("Semana", label(for: week.start)),
                    y: .value("Concluídas", week.count)
                )
                .foregroundStyle(color)

                PointMark(
                    x: .value("Semana", label(for: week.start)),
                    y: .value("Concluídas", week.count)
                )
                .foregroundStyle(color)
                .annotation(position: .top) {
                    Text("\(week.count)")
                        .font(AppFont.caption1)
                }
            }
            .frame(height: 220)

            Text("Conclusões por semana. A atual ainda está em andamento.")
                .font(AppFont.caption1)
                .foregroundStyle(.secondary)
        }
    }

    /// The first day of the week, as "dd/MM".
    private func label(for date: Date) -> String {
        var style = Date.FormatStyle(locale: Locale(identifier: "pt_BR"), timeZone: timeZone)
        style = style.day(.twoDigits).month(.twoDigits)
        return date.formatted(style)
    }
}

/// On which days of the week the household completes the most tasks.
struct WeekdayChart: View {
    let weekdays: [CompletionInsights.Weekday]
    let color: Color

    private var highest: Int {
        weekdays.map(\.count).max() ?? 0
    }

    var body: some View {
        InsightCard(title: "Dias mais produtivos") {
            if highest == 0 {
                Text("Nenhuma tarefa concluída no período.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Chart(weekdays) { day in
                    BarMark(
                        x: .value("Dia", day.name),
                        y: .value("Concluídas", day.count)
                    )
                    .foregroundStyle(day.count == highest ? color : color.opacity(0.35))
                    .annotation(position: .top) {
                        Text("\(day.count)")
                            .font(AppFont.caption1)
                    }
                }
                .frame(height: 220)

                Text("Total de conclusões por dia nas últimas 4 semanas.")
                    .font(AppFont.caption1)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
