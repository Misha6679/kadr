import SwiftUI
import AVFoundation

@main
struct KadrApp: App {
    @StateObject private var store = ProjectStore()
    @StateObject private var player = PlayerModel()
    @StateObject private var exporter = Exporter()

    init() {
        // Звук в предпросмотре даже при выключенном звонке.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                CutView()
                    .tabItem { Label("Cut", systemImage: "scissors") }
                EditView()
                    .tabItem { Label("Edit", systemImage: "slider.horizontal.below.rectangle") }
                Text("Color появится на этапе 3")
                    .tabItem { Label("Color", systemImage: "circle.hexagongrid") }
            }
            .environmentObject(store)
            .environmentObject(player)
            .environmentObject(exporter)
            .onChange(of: store.project, initial: true) { _, project in
                player.load(project) { store.errorMessage = $0 }
            }
            .alert("Kadr", isPresented: Binding(
                get: { store.errorMessage != nil || exporter.message != nil },
                set: { if !$0 { store.errorMessage = nil; exporter.message = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.errorMessage ?? exporter.message ?? "")
            }
            .preferredColorScheme(.dark)
        }
    }
}
