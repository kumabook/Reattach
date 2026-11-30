//
//  NewWindowView.swift
//  Reattach
//

import SwiftUI

struct NewWindowView: View {
    private enum Choice: Hashable {
        case path(String)
        case home
        case custom
    }

    private struct Directory: Identifiable {
        let path: String
        let isCurrent: Bool
        var id: String { path }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var favorites = FavoriteDirectoryManager.shared
    @State private var sessionName: String
    @State private var choice: Choice
    @State private var customPath = ""
    @State private var isCreating = false
    @State private var creationError: String?
    @State private var showUpgrade = false
    @FocusState private var customPathFocused: Bool

    private let sessions: [Session]
    private let serverID: String
    private let currentTarget: String?
    private let onCreate: (_ target: String, _ cwd: String) async throws -> Void

    init(sessions: [Session], serverID: String, currentTarget: String?,
         onCreate: @escaping (_ target: String, _ cwd: String) async throws -> Void) {
        self.sessions = sessions
        self.serverID = serverID
        self.currentTarget = currentTarget
        self.onCreate = onCreate
        let current = sessions.first { session in
            session.windows.contains { window in window.panes.contains { $0.target == currentTarget } }
        }
        let session = current ?? sessions.first(where: \.attached) ?? sessions.first
        _sessionName = State(initialValue: session?.name ?? "")
        _choice = State(initialValue: Self.defaultChoice(in: session, currentTarget: currentTarget))
    }

    private var session: Session? {
        sessions.first { $0.name == sessionName }
    }

    private var currentPath: String? {
        Self.candidateDirectories(in: session, currentTarget: currentTarget).first { $0.isCurrent }?.path
    }

    private var favoriteDirectories: [String] {
        favorites.directories(for: serverID)
    }

    private var directories: [Directory] {
        Self.candidateDirectories(in: session, currentTarget: currentTarget)
            .filter { !favoriteDirectories.contains($0.path) }
    }

    private var trimmedCustomPath: String {
        customPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var requestedDirectory: String? {
        switch choice {
        case .path(let path): path
        case .home: "~"
        case .custom: trimmedCustomPath.isEmpty ? nil : trimmedCustomPath
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if sessions.count > 1 {
                    Section {
                        Picker(String(localized: "Session"), selection: $sessionName) {
                            ForEach(sessions) { session in
                                Text(session.name).tag(session.name)
                            }
                        }
                        .accessibilityIdentifier("newWindowSession")
                    }
                }
                if !favoriteDirectories.isEmpty {
                    Section(String(localized: "Favorites")) {
                        ForEach(favoriteDirectories, id: \.self) { path in
                            row(choice: .path(path), title: path,
                                subtitle: path == currentPath ? String(localized: "Current Pane") : nil,
                                favoritePath: path)
                        }
                    }
                }
                Section {
                    ForEach(directories) { directory in
                        row(choice: .path(directory.path), title: directory.path,
                            subtitle: directory.isCurrent ? String(localized: "Current Pane") : nil,
                            favoritePath: directory.path)
                    }
                    row(choice: .home, title: String(localized: "Home Directory"), subtitle: "~", favoritePath: nil)
                    row(choice: .custom, title: String(localized: "Other"), subtitle: nil, favoritePath: nil)
                    if choice == .custom {
                        HStack {
                            TextField(String(localized: "Path"), text: $customPath)
                                .textInputAutocapitalization(.never)
                                .keyboardType(.asciiCapable)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                                .focused($customPathFocused)
                                .accessibilityIdentifier("newWindowCustomPath")
                            if !trimmedCustomPath.isEmpty {
                                favoriteButton(path: trimmedCustomPath)
                            }
                        }
                    }
                } header: {
                    Text(String(localized: "Directory"))
                } footer: {
                    Text(String(localized: "The new window opens with your default shell in this directory."))
                }
            }
            .navigationTitle(String(localized: "New Window"))
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: sessionName) {
                choice = Self.defaultChoice(in: session, currentTarget: currentTarget)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), systemImage: "xmark") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Create"), systemImage: "checkmark") {
                        create()
                    }
                    .disabled(session == nil || requestedDirectory == nil || isCreating)
                    .accessibilityIdentifier("newWindowCreate")
                }
            }
            .interactiveDismissDisabled(isCreating)
            .alert(String(localized: "Create Window Failed"), isPresented: Binding(get: { creationError != nil }, set: { if !$0 { creationError = nil } })) {
                Button(String(localized: "OK")) { creationError = nil }
            } message: {
                Text(creationError ?? "")
            }
            .sheet(isPresented: $showUpgrade) {
                UpgradeView()
            }
        }
    }

    private func row(choice: Choice, title: String, subtitle: String?, favoritePath: String?) -> some View {
        HStack {
            Button {
                self.choice = choice
                customPathFocused = choice == .custom
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if self.choice == choice {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(self.choice == choice ? .isSelected : [])
            if let favoritePath {
                favoriteButton(path: favoritePath)
            }
        }
    }

    private func favoriteButton(path: String) -> some View {
        let isFavorite = favorites.contains(path, for: serverID)
        return Button {
            if isFavorite {
                favorites.remove(path, for: serverID)
            } else if favorites.canAdd(for: serverID) {
                favorites.add(path, for: serverID)
            } else {
                showUpgrade = true
            }
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"))
    }

    private func create() {
        guard let session, let cwd = requestedDirectory,
              let target = Self.target(in: session, currentTarget: currentTarget) else { return }
        isCreating = true
        Task {
            defer { isCreating = false }
            do {
                try await onCreate(target, cwd)
                dismiss()
            } catch {
                creationError = error.localizedDescription
            }
        }
    }

    private static func target(in session: Session, currentTarget: String?) -> String? {
        let panes = session.windows.flatMap(\.panes)
        if let currentTarget, panes.contains(where: { $0.target == currentTarget }) {
            return currentTarget
        }
        let window = session.windows.first(where: \.active) ?? session.windows.first
        return (window?.panes.first(where: \.active) ?? window?.panes.first)?.target
    }

    private static func candidateDirectories(in session: Session?, currentTarget: String?) -> [Directory] {
        guard let session else { return [] }
        let current = target(in: session, currentTarget: currentTarget)
        let panes = session.windows.flatMap(\.panes)
        let ordered = panes.filter { $0.target == current } + panes.filter { $0.target != current }
        var seen = Set<String>()
        return ordered.compactMap { pane in
            guard !pane.currentPath.isEmpty, seen.insert(pane.currentPath).inserted else { return nil }
            return Directory(path: pane.currentPath, isCurrent: pane.target == current)
        }
    }

    private static func defaultChoice(in session: Session?, currentTarget: String?) -> Choice {
        candidateDirectories(in: session, currentTarget: currentTarget).first.map { .path($0.path) } ?? .home
    }
}
