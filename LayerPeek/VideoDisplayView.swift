import AVFoundation
import CoreMedia
import PrinterKit
import SwiftUI
import UIKit

/// Shows a camera stream's pictures. Any number of these can show the same stream.
struct VideoDisplayView: UIViewRepresentable {
    let stream: CameraStream
    /// Fill the view and cut off what sticks out, instead of showing all of the picture with bars.
    var fills = false

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> VideoLayerView {
        let view = VideoLayerView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.displayLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        context.coordinator.attach(view, to: stream)
        return view
    }

    func updateUIView(_ view: VideoLayerView, context: Context) {
        view.displayLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        context.coordinator.attach(view, to: stream)
    }

    static func dismantleUIView(_ view: VideoLayerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        private var sink: DisplaySink?
        private weak var stream: CameraStream?

        func attach(_ view: VideoLayerView, to stream: CameraStream) {
            if self.stream === stream, sink != nil { return }
            detach()
            let sink = DisplaySink(renderer: view.displayLayer.sampleBufferRenderer)
            self.sink = sink
            self.stream = stream
            stream.add(sink: sink)
        }

        func detach() {
            if let sink {
                stream?.remove(sink: sink)
            }
            sink = nil
            stream = nil
        }
    }
}

/// A view whose layer is the one the system draws video into.
final class VideoLayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer // (it is, by `layerClass`)
    }
}

/// Hands decoded pictures to a video layer. Called on the stream's decoding queue.
private final class DisplaySink: VideoFrameSink, @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    private var format: CMVideoFormatDescription?

    init(renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
    }

    func show(_ pixelBuffer: CVPixelBuffer) {
        if let known = format, !CMVideoFormatDescriptionMatchesImageBuffer(known, imageBuffer: pixelBuffer) {
            format = nil
        }
        if format == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        }
        guard let format else { return }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        // Live video: every picture is shown the moment it arrives.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // (After the app was in the background the layer wants to be emptied before it takes pictures again.)
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sample)
    }

    func clear() {
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}
