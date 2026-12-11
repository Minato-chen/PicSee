import AppKit
import AVFoundation
import Combine
import QuartzCore
import SwiftUI

struct LoadedVideo: Equatable, Sendable {
    let url: URL
    let pixelSize: CGSize
    let byteCount: Int64?
    let duration: Double

    static func load(_ url: URL) async -> LoadedVideo? {
        guard !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              !Task.isCancelled,
              let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
              !Task.isCancelled,
              let naturalSize = try? await track.load(.naturalSize),
              !Task.isCancelled else {
            return nil
        }
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let displayRect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let width = abs(displayRect.width).rounded()
        let height = abs(displayRect.height).rounded()
        guard width > 0, height > 0 else { return nil }
        let rawDuration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        let duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0
        let byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        return LoadedVideo(
            url: url.standardizedFileURL,
            pixelSize: CGSize(width: width, height: height),
            byteCount: byteCount,
            duration: duration
        )
    }
}

@MainActor
final class VideoPlaybackController: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var currentURL: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var isMuted = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var isScrubbing = false

    private nonisolated(unsafe) var timeObserver: Any?
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    private var rateObservation: NSKeyValueObservation?
    private var playbackGeneration = 0

    init() {
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentURL != nil else { return }
                let playing = self.player.rate > 0
                if self.isPlaying != playing {
                    self.isPlaying = playing
                }
            }
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    func load(_ url: URL, duration: Double = 0) {
        let standardized = url.standardizedFileURL
        guard currentURL != standardized else { return }
        stop()
        playbackGeneration += 1
        currentURL = standardized
        self.duration = max(0, duration)
        currentTime = 0
        isPlaying = false
        let item = AVPlayerItem(url: standardized)
        player.isMuted = isMuted
        player.replaceCurrentItem(with: item)
        player.pause()
        installObservers(for: item)
    }

    func togglePlayPause() {
        guard let item = player.currentItem else { return }
        if isPlaying || player.rate > 0 {
            pause()
            return
        }
        let itemDuration = item.duration.isNumeric ? CMTimeGetSeconds(item.duration) : duration
        let total = itemDuration.isFinite && itemDuration > 0 ? itemDuration : duration
        if total > 0, currentTime >= total - 0.05 {
            playbackGeneration += 1
            let expectedGeneration = playbackGeneration
            currentTime = 0
            isPlaying = true
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.playbackGeneration == expectedGeneration else { return }
                    guard finished, self.currentURL != nil else {
                        self.isPlaying = self.player.rate > 0
                        return
                    }
                    self.player.play()
                    self.isPlaying = true
                }
            }
            return
        }
        playbackGeneration += 1
        player.play()
        isPlaying = true
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    func seek(to seconds: Double, exact: Bool = true) {
        guard player.currentItem != nil else { return }
        playbackGeneration += 1
        let clamped = min(max(0, seconds), max(0, duration))
        currentTime = clamped
        let tolerance: CMTime = exact ? .zero : .positiveInfinity
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    func pause() {
        playbackGeneration += 1
        player.pause()
        isPlaying = false
    }

    func stop() {
        playbackGeneration += 1
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentURL = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        isScrubbing = false
    }

    private func installObservers(for item: AVPlayerItem) {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite else { return }
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                self.currentTime = max(0, seconds)
                if self.duration <= 0,
                   let itemDuration = self.player.currentItem?.duration,
                   itemDuration.isNumeric {
                    let total = CMTimeGetSeconds(itemDuration)
                    if total.isFinite && total > 0 {
                        self.duration = total
                    }
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.player.pause()
                self.isPlaying = false
                if self.duration > 0 {
                    self.currentTime = self.duration
                }
            }
        }
    }

    private func removeObservers() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

