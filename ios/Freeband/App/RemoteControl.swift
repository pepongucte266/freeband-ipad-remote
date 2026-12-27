import Foundation

/// Forwards Band 10 "Find Phone" triggers over local Wi-Fi (HTTP) to the Windows BLE HID bridge.
/// Configure from BandOptionsView ("iPad Remote"). Logs go straight into BandLink's diagnostics log.
enum RemoteControl {
    static let enabledKey = "remoteControl.enabled"
    static let hostKey = "remoteControl.host"
    static let portKey = "remoteControl.port"
    static let tokenKey = "remoteControl.token"
    static let actionKey = "remoteControl.action"

    enum Action: String, CaseIterable, Identifiable {
        case playPause = "play_pause"
        case nextTrack = "next_track"
        case prevTrack = "prev_track"
        case volUp = "vol_up"
        case volDown = "vol_down"
        case seekForward = "seek_forward"
        case seekBackward = "seek_backward"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .playPause: return "Play / Pause"
            case .nextTrack: return "Next Track"
            case .prevTrack: return "Previous Track"
            case .volUp: return "Volume Up"
            case .volDown: return "Volume Down"
            case .seekForward: return "Seek +10s"
            case .seekBackward: return "Seek -10s"
            }
        }
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static var host: String {
        (UserDefaults.standard.string(forKey: hostKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var port: Int {
        let raw = UserDefaults.standard.integer(forKey: portKey)
        return (1...65535).contains(raw) ? raw : 8080
    }

    static var token: String {
        (UserDefaults.standard.string(forKey: tokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var selectedAction: Action {
        Action(rawValue: UserDefaults.standard.string(forKey: actionKey) ?? "") ?? .playPause
    }

    /// Sends a single command with 1 retry on transient network errors.
    static func send(_ action: Action? = nil, note: @escaping @MainActor (String) -> Void) {
        let chosen = action ?? selectedAction
        let targetHost = host
        let targetPort = port
        let authToken = token

        guard !targetHost.isEmpty else {
            Task { @MainActor in note("remote: missing laptop IP") }
            return
        }
        guard let url = URL(string: "http://\(targetHost):\(targetPort)/api/command") else {
            Task { @MainActor in note("remote: invalid URL http://\(targetHost):\(targetPort)") }
            return
        }

        Task {
            for attempt in 1...2 {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 2.5)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if !authToken.isEmpty {
                    request.setValue(authToken, forHTTPHeaderField: "X-Auth-Token")
                }
                request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": chosen.rawValue])

                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    await note("remote: \(chosen.rawValue) -> HTTP \(code) (try \(attempt))")
                    return
                } catch {
                    await note("remote: \(chosen.rawValue) failed (try \(attempt)): \(error.localizedDescription)")
                    if attempt == 1 {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
        }
    }
}
