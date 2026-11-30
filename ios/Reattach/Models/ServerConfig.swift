//
//  ServerConfig.swift
//  Reattach
//

import Foundation
import Observation
import ReattachNoise

struct ServerConfig: Codable, Identifiable, Equatable {
    var id: String { deviceId }
    var serverURL: String
    var deviceToken: String
    var deviceId: String
    var deviceName: String
    var serverName: String  // User-friendly name for the server
    var registeredAt: Date
    var cfAccessClientId: String?
    var cfAccessClientSecret: String?
    var synchronizeSelection: Bool? = nil
    /// Set for servers reached through Reattach Relay, where `serverURL` is the relay's device URL.
    var machineKey: String? = nil
    /// Only held until the server list is saved, which moves it to `NoiseKeyStore`.
    var noisePrivateKey: String? = nil

    struct Relay {
        let url: URL
        let machineKey: Data
        let deviceKey: NoiseKeyPair
    }

    var relay: Relay? {
        guard let machineKey, let url = URL(string: serverURL), let key = Data(base64Encoded: machineKey),
              let privateKey = noisePrivateKey.flatMap({ Data(base64Encoded: $0) }) ?? NoiseKeyStore.load(for: deviceId),
              let deviceKey = try? NoiseKeyPair(privateKey: privateKey)
        else { return nil }
        return Relay(url: url, machineKey: key, deviceKey: deviceKey)
    }

    var isRelay: Bool { machineKey != nil }
}

@MainActor
@Observable
class ServerConfigManager {
    static let shared = ServerConfigManager()

    var servers: [ServerConfig] = []
    var activeServerId: String?
    var isDemoMode: Bool = false

    var activeServer: ServerConfig? {
        guard let id = activeServerId else { return servers.first }
        return servers.first { $0.id == id }
    }

    // Preserve existing synchronized behavior for configurations saved before
    // selection modes were introduced.
    var synchronizesSelection: Bool {
        get { activeServer?.synchronizeSelection ?? true }
        set {
            guard var server = activeServer else { return }
            server.synchronizeSelection = newValue
            updateServer(server)
        }
    }

    var isConfigured: Bool {
        isDemoMode || !servers.isEmpty
    }

    func enableDemoMode() {
        isDemoMode = true
        userDefaults.set(true, forKey: demoModeKey)
        PermissionWidgetBridge.synchronize(self)
    }

    func disableDemoMode() {
        isDemoMode = false
        userDefaults.removeObject(forKey: demoModeKey)
        PermissionWidgetBridge.synchronize(self)
    }

    private let userDefaults = UserDefaults.standard
    private let serversKey = "servers_config"
    private let activeServerKey = "active_server_id"
    private let demoModeKey = "demo_mode"

    private init() {
        loadConfig()
    }

    func loadConfig() {
        if let data = userDefaults.data(forKey: serversKey),
           let servers = try? JSONDecoder().decode([ServerConfig].self, from: data) {
            self.servers = servers
        }
        self.activeServerId = userDefaults.string(forKey: activeServerKey)
        self.isDemoMode = userDefaults.bool(forKey: demoModeKey)
        if servers.contains(where: { $0.noisePrivateKey != nil }) {
            save()
        } else {
            PermissionWidgetBridge.synchronize(self)
        }
    }

    private func save() {
        for index in servers.indices {
            guard let key = servers[index].noisePrivateKey.flatMap({ Data(base64Encoded: $0) }),
                  NoiseKeyStore.save(key, for: servers[index].deviceId) else { continue }
            servers[index].noisePrivateKey = nil
        }
        if let data = try? JSONEncoder().encode(servers) {
            userDefaults.set(data, forKey: serversKey)
        }
        userDefaults.set(activeServerId, forKey: activeServerKey)
        PermissionWidgetBridge.synchronize(self)
    }

    var canAddServer: Bool {
        servers.count < PurchaseManager.shared.serverLimit
    }

    func addServer(_ config: ServerConfig) {
        // Remove existing config with same deviceId if exists
        let isUpdate = servers.contains { $0.deviceId == config.deviceId }
        servers.removeAll { $0.deviceId == config.deviceId }

        // Check limit only for new servers
        if !isUpdate && !canAddServer {
            return
        }

        servers.append(config)

        // Set as active if it's the first server
        if activeServerId == nil {
            activeServerId = config.deviceId
        }
        save()
    }

    func removeServer(_ serverId: String) {
        if let relay = servers.first(where: { $0.id == serverId })?.relay, relay.url.isRelayDeviceURL,
           !servers.contains(where: { $0.id != serverId && $0.relay?.url == relay.url }) {
            Task { await RelayConnections.shared.detachSubscription(from: relay.url) }
        }
        RelayConnections.shared.disconnect(serverId)
        NoiseKeyStore.delete(for: serverId)
        servers.removeAll { $0.id == serverId }
        if activeServerId == serverId {
            activeServerId = servers.first?.id
        }
        save()
    }

    func updateServer(_ server: ServerConfig) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
            save()
        }
    }

    func setActiveServer(_ serverId: String) {
        guard servers.contains(where: { $0.id == serverId }) else { return }
        activeServerId = serverId
        save()
    }

    func clearAll() {
        servers.forEach { NoiseKeyStore.delete(for: $0.deviceId) }
        servers = []
        activeServerId = nil
        userDefaults.removeObject(forKey: serversKey)
        userDefaults.removeObject(forKey: activeServerKey)
        PermissionWidgetBridge.synchronize(self)
    }
}
