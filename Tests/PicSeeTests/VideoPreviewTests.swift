import AppKit
import AVFoundation
import CoreVideo
import XCTest
@testable import PicSee

@MainActor
final class VideoPreviewTests: XCTestCase {
    private var directory: URL!
    private var firstImage: URL!
    private var videoURL: URL!
    private var secondImage: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicSee-VideoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        firstImage = directory.appendingPathComponent("001.png").standardizedFileURL
        videoURL = directory.appendingPathComponent("002.mov").standardizedFileURL
        secondImage = directory.appendingPathComponent("003.png").standardizedFileURL
        try Self.writePNG(to: firstImage, width: 16, height: 16)
        try await Self.writeMovie(to: videoURL, width: 64, height: 48)
        try Self.writePNG(to: secondImage, width: 20, height: 20)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testNavigatorIncludesVideosInMixedFolder() throws {
        XCTAssertTrue(FolderImageNavigator.isVideo(URL(fileURLWithPath: "/tmp/clip.MP4")))
        XCTAssertTrue(FolderImageNavigator.isVideo(URL(fileURLWithPath: "/tmp/clip.mov")))
        XCTAssertTrue(FolderImageNavigator.isVideo(URL(fileURLWithPath: "/tmp/clip.m4v")))
        XCTAssertFalse(FolderImageNavigator.isVideo(firstImage))

        let navigator = try FolderImageNavigator(currentImageURL: firstImage)
        XCTAssertEqual(navigator.images, [firstImage, videoURL, secondImage])
        XCTAssertEqual(navigator.nextURL(), videoURL)
    }

    func testKeyboardSpaceTogglesPlaybackOnlyForVideo() {
        XCTAssertEqual(KeyboardNavigation.action(for: 49, isVideo: true), .toggleVideoPlayPause)
        XCTAssertEqual(KeyboardNavigation.action(for: 49, isRepeat: true, isVideo: true), .none)
        XCTAssertEqual(KeyboardNavigation.action(for: 49, isVideo: false), .quit)
        XCTAssertEqual(KeyboardNavigation.action(for: 53, isVideo: true), .quit)
        XCTAssertEqual(KeyboardNavigation.action(for: 53, isFullScreen: true, isVideo: true), .exitFullScreen)
        XCTAssertEqual(KeyboardNavigation.action(for: 124, isVideo: true), .next)
    }

    func testLoadedVideoReadsOrientedSizeAndRejectsCorruptFile() async throws {
        let loaded = await LoadedVideo.load(videoURL)
        let video = try XCTUnwrap(loaded)
        XCTAssertEqual(video.pixelSize, CGSize(width: 64, height: 48))
        XCTAssertNotNil(video.byteCount)

        let portraitURL = directory.appendingPathComponent("portrait.mov").standardizedFileURL
        try await Self.writeMovie(
            to: portraitURL,
            width: 64,
            height: 48,
            transform: CGAffineTransform(rotationAngle: .pi / 2)
        )
        let loadedPortrait = await LoadedVideo.load(portraitURL)
        let portrait = try XCTUnwrap(loadedPortrait)
        XCTAssertEqual(portrait.pixelSize, CGSize(width: 48, height: 64))

        let corruptURL = directory.appendingPathComponent("broken.mp4")
        try Data("not a video".utf8).write(to: corruptURL)
        let corrupt = await LoadedVideo.load(corruptURL)
        XCTAssertNil(corrupt)
    }

    func testNavigatingBetweenImagesAndVideosUpdatesStateAndStopsPlayback() async throws {
        let model = ImageViewerViewModel(loadingMode: .background, imageURL: firstImage)
        try await waitUntil { model.image != nil && model.isNavigationOrderReady }

        model.navigateToNext()
        try await waitUntil { model.currentURL == self.videoURL && model.video != nil && !model.isImageLoading }
        XCTAssertNil(model.image)
        XCTAssertTrue(model.isShowingVideo)
        XCTAssertEqual(model.imagePixelSizeText, "64 × 48 px")
        XCTAssertFalse(model.titleBarText.contains("%"))
        XCTAssertTrue(model.titleBarText.contains("002.mov"))

        XCTAssertEqual(model.videoPlayback.currentURL, videoURL)
        XCTAssertFalse(model.videoPlayback.isPlaying)
        XCTAssertFalse(model.videoPlayback.player.isMuted)

        model.toggleVideoPlayback()
        model.navigateToNext()
        try await waitUntil { model.currentURL == self.secondImage && model.image != nil && !model.isImageLoading }
        XCTAssertNil(model.video)
        XCTAssertFalse(model.isShowingVideo)
        XCTAssertNil(model.videoPlayback.currentURL)
        XCTAssertNil(model.videoPlayback.player.currentItem)
        XCTAssertFalse(model.videoPlayback.isPlaying)
    }

