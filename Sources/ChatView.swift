import SwiftUI

struct ChatView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var chat: ChatModel
    @AppStorage("claudeModel") private var model = ClaudeModel.opus
    @AppStorage("claudeMayLook") private var mayLook = true
    @State private var draft = ""
    @State private var settings = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 8) {
            header
            if !typing || !chat.hasKey { PlayerSurface(player: player.player).frame(height: 210) }
            if chat.hasKey {
                transcript
                input
            } else {
                KeyForm()
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, typing ? 8 : PageMenu.inset)
        .sheet(isPresented: $settings) { ChatSettings(model: $model, mayLook: $mayLook) }
    }

    private var header: some View {
        HStack {
            HomeButton().padding(.trailing, 12)
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo || chat.busy)
                .accessibilityLabel("Отменить")
            Button { player.togglePlay(duration: store.project.duration) } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(store.project.clips.isEmpty)
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
            .padding(.leading, 12)
            Spacer()
            if chat.spent > 0 {
                Text(String(format: "≈ $%.3f", chat.spent)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if chat.hasKey {
                Button { settings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Настройки чата")
                    .padding(.leading, 12)
            }
        }
        .font(.title3)
        .frame(height: 40)
    }

    // MARK: - Разговор

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if chat.entries.isEmpty { hints }
                    ForEach(chat.entries) { row($0) }
                    if chat.busy {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Claude работает").foregroundStyle(.secondary)
                        }
                    } else if chat.canRetry {
                        Button("Продолжить") { chat.retry(model: model, mayLook: mayLook, store: store, player: player) }
                            .buttonStyle(.bordered)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.entries.count) { _, _ in withAnimation { proxy.scrollTo("end") } }
            .onChange(of: chat.busy) { _, _ in withAnimation { proxy.scrollTo("end") } }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private func row(_ entry: ChatModel.Entry) -> some View {
        switch entry.kind {
        case .user:
            Text(entry.text)
                .padding(10)
                .background(.blue.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
        case .claude:
            Text(entry.text).textSelection(.enabled).accessibilityIdentifier("answer")
        case .action:
            Label(entry.text, systemImage: "checkmark")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("action")
        case .problem:
            Label(entry.text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
        }
    }

    private var hints: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Напишите, что изменить в ролике. Например:").foregroundStyle(.secondary)
            ForEach(["Убери первые две секунды", "Сделай цвет теплее и чуть контрастнее", "Добавь субтитры на русском",
                     "Поставь плавные переходы между клипами"], id: \.self) { hint in
                Button(hint) { draft = hint; typing = true }.buttonStyle(.bordered)
            }
        }
    }

    private var input: some View {
        HStack(alignment: .bottom) {
            TextField("Что изменить?", text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .accessibilityIdentifier("message")
            if chat.busy {
                Button { chat.stop() } label: { Image(systemName: "stop.circle.fill") }.accessibilityLabel("Остановить")
            } else {
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill") }
                    .disabled(text.isEmpty || store.project.clips.isEmpty)
                    .accessibilityLabel("Отправить")
            }
        }
        .font(.title2)
    }

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        let message = text
        draft = ""
        typing = false
        chat.send(message, model: model, mayLook: mayLook, store: store, player: player)
    }
}

/// Первый запуск: что это, сколько стоит, что отправляется, и поле для ключа.
private struct KeyForm: View {
    @EnvironmentObject private var chat: ChatModel
    @State private var key = ""
    @State private var problem: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Чат с Claude").font(.headline)
                Text("Напишите, что изменить, и Claude сам поправит монтаж. Нужен ваш ключ Anthropic API: его создают на platform.claude.com в разделе API Keys. Запросы оплачиваются с баланса API.")
                Text("В Anthropic отправляются ваши сообщения, описание проекта с текстом надписей и кадры, которые Claude попросит посмотреть. Видео и звук целиком не отправляются. Просмотр кадров можно выключить в настройках чата.")
                    .foregroundStyle(.secondary)
                SecureField("Ключ, начинается с sk-ant-", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("key")
                if let problem { Text(problem).foregroundStyle(.orange) }
                Button("Сохранить ключ") {
                    do { try chat.saveKey(key) } catch { problem = error.localizedDescription }
                    key = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(!key.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("sk-ant-"))
                Text("Ключ хранится в Keychain этого iPhone и отправляется только в Anthropic.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ChatSettings: View {
    @EnvironmentObject private var chat: ChatModel
    @Environment(\.dismiss) private var dismiss
    @Binding var model: ClaudeModel
    @Binding var mayLook: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Модель", selection: $model) { ForEach(ClaudeModel.allCases) { Text($0.title).tag($0) } }
                        .pickerStyle(.inline)
                        .labelsHidden()
                } header: { Text("Модель") }
                Section {
                    Toggle("Показывать Claude кадры", isOn: $mayLook)
                } footer: {
                    Text("Без этого он не видит картинку и правит цвет и композицию вслепую.")
                }
                Section {
                    Button("Начать новый чат") { chat.reset(); dismiss() }
                    Button("Удалить ключ", role: .destructive) { chat.deleteKey(); dismiss() }
                }
            }
            .navigationTitle("Чат с Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
        }
        .preferredColorScheme(.dark)
    }
}
