import CoreVideo
import XCTest
@testable import Ferry

/// Kodowanie i dekodowanie H.264 (VideoToolbox) oraz format Annex B.
final class H264Tests: XCTestCase {
    /// Syntetyczna klatka BGRA z przesuwającym się wzorem (żeby klatki P coś zawierały).
    static func frame(_ n: Int, width: Int = 1280, height: Int = 720) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pb = buffer!
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * row + x * 4
                p[0] = UInt8((x + n * 8) % 256); p[1] = UInt8((y + n * 4) % 256); p[2] = UInt8(((x / 40 + y / 40 + n) % 2) * 200); p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    func testEncodeDecodeRoundTrip() throws {
        let encoder = H264Encoder()
        let decoder = H264Decoder()
        var keys = 0, bytes = 0
        let start = Date()
        for n in 0..<60 {
            let (data, isKey) = try XCTUnwrap(encoder.encode(Self.frame(n), fps: 30, quality: 0.6))
            if n == 0 { XCTAssertTrue(isKey, "Pierwsza klatka kluczowa") }
            if isKey { keys += 1 }
            bytes += data.count
            XCTAssertEqual(Array(data.prefix(4)), [0, 0, 0, 1], "Annex B")
            let image = try XCTUnwrap(decoder.decode(data), "klatka \(n)")
            XCTAssertEqual(CVPixelBufferGetWidth(image), 1280)
            XCTAssertEqual(CVPixelBufferGetHeight(image), 720)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(image), "Gotowe do pokazania na warstwie")
        }
        let perFrame = Date().timeIntervalSince(start) / 60 * 1000
        print(String(format: "H264 720p: %.1f ms/klatkę (koduj+dekoduj, z generowaniem), średnio %d KB, kluczowe: %d", perFrame, bytes / 60 / 1024, keys))
        XCTAssertLessThan(bytes / 60, 200_000, "Znacznie mniej niż JPEG")
    }

    func testDecoderNeedsKeyframeAndRequestWorks() throws {
        let encoder = H264Encoder()
        _ = encoder.encode(Self.frame(0), fps: 30, quality: 0.6)
        let (pFrame, isKey) = try XCTUnwrap(encoder.encode(Self.frame(1), fps: 30, quality: 0.6))
        XCTAssertFalse(isKey)
        XCTAssertNil(H264Decoder().decode(pFrame), "Bez klatki kluczowej nie da się dekodować")
        encoder.requestKeyframe()
        let (key, keyFlag) = try XCTUnwrap(encoder.encode(Self.frame(2), fps: 30, quality: 0.6))
        XCTAssertTrue(keyFlag)
        XCTAssertNotNil(H264Decoder().decode(key), "Nowy dekoder rusza od klatki kluczowej")
    }

    /// Strumień nagrany koderem Media Foundation na prawdziwym Windowsie (GitHub Actions, 1280×720, 60 klatek,
    /// kluczowe 0 i 30) — dekoder Maca musi oddać każdą klatkę od razu i z właściwymi kolorami.
    func testDecodesStreamFromWindowsEncoder() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "testvectors/screen-h264-windows.bin")
        let bytes = [UInt8](try Data(contentsOf: url))
        var frames: [(Data, Bool)] = []
        var p = 0
        while p < bytes.count {
            let len = Int(bytes[p + 1]) << 24 | Int(bytes[p + 2]) << 16 | Int(bytes[p + 3]) << 8 | Int(bytes[p + 4])
            frames.append((Data(bytes[(p + 5)..<(p + 5 + len)]), bytes[p] == 1))
            p += 5 + len
        }
        XCTAssertEqual(frames.count, 60)
        XCTAssertTrue(frames[0].1)
        let decoder = H264Decoder()
        for (i, (data, _)) in frames.enumerated() {
            let image = try XCTUnwrap(decoder.decode(data), "klatka \(i) z Windows")
            XCTAssertEqual(CVPixelBufferGetWidth(image), 1280)
            XCTAssertEqual(CVPixelBufferGetHeight(image), 720)
            if i == 0 {
                // Lewy górny róg wzoru: B=0, G=0, R=64.
                CVPixelBufferLockBaseAddress(image, .readOnly)
                let px = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
                XCTAssertLessThan(Int(px[0]), 16); XCTAssertLessThan(Int(px[1]), 16); XCTAssertEqual(Double(px[2]), 64, accuracy: 12)
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
            }
        }
    }

    func testNalUnitParsing() {
        let data = Data([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 4, 5])
        XCTAssertEqual(H264Format.nalUnits(data), [Data([0x67, 1, 2]), Data([0x68, 3]), Data([0x65, 4, 5])])
        XCTAssertEqual(H264Bitrate.bitsPerSecond(width: 1920, height: 1080, quality: 0.6, fps: 30), 8_000_000)
        XCTAssertEqual(H264Bitrate.bitsPerSecond(width: 1920, height: 1080, quality: 0.4, fps: 30), 4_000_000)
    }
}
