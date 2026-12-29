import SwiftUI

struct ChatView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var chat: ChatModel
    @AppStorage("claudeModel") private var model = AIModel.opus
    @AppStorage("claudeMayLook") private var claudeMayLook = true
    /// Бесплатный Gemini оставляет присланное себе, поэтому кадры он получает только с разрешения.
    @AppStorage("geminiMayLook") private var geminiMayLook = false
    @State private var draft = ""
    @State private var settings = false
    @FocusState private var typing: Bool

    private var mayLook: Binding<Bool> { model.service == .claude ? $claudeMayLook : $geminiMayLook }
    private var hasKey: Bool { chat.hasKey(model.service) }

    var body: some View {
        VStack(spacing: 8) {
            header
            if !typing || !hasKey { PlayerSurface(player: player.player).frame(height: 210) }
            if hasKey {
                transcript
                input
            } else {
                KeyForm(model: $model).id(model.service)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, typing ? 8 : PageMenu.inset)
        .sheet(isPresented: $settings) { ChatSettings(model: $model, mayLook: mayLook) }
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
            if hasKey {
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
                            Text(chat.waiting ? "\(model.service.title) просит подождать, лимит на минуту" : "\(model.service.title) работает").foregroundStyle(.secondary)
                        }
                    } else if chat.canRetry(with: model) {
                        Button("Продолжить") { chat.retry(model: model, mayLook: mayLook.wrappedValue, store: store, player: player) }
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
        case .answer:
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
        chat.send(message, model: model, mayLook: mayLook.wrappedValue, store: store, player: player)
    }
}

/// Нет ключа: выбор службы, сколько стоит, что отправляется, и поле для ключа.
private struct KeyForm: View {
    @EnvironmentObject private var chat: ChatModel
    @Binding var model: AIModel
    @State private var key = ""
    @State private var problem: String?

    private var service: ChatService { model.service }
    private var about: String {
        switch service {
        case .claude:
            return "Напишите, что изменить, и Claude сам поправит монтаж. Нужен ваш ключ Anthropic API. Запросы оплачиваются с баланса API."
        case .gemini:
            return "Напишите, что изменить, и Gemini от Google сам поправит монтаж. Ключ бесплатный, карта не нужна, но число запросов в день ограничено. Google разрешает этот доступ с 18 лет."
        }
    }
    private var privacy: String {
        switch service {
        case .claude:
            return "В Anthropic отправляются ваши сообщения, описание проекта с текстом надписей и кадры, которые Claude попросит посмотреть. Видео и звук целиком не отправляются. Просмотр кадров можно выключить в настройках чата."
        case .gemini:
            return "В Google отправляются ваши сообщения и описание проекта: тексты надписей, субтитров и маркеров, названия песен. На бесплатном тарифе Google использует их для улучшения своих продуктов, и их могут читать люди: не пишите личного. Кадры не отправляются, пока вы не включите это в настройках чата."
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Кто отвечает", selection: Binding(get: { service }, set: { model = $0.models[0] })) {
                    ForEach(ChatService.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(about)
                Text(privacy).foregroundStyle(.secondary)
                Link("Создать ключ на сайте \(service.company)", destination: service.keyPage)
                SecureField(service == .claude ? "Ключ, начинается с sk-ant-" : "Ключ Gemini API", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("key")
                if let problem { Text(problem).foregroundStyle(.orange) }
                Button("Сохранить ключ") {
                    do { try chat.saveKey(key, for: service) } catch { problem = error.localizedDescription }
                    key = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(!service.accepts(key))
                Text("Ключ хранится в Keychain этого iPhone и отправляется только в \(service.company).")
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
    @Binding var model: AIModel
    @Binding var mayLook: Bool

    var body: some View {
        NavigationStack {
            Form {
                models(.claude, title: "Claude, платно", note: "При переходе между Claude и Gemini разговор начинается заново.")
                models(.gemini, title: "Gemini, бесплатно", note: "Лимит на день у каждой модели свой: кончился у одной, выберите другую.")
                Section {
                    Toggle("Показывать \(model.service.title) кадры", isOn: $mayLook)
                } footer: {
                    Text(model.service == .claude
                         ? "Без этого он не видит картинку и правит цвет и композицию вслепую."
                         : "Без этого он правит цвет и композицию вслепую. На бесплатном тарифе Google оставляет кадры себе, и их могут увидеть люди.")
                }
                Section {
                    Button("Начать новый чат") { chat.reset(); dismiss() }
                    Button("Удалить ключ \(model.service.title)", role: .destructive) { chat.deleteKey(model.service); dismiss() }
                        .disabled(!chat.hasKey(model.service))
                        .accessibilityIdentifier("delete-key")
                }
            }
            .navigationTitle("Настройки чата")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { dismiss() } }
        }
        .preferredColorScheme(.dark)
    }

    private func models(_ service: ChatService, title: String, note: String) -> some View {
        Section {
            ForEach(service.models) { item in
                Button { model = item } label: {
                    HStack {
                        Text(item.title).foregroundStyle(.white)
                        Spacer()
                        if item == model { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityAddTraits(item == model ? .isSelected : [])
            }
        } header: { Text(title) } footer: { Text(note) }
    }
}
