import Foundation

/// Asks for an App Store review once, after the tenth permission request answered in the app.
enum ReviewPrompt {
    static let writeReviewURL = URL(string: "https://apps.apple.com/app/id6757171671?action=write-review")!
    static let threshold = 10
    private static let answeredKey = "answeredPermissionRequests"

    /// True only for the answer that reaches the threshold.
    static func recordAnswer(defaults: UserDefaults = .standard) -> Bool {
        let count = defaults.integer(forKey: answeredKey) + 1
        defaults.set(count, forKey: answeredKey)
        return count == threshold
    }
}