final class VideoCanvasNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var mouseDownPoint: NSPoint?
    private var mouseDownEvent: NSEvent?
    private var pendingSingleClick: DispatchWorkItem?
    var currentURL: URL? {
        didSet {
            if oldValue != currentURL {
                cancelPendingClick()
            }
        }
    }
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?

    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            if playerLayer.player !== newValue {
                playerLayer.player = newValue
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = nil
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = nil
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        mouseDownEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = mouseDownPoint,
              let window,
              !window.styleMask.contains(.titled),
              !window.styleMask.contains(.fullScreen) else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - down.x, current.y - down.y) > 4 else { return }
        cancelPendingClick()
        let dragEvent = mouseDownEvent ?? event
        mouseDownPoint = nil
        mouseDownEvent = nil
        window.performDrag(with: dragEvent)
    }

    override func mouseUp(with event: NSEvent) {
        guard let down = mouseDownPoint else { return }
        mouseDownPoint = nil
        mouseDownEvent = nil
        let up = convert(event.locationInWindow, from: nil)
        guard hypot(up.x - down.x, up.y - down.y) <= 4 else { return }

        if event.clickCount == 2 {
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            onToggleFullScreen?()
        } else if event.clickCount == 1 {
            pendingSingleClick?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.pendingSingleClick = nil
                self?.onTogglePlayPause?()
            }
            pendingSingleClick = work
            let delay = min(0.22, NSEvent.doubleClickInterval)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func cancelPendingClick() {
        pendingSingleClick?.cancel()
        pendingSingleClick = nil
    }
}

struct VideoPlayerView: NSViewRepresentable {
    let url: URL
    let controller: VideoPlaybackController
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void

    func makeNSView(context: Context) -> VideoCanvasNSView {
        let view = VideoCanvasNSView(frame: .zero)
        view.currentURL = url
        view.player = controller.player
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        return view
    }

    func updateNSView(_ nsView: VideoCanvasNSView, context: Context) {
        nsView.currentURL = url
        nsView.player = controller.player
        nsView.onTogglePlayPause = onTogglePlayPause
        nsView.onToggleFullScreen = onToggleFullScreen
    }

    static func dismantleNSView(_ nsView: VideoCanvasNSView, coordinator: ()) {
        nsView.cancelPendingClick()
        nsView.player = nil
    }
}

struct VideoCenterPlayButton: View {
    let titleBarVisible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewerToolbarIcon(symbol: .play)
                .foregroundStyle(.white.opacity(0.96))
                .scaleEffect(1.35)
                .offset(x: 1.5)
                .frame(width: 56, height: 56)
                .background(.black.opacity(0.46), in: Circle())
                .overlay(Circle().stroke(.white.opacity(titleBarVisible ? 0.24 : 0), lineWidth: 1))
                .shadow(color: .black.opacity(titleBarVisible ? 0.32 : 0), radius: 12, x: 0, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("播放视频"))
        .help(L10n.text("播放视频"))
    }
}

struct VideoControlBar: View {
    @ObservedObject private var language = LanguageSettings.shared
    @ObservedObject var controller: VideoPlaybackController
    let isAlwaysOnTop: Bool
    let onToggleAlwaysOnTop: () -> Void
    let isFullScreen: Bool
    let onToggleFullScreen: () -> Void

