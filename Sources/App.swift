import SwiftUI
import AVFoundation

@main
struct KadrApp: App {
    @StateObject private var store = ProjectStore()
    @StateObject private var player = PlayerModel()
    @StateObject private var exporter = Exporter()
    @StateObject private var plugins = PluginLibrary()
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
        // У кого ключ уже есть, остаётся со своей службой; остальным чат сразу доступен через приложение Claude.
        UserDefaults.standard.register(defaults: ["viaClaudeApp": !ChatService.allCases.contains { chat.hasKey($0) }])
        return chat
    }

    var body: some Scene {
        WindowGroup {
            Root()
                .environmentObject(store)
                .environmentObject(player)
                .environmentObject(exporter)
                .environmentObject(chat)
                .environmentObject(plugins)
                .preferredColorScheme(.dark)
        }
    }
}

/// Список проектов, а поверх него — открытый проект.
private struct Root: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var exporter: Exporter
    @EnvironmentObject private var chat: ChatModel
    @State private var home = true
    @State private var page = Page.cut
    @State private var keyboard = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            if home {
                ProjectsView { home = false }
            } else {
                editor
            }
        }
        .environment(\.goHome) {
            player.player.pause()
            home = true
        }
        .onChange(of: store.currentID) { _, _ in
            // Разговор и место воспроизведения относятся к прежнему проекту.
            player.player.pause()
            player.seek(0)
            chat.reset()
        }
        .onChange(of: phase) { _, now in
            // В фоне система не даёт разбирать кадры. Готовое сохранено, дальше продолжим с этого места.
            if now == .background, chat.reading != nil { chat.stop() }
        }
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
    }

    /// Системная панель вкладок скрыта: вместо неё сворачиваемое меню, поэтому видео не меняет размер.
    private var editor: some View {
        TabView(selection: $page) {
            CutView().toolbar(.hidden, for: .tabBar).tag(Page.cut)
            EditView().toolbar(.hidden, for: .tabBar).tag(Page.edit)
            ColorView().toolbar(.hidden, for: .tabBar).tag(Page.color)
            ChatView().toolbar(.hidden, for: .tabBar).tag(Page.chat)
        }
        // Другой проект начинается с чистых страниц: выделение и открытые панели к нему не относятся.
        .id(store.currentID)
        .overlay { if !keyboard { PageMenu(page: $page) } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboard = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboard = false }
    }
}
