import SwiftUI
import AVFoundation

@main
struct KadrApp: App {
    @StateObject private var store = ProjectStore()

    init() {
        // Звук в предпросмотре даже при выключенном звонке.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                CutView()
                    .tabItem { Label("Cut", systemImage: "scissors") }
                Text("Edit появится на этапе 2")
                    .tabItem { Label("Edit", systemImage: "slider.horizontal.below.rectangle") }
                Text("Color появится на этапе 3")
                    .tabItem { Label("Color", systemImage: "circle.hexagongrid") }
            }
            .environmentObject(store)
            .preferredColorScheme(.dark)
        }
    }
}
