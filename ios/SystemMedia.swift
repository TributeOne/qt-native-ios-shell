// Lock screen, Control Center and audio session for the Qt prototype, bridged by
// systemmedia_ios.mm to the QML singleton `SystemMedia`.
//
// Layout: small platform protocols ("seams": audio session, Now Playing, remote commands,
// audio notifications) with one system adapter each, a pure mapping of AVAudioSession's
// interruption and route-change values, and `SystemMediaController` at the end, which wires
// the adapters to a placeholder player that plays bundled test tones. The adapters know
// nothing about Qt; only the controller is exported to Objective-C. No background task is
// needed: the `audio` background mode keeps a playing app alive.
import AVFAudio
import Foundation
import MediaPlayer
import UIKit

// MARK: - Locked

/// A value behind a lock, for the few places that share state across threads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

// MARK: - Seams

/// Whether the app's audio plays alone or mixes with other apps' audio.
enum SessionMode: Sendable {
    case exclusive
    case mixable
}

/// The app's audio session (`AVAudioSession` on iOS). Safe from any thread: the host calls
/// it on a thread of its own.
protocol AudioSessionPlatform: Sendable {
    /// Sets the category for `mode` without activating the session.
    func setCategory(_ mode: SessionMode) throws

    /// Activates the session.
    func activate() throws

    /// Whether another app plays audio right now.
    var isOtherAudioPlaying: Bool { get }

    /// Calls `handler` each time the system's media services were reset, which clears the
    /// session's category, for as long as the process runs. Called once; `handler` runs on
    /// the thread that posts the notification (the main thread on iOS).
    func observeMediaServicesReset(_ handler: @escaping @Sendable () -> Void)
}

/// The system's Now Playing (`MPNowPlayingInfoCenter` on iOS). Safe from any thread.
protocol NowPlayingPlatform: Sendable {
    /// Shows `info`; nil clears what is shown.
    func show(_ info: NowPlayingInfo?)
}

/// The system's remote commands (`MPRemoteCommandCenter` on iOS): the lock screen, the
/// Control Center, headphone buttons. Safe from any thread; `handler` runs on the main
/// thread and answers whether the command was carried out.
protocol RemoteCommandPlatform: Sendable {
    func install(handler: @escaping @Sendable (RemoteCommand) -> Bool)
    func uninstall()
}

/// The audio session's notifications (`AVAudioSession.interruptionNotification` and
/// `routeChangeNotification` on iOS), with their raw values. Safe from any thread; the
/// callbacks run on the thread that posts the notification.
protocol AudioNotificationSource: Sendable {
    /// `onInterruption` gets the raw `AVAudioSession.InterruptionType` and, when the
    /// notification carries one, the raw `InterruptionOptions`; `onRouteChange` gets the
    /// raw `RouteChangeReason`.
    func start(
        onInterruption: @escaping @Sendable (_ rawType: UInt, _ rawOptions: UInt?) -> Void,
        onRouteChange: @escaping @Sendable (_ rawReason: UInt) -> Void
    )
    func stop()
}

/// What the system's Now Playing shows: the item, where playback stands and the item's
/// place in the queue.
struct NowPlayingInfo: Equatable, Sendable {
    var title: String
    var artist: String?
    var durationSeconds: Double?
    var elapsedSeconds: Double
    /// 1 while playing, else 0.
    var rate: Double
    // optional, the Qt side passes no queue; nil leaves the keys out
    var queueIndex: Int?
    var queueCount: Int?
    // cover image for the lock screen and Control Center
    var artwork: UIImage?
}

/// A command of the system's remote controls.
enum RemoteCommand: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
    case stop
    /// To this position of the current item.
    case seek(seconds: Double)
}

// MARK: - Mapping

/// An audio session interruption as the player sees it.
enum Interruption: Equatable, Sendable {
    case began(pause: Bool)
    case ended(shouldResume: Bool)
}

enum HostMapping {
    /// `AVAudioSession.InterruptionType`: began is 1, ended is 0 (AVAudioSessionTypes.h).
    static let interruptionBegan: UInt = 1
    static let interruptionEnded: UInt = 0
    /// `AVAudioSession.InterruptionOptions.shouldResume`.
    static let interruptionShouldResume: UInt = 1
    /// `AVAudioSession.RouteChangeReason.oldDeviceUnavailable`: headphones unplugged, a
    /// Bluetooth device gone.
    static let routeOldDeviceUnavailable: UInt = 2

