//
//  VideoPreview.swift
//  PeerCam
//
//  Bounded, latest-only preview delivery for the app's video pane. Frames are
//  handed to an AVSampleBufferDisplayLayer straight from their CVPixelBuffer,
//  so a preview frame never rebuilds a SwiftUI view tree and never becomes an
//  NSImage.
//

import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import SwiftUI

/// Tracks the single pending preview frame and the generation that owns it.
///
/// `clear()` bumps the generation, so a payload queued before a stop, a stream
/// reset or a layer change can never be presented after that point.
///
/// The type is intentionally free of platform dependencies: it is the part of
/// the preview path that carries the ordering guarantee, so it stays testable
/// on its own.
struct PreviewAdmissionPolicy<Payload> {

    private struct Pending {
        let payload: Payload
        let generation: UInt64
    }

    private var pending: Pending?
    private var drainScheduled = false
    private(set) var generation: UInt64 = 0

    var hasPending: Bool { pending != nil }
    var isDrainScheduled: Bool { drainScheduled }

    /// Keeps `payload` as the only pending frame, replacing any undrained older
    /// one. `token` is the generation the caller observed while it was still
    /// authorized to present, so a `clear()` that lands before this submission
    /// wins over the frame: it is stored already-expired and drains to nothing.
    /// Returns true when the caller must schedule exactly one drain, false when
    /// a drain is already queued.
    mutating func submit(_ payload: Payload, token: UInt64) -> Bool {
        guard token == generation else { return false }
        pending = Pending(payload: payload, generation: token)
        guard drainScheduled == false else { return false }
        drainScheduled = true
        return true
    }

    /// Takes the pending payload for presentation. Returns nil when nothing is
    /// pending, or when a `clear()` invalidated the queued payload.
    mutating func drain() -> Payload? {
        drainScheduled = false
        guard let pending else { return nil }
        self.pending = nil
        guard pending.generation == generation else { return nil }
        return pending.payload
    }

    /// Drops queued presentation and invalidates anything already scheduled.
    mutating func clear() {
        generation &+= 1
        pending = nil
    }
}

/// Frame store shared by the capture preview and the receiver preview.
///
/// Deliberately not an `ObservableObject`: at most one main-queue block exists
/// at a time and a newer frame replaces an undrained older one, so preview cost
/// stays bounded when the main thread is busy.
final class VideoPreview: @unchecked Sendable {

    struct Stats: Equatable {
        var submitted = 0
        var displayed = 0
        var dropped = 0
        var replaced = 0
        var clears = 0
    }

    private let lock = NSLock()
    private var policy = PreviewAdmissionPolicy<CVPixelBuffer>()
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var counters = Stats()
    private var lastPresentationTime = CMTime.invalid
    private var flushScheduled = false

    // MARK: - View attachment

    /// Called by the representable on creation and reuse. A different layer
    /// starts empty, so nothing queued earlier can be replayed into it.
    func attach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock()
        let isNewLayer = displayLayer !== layer
        displayLayer = layer
        if isNewLayer { policy.clear() }
        lock.unlock()

