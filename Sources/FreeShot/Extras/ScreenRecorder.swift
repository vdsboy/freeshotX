import AppKit
import AVFoundation
import CoreMedia
import FreeShotCore
import ScreenCaptureKit

/// Screen recording with SCStream + AVAssetWriter to an H.264 MP4, no audio, cursor shown.
/// (AVAssetWriter rather than SCRecordingOutput, so it runs on macOS 14.)
/// Posts .freeShotRecordingStateChanged on start and stop; MenuBarController turns its icon red.
/// When the file is done it goes to the pipeline as CaptureResult(kind: .recording(url)).
final class ScreenRecorder: NSObject, RecorderModule {
    private enum Phase { case idle, starting, recording, stopping }

    private var phase: Phase = .idle
    private var stopRequested = false
    /// True once the writer has taken its first frame. Stopping before that
    /// leaves no file, so a stop waits for it.
    private var outputStarted = false
    private var stream: SCStream?
    private var writer: VideoFileWriter?
    private let sampleQueue = DispatchQueue(label: "ie.mawla.freeshot.recorder.samples")
    private var outputURL: URL?
    private var started: Date = Date()
    private var geometry: RecordingGeometry?
    private var displayID: CGDirectDisplayID = 0
    private var scale: CGFloat = 2

    /// True from the moment `start` is called until the file is final, so a second
    /// hotkey press during start-up stops the recording rather than starting another.
    var isRecording: Bool { phase != .idle }

    func start(rect: CGRect?, display: CGDirectDisplayID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard phase == .idle else { return }
        let descriptors = DisplayCapture.descriptors()
        let space = CoordinateSpace(displays: descriptors)
        guard let desc = space.display(id: display) ?? rect.flatMap({ space.display(bestFor: $0) }) ?? space.primary,
              let geo = RecordingGeometry.make(rect: rect, on: desc, space: space) else {
            fail("the area is not on a display")
            return
        }
        phase = .starting
        stopRequested = false
        outputStarted = false
        geometry = geo
        displayID = desc.id
        scale = desc.scale
        notify()
        Task { @MainActor in await self.begin(display: desc, geometry: geo) }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        switch phase {
        case .idle, .stopping: return
        case .starting: stopRequested = true
        case .recording:
            if outputStarted { finish(); return }
            stopRequested = true
            // Do not stay red for ever if the first frame never comes.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if self.phase == .recording { self.finish() }
            }
        }
    }

    // MARK: Start

    @MainActor
    private func begin(display desc: DisplayDescriptor, geometry geo: RecordingGeometry) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == desc.id }) else {
                throw RecorderError.displayNotShareable
            }
            // Keep FreeShot's own windows (toast, overlay, HUD) out of the video.
            let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

            let config = SCStreamConfiguration()
            config.sourceRect = geo.sourceRect
            config.width = geo.pixelWidth
            config.height = geo.pixelHeight
            let fps = max(1, ModuleRegistry.shared.settings.recordFPS)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.showsCursor = true
            config.capturesAudio = false
            config.queueDepth = 8
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB

            let settings = ModuleRegistry.shared.settings
            let date = Date()
            let url = FilenameGenerator().uniqueURL(in: settings.saveFolder, kind: .recording, date: date)
            try FileManager.default.createDirectory(at: settings.saveFolder, withIntermediateDirectories: true)

            let output = try VideoFileWriter(url: url, width: geo.pixelWidth, height: geo.pixelHeight,
                                             queue: sampleQueue)
            output.onFirstFrame = { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.outputStarted = true
                    if self.stopRequested && self.phase == .recording { self.finish() }
                }
            }
            output.onError = { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.log("writer error: \(error)")
                    if self.phase == .recording { self.finish() }
                }
            }

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
            if stopRequested {
                // Stopped before capture began: cancel quietly, no file.
                phase = .idle
                notify()
                log("cancelled before start")
                return
            }
            try await stream.startCapture()

            self.stream = stream
            self.writer = output
            self.outputURL = url
            self.started = date
            phase = .recording
            log("recording to \(url.path)")
            if stopRequested && outputStarted { finish() }
        } catch {
            stream = nil
            writer = nil
            phase = .idle
            notify()
            fail("\(error.localizedDescription)")
        }
    }

    // MARK: Stop

    private func finish() {
        guard phase == .recording, let stream else { return }
        phase = .stopping
        Task { @MainActor in
            do {
                try await stream.stopCapture()
            } catch {
                log("stopCapture: \(error)")
            }
            // The writer finalises the file once the stream has stopped.
            guard let writer = self.writer else { self.complete(); return }
            writer.finish { DispatchQueue.main.async { self.complete() } }
            // Fall back after a while if the writer never calls back.
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard self.phase == .stopping else { return }
            self.log("no finish callback; handing the file on anyway")
            self.complete()
        }
    }

    /// Runs once, on main, when the file is final.
    private func complete() {
        guard phase == .stopping || phase == .recording else { return }
        let url = outputURL
        let geo = geometry
        if let stream, let writer { try? stream.removeStreamOutput(writer, type: .screen) }
        stream = nil
        writer = nil
        outputURL = nil
        phase = .idle
        notify()
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            fail("the recording file was not written")
            return
        }
        let registry = ModuleRegistry.shared
        // History de-duplicates by path, so a pipeline that also adds it is harmless.
        registry.history.add(HistoryEntry(url: url, date: started, kind: .recording))
        NotificationCenter.default.post(name: .freeShotHistoryChanged, object: nil)
        registry.pipeline.handle(CaptureResult(image: nil, scale: scale, kind: .recording(url),
                                               rect: geo?.cocoaRect, displayID: displayID, date: started))
    }

    private func notify() {
        NotificationCenter.default.post(name: .freeShotRecordingStateChanged, object: self)
    }

    private func fail(_ why: String) {
        log("failed: \(why)")
        Toast.show("Recording failed: \(why)", symbol: "exclamationmark.triangle.fill", seconds: 3)
    }

    private func log(_ s: String) {
        FileHandle.standardError.write("FreeShot recorder: \(s)\n".data(using: .utf8)!)
    }

    enum RecorderError: LocalizedError {
        case displayNotShareable
        var errorDescription: String? { "the display is not shareable" }
    }
}