    var body: some View {
        HStack(spacing: ViewerToolbarMetrics.spacing) {
            iconButton(
                controller.isPlaying ? .pause : .play,
                label: controller.isPlaying ? L10n.text("暂停视频") : L10n.text("播放视频"),
                action: controller.togglePlayPause
            )

            Text(VideoPlaybackController.formatTime(controller.currentTime))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize()

            VideoScrubber(
                value: controller.currentTime,
                duration: controller.duration,
                onScrubChanged: { scrubbing in
                    controller.isScrubbing = scrubbing
                },
                onSeek: { seconds, exact in
                    controller.seek(to: seconds, exact: exact)
                }
            )
            .frame(minWidth: 44, idealWidth: 160, maxWidth: 160, minHeight: ViewerToolbarMetrics.viewerButtonHeight, maxHeight: ViewerToolbarMetrics.viewerButtonHeight)

            Text(VideoPlaybackController.formatTime(controller.duration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize()

            Button(action: controller.toggleMute) {
                VideoVolumeIcon(muted: controller.isMuted)
                    .frame(width: ViewerToolbarMetrics.buttonSize, height: ViewerToolbarMetrics.viewerButtonHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ViewerToolbarButtonStyle(foreground: .white.opacity(0.95)))
            .accessibilityLabel(controller.isMuted ? L10n.text("取消静音") : L10n.text("静音"))
            .help(controller.isMuted ? L10n.text("取消静音") : L10n.text("静音"))

            ViewerToolbarDivider(color: .white)
                .padding(.horizontal, ViewerToolbarMetrics.viewerDividerPadding)

            iconButton(
                .pin,
                label: L10n.text("窗口置顶"),
                selected: isAlwaysOnTop,
                help: isAlwaysOnTop ? L10n.text("取消置顶（⌃⌘T）") : L10n.text("窗口置顶（⌃⌘T）"),
                action: onToggleAlwaysOnTop
            )
            .accessibilityValue(isAlwaysOnTop ? L10n.text("已开启") : L10n.text("已关闭"))

            iconButton(
                isFullScreen ? .exitFullScreen : .enterFullScreen,
                label: isFullScreen ? L10n.text("退出全屏") : L10n.text("全屏播放"),
                help: isFullScreen ? L10n.text("退出全屏（F / ⌃⌘F）") : L10n.text("全屏播放（F / ⌃⌘F）"),
                action: onToggleFullScreen
            )
        }
        .modifier(ViewerToolbarSurface())
    }

    private func iconButton(
        _ symbol: ViewerToolbarIcon.Symbol,
        label: String,
        selected: Bool = false,
        help: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ViewerToolbarIcon(symbol: symbol)
                .frame(width: ViewerToolbarMetrics.buttonSize, height: ViewerToolbarMetrics.viewerButtonHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(ViewerToolbarButtonStyle(selected: selected, foreground: .white.opacity(0.95)))
        .accessibilityLabel(label)
        .help(help ?? label)
    }
}

private struct VideoScrubber: View {
    let value: Double
    let duration: Double
    let onScrubChanged: (Bool) -> Void
    let onSeek: (Double, Bool) -> Void
    @State private var isHovering = false
    @State private var isDragging = false

    private var progress: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(max(value / duration, 0), 1))
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let fillWidth = width * progress
            let thumbSize: CGFloat = (isHovering || isDragging) ? 10 : 7

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.24))
                    .frame(height: 3)

                Capsule()
                    .fill(.white.opacity(0.92))
                    .frame(width: fillWidth, height: 3)

                Circle()
                    .fill(.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                    .offset(x: min(max(0, fillWidth - thumbSize / 2), max(0, width - thumbSize)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onScrubChanged(true)
                        }
                        guard duration > 0 else { return }
                        let fraction = min(max(gesture.location.x / width, 0), 1)
                        onSeek(Double(fraction) * duration, false)
                    }
                    .onEnded { gesture in
                        if duration > 0 {
                            let fraction = min(max(gesture.location.x / width, 0), 1)
                            onSeek(Double(fraction) * duration, true)
                        }
                        isDragging = false
                        onScrubChanged(false)
                    }
            )
            .accessibilityLabel(L10n.text("播放进度"))
        }
    }
}

private struct VideoVolumeIcon: View {
    let muted: Bool

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 24, y: size.height / 24)
            var path = Path()
            path.move(to: CGPoint(x: 3, y: 9.5))
            path.addLine(to: CGPoint(x: 7.5, y: 9.5))
            path.addLine(to: CGPoint(x: 12.5, y: 5))
            path.addLine(to: CGPoint(x: 12.5, y: 19))
            path.addLine(to: CGPoint(x: 7.5, y: 14.5))
            path.addLine(to: CGPoint(x: 3, y: 14.5))
            path.closeSubpath()

            if muted {
                path.move(to: CGPoint(x: 16, y: 9))
                path.addLine(to: CGPoint(x: 21, y: 15))
                path.move(to: CGPoint(x: 21, y: 9))
                path.addLine(to: CGPoint(x: 16, y: 15))
            } else {
                path.move(to: CGPoint(x: 16, y: 8.8))
                path.addQuadCurve(to: CGPoint(x: 16, y: 15.2), control: CGPoint(x: 18.4, y: 12))
                path.move(to: CGPoint(x: 18.8, y: 6))
                path.addQuadCurve(to: CGPoint(x: 18.8, y: 18), control: CGPoint(x: 22.6, y: 12))
            }
            context.stroke(
                path,
                with: .foreground,
                style: StrokeStyle(
                    lineWidth: ViewerToolbarMetrics.strokeWidth,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
        }
        .frame(width: ViewerToolbarMetrics.iconSize, height: ViewerToolbarMetrics.iconSize)
        .accessibilityHidden(true)
    }
}
