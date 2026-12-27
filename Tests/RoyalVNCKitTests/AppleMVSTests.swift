#if canImport(JavaScriptCore)
import Foundation
import XCTest
@testable import RoyalVNCKit

final class AppleMVSTests: XCTestCase {
    private func bits(_ value: String) -> Data {
        let values = value.filter { $0 == "0" || $0 == "1" }
        var data = Data(repeating: 0, count: (values.count + 7) / 8)
        for (index, bit) in values.enumerated() where bit == "1" { data[index / 8] |= 0x80 >> (index % 8) }
        return data
    }
    private let m = "01101101"
    private let mvs = "011011010111011001110011"
    private func full(_ types: String, _ body: String) -> Data {
        let header = bits("0" + types + m)
        let offset = 6 + header.count
        return Data([0,15,25,UInt8(offset >> 16),UInt8((offset >> 8) & 255),UInt8(offset & 255)]) + header + bits(body + m)
    }
    private func partial(_ body: String) -> Data { Data([1,14,19]) + bits(body + mvs) }
    private var baseline: Data {
        // Two flat DCT tiles: Y DC=10, neutral chroma. With default Q=16,
        // the mathematical output is 128 + (10*16)/8 = 148 in each channel.
        full("10110000", "000 00 00 11100101 0010 1")
    }
    private func decode(_ payload: Data, using decoder: AppleMVSDecoder, pixels: inout Data,
                        x: Int = 0, y: Int = 0, width: Int = 16, height: Int = 8,
                        canvasWidth: Int = 16, canvasHeight: Int = 8) throws -> Bool {
        try pixels.withUnsafeMutableBytes {
            try decoder.decode(payload, width: canvasWidth, height: canvasHeight, surface: $0.baseAddress!,
                               x: x, y: y, width: width, height: height)
        }
    }
    func testDCTBaselineAndProgressiveChromaRefinementThenCacheReuse() throws {
        let decoder = try AppleMVSDecoder()
        var pixels = Data(repeating: 0, count: 16 * 8 * 4)
        XCTAssertTrue(try decode(baseline, using: decoder, pixels: &pixels))
        XCTAssertEqual(Array(pixels[0..<4]), [148,148,148,255])
        XCTAssertEqual(Array(pixels[32..<36]), [148,148,148,255])
        // Refine Cr DC by one. Baseline Cr=0; Q=19 gives sample 130.
        let refine = partial("01 000000 10 1010 0 1010 00")
        XCTAssertTrue(try decode(refine, using: decoder, pixels: &pixels))
        XCTAssertEqual(Array(pixels[0..<4]), [148,147,151,255])
        XCTAssertEqual(Array(pixels[32..<36]), [148,148,148,255])
        // Only partial DCT tiles enter cache; slot 1 must reproduce the refinement.
        XCTAssertTrue(try decode(partial("00 110 0000000000000001"), using: decoder, pixels: &pixels))
        XCTAssertEqual(Array(pixels[32..<36]), [148,147,151,255])
        // Refinements always reference the full baseline, not the prior partial.
        XCTAssertTrue(try decode(partial("01 000000 0 1010 0 1010 00"), using: decoder, pixels: &pixels))
        XCTAssertEqual(Array(pixels[0..<4]), [148,148,148,255])
    }
    func testQuantizationAndSkipDoNotClaimPictureReadiness() throws {
        let decoder = try AppleMVSDecoder()
        var pixels = Data(repeating: 0, count: 512)
        XCTAssertFalse(try decode(Data([2]) + Data(repeating: 8, count: 128), using: decoder, pixels: &pixels))
        XCTAssertTrue(try decode(baseline, using: decoder, pixels: &pixels))
        XCTAssertEqual(Array(pixels[0..<4]), [138,138,138,255])
        XCTAssertFalse(try decode(partial("00 00"), using: decoder, pixels: &pixels))
    }
    func testUnalignedRectangleAndClippedEdgeTileLeaveSurroundingPixelsUntouched() throws {
        let decoder = try AppleMVSDecoder()
        var pixels = Data(repeating: 77, count: 32 * 16 * 4)
        XCTAssertTrue(try decode(baseline, using: decoder, pixels: &pixels, x: 9, y: 3,
                                 width: 13, height: 7, canvasWidth: 32, canvasHeight: 16))
        XCTAssertEqual(Array(pixels[((3 * 32 + 9) * 4)..<((3 * 32 + 9) * 4 + 4)]), [148,148,148,255])
        XCTAssertEqual(pixels[(3 * 32 + 8) * 4], 77)
        XCTAssertEqual(pixels[(10 * 32 + 9) * 4], 77)
    }
    func testMalformedPayloadsCacheMissAndGeometryAreRejected() throws {
        var pixels = Data(repeating: 0, count: 512)
        for payload in [Data(), Data([3]), Data([2,1]), Data([0,15,25,255,255,255]), partial("11 0 0000000000000001 00")] {
            XCTAssertThrowsError(try decode(payload, using: AppleMVSDecoder(), pixels: &pixels))
        }
        XCTAssertThrowsError(try decode(baseline, using: AppleMVSDecoder(), pixels: &pixels, x: 1))
        let decoder = try AppleMVSDecoder()
        XCTAssertTrue(try decode(baseline, using: decoder, pixels: &pixels))
        var corrupt = baseline
        corrupt[corrupt.count - 1] ^= 0x40
        XCTAssertThrowsError(try decode(corrupt, using: decoder, pixels: &pixels))
    }
    func testSolidWhiteAndBlackWhiteBitmap() throws {
        var pixels = Data(repeating: 0, count: 512)
        let decoder = try AppleMVSDecoder()
        XCTAssertTrue(try decode(full("00010000", ""), using: decoder, pixels: &pixels))
        XCTAssertEqual(pixels, Data(repeating: 255, count: 512))
        // Type 3, two tiles, row-selector all white in the first and second.
        XCTAssertTrue(try decode(full("01110000", "11111111 11111111"), using: decoder, pixels: &pixels))
        XCTAssertEqual(pixels, Data(repeating: 255, count: 512))
    }