extension ScreenRecorder: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        DispatchQueue.main.async {
            self.log("stream stopped: \(error)")
            // The user can stop sharing from the system menu; keep what was recorded.
            if self.phase == .recording {
                self.phase = .stopping
                if let writer = self.writer {
                    writer.finish { DispatchQueue.main.async { self.complete() } }
                } else {
                    self.complete()
                }
            }
        }
    }
}

/// Writes the stream's complete frames to an H.264 MP4. Every call runs on `queue`,
/// the stream's sample queue, except `finish`, which hops onto it.
private final class VideoFileWriter: NSObject, SCStreamOutput {
    var onFirstFrame: (() -> Void)?
    var onError: ((Error) -> Void)?

    private let assetWriter: AVAssetWriter
    private let input: AVAssetWriterInput
    private let queue: DispatchQueue
    private var started = false
    private var finished = false

    init(url: URL, width: Int, height: Int, queue: DispatchQueue) throws {
        self.queue = queue
        assetWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // H.264 wants even dimensions.
        let w = max(2, width & ~1), h = max(2, height & ~1)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = true
        super.init()
        guard assetWriter.canAdd(input) else { throw RecorderWriterError.cannotAddInput }
        assetWriter.add(input)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !finished, sampleBuffer.isValid, Self.isCompleteFrame(sampleBuffer) else { return }
        if !started {
            guard assetWriter.startWriting() else {
                finished = true
                onError?(assetWriter.error ?? RecorderWriterError.cannotStart)
                return
            }
            assetWriter.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            started = true
            onFirstFrame?()
        }
        if input.isReadyForMoreMediaData, !input.append(sampleBuffer) {
            finished = true
            onError?(assetWriter.error ?? RecorderWriterError.appendFailed)
        }
    }

    /// Closes the file and calls `done` once (on any queue).
    func finish(_ done: @escaping () -> Void) {
        queue.async {
            guard self.started, self.assetWriter.status == .writing else {
                self.finished = true
                done()
                return
            }
            self.finished = true
            self.input.markAsFinished()
            self.assetWriter.finishWriting { done() }
        }
    }

    /// ScreenCaptureKit also sends idle and blank frames; only complete ones carry an image.
    private static func isCompleteFrame(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }
}

private enum RecorderWriterError: LocalizedError {
    case cannotAddInput, cannotStart, appendFailed
    var errorDescription: String? {
        switch self {
        case .cannotAddInput: return "the video writer refused its input"
        case .cannotStart: return "the video writer could not start"
        case .appendFailed: return "a video frame could not be written"
        }
    }
}