        // Appearance is configured once per layer. Re-applying it on every
        // SwiftUI update would risk implicit Core Animation transactions.
        guard isNewLayer else { return }
        layer.videoGravity = .resizeAspect
        // Black letterbox fill: aspect-fit video plus black bars, matching the
        // pane background behind it.
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
        layer.flushAndRemoveImage()
    }

    func detach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock()
        let matches = displayLayer === layer
        if matches { displayLayer = nil }
        lock.unlock()
        guard matches else { return }
        layer.flushAndRemoveImage()
    }

    // MARK: - Submission

    /// Admission is bounded to one pending frame and one main-queue block.
    func submit(_ buffer: CVPixelBuffer, token: UInt64) {
        lock.lock()
        // Without a layer there is nothing to present into; admitting the frame
        // would latch the drain flag for a block that is never scheduled.
        guard displayLayer != nil else {
            counters.submitted += 1
            counters.dropped += 1
            lock.unlock()
            return
        }
        let needsDrain = policy.submit(buffer, token: token)
        counters.submitted += 1
        if needsDrain == false { counters.replaced += 1 }
        lock.unlock()
        guard needsDrain else { return }
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    /// Clears queued presentation and blacks the layer. Safe to call from any
    /// queue, including when the preview pane is already empty.
    func clear() {
        lock.lock()
        policy.clear()
        counters.clears += 1
        lastPresentationTime = .invalid
        let layer = displayLayer
        let shouldScheduleFlush = layer != nil && flushScheduled == false
        if shouldScheduleFlush { flushScheduled = true }
        lock.unlock()
        guard shouldScheduleFlush else { return }
        DispatchQueue.main.async { [weak self] in self?.flushOnMain() }
    }

    func snapshot() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return counters
    }

    /// Generation a caller must capture before handing over a frame. Submitting
    /// with an older token after a `clear()` yields an empty drain, so a frame
    /// already in flight can never replay after a stop or reconnect.
    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return policy.generation
    }

    // MARK: - Main-queue presentation

    private func drain() {
        lock.lock()
        let buffer = policy.drain()
        let generation = policy.generation
        let layer = displayLayer
        lock.unlock()

        guard let buffer else { return }
        guard let layer else { countDrop(); return }
        if layer.status == .failed { layer.flush() }
        // Never queue behind the display layer: an unready layer drops this
        // frame instead of building a latency backlog.
        guard layer.isReadyForMoreMediaData else { countDrop(); return }
        guard let sample = Self.makeSampleBuffer(from: buffer, presentationTime: nextPresentationTime()) else {
            countDrop()
            return
        }
        // DisplayImmediately is a per-sample attachment, not a buffer attachment.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let entry = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(entry,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        lock.lock()
        guard policy.generation == generation, displayLayer === layer else { lock.unlock(); return }
        layer.enqueue(sample)
        counters.displayed += 1
        lock.unlock()
    }

    private func flushOnMain() {
        lock.lock()
        let layer = displayLayer
        flushScheduled = false
        lock.unlock()
        layer?.flushAndRemoveImage()
    }

    private func countDrop() {
        lock.lock()
        counters.dropped += 1
        lock.unlock()
    }

    /// Host-clock presentation times stay monotonic across layer reuse; the
    /// display-immediately attachment makes the value advisory only.
    private func nextPresentationTime() -> CMTime {
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        lock.lock()
        defer { lock.unlock() }
        guard host.isValid, host.isNumeric else {
            let fallback = lastPresentationTime.isValid
                ? lastPresentationTime + CMTime(value: 1, timescale: 30)
                : CMTime(value: 1, timescale: 30)
            lastPresentationTime = fallback
            return fallback
        }
        var time = host
        if lastPresentationTime.isValid, time <= lastPresentationTime {
            time = lastPresentationTime + CMTime(value: 1, timescale: 1000)
        }
        lastPresentationTime = time
        return time
    }

    private static func makeSampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == noErr, let format else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }
}

// MARK: - SwiftUI bridge

/// Backing layer for the preview pane. The layer is created once and handed to
/// `VideoPreview`, which enqueues sample buffers on the main queue.
final class PreviewLayerView: NSView {

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func makeBackingLayer() -> CALayer {
        AVSampleBufferDisplayLayer()
    }

    var displayLayer: AVSampleBufferDisplayLayer? {
        layer as? AVSampleBufferDisplayLayer
    }
}

struct VideoPreviewView: NSViewRepresentable {

    /// Not observed: frames arrive through the display layer, never through
    /// SwiftUI state.
    let store: VideoPreview

    final class Coordinator {
        let store: VideoPreview
        init(store: VideoPreview) { self.store = store }
        func detach(_ view: PreviewLayerView) {
            guard let layer = view.displayLayer else { return }
            store.detach(layer)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(store: store) }

    func makeNSView(context: Context) -> PreviewLayerView {
        let view = PreviewLayerView()
        if let layer = view.displayLayer { store.attach(layer) }
        return view
    }

    func updateNSView(_ nsView: PreviewLayerView, context: Context) {
        guard let layer = nsView.displayLayer else { return }
        store.attach(layer)
    }

    static func dismantleNSView(_ nsView: PreviewLayerView, coordinator: Coordinator) {
        coordinator.detach(nsView)
    }
}
