//
//  FavoriteDirectory.swift
//  Reattach
//

import Foundation
import Observation

@MainActor
@Observable
class FavoriteDirectoryManager {
    static let shared = FavoriteDirectoryManager()

    private(set) var directoriesByServer: [String: [String]] = [:]
    private let userDefaultsKey = "favoriteDirectories"

    private init() {
        if let data = UserDefaults.standard.data(forKey: userDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            directoriesByServer = decoded
        }
    }

    func directories(for serverID: String) -> [String] {
        directoriesByServer[serverID] ?? []
    }

    func contains(_ path: String, for serverID: String) -> Bool {
        directories(for: serverID).contains(path)
    }

    func canAdd(for serverID: String) -> Bool {
        directories(for: serverID).count < PurchaseManager.shared.directoryLimit
    }

    func add(_ path: String, for serverID: String) {
        guard canAdd(for: serverID), !contains(path, for: serverID) else { return }
        directoriesByServer[serverID, default: []].append(path)
        save()
    }

    func remove(_ path: String, for serverID: String) {
        directoriesByServer[serverID]?.removeAll { $0 == path }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(directoriesByServer) else { return }
        UserDefaults.standard.set(data, forKey: userDefaultsKey)
    }
}
