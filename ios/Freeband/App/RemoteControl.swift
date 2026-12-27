import AVFoundation
import Foundation
import MediaPlayer

/// Forwards Band 10 controls to the Windows BLE HID bridge.
/// Transport priority:
///   1. Direct Bluetooth LE custom GATT (BridgeBleClient) - no Wi-Fi, no IP, no router issues!
///   2. Optional HTTP REST over local Wi-Fi fallback if BLE isn't ready and Laptop IP is configured.
/// Triggers:
///   1. Band 10 native Music Control screen (iOS AMS via MPRemoteCommandCenter + Xiaomi Protobuf 18/2)
///   2. Optional Volume button forwarding (AVAudioSession.outputVolume KVO, OFF by default)
///   3. Optional legacy Find Phone trigger (OFF by default so Find Phone rings normally!)
final class RemoteControl {
    static let shared = RemoteControl()

    static let enabledKey = "remoteControl.enabled"
    static let useBleKey = "remoteControl.useBle"
    static let useMusicKey = "remoteControl.useMusic"
    static let useVolumeKey = "remoteControl.useVolume"
    static let useFindPhoneKey = "remoteControl.useFindPhone"
    static let hostKey = "remoteControl.host"
    static let portKey = "remoteControl.port"
    static let tokenKey = "remoteControl.token"
    static let actionKey = "remoteControl.action"

    let ble = BridgeBleClient()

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

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Defaults to TRUE so iPhone talks straight to Laptop over Bluetooth LE.
    static var useBle: Bool {
        if UserDefaults.standard.object(forKey: useBleKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: useBleKey)
    }

    /// Defaults to TRUE so Band 10's native Music Control drives iPad YouTube.
    static var useMusic: Bool {
        if UserDefaults.standard.object(forKey: useMusicKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: useMusicKey)
    }

    /// Defaults to FALSE because observing outputVolume also changes iPhone media volume.
    static var useVolume: Bool { UserDefaults.standard.bool(forKey: useVolumeKey) }

    /// Defaults to FALSE so Find Phone works normally unless explicitly enabled.
    static var useFindPhone: Bool { UserDefaults.standard.bool(forKey: useFindPhoneKey) }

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

    private var silentPlayer: AVAudioPlayer?
    private var commandsInstalled = false
    private var isMediaActive = false
    private var volumeObservation: NSKeyValueObservation?
    private var lastOutputVolume: Float?
    private var logHandler: (@MainActor (String) -> Void)?
    private var lastProtoVolume: UInt64?

    private init() {}

    func syncMediaSession(note: @escaping @MainActor (String) -> Void) {
        logHandler = note
        ble.setActive(Self.isEnabled && Self.useBle, note: note)
        if Self.isEnabled && Self.useMusic {
            startMediaSession(note: note)
        } else {
            stopMediaSession(note: note)
        }
        syncVolumeObserver(note: note)
    }

