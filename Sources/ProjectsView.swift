import SwiftUI

/// Начальный экран: все проекты.
struct ProjectsView: View {
    @EnvironmentObject private var store: ProjectStore
    let enter: () -> Void
    @State private var renamed: ProjectInfo?
    @State private var title = ""
    @State private var doomed: ProjectInfo?

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Проекты").font(.largeTitle.bold())
                Spacer()
                Button {
                    store.createProject()
                    enter()
                } label: {
                    Label("Новый", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("newproject")
            }
            if store.projects.isEmpty {
                ContentUnavailableView("Пока пусто", systemImage: "film.stack",
                                       description: Text("Создайте проект и добавьте в него видео."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 18) {
                        ForEach(store.projects) { card($0) }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.black)
        .alert("Название проекта", isPresented: Binding(get: { renamed != nil }, set: { if !$0 { renamed = nil } })) {
            TextField("Название", text: $title)
            Button("Сохранить") { if let renamed { store.renameProject(renamed.id, to: title) } }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Удалить проект?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                            titleVisibility: .visible) {
            Button("Удалить «\(doomed?.name ?? "")»", role: .destructive) { if let doomed { store.deleteProject(doomed.id) } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Вернуть его будет нельзя. Видео в «Фото» останутся.")
        }
    }

    private func card(_ info: ProjectInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                store.open(info.id)
                enter()
            } label: {
                ZStack {
                    if let cover = info.cover {
                        SourceFrame(file: cover.fileName, time: cover.inPoint)
                    } else {
                        Color.gray.opacity(0.25).overlay { Image(systemName: "film").foregroundStyle(.secondary) }
                    }
                }
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottomTrailing) {
                    Text(timeLabel(info.duration))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(info.name)
            .accessibilityIdentifier("project")
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(info.modified.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Menu {
                    Button("Переименовать", systemImage: "pencil") {
                        title = info.name
                        renamed = info
                    }
                    Button("Сделать копию", systemImage: "plus.square.on.square") { store.duplicateProject(info.id) }
                    Button("Удалить", systemImage: "trash", role: .destructive) { doomed = info }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 36, height: 36)
                }
                .accessibilityLabel("Действия с проектом")
            }
        }
    }
}

/// Возвращает к списку проектов. Стоит слева вверху на каждой странице.
struct HomeButton: View {
    @Environment(\.goHome) private var goHome

    var body: some View {
        Button { goHome() } label: { Image(systemName: "house") }
            .font(.title3)
            .accessibilityLabel("Проекты")
    }
}

private struct GoHomeKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var goHome: () -> Void {
        get { self[GoHomeKey.self] }
        set { self[GoHomeKey.self] = newValue }
    }
}
