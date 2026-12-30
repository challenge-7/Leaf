//
//  CollaborationDonutChart.swift
//  Leaf
//
//  Created by Lucas on 21/12/26.
//

import SwiftUI
import Charts
import CloudKit

/// Card "Quem concluiu": how the week's completions are split between residents.
struct CollaborationDonutChart: View {
    let summary: CollaborationSummary
    let currentResidentID: ResidentProfile.ID

    @State private var selectedValue: Int?

    private struct Slice: Identifiable {
        let id: String
        let name: String
        let color: Color
        let count: Int
    }

    private var slices: [Slice] {
        var result = summary.contributions.map { item in
            Slice(
                id: item.id.recordName,
                name: item.id == currentResidentID ? "Você" : item.resident.name,
                color: Color(item.resident.color),
                count: item.completionCount
            )
        }
        if summary.unmatchedTotal > 0 {
            result.append(Slice(id: "unmatched", name: "Sem perfil", color: .gray, count: summary.unmatchedTotal))
        }
        return result
    }

    private var total: Int {
        slices.reduce(0) { $0 + $1.count }
    }

    /// The slice under the finger. The chart reports a position in the running sum.
    private var selected: Slice? {
        guard let selectedValue else { return nil }
        var sum = 0
        return slices.first { slice in
            sum += slice.count
            return slice.count > 0 && selectedValue <= sum
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quem concluiu essa semana")
                .font(AppFont.bodyEmphasized)

            if total == 0 {
                Text("Nenhuma tarefa concluída nesta semana.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                chart
                ForEach(slices) { slice in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(slice.color)
                            .frame(width: 10, height: 10)
                        Text(slice.name)
                        Spacer()
                        Text("\(slice.count)")
                            .foregroundStyle(.secondary)
                    }
                    .font(AppFont.subheadline)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private var chart: some View {
        Chart(slices) { slice in
            SectorMark(
                angle: .value("Concluídas", slice.count),
                innerRadius: .ratio(0.65),
                angularInset: 1.5
            )
            .cornerRadius(4)
            .foregroundStyle(slice.color)
            .opacity(selected == nil || selected?.id == slice.id ? 1 : 0.4)
            .accessibilityLabel(slice.name)
            .accessibilityValue("\(slice.count) concluídas")
        }
        .chartAngleSelection(value: $selectedValue)
        .chartBackground { _ in
            VStack(spacing: 2) {
                Text("\(selected?.count ?? total)")
                    .font(AppFont.title2Emphasized)
                Text(selected?.name ?? "concluídas")
                    .font(AppFont.caption1)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 220)
    }
}