    func syncVolumeObserver(note: @escaping @MainActor (String) -> Void) {
        logHandler = note
        let want = Self.isEnabled && Self.useMusic && Self.useVolume
        if want {
            guard volumeObservation == nil else { return }
            let session = AVAudioSession.sharedInstance()
            lastOutputVolume = session.outputVolume
            volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let self, let newVol = change.newValue else { return }
                guard Self.isEnabled && Self.useMusic && Self.useVolume else { return }
                let prev = self.lastOutputVolume ?? newVol
                self.lastOutputVolume = newVol
                let delta = newVol - prev
                guard abs(delta) > 0.001 else { return }
                let action: Action = delta > 0 ? .volUp : .volDown
                let handler = self.logHandler ?? { _ in }
                Task { @MainActor in handler("remote: [VOL] \(prev) -> \(newVol) => \(action.rawValue)") }
                Self.send(action, note: handler)
            }
            Task { @MainActor in note("remote: volume observer ON") }
        } else if volumeObservation != nil {
            volumeObservation?.invalidate()
            volumeObservation = nil
            lastOutputVolume = nil
            Task { @MainActor in note("remote: volume observer OFF") }
        }
    }

    func startMediaSession(note: @escaping @MainActor (String) -> Void) {
        logHandler = note
        guard !isMediaActive else {
            updateNowPlaying()
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)

            let wav = Self.makeSilentWav(seconds: 1, sampleRate: 8000)
            let player = try AVAudioPlayer(data: wav)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            silentPlayer = player
            isMediaActive = true
            installRemoteCommandsIfNeeded()
            updateNowPlaying()
            Task { @MainActor in note("remote: music session started (AMS ready)") }
        } catch {
            Task { @MainActor in note("remote: music session failed: \(error.localizedDescription)") }
        }
    }

    func stopMediaSession(note: @escaping @MainActor (String) -> Void) {
        guard isMediaActive else { return }
        silentPlayer?.stop()
        silentPlayer = nil
        isMediaActive = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        Task { @MainActor in note("remote: music session stopped") }
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "YouTube on iPad",
            MPMediaItemPropertyArtist: "Band 10 Remote",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPMediaItemPropertyPlaybackDuration: 60.0
        ]
    }

    private func installRemoteCommandsIfNeeded() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.playPause, label: "toggle")
            return .success
        }

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.playPause, label: "play")
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.playPause, label: "pause")
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.nextTrack, label: "next")
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.prevTrack, label: "prev")
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.seekForward, label: "skip+10")
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.triggerFromAMS(.seekBackward, label: "skip-10")
            return .success
        }
    }

    private func triggerFromAMS(_ action: Action, label: String) {
        guard Self.isEnabled && Self.useMusic else { return }
        let note = logHandler ?? { _ in }
        Task { @MainActor in note("remote: [AMS] \(label) -> \(action.rawValue)") }
        Self.send(action, note: note)
        updateNowPlaying()
    }

    /// Maps Xiaomi Protobuf Command{18,2} music(20).mediaKey(2).{key 1, volume 2}
    func handleProtoMediaKey(_ key: UInt64, volume: UInt64?, note: @escaping @MainActor (String) -> Void) {
        guard Self.isEnabled && Self.useMusic else { return }
        switch key {
        case 0, 1, 2:
            Task { @MainActor in note("remote: [18/2] key=\(key) -> play_pause") }
            Self.send(.playPause, note: note)
        case 3:
            Task { @MainActor in note("remote: [18/2] key=3 -> prev_track") }
            Self.send(.prevTrack, note: note)
        case 4:
            Task { @MainActor in note("remote: [18/2] key=4 -> next_track") }
            Self.send(.nextTrack, note: note)
        case 5:
            guard let targetVol = volume else { return }
            let action: Action
            if let prev = lastProtoVolume {
                action = targetVol > prev ? .volUp : (targetVol < prev ? .volDown : (targetVol >= 50 ? .volUp : .volDown))
            } else {
                action = targetVol >= 50 ? .volUp : .volDown
            }
            lastProtoVolume = targetVol
            Task { @MainActor in note("remote: [18/2] volume=\(targetVol) -> \(action.rawValue)") }
            Self.send(action, note: note)
        default:
            Task { @MainActor in note("remote: [18/2] unhandled key=\(key)") }
        }
    }

    private static func makeSilentWav(seconds: Int, sampleRate: Int) -> Data {
        let numSamples = seconds * sampleRate
        let dataSize = numSamples * 2
        let fileSize = 36 + dataSize

        var data = Data()
        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(UInt32(fileSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        appendASCII("data")
        appendLE(UInt32(dataSize))
        data.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        return data
    }

    /// Sends over direct BLE first; falls back to Wi-Fi HTTP only if BLE isn't connected and IP is set.
    static func send(_ action: Action? = nil, note: @escaping @MainActor (String) -> Void) {
        let chosen = action ?? selectedAction
        let authToken = token

        if useBle {
            let sentOverBle = shared.ble.send(action: chosen.rawValue, token: authToken, note: note)
            if sentOverBle { return }
            if host.isEmpty { return } // queued for BLE auto-reconnect
        }

        sendHttp(chosen, note: note)
    }

    private static func sendHttp(_ chosen: Action, note: @escaping @MainActor (String) -> Void) {
        let targetHost = host
        let targetPort = port
        let authToken = token

        guard !targetHost.isEmpty else {
            Task { @MainActor in note("remote: BLE not ready & no laptop IP") }
            return
        }
        guard let url = URL(string: "http://\(targetHost):\(targetPort)/api/command") else {
            Task { @MainActor in note("remote: invalid URL http://\(targetHost):\(targetPort)") }
            return
        }

        Task {
            for attempt in 1...2 {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5.0)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if !authToken.isEmpty {
                    request.setValue(authToken, forHTTPHeaderField: "X-Auth-Token")
                }
                request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": chosen.rawValue])

                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    await note("remote: [HTTP] \(chosen.rawValue) -> \(code) (try \(attempt))")
                    return
                } catch {
                    await note("remote: [HTTP] \(chosen.rawValue) failed (try \(attempt)): \(error.localizedDescription)")
                    if attempt == 1 {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
        }
    }
}
