import SwiftUI
import AVFoundation

@main
struct KadrApp: App {
    @StateObject private var store = ProjectStore()
    @StateObject private var player = PlayerModel()
    @StateObject private var exporter = Exporter()
    @StateObject private var chat = KadrApp.makeChat()

    init() {
        // Звук в предпросмотре даже при выключенном звонке.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    @MainActor private static func makeChat() -> ChatModel {
        let chat = ChatModel()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-fakeClaude") { chat.client = .fake }
        #endif
        return chat
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                CutView()
                    .tabItem { Label("Cut", systemImage: "scissors") }
                EditView()
                    .tabItem { Label("Edit", systemImage: "slider.horizontal.below.rectangle") }
                ColorView()
                    .tabItem { Label("Color", systemImage: "circle.hexagongrid") }
                ChatView()
                    .tabItem { Label("Чат", systemImage: "bubble.left.and.text.bubble.right") }
            }
            .environmentObject(store)
            .environmentObject(player)
            .environmentObject(exporter)
            .environmentObject(chat)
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
