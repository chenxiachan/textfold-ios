import SwiftUI
import TextFoldDuoLayout
import UniformTypeIdentifiers

@main
struct TextFoldNativeApp: App {
    var body: some Scene {
        WindowGroup { NativeLibraryView() }
    }
}

struct NativeLibraryView: View {
    private enum Sheet: String, Identifiable {
        case link, settings, trash
        var id: String { rawValue }
    }

    @AppStorage("readerAppearance") private var appearance = "system"
    @AppStorage("readerPanePreference") private var preference = DuoReaderPreference.adaptive.rawValue
    @SceneStorage("openedNativeDocument") private var lastOpened = ""
    @State private var library: NativeLibrary?
    @State private var path: [NativeEntry] = []
    @State private var entries: [NativeEntry] = []
    @State private var sheet: Sheet?
    @State private var importing = false
    @State private var working = false
    @State private var query = ""
    @State private var link = ""
    @State private var incomingLink: NativeReaderLink?
    @State private var renameTarget: NativeEntry?
    @State private var newName = ""
    @State private var error: String?

    private static let sharedLibrary = Result { try NativeLibrary.applicationSupport() }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if working { ProgressView("Importing document…") }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button("Dismiss message") { self.error = nil }
                    }
                }
                if entries.isEmpty, !working, error == nil {
                    ContentUnavailableView("Library is empty", systemImage: "books.vertical")
                }
                ForEach(entries.filter { entry in query.isEmpty || entry.displayTitle.localizedStandardContains(query) }) { entry in
                    NavigationLink(value: entry) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(entry.displayTitle).font(.headline)
                            if entry.isExample == true {
                                Text("Example").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text(entry.importedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 5)
                    }
                    .swipeActions {
                        Button("Trash", systemImage: "trash", role: .destructive) { trashEntry(entry) }
                    }
                    .contextMenu {
                        Button("Move to Trash", systemImage: "trash", role: .destructive) { trashEntry(entry) }
                        Button("Rename", systemImage: "pencil") {
                            newName = entry.displayTitle
                            renameTarget = entry
                        }
                    }
                }
            }
            .navigationTitle("TextFold")
            .searchable(text: $query, prompt: "Search library")
            .navigationDestination(for: NativeEntry.self) { entry in
                if let library {
                    NativeReaderHost(library: library, entry: entry,
                                     preference: DuoReaderPreference(rawValue: preference) ?? .adaptive,
                                     incomingLink: incomingLink.flatMap { entry.matches(paperID: $0.paper) ? $0 : nil })
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Trash", systemImage: "trash") { sheet = .trash }
                    Button("Settings", systemImage: "gearshape") { sheet = .settings }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Import HTML or JSON file", systemImage: "doc") { importing = true }
                        Button("Import share link", systemImage: "link") { sheet = .link }
                    } label: {
                        Label("Import", systemImage: "plus")
                    }
                    .disabled(working || library == nil)
                }
            }
        }
        .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        .task { await load() }
        .onChange(of: path) { _, value in
            lastOpened = value.last?.id.uuidString ?? ""
            if value.isEmpty { incomingLink = nil }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.html, .json, .data], allowsMultipleSelection: true) { result in
            Task { await importFiles(result) }
        }
        .onOpenURL { url in
            Task {
                if library == nil { await load() }
                if url.isFileURL {
                    await importFiles(.success([url]))
                } else if let action = TextFoldURL(url) {
                    switch action {
                    case .importShare(let shareURL):
                        await importShareLink(shareURL.absoluteString)
                    case .open(let readerLink):
                        await openLink(readerLink)
                    }
                }
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .trash:
                if let library {
                    NativeTrashView(library: library) { entries = try await library.entries() }
                }
            case .settings:
                NavigationStack {
                    Form {
                        Picker("Appearance", selection: $appearance) {
                            Text("System").tag("system")
                            Text("Light").tag("light")
                            Text("Dark").tag("dark")
                        }
                        Picker("Reader layout", selection: $preference) {
                            Text("Automatic").tag(DuoReaderPreference.adaptive.rawValue)
                            Text("Single panel").tag(DuoReaderPreference.singlePane.rawValue)
                        }
                    }
                    .navigationTitle("Settings")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { self.sheet = nil } } }
                }
            case .link:
                NavigationStack {
                    Form {
                        Section {
                            TextField("https://textfold-share.openshelf-pub.workers.dev/s/…", text: $link)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            Button("Import") {
                                let input = link
                                self.sheet = nil
                                Task { await importShareLink(input) }
                            }
                            .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } footer: {
                            Text("Paste a TextFold share link, or tap Add to my TextFold on a shared page.")
                        }
                    }
                    .navigationTitle("Import share link")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { self.sheet = nil } } }
                }
            }
        }
        .alert("Rename document", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Title", text: $newName)
            Button("Save") {
                guard let target = renameTarget, let library else { return }
                let name = newName
                Task {
                    do {
                        try await library.rename(target.id, to: name)
                        entries = try await library.entries()
                    } catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @MainActor private func openLink(_ link: NativeReaderLink) async {
        guard let library else { return }
        let matching = entries.filter { $0.matches(paperID: link.paper) }
        var entry = matching.first
        if let note = link.note {
            entry = nil
            for candidate in matching {
                do {
                    let opened = try await library.open(candidate.id)
                    let notes = try await opened.notes.load()
                    if notes.notes.contains(where: { $0.id == note }) {
                        entry = candidate
                        break
                    }
                } catch { continue }
            }
        }
        guard let entry else {
            error = "This TextFold link could not be opened. Import the document and its notes first."
            return
        }
        incomingLink = link
        path = [entry]
    }

    private func trashEntry(_ entry: NativeEntry) {
        guard let library else { return }
        Task {
            do {
                try await library.setTrashed(entry.id, true)
                entries = try await library.entries()
            } catch { self.error = error.localizedDescription }
        }
    }

    @MainActor private func load() async {
        guard library == nil else { return }
        do {
            let created = try Self.sharedLibrary.get()
            _ = try await created.example()
            entries = try await created.entries()
            library = created
            if let entry = entries.first(where: { $0.id.uuidString == lastOpened }) { path = [entry] }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func importFiles(_ result: Result<[URL], Error>) async {
        guard let library, !working else { return }
        working = true
        defer { working = false }
        do {
            let urls = try result.get()
            var imported: [NativeEntry] = []
            var issues: [String] = []
            for url in urls {
                do { imported += try await library.importFile(url) }
                catch { issues.append("\(url.lastPathComponent): \(error.localizedDescription)") }
            }
            entries = try await library.entries()
            error = issues.isEmpty ? nil : issues.joined(separator: "\n")
            if imported.count == 1, issues.isEmpty { path = imported }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func importShareLink(_ input: String) async {
        guard let library, !working else { return }
        working = true
        defer { working = false }
        do {
            let (html, canonical) = try await ShareLinkImporter().fetch(input)
            let entry = try await library.importSharedHTML(html, shareLink: canonical)
            entries = try await library.entries()
            path = [entry]
            link = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct NativeTrashView: View {
    let library: NativeLibrary
    let onRestore: () async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [NativeEntry] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error) }
                ForEach(entries) { entry in
                    HStack {
                        Text(entry.displayTitle)
                        Spacer()
                        Button("Restore") {
                            Task {
                                do {
                                    try await library.setTrashed(entry.id, false)
                                    entries = try await library.entries(inTrash: true)
                                    try await onRestore()
                                } catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                }
            }
            .overlay { if entries.isEmpty && error == nil { ContentUnavailableView("Trash is empty", systemImage: "trash") } }
            .navigationTitle("Trash")
            .toolbar { Button("Done") { dismiss() } }
            .task {
                do { entries = try await library.entries(inTrash: true) }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}