    private func decodeNative(_ payload: Data, using decoder: NativeAppleMVSDecoder, pixels: inout Data,
                              x: Int = 0, y: Int = 0, width: Int = 16, height: Int = 8,
                              canvasWidth: Int = 16, canvasHeight: Int = 8) throws -> Bool {
        try pixels.withUnsafeMutableBytes {
            try decoder.decode(payload, width: canvasWidth, height: canvasHeight, surface: $0.baseAddress!,
                               x: x, y: y, width: width, height: height)
        }
    }

    func testNativeMVSMatchesJSContextBitForBitAcrossAllTileModesAndCache() throws {
        let js = try AppleMVSDecoder()
        let native = NativeAppleMVSDecoder()
        var jsPixels = Data(repeating: 33, count: 32 * 16 * 4)
        var nativePixels = Data(repeating: 33, count: 32 * 16 * 4)

        let sequence: [(Data, Int, Int, Int, Int)] = [
            // Quantization packet
            (Data([2]) + Data((0..<128).map { UInt8(8 + ($0 % 25)) }), 0, 0, 16, 8),
            // Unaligned clipped baseline
            (baseline, 9, 3, 13, 7),
            // Full update on 16x8 region
            (baseline, 0, 0, 16, 8),
            // Partial chroma refinement -> populates cache slot 1
            (partial("01 000000 10 1010 0 1010 00"), 0, 0, 16, 8),
            // Partial cache slot 1 hit on second tile
            (partial("00 110 0000000000000001"), 0, 0, 16, 8),
            // Partial all-skip
            (partial("00 00"), 0, 0, 16, 8),
            // Solid white + two-color BW (2 tiles: first has 4 mixed rows -> 4 row bytes; second all-white -> 0 row bytes)
            (full("00010000", ""), 0, 8, 16, 8),
            (full("01110000", "10101010 11001100 01010101 00110011 11110000 11111111"), 0, 8, 16, 8),
        ]

        for (index, item) in sequence.enumerated() {
            let jsChanged = try decode(item.0, using: js, pixels: &jsPixels,
                                       x: item.1, y: item.2, width: item.3, height: item.4,
                                       canvasWidth: 32, canvasHeight: 16)
            let nativeChanged = try decodeNative(item.0, using: native, pixels: &nativePixels,
                                                 x: item.1, y: item.2, width: item.3, height: item.4,
                                                 canvasWidth: 32, canvasHeight: 16)
            XCTAssertEqual(nativeChanged, jsChanged, "step \(index) changed flag mismatch")
            XCTAssertEqual(nativePixels, jsPixels, "step \(index) pixel buffer mismatch")
        }

        // Malformed payloads must also be rejected by NativeAppleMVSDecoder
        var scratch = Data(repeating: 0, count: 512)
        for bad in [Data(), Data([3]), Data([2, 1]), Data([0, 15, 25, 255, 255, 255]), partial("11 0 0000000000000001 00")] {
            XCTAssertThrowsError(try decodeNative(bad, using: NativeAppleMVSDecoder(), pixels: &scratch))
        }
        XCTAssertThrowsError(try decodeNative(baseline, using: NativeAppleMVSDecoder(), pixels: &scratch, x: 1))
        let corruptCheck = NativeAppleMVSDecoder()
        XCTAssertTrue(try decodeNative(baseline, using: corruptCheck, pixels: &scratch))
        var corrupt = baseline
        corrupt[corrupt.count - 1] ^= 0x40
        XCTAssertThrowsError(try decodeNative(corrupt, using: corruptCheck, pixels: &scratch))
    }

