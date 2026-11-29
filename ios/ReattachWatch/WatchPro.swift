import Observation
import StoreKit

/// Reattach Pro is a universal purchase, but the Watch's entitlements can lag behind a purchase made on
/// iPhone, so the state the iPhone app sends over WatchConnectivity also counts.
@MainActor
@Observable
final class WatchPro {
    static let shared = WatchPro()

    private(set) var isPro = false
    private let productID = "tokyo.kumabook.tmux.reattach.pro"
    private let phoneProKey = "phonePro"
    private var ownsEntitlement = false
    private var updates: Task<Void, Never>?

    private init() {
        #if DEBUG
        isPro = true
        #else
        updates = Task { [weak self] in
            for await _ in Transaction.updates { await self?.refresh() }
        }
        isPro = UserDefaults.standard.bool(forKey: phoneProKey)
        Task { await refresh() }
        #endif
    }

    func refresh() async {
        #if !DEBUG
        var owned = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result, transaction.productID == productID,
               transaction.revocationDate == nil {
                owned = true
            }
        }
        ownsEntitlement = owned
        isPro = owned || UserDefaults.standard.bool(forKey: phoneProKey)
        #endif
    }

    func setPhonePro(_ phonePro: Bool) {
        #if !DEBUG
        UserDefaults.standard.set(phonePro, forKey: phoneProKey)
        isPro = ownsEntitlement || phonePro
        #endif
    }
}
