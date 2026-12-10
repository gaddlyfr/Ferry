import CoreMedia
import Foundation
import VideoToolbox

/// Kodek podglądu ekranu (PROTOCOL 6.4).
enum ScreenCodec: String, Sendable {
    case jpeg
    case h264
}

/// Przepływność H.264 z jakości i rozmiaru: ok. 4 / 8 / 16 Mbit/s dla 1080p (niska / średnia / wysoka).
enum H264Bitrate {
    static func bitsPerSecond(width: Int, height: Int, quality: Double, fps: Int) -> Int {
        let base = 8_000_000.0 * Double(width * height) / Double(1920 * 1080)
        let qualityFactor = pow(2, (quality - 0.6) / 0.2) // 0,4 → ×0,5; 0,6 → ×1; 0,8 → ×2
        let fpsFactor = max(0.5, min(1.5, Double(fps) / 30))
        return Int(max(500_000, min(40_000_000, base * qualityFactor * fpsFactor)))
    }
}

/// Sprzętowy koder H.264 (VideoToolbox), niskie opóźnienie: bez klatek B, klatka kluczowa co 2 s albo na żądanie.
/// Wynik: Annex B (kody startu), klatka kluczowa z SPS i PPS.
final class H264Encoder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var config: (width: Int, height: Int, fps: Int, bitrate: Int)?
    private var forceKey = true
    private var frameIndex: Int64 = 0

    func requestKeyframe() {
        lock.lock()
        forceKey = true
        lock.unlock()
    }

    func encode(_ buffer: CVPixelBuffer, fps: Int, quality: Double) -> (data: Data, isKey: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bitrate = H264Bitrate.bitsPerSecond(width: width, height: height, quality: quality, fps: fps)
        if session == nil || config?.width != width || config?.height != height || config?.fps != fps {
            guard makeSession(width: width, height: height, fps: fps, bitrate: bitrate) else { return nil }
        } else if config?.bitrate != bitrate, let session {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
            config?.bitrate = bitrate
        }
        guard let session else { return nil }
        let key = forceKey
        forceKey = false
        frameIndex += 1
        let properties = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        var result: (Data, Bool)?
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                                                     presentationTimeStamp: CMTime(value: frameIndex, timescale: CMTimeScale(fps)),
                                                     duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                                     frameProperties: properties, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample else { return }
            result = H264Format.annexB(from: sample)
        }
        guard status == noErr else {
            self.session = nil
            forceKey = true
            return nil
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        if result == nil { forceKey = true }
        return result
    }

    private func makeSession(width: Int, height: Int, fps: Int, bitrate: Int) -> Bool {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        var created: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status != noErr {
            // Starsze komputery bez trybu niskiego opóźnienia — zwykła sesja.
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let created else { return false }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(created)
        session = created
        config = (width, height, fps, bitrate)
        forceKey = true
        return true
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }
}

/// Dekoder H.264 (VideoToolbox): Annex B → bufor obrazu (BGRA, IOSurface — można go od razu pokazać na warstwie).
final class H264Decoder: @unchecked Sendable {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: (sps: Data, pps: Data)?

    /// nil = nie da się zdekodować (np. brak klatki kluczowej) — trzeba poprosić o klatkę kluczową.
    func decode(_ annexB: Data) -> CVPixelBuffer? {
        let units = H264Format.nalUnits(annexB)
        var sps: Data?, pps: Data?
        var slices: [Data] = []
        for unit in units {
            guard let header = unit.first else { continue }
            switch header & 0x1F {
            case 7: sps = unit
            case 8: pps = unit
            case 9: continue // separator
            default: slices.append(unit)
            }
        }
        if let sps, let pps, parameterSets?.sps != sps || parameterSets?.pps != pps {
            guard makeSession(sps: sps, pps: pps) else { return nil }
        }
        guard let session, let format, !slices.isEmpty else { return nil }
        // AVCC: długość (4 bajty) + jednostka NAL.
        var avcc = Data()
        for slice in slices {
            withUnsafeBytes(of: UInt32(slice.count).bigEndian) { avcc.append(contentsOf: $0) }
            avcc.append(slice)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                                                          dataLength: avcc.count) }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                        sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        var output: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { output = image }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return status == noErr ? output : nil
    }

    private func makeSession(sps: Data, pps: Data) -> Bool {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        var created: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                                                                           parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &created)
            }
        }
        guard status == noErr, let created else { return false }
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        var decoder: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: created, decoderSpecification: nil, imageBufferAttributes: attributes,
                                           outputCallback: nil, decompressionSessionOut: &decoder) == noErr, let decoder else { return false }
        session = decoder
        format = created
        parameterSets = (sps, pps)
        return true
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }
}

/// Przeliczenia formatów H.264: AVCC (długości) ↔ Annex B (kody startu).
enum H264Format {
    static let startCode = Data([0, 0, 0, 1])

    /// Próbka z kodera → Annex B; dla klatki kluczowej z SPS i PPS na początku.
    static func annexB(from sample: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var output = Data()
        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let pointer {
                    output.append(startCode)
                    output.append(pointer, count: size)
                }
            }
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return nil }
        let avcc = Data(bytes: pointer, count: length)
        var offset = 0
        while offset + 4 <= avcc.count {
            let size = avcc[avcc.startIndex + offset..<avcc.startIndex + offset + 4].reduce(0) { $0 << 8 | Int($1) }
            offset += 4
            guard size > 0, offset + size <= avcc.count else { break }
            output.append(startCode)
            output.append(avcc[avcc.startIndex + offset..<avcc.startIndex + offset + size])
            offset += size
        }
        return (output, isKey)
    }

    /// Annex B → jednostki NAL (bez kodów startu; kody 3- i 4-bajtowe).
    static func nalUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(index: Int, length: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                }
                if i + 3 < bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        var units: [Data] = []
        for (n, start) in starts.enumerated() {
            let begin = start.index + start.length
            let end = n + 1 < starts.count ? starts[n + 1].index : bytes.count
            if end > begin { units.append(Data(bytes[begin..<end])) }
        }
        return units
    }
}