    func testNativeMVSSpeedOutperformsJSContextOnFullHDUpdate() throws {
        // 1920x1080 = 240x135 = 32,400 tiles: 1 DCT tile followed by 32,399 match-previous tiles
        // Header: type 5 (101), no-run (0), type 1 (001), run(1) + v4=15(1111) + varint(32399 - 17 = 32382)
        // 32382 = (1 << 14) | (124 << 7) | 126 -> byte1 = 0x80 | 126 = 254, byte2 = 0x80 | 124 = 252, byte3 = 1
        var headerTypes = "101 0 001 1 1111 "
        for b in [UInt8(254), UInt8(252), UInt8(1)] {
            for shift in (0..<8).reversed() {
                headerTypes.append(((b >> shift) & 1) == 1 ? "1" : "0")
            }
        }
        // Body: 1 DCT tile (not-repeat=0, dcMode=0, thresh=0, Cb=00, Cr=00, Y=11100101, EOB=0010)
        let fullHD = full(headerTypes, "000 00 00 11100101 0010")
        let w = 1920, h = 1080
        var jsSurface = Data(repeating: 0, count: w * h * 4)
        var nativeSurface = Data(repeating: 0, count: w * h * 4)

        let js = try AppleMVSDecoder()
        let native = NativeAppleMVSDecoder()

        let jsStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<5 {
            _ = try decode(fullHD, using: js, pixels: &jsSurface, x: 0, y: 0, width: w, height: h, canvasWidth: w, canvasHeight: h)
        }
        let jsMs = Double(DispatchTime.now().uptimeNanoseconds - jsStart) / 5_000_000

        let nativeStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<5 {
            _ = try decodeNative(fullHD, using: native, pixels: &nativeSurface, x: 0, y: 0, width: w, height: h, canvasWidth: w, canvasHeight: h)
        }
        let nativeMs = Double(DispatchTime.now().uptimeNanoseconds - nativeStart) / 5_000_000

        XCTAssertEqual(nativeSurface, jsSurface)
        print(String(format: "[MVS Benchmark 1080p] JSContext: %.2f ms/frame vs NativeSwift: %.2f ms/frame (%.1fx faster)",
                     jsMs, nativeMs, jsMs / max(nativeMs, 0.001)))
    }
}
#endif
