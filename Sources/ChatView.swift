import PhotosUI
import SwiftUI

struct ChatView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var chat: ChatModel
    @AppStorage("claudeModel") private var model = AIModel.opus
    @AppStorage("claudeMayLook") private var claudeMayLook = true
    /// Бесплатный Gemini оставляет присланное себе, поэтому кадры он получает только с разрешения.
    @AppStorage("geminiMayLook") private var geminiMayLook = false
    /// Без ключа: запрос и ответ пользователь переносит через приложение Claude.
    @AppStorage("viaClaudeApp") private var viaApp = true
    @AppStorage("speechLanguage") private var language = "ru-RU"
    @State private var draft = ""
    @State private var settings = false
    @FocusState private var typing: Bool
    @Environment(\.openURL) private var openURL
    /// Службы, для которых пользователь согласился отправлять расшифровку речи и кадры. До 0.7 кадры не уходили, поэтому ключ новый.
    @AppStorage("montageConsent7") private var consent = ""
    @State private var asking: Asking?
    @State private var choosingSample = false
    @State private var pickedSample: PhotosPickerItem?

    /// Что сделать после согласия и какую просьбу вернуть в поле ввода при отказе.
    private struct Asking {
        let wish: String?
        let go: () -> Void
    }

    private var mayLook: Binding<Bool> { model.service == .claude ? $claudeMayLook : $geminiMayLook }
    private var ready: Bool { viaApp || chat.hasKey(model.service) }

    var body: some View {
        VStack(spacing: 8) {
            header
            if !typing || !ready { PlayerSurface(player: player.player).frame(height: 210) }
            if ready {
                transcript
                tools
                input
            } else {
                KeyForm(model: $model, viaApp: $viaApp).id(model.service)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, typing ? 8 : PageMenu.inset)
        // Речь разобрана не на том языке: разбираем заново, кадры при этом берутся готовые.
        .onChange(of: language) { _, _ in if let wish = chat.ready { montage(wish, always: true) } }
        .confirmationDialog("Отправить расшифровку речи?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { asked in
            Button("Отправлять в \(model.service.company)") {
                consent += " " + mark
                asked.go()
            }
            Button("Отмена", role: .cancel) { if let wish = asked.wish { draft = wish } }
        } message: { _ in
            Text(model.service == .gemini
                 ? "Для автомонтажа в Google уйдёт расшифровка всей речи из ваших видео, описание кадров и эмоций на лицах\(pictures). На бесплатном тарифе Google использует присланное, и его могут смотреть люди."
                 : "Для автомонтажа в Anthropic уйдёт расшифровка всей речи из ваших видео, описание кадров и эмоций на лицах\(pictures).")
        }
        .sheet(isPresented: $settings) { ChatSettings(model: $model, mayLook: mayLook, viaApp: $viaApp) }
        .photosPicker(isPresented: $choosingSample, selection: $pickedSample, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: pickedSample) { _, item in
            guard let item else { return }
            pickedSample = nil
            chat.learn(store: store) {
                guard let movie = try await item.loadTransferable(type: MovieFile.self) else { throw EditorError.noVideo }
                return movie.url
            }
        }
    }

    /// Согласие на кадры спрашиваем отдельно от согласия на расшифровку.
    private var mark: String { "(" + model.service.rawValue + (mayLook.wrappedValue ? "+кадры)" : ")") }
    /// Добавка к вопросу о согласии: кадры уходят, только если их показ включён.
    private var pictures: String { mayLook.wrappedValue ? ", до \(Sheet.limit) самих кадров" : "" }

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
            if ready {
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
                    if let reading = chat.reading {
                        ProgressView(value: reading.done) { Text(reading.text).foregroundStyle(.secondary) }
                    } else if chat.busy {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(status).foregroundStyle(.secondary)
                        }
                    } else if let answer = chat.unfinished {
                        Button("Продолжить") { chat.paste(answer, store: store, player: player) }.buttonStyle(.borderedProminent)
                    } else if let wish = chat.paused {
                        Button("Продолжить разбор") { montage(wish) }.buttonStyle(.borderedProminent)
                    } else if let wish = chat.ready {
                        if viaApp, !chat.sheets.isEmpty { SheetCard(pages: chat.sheets) }
                        Button(viaApp ? "Скопировать запрос и открыть Claude" : "Отправить в \(model.service.title)") { deliver(wish) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("deliver")
                    } else if viaApp {
                        if let correction = chat.correction {
                            Button("Попросить Claude исправить") { carry(correction) }.buttonStyle(.bordered)
                        } else if !chat.sheets.isEmpty {
                            // Запрос уже в Claude, а листы могли не прикрепиться.
                            ShareLink(items: chat.sheets) { Label("Поделиться листами с кадрами", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.bordered)
                        }
                    } else if chat.canRetry(with: model) {
                        Button("Продолжить") {
                            let go = { chat.retry(model: model, mayLook: mayLook.wrappedValue, store: store, player: player) }
                            if chat.carriesFootage { withConsent(nil, go) } else { go() }
                        }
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
            .onChange(of: chat.ready) { _, _ in withAnimation { proxy.scrollTo("end") } }
        }
        .frame(maxHeight: .infinity)
    }

    private var status: String {
        if viaApp { return "Применяю правки" }
        return chat.waiting ? "\(model.service.title) просит подождать, лимит на минуту" : "\(model.service.title) работает"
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
            if viaApp {
                Text("Напишите, что изменить. Kadr скопирует запрос и откроет Claude: вставьте его там, а готовый ответ скопируйте и вставьте сюда, правки применятся сразу. Ключ не нужен, тратятся лимиты вашей подписки Claude.")
                Text("Claude получит просьбу и описание проекта: тексты надписей, субтитров и маркеров, названия песен. Для автомонтажа и правок собранного им ролика — ещё расшифровку речи, краткое описание кадров, хода камеры и эмоций на лицах, а ещё листы с кадрами, если вы их прикрепите. Видео и звук в Claude не отправляются. Речь распознаёт телефон, а если модели для языка на нём нет — Apple.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(viaApp ? "Например:" : "Напишите, что изменить в ролике. Например:").foregroundStyle(.secondary)
            ForEach(["Автомонтаж, 20 секунд, динамично", "Убери первые две секунды", "Сделай цвет теплее и чуть контрастнее", "Добавь субтитры на русском",
                     "Поставь плавные переходы между клипами"], id: \.self) { hint in
                Button(hint) { draft = hint; typing = true }.buttonStyle(.bordered)
            }
            Button("Автомонтаж в ритме другого ролика") { choosingSample = true }
                .buttonStyle(.bordered)
                .disabled(chat.busy || store.project.clips.isEmpty)
        }
    }

    private var tools: some View {
        HStack(spacing: 4) {
            Button("Автомонтаж", systemImage: "wand.and.stars") {
                if took(text) { return }
                // Текст из поля ввода — пожелание к монтажу.
                let wish = text.isEmpty ? "Автомонтаж" : ChatModel.wantsMontage(text) ? text : "Автомонтаж: " + text
                draft = ""
                typing = false
                montage(wish)
            }
            .buttonStyle(.bordered)
            .disabled(chat.busy || store.project.clips.isEmpty)
            Menu {
                Picker("Речь в видео", selection: $language) {
                    Text("Речь на русском").tag("ru-RU")
                    Text("Речь на английском").tag("en-US")
                    Text("Речь на турецком").tag("tr-TR")
                }
            } label: { Text(language.prefix(2).uppercased()).font(.footnote.weight(.semibold)).frame(width: 38, height: 34).contentShape(Rectangle()) }
                .accessibilityLabel("Язык речи в видео")
                .disabled(chat.busy)
            sample
            Spacer()
            if viaApp {
                // Системная кнопка вставки: с ней iOS не спрашивает разрешение на чужой буфер обмена.
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in chat.paste(strings.joined(separator: "\n"), store: store, player: player) }
                }
                .disabled(chat.busy || store.project.clips.isEmpty)
            }
        }
        .font(.callout)
        .dynamicTypeSize(...DynamicTypeSize.large)   // крупнее четыре кнопки в строку не помещаются
    }

    /// Ролик-образец: из него берётся только ритм склеек.
    private var sample: some View {
        Menu {
            if let sample = store.project.template {
                Section("Образец: кадров \(sample.shots) за \(timeLabel(ticks(sample.length)))") {
                    Button("Другой образец", systemImage: "film") { choosingSample = true }
                    Button("Убрать образец", systemImage: "trash", role: .destructive) { store.edit { $0.template = nil } }
                }
            } else {
                Button("Взять ритм из другого ролика", systemImage: "film") { choosingSample = true }
            }
        } label: { Image(systemName: store.project.template == nil ? "film" : "film.fill").frame(width: 38, height: 34).contentShape(Rectangle()) }
            .accessibilityLabel("Образец ритма")
            .disabled(chat.busy || store.project.clips.isEmpty)
    }

    private var input: some View {
        HStack(alignment: .bottom) {
            TextField("Что изменить?", text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .accessibilityIdentifier("message")
                // Ответ Claude часто вставляют сюда, а не кнопкой «Вставить»: применяем его сразу.
                .onChange(of: draft) { _, _ in _ = took(text) }
            if chat.busy {
                Button { chat.stop() } label: { Image(systemName: "stop.circle.fill") }.accessibilityLabel("Остановить")
            } else {
                Button { send() } label: { Image(systemName: viaApp ? "arrow.up.forward.circle.fill" : "arrow.up.circle.fill") }
                    .disabled(text.isEmpty || store.project.clips.isEmpty)
                    .accessibilityLabel(viaApp ? "Скопировать запрос и открыть Claude" : "Отправить")
            }
        }
        .font(.title2)
    }

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Ответ Claude, вставленный в поле ввода, — это правки, а не новая просьба.
    private func took(_ message: String) -> Bool {
        guard !chat.busy, !store.project.clips.isEmpty, Handoff.isCarried(message) else { return false }
        draft = ""
        typing = false
        chat.paste(message, store: store, player: player)
        return true
    }

    private func send() {
        if took(text) { return }
        let message = text
        draft = ""
        typing = false
        // Правкам собранного ролика тоже нужен разбор: если он готов, это мгновенно.
        if ChatModel.wantsMontage(message) || (viaApp && !store.project.sources.isEmpty) {
            montage(message, pictures: ChatModel.rebuilds(message))
        } else if viaApp {
            carry(chat.handOff(message, store: store, player: player))
        } else {
            chat.send(message, model: model, mayLook: mayLook.wrappedValue, store: store, player: player)
        }
    }

    /// pictures — нужны ли листы: для «сделай титр жёлтым» выбирать кадры незачем.
    private func montage(_ wish: String, always: Bool = false, pictures: Bool = true) {
        withConsent(wish) {
            player.player.pause()
            chat.prepareMontage(wish, store: store, waits: viaApp, always: always, pictures: pictures && (viaApp || mayLook.wrappedValue)) { deliver(wish) }
        }
    }

    /// Расшифровка речи уходит службе по ключу только после согласия, для каждой службы отдельно.
    private func withConsent(_ wish: String?, _ go: @escaping () -> Void) {
        if viaApp || consent.contains(mark) || consent.contains("(" + model.service.rawValue + "+кадры)") { go() } else { asking = Asking(wish: wish, go: go) }
    }

    private func deliver(_ wish: String) {
        if took(text) { return }   // пока шёл разбор, в поле уже вставили готовый ответ
        // Клипы поправили, пока просьба ждала: на листах уже другие номера.
        if chat.outdated(store) { return montage(wish) }
        if viaApp {
            carry(chat.handOff(wish, montage: true, store: store, player: player), chat.sheets)
        } else {
            withConsent(nil) { chat.send(wish, model: model, mayLook: mayLook.wrappedValue, montage: true, store: store, player: player) }
        }
    }

    private func carry(_ prompt: String, _ sheets: [URL] = []) {
        UIPasteboard.general.string = prompt
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-fakeClaude") { return }   // тест остаётся в Kadr
        #endif
        Task {
            do {
                if !sheets.isEmpty { try await Sheet.keep(sheets) }
                openURL(Handoff.link)
            } catch {
                chat.warn("Листы не попали в «Фото»: \(error.localizedDescription). Отправьте их в Claude кнопкой «Поделиться», запрос уже скопирован.")
            }
        }
    }
}

/// Листы с кадрами перед отправкой: что увидит Claude и что с ними сделать.
private struct SheetCard: View {
    let pages: [URL]
    @State private var images: [UIImage] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                        Image(uiImage: image).resizable().scaledToFit().frame(height: 170).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .frame(height: 170)
            Text("Эти листы увидит Claude, по номерам он выберет моменты. Kadr положит их в «Фото» и скопирует запрос. В Claude:")
            Text("1. Вставьте запрос.\n2. Нажмите «+» и прикрепите последние фото, листов: \(pages.count).\n3. Отправьте, скопируйте ответ и вставьте его здесь.")
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sheets")
        .task {
            guard images.isEmpty else { return }   // карточка показывается снова, когда возвращаются на страницу
            var loaded: [UIImage] = []
            for page in pages {
                guard let image = UIImage(contentsOfFile: page.path), image.size.height > 0 else { continue }
                let small = CGSize(width: 510 * image.size.width / image.size.height, height: 510)
                loaded.append(await image.byPreparingThumbnail(ofSize: small) ?? image)
            }
            if !Task.isCancelled { images = loaded }
        }
    }
}

