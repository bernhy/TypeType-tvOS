import CoreMedia
import CoreVideo
import Foundation

/// A playback-owned pool, shared by successive decoder generations for the
/// same selected video. CoreVideo only recycles a surface once its last
/// owner (including the renderer) releases it. Rapid seeks therefore do not
/// allocate a fresh set of 4K surfaces for every cancelled decoder.
final class SabrVP9SurfacePool: @unchecked Sendable {
    private struct Key: Equatable {
        let width: Int
        let height: Int
        let pixelType: OSType
    }

    private struct Entry {
        let key: Key
        let pool: CVPixelBufferPool
        let auxiliary: CFDictionary
    }

    static func limit(width: Int, height: Int, pixelType: OSType) -> Int {
        let tenBit = pixelType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            pixelType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        return SabrVP9SoftwarePolicy.surfaceLimit(width: width, height: height, tenBit: tenBit)
    }

    private let lock = NSLock()
    private var entry: Entry?

    /// nil means the existing allocation threshold is reached. The caller
    /// must retry BEFORE consuming the corresponding compressed packet.
    func take(width: Int, height: Int, pixelType: OSType) throws -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let key = Key(width: width, height: height, pixelType: pixelType)
        if entry?.key != key {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelType,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferBytesPerRowAlignmentKey as String: 64
            ]
            var created: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                attributes as CFDictionary, &created)
            guard status == kCVReturnSuccess, let created else {
                throw SabrFailure.unsupported("libvpx: cannot create pixel buffer pool (\(status))")
            }
            let limit = Self.limit(width: width, height: height, pixelType: pixelType)
            let auxiliary = [kCVPixelBufferPoolAllocationThresholdKey as String: limit] as CFDictionary
            entry = Entry(key: key, pool: created, auxiliary: auxiliary)
            #if DEBUG
            NSLog("TypeType VP9 LIBVPX pool-created width=%d height=%d limit=%d", width, height, limit)
            #endif
        }
        guard let entry else { throw SabrFailure.unsupported("libvpx: missing pool") }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, entry.pool, entry.auxiliary, &pixelBuffer)
        if status == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw SabrFailure.unsupported("libvpx: pixel buffer allocation failed (\(status))")
        }
        return pixelBuffer
    }
}

/// One stateful decoder per playback consumer (new on seek/reconnect).
/// Only this serial queue touches libvpx, its references and output format.
/// Decoded surfaces (not codec reference frames) can be reused after a seek.
final class SabrVP9SoftwareDecoder: @unchecked Sendable {
    enum Output {
        case frame(CMSampleBuffer)
        case skipped
        case backpressure
    }

    // Cancellation is checked between packets, so longer batches reduce
    // actor round trips during 4K seeks without delaying the next seek.
    static let prerollBatchLimit = 12

    private let queue = DispatchQueue(label: "org.typetype.tv.vp9.decode", qos: .userInitiated)
    private let threads: Int
    private let surfaces: SabrVP9SurfacePool
    private var context: OpaquePointer?
    private var inputFormat: CMFormatDescription?
    private var outputFormat: CMVideoFormatDescription?
    private var configuration: Data?
    private var colorAttachments: CFDictionary?
    private var pixelType: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private var width = 0
    private var height = 0
    private var started = false
    #if DEBUG
    private var frames = 0
    private var totalDecodeMs = 0.0
    private var maxDecodeMs = 0.0
    private var waits = 0
    private var prerollPackets = 0
    private var prerollMs = 0.0
    #endif

    init(threads: Int, surfaces: SabrVP9SurfacePool = SabrVP9SurfacePool()) {
        self.threads = threads
        self.surfaces = surfaces
    }

    deinit {
        // All submissions retain self until their continuation completes.
        // Destroy worker threads away from the UI actor as well.
        if let context {
            queue.async { TTVP9Destroy(context) }
        }
    }

    private static func attachments(_ sample: CMSampleBuffer) -> NSDictionary? {
        (CMSampleBufferGetSampleAttachmentsArray(sample,
            createIfNecessary: false) as? [NSDictionary])?.first
    }

