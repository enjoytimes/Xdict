import Foundation

/// Freezes the permitted capabilities for one phone lookup without changing saved preferences.
@MainActor
enum PhoneLookupServices {
    static func make(options: PhoneLookupOptions, engines: [Explainer.Engine],
                     settings: PhoneSettingsSnapshot? = nil) -> LookupServices {
        let settings = settings ?? PhoneSetup.refreshSharedSettings()
        let options = settings.trusted ? options : .localOnly
        var services = LookupServices.live
        // Capture all provider models at the request boundary, including any fallback provider.
        let models = settings.models
        services.transports.displayName = { engine in
            guard let name = models[engine] else { return engine.title }
            return "\(name)（\(engine.title)）"
        }
        services.transports.stream = { engine, system, user in
            PhoneEngines.stream(engine, system: system, user: user, model: models[engine])
        }
        services.transports.structured = { engine, system, user, schema in
            try await PhoneEngines.structured(engine, system: system, user: try await user(), schema: schema,
                                              model: models[engine])
        }
        return services.restricted(to: options, engines: engines, runtime: PhoneSetup.runtime)
    }
}
