import Foundation

/// Where settings live: the standard defaults on the Mac; on iPhone the App Group's, so the app, its Action extension
/// and its Shortcuts intent see the same settings. Set once at launch, before anything reads a setting.
enum AppDefaults {
    nonisolated(unsafe) static var store: UserDefaults = .standard
}