    private static func isIndependent(_ attachments: NSDictionary?) -> Bool {
        attachments?[kCMSampleAttachmentKey_DependsOnOthers] as? Bool == false &&
            attachments?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    private static func isHidden(_ sample: CMSampleBuffer, attachments: NSDictionary?,
                                 discardBeforeMs: Int64) -> Bool {
        (attachments?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool ?? false) ||
            CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample),
                          CMTime(value: discardBeforeMs, timescale: 1_000)) < 0
    }

    static func hiddenPrefixEnd(in samples: [CMSampleBuffer], from start: Int,
                                discardBeforeMs: Int64) -> Int {
        var index = start
        while index < samples.count, index - start < prerollBatchLimit {
            let sample = samples[index]
            guard isHidden(sample, attachments: attachments(sample),
                           discardBeforeMs: discardBeforeMs) else { break }
            index += 1
        }
        return index
    }

    /// The WebM reader marks only verified VP9 keyframes as independent.
    /// Drop older queued GOPs before the last such RAP at/before the seek
    /// target. Never skip past a visible sample at/after the target, nor
    /// trust missing sync attachments. Native/hardware seek is unchanged.
    static func seekPrefixStart(in samples: ArraySlice<CMSampleBuffer>,
                                targetMs: Int64) -> Int {
        let target = CMTime(value: targetMs, timescale: 1_000)
        var latest = samples.startIndex
        for index in samples.indices {
            let sample = samples[index]
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let flags = attachments(sample)
            guard pts.isNumeric else { break }
            let comparison = CMTimeCompare(pts, target)
            if comparison <= 0, isIndependent(flags) {
                latest = index
            }
            if comparison >= 0 && !isHidden(sample, attachments: flags,
                                             discardBeforeMs: targetMs) {
                break
            }
        }
        return latest
    }

    /// Preroll references must be fully decoded, but do not enter the
    /// renderer or allocate output surfaces. Submit a bounded batch directly
    /// to the serial queue instead of bouncing to the main actor per packet.
    func decodePreroll(_ packets: ArraySlice<CMSampleBuffer>,
                       discardBeforeMs: Int64) async throws {
        guard packets.count <= Self.prerollBatchLimit else {
            throw SabrFailure.unsupported("libvpx: oversized preroll batch")
        }
        try Task.checkCancellation()
        // A cancelled seek may finish the current packet, but should not
        // use the CPU for the remaining obsolete frames in this batch.
        let cancellation = DispatchWorkItem {}
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    continuation.resume(with: Result {
                        try autoreleasepool {
                            #if DEBUG
                            let before = SabrConsoleDiagnostics.verbose ? ProcessInfo.processInfo.systemUptime : 0
                            #endif
                            for packet in packets {
                                if cancellation.isCancelled { throw CancellationError() }
                                guard case .skipped = try self.decodeOnQueue(packet,
                                    discardBeforeMs: discardBeforeMs, prerollOnly: true) else {
                                    throw SabrFailure.unsupported("libvpx: visible packet in preroll batch")
                                }
                            }
                            #if DEBUG
                            if SabrConsoleDiagnostics.verbose {
                                self.prerollPackets += packets.count
                                self.prerollMs += (ProcessInfo.processInfo.systemUptime - before) * 1_000
                            }
                            #endif
                        }
                    })
                }
            }
        }, onCancel: { cancellation.cancel() })
        try Task.checkCancellation()
    }

    func decode(_ sample: CMSampleBuffer, discardBeforeMs: Int64) async throws -> Output {
        try Task.checkCancellation()
        let measured = try await decodeTimed(sample, discardBeforeMs: discardBeforeMs)
        return measured.output
    }

    func decodeTimed(_ sample: CMSampleBuffer, discardBeforeMs: Int64) async throws
        -> (output: Output, milliseconds: Double) {
        try Task.checkCancellation()
        let result: (Output, Double) = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try autoreleasepool {
                        let before = DispatchTime.now().uptimeNanoseconds
                        let output = try self.decodeOnQueue(sample, discardBeforeMs: discardBeforeMs)
                        let elapsed = DispatchTime.now().uptimeNanoseconds - before
                        return (output, Double(elapsed) / 1_000_000)
                    }
                })
            }
        }
        try Task.checkCancellation()
        return result
    }

    /// A WebM fragment shares one cached CoreMedia format description.
    /// Parse/bridge/validate vpcC once per distinct description, not every
    /// packet. Still validate content when a different description arrives.
    private func prepareFormat(_ format: CMFormatDescription) throws {
        if let inputFormat, inputFormat === format { return }
        guard let atoms = CMFormatDescriptionGetExtension(format,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let config = atoms["vpcC"] as? Data, config.count >= 12 else {
            throw SabrFailure.unsupported("libvpx: missing VP9 format")
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let w = Int(dimensions.width), h = Int(dimensions.height)
        let bytes = Array(config.prefix(12))
        guard SabrVP9SoftwarePolicy.supportsDimensions(width: w, height: h),
              SabrVP9SoftwarePolicy.supportsProfile(bytes[4], depth: bytes[6] >> 4),
              (bytes[6] >> 1) & 7 <= 1 else {
            throw SabrFailure.unsupported("libvpx: expected 8-bit or 10-bit VP9 4:2:0")
        }
        if let configuration {
            guard configuration == config, width == w, height == h else {
                // A fresh decoder generation is required for format changes.
                throw SabrFailure.unsupported("libvpx: midstream format change")
            }
        } else {
            width = w
            height = h
            let full = bytes[6] & 1 == 1
            if bytes[6] >> 4 == 10 {
                pixelType = full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                 : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else {
                pixelType = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            }
            configuration = config
            colorAttachments = Self.makeColorAttachments(config: bytes)
        }
        inputFormat = format
    }

    private func decodeOnQueue(_ sample: CMSampleBuffer,
                               discardBeforeMs: Int64, prerollOnly: Bool = false) throws -> Output {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              CMSampleBufferGetNumSamples(sample) == 1 else {
            throw SabrFailure.unsupported("libvpx: missing VP9 format")
        }
        try prepareFormat(format)
        let attachments = Self.attachments(sample)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        // Skip any leading undecodable inter frames after a new seek. Once
        // a real RAP arrives all packets, including invisible ones, matter.
        let hidden = Self.isHidden(sample, attachments: attachments,
                                   discardBeforeMs: discardBeforeMs)
        if prerollOnly && !hidden {
            throw SabrFailure.unsupported("libvpx: visible packet in preroll batch")
        }
        if !started && !Self.isIndependent(attachments) { return .skipped }

        var pixelBuffer: CVPixelBuffer?
        if !hidden {
            pixelBuffer = try surfaces.take(width: width, height: height, pixelType: pixelType)
            if pixelBuffer == nil {
                // No input consumed; retry when a renderer-held surface
                // becomes free, even across a rapid seek.
                #if DEBUG
                if SabrConsoleDiagnostics.verbose { waits += 1 }
                #endif
                return .backpressure
            }
        }
        if context == nil {
            guard let created = TTVP9Create(Int32(threads)) else {
                throw SabrFailure.unsupported("libvpx: decoder initialization failed")
            }
            context = created
            #if DEBUG
            NSLog("TypeType VP9 LIBVPX init width=%d height=%d threads=%d poolLimit=%d",
                  width, height, threads,
                  SabrVP9SurfacePool.limit(width: width, height: height, pixelType: pixelType))
            #endif
        }
        guard let context else { throw SabrFailure.unsupported("libvpx: missing decoder") }
        #if DEBUG
        let before = SabrConsoleDiagnostics.verbose ? ProcessInfo.processInfo.systemUptime : 0
        #endif
        let result = TTVP9Decode(context, sample, pixelBuffer)
        guard result >= 0 else {
            throw SabrFailure.unsupported("libvpx: \(String(cString: TTVP9Error(context)))")
        }
        started = true
        guard result == 1, let pixelBuffer else { return .skipped }
        if let colorAttachments {
            CVBufferSetAttachments(pixelBuffer, colorAttachments, .shouldPropagate)
        }
        if outputFormat == nil {
            var created: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                formatDescriptionOut: &created)
            guard status == noErr, let created else {
                throw SabrFailure.unsupported("libvpx: image format failed (\(status))")
            }
            outputFormat = created
        }
        guard let outputFormat else { throw SabrFailure.unsupported("libvpx: missing output format") }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: outputFormat, sampleTiming: &timing, sampleBufferOut: &output)
        guard status == noErr, let output else {
            throw SabrFailure.unsupported("libvpx: image sample failed (\(status))")
        }
        #if DEBUG
        if SabrConsoleDiagnostics.verbose {
            let elapsed = (ProcessInfo.processInfo.systemUptime - before) * 1_000
            frames += 1
            totalDecodeMs += elapsed
            maxDecodeMs = max(maxDecodeMs, elapsed)
            if frames == 1 || frames % 120 == 0 {
                NSLog("TypeType VP9 LIBVPX frames=%d avgDecodeCopyMs=%.2f maxMs=%.2f poolWaits=%d",
                      frames, totalDecodeMs / Double(frames), maxDecodeMs, waits)
            }
            if frames == 1 {
                NSLog("TypeType VP9 LIBVPX preroll packets=%d decodeMs=%.2f", prerollPackets, prerollMs)
            }
        }
        #endif
        return .frame(output)
    }

    private static func makeColorAttachments(config: [UInt8]) -> CFDictionary {
        // vpcC carries the same ISO color metadata as the WebM track.
        let matrix: CFString
        switch config[9] {
        case 5, 6: matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case 9: matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020
        default: matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        let primaries: CFString
        switch config[7] {
        case 5: primaries = kCVImageBufferColorPrimaries_EBU_3213
        case 6: primaries = kCVImageBufferColorPrimaries_SMPTE_C
        case 9: primaries = kCVImageBufferColorPrimaries_ITU_R_2020
        default: primaries = kCVImageBufferColorPrimaries_ITU_R_709_2
        }
        let transfer: CFString
        switch config[8] {
        case 14, 15: transfer = kCVImageBufferTransferFunction_ITU_R_2020
        case 16: transfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case 18: transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: transfer = kCVImageBufferTransferFunction_ITU_R_709_2
        }
        return [
            kCVImageBufferYCbCrMatrixKey as String: matrix,
            kCVImageBufferColorPrimariesKey as String: primaries,
            kCVImageBufferTransferFunctionKey as String: transfer
        ] as CFDictionary
    }
}
