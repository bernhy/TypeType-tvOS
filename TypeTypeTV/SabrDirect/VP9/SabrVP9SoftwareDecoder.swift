import CoreMedia
import CoreVideo
import Foundation

/// One stateful decoder per playback consumer (new on seek/reconnect).
/// Only this serial queue touches libvpx, its references and the output pool.
final class SabrVP9SoftwareDecoder: @unchecked Sendable {
    enum Output {
        case frame(CMSampleBuffer)
        case skipped
        case backpressure
    }

    private let queue = DispatchQueue(label: "org.typetype.tv.vp9.decode", qos: .userInitiated)
    private let threads: Int
    private var context: OpaquePointer?
    private var pool: CVPixelBufferPool?
    private var outputFormat: CMVideoFormatDescription?
    private var configuration: Data?
    private var width = 0
    private var height = 0
    private var started = false
    #if DEBUG
    private var frames = 0
    private var totalDecodeMs = 0.0
    private var maxDecodeMs = 0.0
    private var waits = 0
    #endif

    init(threads: Int) { self.threads = threads }

    deinit {
        // All submissions retain self until their continuation completes.
        // Destroy worker threads away from the UI actor as well.
        if let context {
            queue.async { TTVP9Destroy(context) }
        }
    }

    func decode(_ sample: CMSampleBuffer, discardBeforeMs: Int64) async throws -> Output {
        try Task.checkCancellation()
        let result: Output = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try autoreleasepool {
                        try self.decodeOnQueue(sample, discardBeforeMs: discardBeforeMs)
                    }
                })
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func decodeOnQueue(_ sample: CMSampleBuffer,
                               discardBeforeMs: Int64) throws -> Output {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              CMSampleBufferGetNumSamples(sample) == 1,
              let atoms = CMFormatDescriptionGetExtension(format,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let config = atoms["vpcC"] as? Data, config.count >= 12 else {
            throw SabrFailure.unsupported("libvpx: missing VP9 format")
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let w = Int(dimensions.width), h = Int(dimensions.height)
        let bytes = Array(config.prefix(12))
        guard SabrVP9SoftwarePolicy.supportsDimensions(width: w, height: h),
              bytes[4] == 0, bytes[6] >> 4 == 8,
              (bytes[6] >> 1) & 7 <= 1, bytes[8] != 16, bytes[8] != 18 else {
            throw SabrFailure.unsupported("libvpx: only SDR VP9 profile 0 (8-bit 4:2:0)")
        }
        let pixelType = bytes[6] & 1 == 1
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample,
            createIfNecessary: false) as? [NSDictionary])?.first
        let isSync = !(attachments?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        // Skip any leading undecodable inter frames after a new seek. Once
        // a real RAP arrives all packets, including invisible ones, matter.
        if !started && !isSync { return .skipped }
        let hidden = (attachments?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool ?? false) ||
            CMTimeCompare(pts, CMTime(value: discardBeforeMs, timescale: 1_000)) < 0

        if configuration == nil {
            width = w
            height = h
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelType,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferBytesPerRowAlignmentKey as String: 64
            ]
            var created: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                attributes as CFDictionary, &created)
            guard status == kCVReturnSuccess, let created else {
                throw SabrFailure.unsupported("libvpx: cannot create NV12 pool (\(status))")
            }
            pool = created
            configuration = config
        } else if configuration != config || width != w || height != h {
            // Do not create a second pool while the renderer owns the first.
            // A new playback generation can safely configure another format.
            throw SabrFailure.unsupported("libvpx: midstream format change")
        }

        var pixelBuffer: CVPixelBuffer?
        if !hidden {
            guard let pool else { throw SabrFailure.unsupported("libvpx: missing pool") }
            let limit = SabrVP9SoftwarePolicy.surfaceLimit(width: w, height: h)
            let auxiliary = [kCVPixelBufferPoolAllocationThresholdKey as String: limit]
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                kCFAllocatorDefault, pool, auxiliary as CFDictionary, &pixelBuffer)
            if status == kCVReturnWouldExceedAllocationThreshold {
                // Crucially no libvpx input was consumed. The caller retries
                // this same compressed packet when a surface becomes free.
                #if DEBUG
                waits += 1
                #endif
                return .backpressure
            }
            guard status == kCVReturnSuccess, pixelBuffer != nil else {
                throw SabrFailure.unsupported("libvpx: NV12 allocation failed (\(status))")
            }
        }
        if context == nil {
            guard let created = TTVP9Create(Int32(threads)) else {
                throw SabrFailure.unsupported("libvpx: decoder initialization failed")
            }
            context = created
            #if DEBUG
            NSLog("TypeType VP9 LIBVPX init width=%d height=%d threads=%d poolLimit=%d",
                  w, h, threads, SabrVP9SoftwarePolicy.surfaceLimit(width: w, height: h))
            #endif
        }
        guard let context else { throw SabrFailure.unsupported("libvpx: missing decoder") }
        #if DEBUG
        let before = ProcessInfo.processInfo.systemUptime
        #endif
        let result = TTVP9Decode(context, sample, pixelBuffer)
        guard result >= 0 else {
            throw SabrFailure.unsupported("libvpx: \(String(cString: TTVP9Error(context)))")
        }
        started = true
        guard result == 1, let pixelBuffer else { return .skipped }
        Self.attachColor(to: pixelBuffer, config: bytes)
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
        let elapsed = (ProcessInfo.processInfo.systemUptime - before) * 1_000
        frames += 1
        totalDecodeMs += elapsed
        maxDecodeMs = max(maxDecodeMs, elapsed)
        if frames == 1 || frames % 120 == 0 {
            NSLog("TypeType VP9 LIBVPX frames=%d avgDecodeCopyMs=%.2f maxMs=%.2f poolWaits=%d",
                  frames, totalDecodeMs / Double(frames), maxDecodeMs, waits)
        }
        #endif
        return .frame(output)
    }

    private static func attachColor(to pixelBuffer: CVPixelBuffer, config: [UInt8]) {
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
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    }
}