    func testTrashingVideoStopsPlaybackAndUndoRestoresIt() async throws {
        let model = ImageViewerViewModel(
            loadingMode: .background,
            imageURL: videoURL,
            imageTrash: StubTrash()
        )
        try await waitUntil { model.video != nil && model.isNavigationOrderReady }
        XCTAssertEqual(model.videoPlayback.currentURL, videoURL)
        XCTAssertFalse(model.videoPlayback.isPlaying)
        XCTAssertTrue(model.canTrashCurrentImage)

        model.trashCurrentImage()
        try await waitUntil { model.currentURL == self.secondImage && model.image != nil && !model.isImageLoading }
        XCTAssertNil(model.videoPlayback.currentURL)
        XCTAssertTrue(model.canUndoDeletion)

        model.undoDeletion()
        try await waitUntil { model.currentURL == self.videoURL && model.video != nil && !model.isImageLoading }
        XCTAssertTrue(model.isShowingVideo)
    }

    func testSlideshowSkipsVideoFiles() async throws {
        var tick: (@Sendable () -> Void)?
        let slideshow = SlideshowController(sleep: { _ in
            await withCheckedContinuation { continuation in
                tick = { continuation.resume() }
            }
        })
        let model = ImageViewerViewModel(
            loadingMode: .background,
            imageURL: firstImage,
            slideshow: slideshow
        )
        try await waitUntil { model.image != nil && model.isNavigationOrderReady }
        model.startSlideshow()
        try await waitUntil { tick != nil }
        let advance = tick
        tick = nil
        advance?()
        try await waitUntil { model.currentURL == self.secondImage && model.image != nil && !model.isImageLoading }
        XCTAssertNil(model.video)
        slideshow.stop()
    }

    func testTitleBarOmitsZoomWhenNil() {
        let title = ViewerTitleBarText.fitting(
            filename: "clip.mov",
            fileSize: "1 MB",
            pixelSize: "1920 × 1080 px",
            zoom: nil,
            frameWidth: .infinity,
            styleMask: [.titled]
        )
        XCTAssertEqual(title, "clip.mov | 1 MB | 1920 × 1080 px")
        XCTAssertEqual(VideoPlaybackController.formatTime(0), "0:00")
        XCTAssertEqual(VideoPlaybackController.formatTime(65.9), "1:05")
        XCTAssertEqual(VideoPlaybackController.formatTime(3661), "1:01:01")
    }

    func testTrashFailurePreservesVideoPlayerInPausedState() async throws {
        let model = ImageViewerViewModel(
            loadingMode: .background,
            imageURL: videoURL,
            imageTrash: FailingTrash()
        )
        try await waitUntil { model.video != nil && model.isNavigationOrderReady }
        model.toggleVideoPlayback()
        XCTAssertTrue(model.videoPlayback.isPlaying)

        model.trashCurrentImage()
        XCTAssertNotNil(model.fileOperationError)
        XCTAssertEqual(model.currentURL, videoURL)
        XCTAssertNotNil(model.video)
        XCTAssertEqual(model.videoPlayback.currentURL, videoURL)
        XCTAssertNotNil(model.videoPlayback.player.currentItem)
        XCTAssertFalse(model.videoPlayback.isPlaying)
        model.stopVideoPlayback()
    }

    func testExternalOpenFailurePausesAndPreservesCurrentVideo() async throws {
        let model = ImageViewerViewModel(loadingMode: .background, imageURL: videoURL)
        try await waitUntil { model.video != nil && model.isNavigationOrderReady }
        model.toggleVideoPlayback()
        XCTAssertTrue(model.videoPlayback.isPlaying)

        let badURL = directory.appendingPathComponent("broken.mp4")
        try Data("bad".utf8).write(to: badURL)
        model.openImage(badURL)
        try await waitUntil { !model.isImageLoading }
        XCTAssertEqual(model.currentURL, videoURL)
        XCTAssertNotNil(model.video)
        XCTAssertFalse(model.videoPlayback.isPlaying)
        XCTAssertNotNil(model.videoPlayback.player.currentItem)
        model.stopVideoPlayback()
    }

    func testSwitchingVideoCancelsReplaySeekFromPreviousEnd() async throws {
        let secondVideo = directory.appendingPathComponent("004.mov").standardizedFileURL
        try await Self.writeMovie(to: secondVideo, width: 64, height: 48)
        let controller = VideoPlaybackController()
        controller.load(videoURL, duration: 0.1)
        controller.seek(to: 0.1)
        // Trigger async replay-from-zero seek, then immediately switch to another video.
        controller.togglePlayPause()
        controller.load(secondVideo, duration: 0.1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(controller.currentURL, secondVideo)
        XCTAssertFalse(controller.isPlaying)
        controller.stop()
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func writePNG(to url: URL, width: Int, height: Int) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    private static func writeMovie(
        to url: URL,
        width: Int,
        height: Int,
        transform: CGAffineTransform = .identity
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for frameIndex in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32ARGB,
                nil,
                &pixelBuffer
            )
            XCTAssertEqual(status, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frameIndex), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}

private final class StubTrash: ImageTrashing, @unchecked Sendable {
    private let trashDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("PicSee-StubTrash-\(UUID().uuidString)")

    func trash(_ url: URL) throws -> URL? {
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        let destination = trashDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    func restore(_ trashedURL: URL, to originalURL: URL) throws {
        try FileManager.default.moveItem(at: trashedURL, to: originalURL)
    }
}

private struct FailingTrash: ImageTrashing {
    struct StubError: Error {}
    func trash(_ url: URL) throws -> URL? { throw StubError() }
    func restore(_ trashedURL: URL, to originalURL: URL) throws { throw StubError() }
}