    /// An `AVAudioSession` interruption: a begin pauses, an end resumes when the system says
    /// so. Nil for a type this does not know.
    static func interruption(rawType: UInt, rawOptions: UInt?) -> Interruption? {
        switch rawType {
        case interruptionBegan:
            return .began(pause: true)
        case interruptionEnded:
            let shouldResume = (rawOptions ?? 0) & interruptionShouldResume != 0
            return .ended(shouldResume: shouldResume)
        default:
            return nil
        }
    }

    /// Whether a route change takes the output away (unplugged headphones), which pauses.
    static func isBecomingNoisy(rawReason: UInt) -> Bool {
        rawReason == routeOldDeviceUnavailable
    }
}

// MARK: - System adapters

/// `AVAudioSession`, which is safe from any thread: category `.playback` with mode
/// `.default`, mixable with other apps' audio only when asked to. Keeps the
/// observer of the media services' reset for as long as it lives (the process, for
/// the shared controller).
final class SystemAudioSession: AudioSessionPlatform {
    private let resetObserver = Locked<(any NSObjectProtocol)?>(nil)

    func setCategory(_ mode: SessionMode) throws {
        let options: AVAudioSession.CategoryOptions =
            switch mode {
            case .exclusive: []
            case .mixable: [.mixWithOthers]
            }
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: options)
    }

    func activate() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    var isOtherAudioPlaying: Bool {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    /// Apple posts `mediaServicesWereResetNotification` on the main thread, without user
    /// info; observed on the posting thread. A second call replaces the first observer.
    func observeMediaServicesReset(_ handler: @escaping @Sendable () -> Void) {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { _ in
            handler()
        }
        let replaced = resetObserver.withLock { held in
            defer { held = observer }
            return held
        }
        if let replaced {
            NotificationCenter.default.removeObserver(replaced)
        }
    }
}

/// `MPNowPlayingInfoCenter`, which is safe from any thread, with artwork.
struct SystemNowPlaying: NowPlayingPlatform {
    func show(_ info: NowPlayingInfo?) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info.map(Self.dictionary)
    }

    private static func dictionary(_ info: NowPlayingInfo) -> [String: Any] {
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsedSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: info.rate,
        ]
        // the queue keys only when given (see NowPlayingInfo)
        if let queueIndex = info.queueIndex, let queueCount = info.queueCount {
            values[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queueIndex
            values[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueCount
        }
        if let artist = info.artist {
            values[MPMediaItemPropertyArtist] = artist
        }
        if let duration = info.durationSeconds {
            values[MPMediaItemPropertyPlaybackDuration] = duration
        }
        // The system calls the handler on a thread of its own, for any size;
        // the image is immutable, so handing it back scaled by the system is fine.
        if let artwork = info.artwork {
            values[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        return values
    }
}

/// `MPRemoteCommandCenter`: play, pause, play-pause, next, previous, stop and the
/// position slider, enabled while installed. Installs and removals happen on the main
/// thread, in the order of the calls; the handler answers `.success` or `.commandFailed`.
@MainActor
final class SystemRemoteCommands: RemoteCommandPlatform {
    private var targets: [(command: MPRemoteCommand, target: Any)] = []

    nonisolated init() {}

    nonisolated func install(handler: @escaping @Sendable (RemoteCommand) -> Bool) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.removeTargets()
                let center = MPRemoteCommandCenter.shared()
                let commands: [(MPRemoteCommand, (MPRemoteCommandEvent) -> RemoteCommand?)] = [
                    (center.playCommand, { _ in .play }),
                    (center.pauseCommand, { _ in .pause }),
                    (center.togglePlayPauseCommand, { _ in .togglePlayPause }),
                    (center.nextTrackCommand, { _ in .next }),
                    (center.previousTrackCommand, { _ in .previous }),
                    (center.stopCommand, { _ in .stop }),
                    (center.changePlaybackPositionCommand, Self.seek),
                ]
                for (command, remote) in commands {
                    command.isEnabled = true
                    self.targets.append((command, command.addTarget(handler: Self.target(remote, handler: handler))))
                }
            }
        }
    }

    nonisolated func uninstall() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.removeTargets()
            }
        }
    }

    private func removeTargets() {
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
    }

    /// Built outside the main actor: the system calls targets on the main thread, but the
    /// handler is safe from any.
    private nonisolated static func target(
        _ remote: @escaping (MPRemoteCommandEvent) -> RemoteCommand?,
        handler: @escaping @Sendable (RemoteCommand) -> Bool
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { event in
            guard let command = remote(event) else { return .commandFailed }
            return handler(command) ? .success : .commandFailed
        }
    }

    private nonisolated static func seek(_ event: MPRemoteCommandEvent) -> RemoteCommand? {
        (event as? MPChangePlaybackPositionCommandEvent).map { .seek(seconds: $0.positionTime) }
    }
}

