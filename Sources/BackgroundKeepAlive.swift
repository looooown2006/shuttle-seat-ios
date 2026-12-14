import AVFoundation
import Foundation

@MainActor
final class BackgroundKeepAlive {
    private static let silentWavData = makeSilentWavData()

    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var retryTask: Task<Void, Never>?
    private var sessionActive = false
    private var isDesiredRunning = false
    private var generation: Int = 0
    var onRunningStateChanged: (@MainActor (Bool) -> Void)?
    private(set) var isRunning = false {
        didSet {
            if oldValue != isRunning {
                onRunningStateChanged?(isRunning)
            }
        }
    }

    deinit {
        retryTask?.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        player?.stop()
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func start() {
        isDesiredRunning = true
        if observers.isEmpty {
            generation &+= 1
            observeSessionEvents(generation: generation)
        }
        if isRunning && player?.isPlaying == true {
            return
        }
        retryTask?.cancel()
        retryTask = nil
        if !activateAndPlay(recreatePlayer: player == nil) {
            scheduleRetry()
        }
    }

    func stop() {
        isDesiredRunning = false
        generation &+= 1
        retryTask?.cancel()
        retryTask = nil
        removeObservers()
        player?.stop()
        player = nil
        isRunning = false
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func removeObservers() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func activateAndPlay(recreatePlayer: Bool) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            sessionActive = true
            if !recreatePlayer, let existing = player {
                if existing.isPlaying || existing.play() {
                    isRunning = true
                    return true
                }
            }
            player?.stop()
            player = nil
            let p = try AVAudioPlayer(data: Self.silentWavData, fileTypeHint: AVFileType.wav.rawValue)
            p.numberOfLoops = -1
            // PCM samples are all zeros (silent); non-zero gain avoids iOS treating stream as muted.
            p.volume = 0.01
            p.prepareToPlay()
            guard p.play() else {
                p.stop()
                isRunning = false
                return false
            }
            player = p
            isRunning = true
            return true
        } catch {
            player?.stop()
            player = nil
            isRunning = false
            return false
        }
    }

    private func scheduleRetry() {
        guard isDesiredRunning else { return }
        retryTask?.cancel()
        let expectedGeneration = generation
        retryTask = Task { @MainActor [weak self] in
            let backoffSeconds: [UInt64] = [1, 2, 4, 8, 15]
            for delay in backoffSeconds {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard let self, !Task.isCancelled,
                      self.isDesiredRunning,
                      self.generation == expectedGeneration,
                      self.player?.isPlaying != true else { return }
                if self.activateAndPlay(recreatePlayer: true) {
                    return
                }
            }
        }
    }

    private func resumeIfRunning(expectedGeneration: Int) {
        guard isDesiredRunning, generation == expectedGeneration else { return }
        retryTask?.cancel()
        retryTask = nil
        if !activateAndPlay(recreatePlayer: false) {
            scheduleRetry()
        }
    }

    private func handleMediaServicesReset(expectedGeneration: Int) {
        guard isDesiredRunning, generation == expectedGeneration else { return }
        // Media daemon was reset by iOS; drop invalidated player without deactivating reset session.
        retryTask?.cancel()
        retryTask = nil
        player?.stop()
        player = nil
        sessionActive = false
        isRunning = false
        if !activateAndPlay(recreatePlayer: true) {
            scheduleRetry()
        }
    }

    private func observeSessionEvents(generation expectedGeneration: Int) {
        removeObservers()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                switch type {
                case .began:
                    self.isRunning = false
                case .ended:
                    self.resumeIfRunning(expectedGeneration: expectedGeneration)
                @unknown default:
                    break
                }
            }
        }

        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration, self.isDesiredRunning,
                      self.player?.isPlaying != true else { return }
                self.resumeIfRunning(expectedGeneration: expectedGeneration)
            }
        }

        let mediaReset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset(expectedGeneration: expectedGeneration)
            }
        }

        observers = [interruption, routeChange, mediaReset]
    }

    /// Generates a 1-second 8kHz 16-bit mono silent PCM WAV in memory (no bundled audio file needed).
    private nonisolated static func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