/// Нет ключа: выбор службы, сколько стоит, что отправляется, и поле для ключа.
private struct KeyForm: View {
    @EnvironmentObject private var chat: ChatModel
    @Binding var model: AIModel
    @Binding var viaApp: Bool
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
            return "В Anthropic отправляются ваши сообщения, описание проекта с текстом надписей и кадры, которые Claude попросит посмотреть. Для автомонтажа — ещё расшифровка речи, описание кадров и эмоций на лицах и листы с кадрами. Видео и звук целиком не отправляются. Просмотр кадров можно выключить в настройках чата."
        case .gemini:
            return "В Google отправляются ваши сообщения и описание проекта: тексты надписей, субтитров и маркеров, названия песен. На бесплатном тарифе Google использует их для улучшения своих продуктов, и их могут читать люди: не пишите личного. Автомонтаж отправляет туда же расшифровку всей речи из ваших видео, описание кадров и эмоций на лицах. Кадры не отправляются, пока вы не включите это в настройках чата."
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
                Button("Без ключа, через приложение Claude") { viaApp = true }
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
    @Binding var viaApp: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    choice("Приложение Claude", chosen: viaApp) { viaApp = true }
                } header: { Text("Claude по подписке") } footer: {
                    Text("Ключ не нужен, тратятся лимиты вашей подписки. Запрос и ответ вы переносите через буфер обмена.")
                }
                models(.claude, title: "Claude по ключу, платно", note: "При переходе между Claude и Gemini разговор начинается заново.")
                models(.gemini, title: "Gemini по ключу, бесплатно", note: "Лимит на день у каждой модели свой: кончился у одной, выберите другую.")
                if !viaApp {
                    Section {
                        Toggle("Показывать \(model.service.title) кадры", isOn: $mayLook)
                    } footer: {
                        Text(model.service == .claude
                             ? "Без этого он не видит картинку и правит цвет и композицию вслепую. Для автомонтажа он получит листы с кадрами всех исходников."
                             : "Без этого он правит цвет и композицию вслепую. Для автомонтажа он получит листы с кадрами всех исходников. На бесплатном тарифе Google оставляет кадры себе, и их могут увидеть люди.")
                    }
                }
                Section {
                    Button("Начать новый чат") { chat.reset(); dismiss() }
                    if !viaApp {
                        Button("Удалить ключ \(model.service.title)", role: .destructive) { chat.deleteKey(model.service); dismiss() }
                            .disabled(!chat.hasKey(model.service))
                            .accessibilityIdentifier("delete-key")
                    }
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
                choice(item.title, chosen: !viaApp && item == model) { model = item; viaApp = false }
            }
        } header: { Text(title) } footer: { Text(note) }
    }

    private func choice(_ title: String, chosen: Bool, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack {
                Text(title).foregroundStyle(.white)
                Spacer()
                if chosen { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
