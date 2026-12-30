//
//  ReportExport.swift
//  Leaf
//
//  Created by Lucas on 29/12/26.
//

import SwiftUI

// MARK: - Card background

extension EnvironmentValues {
    /// Whether the view is being drawn into the exported report.
    @Entry var isExportingReport = false
}

private struct ReportCardBackground: ViewModifier {
    @Environment(\.isExportingReport) private var isExporting

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)

        // The glass effect is not drawn in a PDF, so the export uses a border.
        if isExporting {
            content.overlay(shape.stroke(.gray.opacity(0.3)))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    /// The background of the report cards.
    func reportCardBackground() -> some View {
        modifier(ReportCardBackground())
    }
}

// MARK: - PDF

/// A generated report file, ready to be shared.
struct ExportedReport: Identifiable {
    let url: URL
    var id: URL { url }
}

/// One page of the report: a header followed by the cards.
struct ReportPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(AppFont.title2Emphasized)
                Text(subtitle)
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            }
            content
        }
        .padding()
        .frame(width: 500)
        .background(.white)
        .environment(\.isExportingReport, true)
        .environment(\.colorScheme, .light)
    }
}

enum ReportPDF {
    enum ExportError: Error {
        case couldNotCreateFile
    }

    /// Writes one A4 page for each view, shrinking it when it does not fit.
    @MainActor
    static func make(pages: [AnyView]) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "Relatorio-Leaf.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let margin: CGFloat = 24

        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw ExportError.couldNotCreateFile
        }

        for page in pages {
            ImageRenderer(content: page).render { size, draw in
                let scale = min(
                    (box.width - margin * 2) / size.width,
                    (box.height - margin * 2) / size.height
                )
                pdf.beginPDFPage(nil)
                // PDF coordinates start at the bottom, so this places the view at the top.
                pdf.translateBy(
                    x: (box.width - size.width * scale) / 2,
                    y: box.height - margin - size.height * scale
                )
                pdf.scaleBy(x: scale, y: scale)
                draw(pdf)
                pdf.endPDFPage()
            }
        }

        pdf.closePDF()
        return url
    }
}

/// The sheet that offers the generated file to the share menu.
struct ShareReportSheet: View {
    let report: ExportedReport

    var body: some View {
        VStack(spacing: 16) {
            Text("Relatório pronto")
                .font(AppFont.title2Emphasized)

            ShareLink(item: report.url) {
                Label("Compartilhar PDF", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .presentationDetents([.height(180)])
    }
}
