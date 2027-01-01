import Foundation

/// UserDefaults adapter keyed by "CameraKit.CameraSettings" (07-settings.md §Persistence).
///
/// All members are static so the engine actor can call them from a detached Task
/// without violating strict concurrency (UserDefaults is Sendable in practice).
enum SettingsPersistence {
    static let key = "CameraKit.CameraSettings"

    static func save(_ settings: CameraSettings, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    /// Load persisted CameraSettings, stripping `wbMode = .manual` plus the gain triple.
    ///
    /// Calibration is a per-session intent: each launch should start in continuous
    /// AWB so a stale manual lock from a prior session doesn't sticky-tint the
    /// preview. `.auto` and `.locked` round-trip unchanged because those are
    /// explicit user choices.
    static func load(defaults: UserDefaults = .standard) -> CameraSettings? {
        guard let data = defaults.data(forKey: key) else { return nil }
        guard var settings = try? JSONDecoder().decode(CameraSettings.self, from: data) else {
            return nil
        }
        if settings.wbMode == .manual {
            settings.wbMode = nil
            settings.wbGainR = nil
            settings.wbGainG = nil
            settings.wbGainB = nil
        }
        return settings
    }

    // MARK: - Stage 04 — ProcessingParameters persistence
    // Key per architecture/07-settings.md §Persistence.
    // `.v2`: contrast convention changed from [0,2]/1.0-identity to
    // [-1,1]/0.0-identity. Bumping the key discards pre-change blobs so a stale
    // contrast=1.0 (old identity) isn't re-applied as max contrast under the new
    // scheme — users simply start at the new identity.
    static let processingKey = "CameraKit.ProcessingParameters.v2"

    /// The processing parameters and the white patch that they follow, stored as one value so
    /// that a launch never reads the one without the other.
    struct StoredProcessing: Codable {
        var parameters: ProcessingParameters
        var whitePatch: WhitePatch?

        private enum CodingKeys: String, CodingKey { case whitePatch }

        init(parameters: ProcessingParameters, whitePatch: WhitePatch?) {
            self.parameters = parameters
            self.whitePatch = whitePatch
        }

        // The patch is one more key beside those of the parameters.
        init(from decoder: any Decoder) throws {
            parameters = try ProcessingParameters(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            whitePatch = try c.decodeIfPresent(WhitePatch.self, forKey: .whitePatch)
        }

        func encode(to encoder: any Encoder) throws {
            try parameters.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(whitePatch, forKey: .whitePatch)
        }
    }

    static func saveProcessing(
        _ params: ProcessingParameters,
        whitePatch: WhitePatch? = nil,
        defaults: UserDefaults = .standard
    ) {
        let stored = StoredProcessing(parameters: params, whitePatch: whitePatch)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: processingKey)
    }

    static func loadStoredProcessing(defaults: UserDefaults = .standard) -> StoredProcessing? {
        guard let data = defaults.data(forKey: processingKey) else { return nil }
        return try? JSONDecoder().decode(StoredProcessing.self, from: data)
    }

    /// Load persisted `ProcessingParameters`.
    ///
    /// The key is **not** bumped for linear-normalization-stage: old `…v2` blobs
    /// predate the normalization fields, and `ProcessingParameters.init(from:)`
    /// decodes every field via `decodeIfPresent` with identity defaults — so a
    /// pre-normalization blob round-trips its brightness/contrast/saturation/gamma
    /// *values* instead of resetting, while new normalization fields come up at
    /// identity/disabled. The legacy black-balance is removed entirely (breaking,
    /// tasks.md §4): its persisted keys are ignored (not applied, not migrated) and
    /// the black point is calibrated fresh.
    static func loadProcessing(defaults: UserDefaults = .standard) -> ProcessingParameters? {
        loadStoredProcessing(defaults: defaults)?.parameters
    }
}