/// `AVAudioSession`'s interruption and route-change notifications, observed on the
/// posting thread, as raw values.
final class SystemAudioNotifications: AudioNotificationSource {
    private let observers = Locked<[any NSObjectProtocol]>([])

    func start(
        onInterruption: @escaping @Sendable (_ rawType: UInt, _ rawOptions: UInt?) -> Void,
        onRouteChange: @escaping @Sendable (_ rawReason: UInt) -> Void
    ) {
        stop()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { notification in
            guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            onInterruption(rawType, notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { notification in
            guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            onRouteChange(rawReason)
        }
        observers.withLock { $0 = [interruption, routeChange] }
    }

    func stop() {
        let removed = observers.withLock { observers in
            defer { observers = [] }
            return observers
        }
        for observer in removed {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

// MARK: - The prototype's controller and placeholder player

/// Drives the adapters above and plays bundled files with `AVAudioPlayer` (a stand-in for
/// a real audio engine). The state
/// stays with the app (QML): system commands, interruptions and unplugged headphones go
/// out as requests (`onPlay`, `onPause`, `onNext`), and QML answers with `play()`/`pause()`.
/// Only a seek and "previous" (back to the start) go to the player directly. Called on the
/// main thread; every callback runs on the main thread.
///
/// The player, the session's activation and Now Playing run on a serial queue (`queue`), in
/// the order of the calls: they block for tens of ms (a song change while playing: stopping
/// the old player and `prepareToPlay` about 25 to 35 ms, `setActive` and `play` about 25 ms,
/// the first activation about 70 ms), which held up the first frame of the song page's
/// push (docs/findings.md). `player` and `info` belong to the queue; `playing` is the
/// requested state on the main thread (play-pause from the lock screen reads it).
@objc(SystemMediaController)
// @unchecked Sendable: `player` and `info` are touched on `queue` only, everything else on
// the main thread; the closures below hop there first
public final class SystemMediaController: NSObject, @unchecked Sendable {
    @objc public var onPlay: (() -> Void)?
    @objc public var onPause: (() -> Void)?
    @objc public var onNext: (() -> Void)?
    @objc public var onEnded: (() -> Void)?
    @objc public var onLog: ((String) -> Void)?
    // log what MPNowPlayingInfoCenter holds after each change (--debug, --frame-log)
    @objc public var logNowPlaying = false

    private let audioSession = SystemAudioSession()
    private let nowPlaying = SystemNowPlaying()
    private let remoteCommands = SystemRemoteCommands()
    private let notifications = SystemAudioNotifications()
    private let queue = DispatchQueue(label: "SystemMedia.player", qos: .userInitiated)
    private var player: AVAudioPlayer? // queue
    private var info: NowPlayingInfo? // queue
    private var playing = false // main thread
    private lazy var finish = PlayerFinish { [weak self] player in
        self?.queue.async { self?.finished(player) }
    }

    /// Sets the category (not yet active: that would stop other apps' audio before the
    /// first play) and installs the remote commands and observers. Call once, after the
    /// callbacks are set.
    @objc public func start() {
        setCategory()
        audioSession.observeMediaServicesReset { [weak self] in
            DispatchQueue.main.async { self?.mediaServicesReset() }
        }
        remoteCommands.install { [weak self] command in
            MainActor.assumeIsolated { self?.handle(command) ?? false }
        }
        notifications.start(
            onInterruption: { [weak self] rawType, rawOptions in
                DispatchQueue.main.async { self?.interrupted(rawType: rawType, rawOptions: rawOptions) }
            },
            onRouteChange: { [weak self] rawReason in
                DispatchQueue.main.async { self?.routeChanged(rawReason: rawReason) }
            }
        )
    }

    /// Loads bundle file `tone<audioIndex>.wav` from its start, paused, and shows the track;
    /// QML follows with `play()` while it plays. `cover` runs on the queue (the image is
    /// decoded there, too).
    @objc public func setTrack(title: String, artist: String, cover: (() -> UIImage?)?, audioIndex: Int) {
        queue.async { [self] in
            player?.stop()
            player = nil
            if let url = Bundle.main.url(forResource: "tone\(audioIndex)", withExtension: "wav") {
                do {
                    let p = try AVAudioPlayer(contentsOf: url)
                    p.delegate = finish
                    p.prepareToPlay()
                    player = p
                } catch {
                    log("cannot open \(url.lastPathComponent): \(error)")
                }
            } else {
                log("no bundle file tone\(audioIndex).wav")
            }
            info = NowPlayingInfo(title: title, artist: artist, durationSeconds: player?.duration,
                                  elapsedSeconds: 0, rate: 0, artwork: cover?())
            show()
        }
    }

    /// Activates the session (before every command that makes the player play) and plays.
    @objc public func play() {
        playing = true
        queue.async { [self] in
            do {
                try audioSession.activate()
                log("session active, other audio playing: \(audioSession.isOtherAudioPlaying)")
            } catch {
                log("session activation failed: \(error)")
            }
            if player?.play() == false { log("player did not start") }
            show()
        }
    }

    @objc public func pause() {
        playing = false
        queue.async { [self] in
            player?.pause()
            show()
        }
    }

    private func setCategory() {
        do {
            try audioSession.setCategory(.exclusive)
            let s = AVAudioSession.sharedInstance()
            log("category \(s.category.rawValue), mode \(s.mode.rawValue), options \(s.categoryOptions.rawValue)")
        } catch {
            log("setCategory failed: \(error)")
        }
    }

    /// The reset clears the category, so this sets the mode again.
    private func mediaServicesReset() {
        log("media services were reset")
        setCategory()
    }

    private func handle(_ command: RemoteCommand) -> Bool {
        log("remote command \(command)")
        switch command {
        case .play: onPlay?()
        case .pause, .stop: onPause?()
        case .togglePlayPause: playing ? onPause?() : onPlay?()
        case .next: onNext?()
        case .previous:
            queue.async { [self] in
                player?.currentTime = 0
                show()
            }
        case .seek(let seconds):
            guard seconds.isFinite else { return false }
            queue.async { [self] in
                guard let player else { return }
                player.currentTime = min(max(seconds, 0), player.duration)
                show()
            }
        }
        return true
    }

    private func interrupted(rawType: UInt, rawOptions: UInt?) {
        guard let interruption = HostMapping.interruption(rawType: rawType, rawOptions: rawOptions) else { return }
        log("interruption \(interruption)")
        switch interruption {
        case .began: onPause?()
        case .ended(let shouldResume): if shouldResume { onPlay?() }
        }
    }

    private func routeChanged(rawReason: UInt) {
        guard HostMapping.isBecomingNoisy(rawReason: rawReason) else { return }
        log("becoming noisy")
        onPause?()
    }

    /// Now Playing with the player's position and rate (on the queue).
    private func show() {
        guard var info else { return nowPlaying.show(nil) }
        info.elapsedSeconds = player?.currentTime ?? 0
        info.rate = (player?.isPlaying ?? false) ? 1 : 0
        nowPlaying.show(info)
        if logNowPlaying {
            let shown = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            log(String(format: "now playing: %@ / %@, duration %.1f s, elapsed %.2f s, rate %.0f, artwork %@",
                       shown[MPMediaItemPropertyTitle] as? String ?? "-", shown[MPMediaItemPropertyArtist] as? String ?? "-",
                       shown[MPMediaItemPropertyPlaybackDuration] as? Double ?? -1,
                       shown[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -1,
                       shown[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? -1,
                       shown[MPMediaItemPropertyArtwork] == nil ? "no" : "yes"))
        }
    }

    /// On the queue: the delegate's thread is AVFoundation's.
    private func finished(_ player: AVAudioPlayer) {
        guard player === self.player else { return }
        show()
        DispatchQueue.main.async { [weak self] in self?.onEnded?() }
    }

    /// From any thread; the callback runs on the main thread.
    private func log(_ message: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.log(message) }
            return
        }
        onLog?(message)
    }
}

/// The player's delegate, apart from the controller so that `NativeShell-Swift.h` (also read by
/// nativechrome_ios.mm, which does not import AVFoundation) names no AVFoundation protocol.
private final class PlayerFinish: NSObject, AVAudioPlayerDelegate {
    private let finished: (AVAudioPlayer) -> Void

    init(_ finished: @escaping (AVAudioPlayer) -> Void) {
        self.finished = finished
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(player)
    }
}
