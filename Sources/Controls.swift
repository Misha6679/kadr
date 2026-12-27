import SwiftUI

/// Строка со слайдером. begin вызывается один раз в начале жеста (для отмены).
struct SliderRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    var format = "%.2f"
    let begin: @MainActor () -> Void
    let change: @MainActor (Double) -> Void

    var body: some View {
        HStack {
            Text(title).frame(width: 92, alignment: .leading)
            Slider(value: Binding(get: { clamp(value, range.lowerBound, range.upperBound) }, set: { change($0) }), in: range,
                   onEditingChanged: { if $0 { begin() } })
                .accessibilityIdentifier(title)
            Text(String(format: format, value))
                .monospacedDigit()
                .frame(width: 46, alignment: .trailing)
        }
        .font(.caption)
    }
}

struct ExportButton: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var exporter: Exporter

    var body: some View {
        if let progress = exporter.progress {
            ProgressView(value: progress).frame(width: 90)
        } else {
            Button("Экспорт") {
                player.player.pause()
                let project = store.project
                Task { await exporter.export(project) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.project.clips.isEmpty)
        }
    }
}
