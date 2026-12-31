import Foundation

/// Speech children need the user's home and locale, not Dict's credentials or interpreter/loader overrides.
/// Keep the same minimal allowlist as ClaudeCode; never forward the inherited PATH or HOME.
enum SpeechEnvironment {
    static func make(inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = ["HOME": NSHomeDirectory(),
                           "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        for name in ["USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL"] {
            environment[name] = inherited[name]
        }
        return environment
    }
}
