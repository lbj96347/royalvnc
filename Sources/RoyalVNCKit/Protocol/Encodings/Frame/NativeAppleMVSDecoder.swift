// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Native Swift port of the ARD MVS (encoding 1011) decoder originally from
// https://github.com/peetinc/noVNC-ARD (Copyright (c) 2026 Peet, Inc., MPL-2.0;
// see Sources/RoyalVNCKit/Resources/AppleMVS/PROVENANCE.md and LICENSE.txt).

import Foundation

/// Compiled native Swift decoder for Apple MVS (encoding 1011).
/// Operates directly on the BGRA32 framebuffer surface without JavaScriptCore or intermediate canvas copies.
final class NativeAppleMVSDecoder {
    private static let cacheSize = 65_000
    private static let cacheEntryY = 64
    private static let cacheEntryCr = 15
    private static let cacheEntryCb = 20
    private static let cacheEntrySize = 99 // 64 + 15 + 20
    private static let cbOffset = 64
    private static let crOffset = 128

    private static let zigzag: [Int] = [
         0,  1,  8, 16,  9,  2,  3, 10, 17, 24, 32, 25, 18, 11,  4,  5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13,  6,  7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63
    ]

    private static let defaultLumaQuant: [Int] = [
        16, 11, 11, 14, 24, 22, 24, 33,
        11, 12, 11, 11, 26, 18, 19, 23,
        13, 13, 14, 24, 20, 21, 22, 28,
        13, 17, 14, 21, 23, 25, 34, 34,
        17, 22, 18, 25, 31, 32, 34, 44,
        24, 20, 17, 27, 35, 40, 44, 54,
        30, 35, 28, 30, 34, 44, 54, 64,
        35, 30, 33, 38, 45, 55, 65, 75
    ]

    private static let defaultChromaQuant: [Int] = [
        19, 19, 24, 47, 76, 99, 99, 99,
        19, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99,
        47, 66, 99, 99, 99, 99, 99, 99,
        76, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99
    ]

    private struct YCbCrTables {
        let crR: [Int]
        let cbB: [Int]
        let crG: [Int]
        let cbG: [Int]
    }

    private static let colorTables: YCbCrTables = {
        var crR = [Int](repeating: 0, count: 256)
        var cbB = [Int](repeating: 0, count: 256)
        var crG = [Int](repeating: 0, count: 256)
        var cbG = [Int](repeating: 0, count: 256)
        for i in 0..<256 {
            let x = i - 128
            crR[i] = (91_881 * x + 32_768) >> 16
            cbB[i] = (116_130 * x + 32_768) >> 16
            crG[i] = -46_802 * x
            cbG[i] = -22_554 * x + 32_768
        }
        return YCbCrTables(crR: crR, cbB: cbB, crG: crG, cbG: cbG)
    }()

    private struct HuffmanTables {
        let maxCode: [Int]
        let minCode: [Int]
        let valPtr: [Int]
        let values: [UInt8]
        /// Packed `(length << 8) | symbol` for codes <= 8 bits; 0 when > 8 bits.
        let fast8: [UInt16]
    }

    private static let acHuffman: HuffmanTables = {
        let bits: [Int] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125]
        let values: [UInt8] = [
            0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12,
            0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
            0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08,
            0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
            0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16,
            0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
            0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
            0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
            0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
            0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
            0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
            0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
            0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98,
            0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
            0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6,
            0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
            0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4,
            0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
            0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA,
            0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
            0xF9, 0xFA
        ]
        var maxCode = [Int](repeating: -1, count: 17)
        var minCode = [Int](repeating: 0, count: 17)
        var valPtr = [Int](repeating: 0, count: 17)
        var fast8 = [UInt16](repeating: 0, count: 256)

        var code = 0
        var valIdx = 0
        for len in 1...16 {
            let count = bits[len - 1]
            if count == 0 {
                maxCode[len] = -1
                code <<= 1
                continue
            }
            minCode[len] = code
            valPtr[len] = valIdx
            if len <= 8 {
                let shift = 8 - len
                let span = 1 << shift
                for i in 0..<count {
                    let sym = UInt16(values[valIdx + i])
                    let packed = (UInt16(len) << 8) | sym
                    let prefix = (code + i) << shift
                    for fill in 0..<span {
                        fast8[prefix + fill] = packed
                    }
                }
            }
            valIdx += count
            maxCode[len] = code + count - 1
            code = (code + count) << 1
        }
        return HuffmanTables(maxCode: maxCode, minCode: minCode, valPtr: valPtr, values: values, fast8: fast8)
    }()

    private let logger: VNCLogger?
    private var lumaQuant = NativeAppleMVSDecoder.defaultLumaQuant
    private var chromaQuant = NativeAppleMVSDecoder.defaultChromaQuant

    private var coeffs = [Int16](repeating: 0, count: 192)
    private var dpcmState = [Int16](repeating: 0, count: 192)
    private var tileBuf = [UInt32](repeating: 0xFF00_0000, count: 64)
    private var cacheEntry = [Int8](repeating: 0, count: NativeAppleMVSDecoder.cacheEntrySize)
    private var dqBuf = [Int](repeating: 0, count: 64)
    private var idctWorkspace = [Int](repeating: 0, count: 64)
    private var ySpatial = [UInt8](repeating: 0, count: 64)
    private var cbSpatial = [UInt8](repeating: 0, count: 64)
    private var crSpatial = [UInt8](repeating: 0, count: 64)

    private var solidPixel: UInt32 = 0xFF00_0000
    private var twoColorA: UInt32 = 0xFFFF_FFFF
    private var twoColorB: UInt32 = NativeAppleMVSDecoder.packBGRA(r: 181, g: 213, b: 254)

    private var cache = [Int8](repeating: 0, count: NativeAppleMVSDecoder.cacheSize * NativeAppleMVSDecoder.cacheEntrySize)
    private var cacheWriteIdx = 0
    private var cacheLastIdx = 0
    private var cacheCount = 0
    private var cachePixels: [UInt32]?
    private var cachePixelGen: [UInt32]?
    private var quantGen: UInt32 = 1

    private var fbWidth = 0
    private var fbHeight = 0
    private var screenTilesX = 0
    private var screenTilesTotal = 0

    private var tileDescThreshold = [UInt8]()
    private var tileDescYCoeffs = [Int8]()
    private var tileDescCbValid = [UInt8]()
    private var tileDescCbDC = [Int8]()
    private var tileDescCrValid = [UInt8]()
    private var tileDescCrDC = [Int8]()
    private var tileDescFrameSeq = [UInt32]()
    private var tileDescRefIndex = [Int32]()
    private var tileDescMatchX = [Int16]()
    private var tileDescMatchY = [Int16]()
    private var frameSeq: UInt32 = 0

    init(logger: VNCLogger? = nil) {
        self.logger = logger
    }

    @inline(__always)
    private static func packBGRA(r: UInt8, g: UInt8, b: UInt8) -> UInt32 {
        UInt32(b) | (UInt32(g) << 8) | (UInt32(r) << 16) | 0xFF00_0000
    }

    @inline(__always)
    private static func clamp255(_ v: Int) -> UInt8 {
        if v <= 0 { return 0 }
        if v >= 255 { return 255 }
        return UInt8(v)
    }

    @inline(__always)
    private static func truncInt8(_ v: Int) -> Int {
        Int(Int8(truncatingIfNeeded: v))
    }

    private func fail(_ reason: String) throws -> Never {
        logger?.logError("Apple MVS decode failed: \(reason)")
        throw VNCError.protocol(.invalidData)
    }

    private func ensureScreenState(width: Int, height: Int) {
        guard width != fbWidth || height != fbHeight else { return }
        fbWidth = width
        fbHeight = height
        screenTilesX = (width + 7) / 8
        let screenTilesY = (height + 7) / 8
        screenTilesTotal = screenTilesX * screenTilesY

        tileDescThreshold = [UInt8](repeating: 0, count: screenTilesTotal)
        tileDescYCoeffs = [Int8](repeating: 0, count: screenTilesTotal * 64)
        tileDescCbValid = [UInt8](repeating: 0, count: screenTilesTotal)
        tileDescCbDC = [Int8](repeating: 0, count: screenTilesTotal)
        tileDescCrValid = [UInt8](repeating: 0, count: screenTilesTotal)
        tileDescCrDC = [Int8](repeating: 0, count: screenTilesTotal)
        tileDescFrameSeq = [UInt32](repeating: 0, count: screenTilesTotal)
        tileDescRefIndex = [Int32](repeating: -1, count: screenTilesTotal)
        tileDescMatchX = [Int16](repeating: 0, count: screenTilesTotal)
        tileDescMatchY = [Int16](repeating: 0, count: screenTilesTotal)
    }

    func decode(_ payload: Data, width canvasWidth: Int, height canvasHeight: Int,
                surface: UnsafeMutableRawPointer, x: Int, y: Int, width: Int, height: Int) throws -> Bool {
        guard (1...AppleMVSLimits.maximumPayload).contains(payload.count),
              canvasWidth > 0, canvasHeight > 0, canvasWidth <= 16_384, canvasHeight <= 16_384,
              canvasWidth * canvasHeight <= AppleMVSLimits.maximumPixels,
              x >= 0, y >= 0, width >= 0, height >= 0,
              x <= canvasWidth, y <= canvasHeight,
              width <= canvasWidth - x, height <= canvasHeight - y else {
            try fail("invalid bounds or payload size")
        }

        return try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                try fail("empty payload buffer")
            }
            let count = payload.count
            let updateType = base[0]
            if updateType > 2 ||
                (updateType == 2 && count != 129) ||
                (updateType == 0 && count < 8) ||
                (updateType == 1 && count < 6) {
                try fail("invalid update header")
            }
            if updateType != 2 && (base[1] > 64 || base[2] > 64) {
                try fail("invalid coefficient limit")
            }

            ensureScreenState(width: canvasWidth, height: canvasHeight)
            let fb = surface.assumingMemoryBound(to: UInt32.self)

            if updateType != 2 && (x + width > fbWidth || y + height > fbHeight) {
                try fail("bad rectangle \(width)x\(height) at \(x),\(y)")
            }

            switch updateType {
            case 2:
                for i in 0..<64 {
                    lumaQuant[i] = Int(base[1 + i])
                    chromaQuant[i] = Int(base[65 + i])
                }
                quantGen &+= 1
                return false
            case 0:
                try handleFullUpdate(base: base, count: count, fb: fb, x: x, y: y, width: width, height: height)
                return width > 0 && height > 0
            case 1:
                return try handlePartialUpdate(base: base, count: count, fb: fb, x: x, y: y, width: width, height: height)
            default:
                try fail("unknown update type \(updateType)")
            }
        }
    }

    // MARK: - Full Update

    private func handleFullUpdate(base: UnsafePointer<UInt8>, count: Int, fb: UnsafeMutablePointer<UInt32>,
                                  x: Int, y: Int, width: Int, height: Int) throws {
        let threshold1 = Int(base[1])
        let threshold2 = Int(base[2])

        let tilesX = (width + 7) / 8
        let tilesY = (height + 7) / 8
        let totalTiles = tilesX * tilesY

        let bodyOffset = (Int(base[3]) << 16) | (Int(base[4]) << 8) | Int(base[5])
        if bodyOffset < 6 || bodyOffset > count {
            try fail("invalid body offset \(bodyOffset)")
        }

        var headerBits = MVSBitReader(base: base + 6, byteCount: bodyOffset - 6)
        var bodyBits = MVSBitReader(base: base + bodyOffset, byteCount: count - bodyOffset)

        _ = try headerBits.readBit() // Leading ignored bit

        frameSeq &+= 1
        for i in 0..<192 { dpcmState[i] = 0 }
        solidPixel = 0xFF00_0000
        twoColorA = 0xFFFF_FFFF
        twoColorB = Self.packBGRA(r: 181, g: 213, b: 254)

        var prevDctIdx = -1
        var prevTileX = x
        var prevTileY = y

        var tileIdx = 0
        while tileIdx < totalTiles {
            let tileType = try headerBits.readBits(3)
            var runCount = 1

            if try headerBits.readBit() == 1 {
                let v4 = try headerBits.readBits(4)
                if v4 < 15 {
                    runCount = v4 + 2
                } else {
                    let byte1 = try headerBits.readBits(8)
                    let varint: Int
                    if (byte1 & 0x80) == 0 {
                        varint = byte1
                    } else {
                        let byte2 = try headerBits.readBits(8)
                        if (byte2 & 0x80) == 0 {
                            varint = (byte2 << 7) | (byte1 & 0x7F)
                        } else {
                            let byte3 = try headerBits.readBits(8)
                            varint = (byte3 << 14) | ((byte2 & 0x7F) << 7) | (byte1 & 0x7F)
                        }
                    }
                    runCount = varint + 17
                }
            }

            while runCount > 0 && tileIdx < totalTiles {
                runCount -= 1
                let tileCol = tileIdx % tilesX
                let tileRow = (tileIdx - tileCol) / tilesX
                tileIdx += 1

                let tileX = x + tileCol * 8
                let tileY = y + tileRow * 8
                let tileW = min(8, x + width - tileX)
                let tileH = min(8, y + height - tileY)
                let screenIdx = (tileY >> 3) * screenTilesX + (tileX >> 3)

                tileDescFrameSeq[screenIdx] = frameSeq
                tileDescRefIndex[screenIdx] = -1

                var rendered = true

                switch tileType {
                case 0: // White fill
                    for i in 0..<64 { tileBuf[i] = 0xFFFF_FFFF }
                case 1: // Match previous tile
                    tileDescRefIndex[screenIdx] = Int32(screenIdx - 1)
                    tileDescMatchX[screenIdx] = Int16(prevTileX)
                    tileDescMatchY[screenIdx] = Int16(prevTileY)
                    copyTile(fb: fb, srcX: prevTileX, srcY: prevTileY, dstX: tileX, dstY: tileY, tileW: tileW, tileH: tileH)
                    rendered = false
                case 2: // Match tile above
                    tileDescRefIndex[screenIdx] = Int32(screenIdx - screenTilesX)
                    tileDescMatchX[screenIdx] = Int16(tileX)
                    tileDescMatchY[screenIdx] = Int16(tileY - 8)
                    copyTile(fb: fb, srcX: tileX, srcY: tileY - 8, dstX: tileX, dstY: tileY, tileW: tileW, tileH: tileH)
                    rendered = false
                case 3: // Black/white bitmap
                    try decodeTwoColorBW(&bodyBits)
                case 4: // Solid or two-color bitmap
                    try decodeSolidOrTwoColor(&bodyBits)
                case 5: // DCT encoded
                    try decodeDCT(&bodyBits, threshold1: threshold1, threshold2: threshold2,
                                  screenIdx: screenIdx, prevDctIdx: prevDctIdx)
                    prevDctIdx = screenIdx
                case 6: // Cache by index
                    rendered = try loadCacheAndRender(try bodyBits.readBits(16))
                case 7: // Cache next
                    rendered = try loadCacheAndRender((cacheLastIdx + 1) & 0xFFFF)
                default:
                    try fail("invalid tile type \(tileType)")
                }

                if rendered {
                    putTile(fb: fb, tileX: tileX, tileY: tileY, tileW: tileW, tileH: tileH)
                }

                prevTileX = tileX
                prevTileY = tileY
            }
        }

        let headerEnd = try headerBits.readBits(8)
        if headerEnd != 0x6d {
            try fail("header end marker mismatch: \(headerEnd)")
        }
        let bodyEnd = try bodyBits.readBits(8)
        if bodyEnd != 0x6d {
            try fail("body end marker mismatch: \(bodyEnd)")
        }
    }

    // MARK: - Partial Update

    private func handlePartialUpdate(base: UnsafePointer<UInt8>, count: Int, fb: UnsafeMutablePointer<UInt32>,
                                     x: Int, y: Int, width: Int, height: Int) throws -> Bool {
        let crACLimit = min(Int(base[1]), 64)
        let cbACLimit = min(Int(base[2]), 64)

        let tilesX = (width + 7) / 8
        let tilesY = (height + 7) / 8
        let totalTiles = tilesX * tilesY

        var bs = MVSBitReader(base: base + 3, byteCount: count - 3)
        var anyChanged = false

        for tileIdx in 0..<totalTiles {
            let tileCol = tileIdx % tilesX
            let tileRow = (tileIdx - tileCol) / tilesX
            let tileX = x + tileCol * 8
            let tileY = y + tileRow * 8
            let tileW = min(8, x + width - tileX)
            let tileH = min(8, y + height - tileY)
            let screenIdx = (tileY >> 3) * screenTilesX + (tileX >> 3)

            switch try bs.readBits(2) {
            case 0: // Skip
                break
            case 1: // Partial DCT
                try decodePartialDCT(&bs, screenIdx: screenIdx, crACLimit: crACLimit, cbACLimit: cbACLimit)
                putTile(fb: fb, tileX: tileX, tileY: tileY, tileW: tileW, tileH: tileH)
                if tileW > 0 && tileH > 0 { anyChanged = true }
            case 2: // Match
                let refIdx = Int(tileDescRefIndex[screenIdx])
                if refIdx >= 0 && refIdx < screenTilesTotal &&
                    tileDescFrameSeq[screenIdx] == tileDescFrameSeq[refIdx] {
                    copyTile(fb: fb,
                             srcX: Int(tileDescMatchX[screenIdx]),
                             srcY: Int(tileDescMatchY[screenIdx]),
                             dstX: tileX, dstY: tileY, tileW: tileW, tileH: tileH)
                    if tileW > 0 && tileH > 0 { anyChanged = true }
                }
            case 3: // Cache
                let cacheIdx = (try bs.readBit() == 1)
                    ? ((cacheLastIdx + 1) & 0xFFFF)
                    : try bs.readBits(16)
                if try loadCacheAndRender(cacheIdx) {
                    putTile(fb: fb, tileX: tileX, tileY: tileY, tileW: tileW, tileH: tileH)
                    if tileW > 0 && tileH > 0 { anyChanged = true }
                }
            default:
                break
            }
        }

        let m = try bs.readBits(8)
        let v = try bs.readBits(8)
        let s = try bs.readBits(8)
        if m != 0x6d || v != 0x76 || s != 0x73 {
            try fail("partial end marker mismatch")
        }
        return anyChanged
    }

    // MARK: - Tile Decoders

    private func decodeTwoColorBW(_ bs: inout MVSBitReader) throws {
        let rowSelector = try bs.readBits(8)
        for row in 0..<8 {
            let rowBase = row * 8
            if ((rowSelector >> (7 - row)) & 1) != 0 {
                for col in 0..<8 { tileBuf[rowBase + col] = 0xFFFF_FFFF }
            } else {
                let pixelBits = try bs.readBits(8)
                for col in 0..<8 {
                    let white = ((pixelBits >> (7 - col)) & 1) != 0
                    tileBuf[rowBase + col] = white ? 0xFFFF_FFFF : 0xFF00_0000
                }
            }
        }
    }

    private func decodeSolidOrTwoColor(_ bs: inout MVSBitReader) throws {
        let twoColor = try bs.readBit() == 1
        let reuse = try bs.readBit() == 1

        if !twoColor {
            if !reuse {
                solidPixel = try readYCbCr20(&bs)
            }
            let p = solidPixel
            for i in 0..<64 { tileBuf[i] = p }
        } else {
            if !reuse {
                twoColorA = try readYCbCr20(&bs)
                twoColorB = try readYCbCr20(&bs)
            }
            let colorA = twoColorA
            let colorB = twoColorB
            let rowSelector = try bs.readBits(8)
            for row in 0..<8 {
                let rowBase = row * 8
                let pixelBits = (((rowSelector >> (7 - row)) & 1) != 0) ? 0xFF : try bs.readBits(8)
                for col in 0..<8 {
                    tileBuf[rowBase + col] = (((pixelBits >> (7 - col)) & 1) != 0) ? colorA : colorB
                }
            }
        }
    }

    private func readYCbCr20(_ bs: inout MVSBitReader) throws -> UInt32 {
        let y = try bs.readBits(8)
        let cb = (try bs.readBits(6)) << 2
        let cr = (try bs.readBits(6)) << 2
        let tables = Self.colorTables
        let r = Self.clamp255(y + tables.crR[cr])
        let g = Self.clamp255(y + ((tables.cbG[cb] + tables.crG[cr]) >> 16))
        let b = Self.clamp255(y + tables.cbB[cb])
        return Self.packBGRA(r: r, g: g, b: b)
    }

    private func decodeDCT(_ bs: inout MVSBitReader, threshold1: Int, threshold2: Int,
                           screenIdx: Int, prevDctIdx: Int) throws {
        for i in 0..<192 { coeffs[i] = 0 }

        if try bs.readBit() == 1 {
            if prevDctIdx < 0 {
                try fail("repeat tile without previous DCT tile")
            }
            for i in 0..<64 { coeffs[i] = dpcmState[i] }
            coeffs[Self.cbOffset] = dpcmState[Self.cbOffset]
            coeffs[Self.crOffset] = dpcmState[Self.crOffset]
            copyTileDesc(from: prevDctIdx, to: screenIdx)
        } else {
            let dcMode = try bs.readBit()
            let threshold = (try bs.readBit() == 1) ? threshold2 : threshold1

            if dcMode == 0 {
                let cbRice = try decodeDCRice(&bs)
                let prevCb = Int(dpcmState[Self.cbOffset])
                let cbHalf = (prevCb + (prevCb < 0 ? 1 : 0)) >> 1
                coeffs[Self.cbOffset] = Int16(truncatingIfNeeded: (cbHalf - cbRice) * 2)

                let crRice = try decodeDCRice(&bs)
                let prevCr = Int(dpcmState[Self.crOffset])
                let crHalf = (prevCr + (prevCr < 0 ? 1 : 0)) >> 1
                coeffs[Self.crOffset] = Int16(truncatingIfNeeded: (crHalf - crRice) * 2)
            } else {
                coeffs[Self.cbOffset] = dpcmState[Self.cbOffset]
                coeffs[Self.crOffset] = dpcmState[Self.crOffset]
            }
            let yRice = try decodeDCRice(&bs)
            coeffs[0] = Int16(truncatingIfNeeded: Int(dpcmState[0]) - yRice)

            var pos = 1
            while pos < 64 {
                let ac = try decodeACCoefficient(&bs, zigzagPos: pos, threshold: threshold)
                if ac.eob { break }
                if ac.skip > 0 {
                    pos += ac.skip
                } else {
                    coeffs[pos] = Int16(truncatingIfNeeded: ac.value)
                    pos += 1
                }
            }

            tileDescThreshold[screenIdx] = UInt8(truncatingIfNeeded: threshold)
            let descBase = screenIdx * 64
            for i in 0..<64 {
                tileDescYCoeffs[descBase + i] = Int8(truncatingIfNeeded: coeffs[i])
            }
            tileDescCbValid[screenIdx] = 1
            tileDescCbDC[screenIdx] = Int8(truncatingIfNeeded: coeffs[Self.cbOffset])
            tileDescCrValid[screenIdx] = 1
            tileDescCrDC[screenIdx] = Int8(truncatingIfNeeded: coeffs[Self.crOffset])
        }

        for i in 0..<192 { dpcmState[i] = coeffs[i] }
        dequantAndRender()
    }

    private func copyTileDesc(from: Int, to: Int) {
        tileDescThreshold[to] = tileDescThreshold[from]
        let srcBase = from * 64
        let dstBase = to * 64
        for i in 0..<64 {
            tileDescYCoeffs[dstBase + i] = tileDescYCoeffs[srcBase + i]
        }
        tileDescCbValid[to] = tileDescCbValid[from]
        tileDescCbDC[to] = tileDescCbDC[from]
        tileDescCrValid[to] = tileDescCrValid[from]
        tileDescCrDC[to] = tileDescCrDC[from]
        tileDescFrameSeq[to] = tileDescFrameSeq[from]
        tileDescRefIndex[to] = tileDescRefIndex[from]
        tileDescMatchX[to] = tileDescMatchX[from]
        tileDescMatchY[to] = tileDescMatchY[from]
    }

    private func decodePartialDCT(_ bs: inout MVSBitReader, screenIdx: Int,
                                  crACLimit: Int, cbACLimit: Int) throws {
        if tileDescCrValid[screenIdx] == 0 || tileDescCbValid[screenIdx] == 0 {
            try fail("partial DCT without full update baseline")
        }

        for i in 0..<192 { coeffs[i] = 0 }
        for i in 0..<Self.cacheEntrySize { cacheEntry[i] = 0 }

        let threshold = Int(tileDescThreshold[screenIdx])
        let descBase = screenIdx * 64
        let descEnd = descBase + 64

        let yDC = tileDescYCoeffs[descBase]
        coeffs[0] = Int16(yDC)
        cacheEntry[0] = yDC

        let acCount = try bs.readBits(6)
        let end = acCount + 1

        var descPos = descBase + 1
        var entryPos = 1

        let phase1End = min(end, threshold)
        if threshold < 15 {
            if phase1End > 1 {
                for pos in 1..<phase1End {
                    let prev = descPos < descEnd ? Int(tileDescYCoeffs[descPos]) : 0
                    descPos += 1
                    let value: Int
                    if prev == 0 {
                        value = Self.truncInt8(try decodeDCRice(&bs))
                    } else {
                        let delta = try bs.readBits(3)
                        value = Self.truncInt8(prev >= 0 ? prev + delta : prev - delta)
                    }
                    coeffs[pos] = Int16(value)
                    cacheEntry[entryPos] = Int8(value)
                    entryPos += 1
                }
            }
        } else {
            if phase1End > 1 {
                for pos in 1..<phase1End {
                    let prev = descPos < descEnd ? Int(tileDescYCoeffs[descPos]) : 0
                    descPos += 1
                    var value = 0
                    if prev == 0 {
                        if try bs.readBit() == 1 {
                            value = (try bs.readBit() == 1) ? -1 : 1
                        }
                    } else {
                        let delta = try bs.readBit()
                        value = Self.truncInt8(prev >= 0 ? prev + delta : prev - delta)
                    }
                    coeffs[pos] = Int16(value)
                    cacheEntry[entryPos] = Int8(value)
                    entryPos += 1
                }
            }
        }

        if acCount >= threshold {
            let deltaBits = threshold < 15 ? 4 : 3
            let startPos = max(1, threshold)
            if startPos < end {
                for pos in startPos..<end {
                    let prev = descPos < descEnd ? Int(tileDescYCoeffs[descPos]) : 0
                    descPos += 1
                    let value: Int
                    if prev == 0 {
                        value = Self.truncInt8(try decodeDCRice(&bs))
                    } else {
                        let delta = try bs.readBits(deltaBits)
                        value = Self.truncInt8(prev >= 0 ? prev + delta : prev - delta)
                    }
                    coeffs[pos] = Int16(value)
                    cacheEntry[entryPos] = Int8(value)
                    entryPos += 1
                }
            }
        }

        coeffs[Self.crOffset] = Int16(try decodeChromaDCDelta(&bs, baseline: Int(tileDescCrDC[screenIdx])))
        try decodeHuffmanAC(&bs, offset: Self.crOffset, limit: crACLimit)
        for i in 0..<Self.cacheEntryCr {
            cacheEntry[Self.cacheEntryY + i] = Int8(truncatingIfNeeded: coeffs[Self.crOffset + i])
        }

        coeffs[Self.cbOffset] = Int16(try decodeChromaDCDelta(&bs, baseline: Int(tileDescCbDC[screenIdx])))
        try decodeHuffmanAC(&bs, offset: Self.cbOffset, limit: cbACLimit)
        for i in 0..<Self.cacheEntryCb {
            cacheEntry[Self.cacheEntryY + Self.cacheEntryCr + i] = Int8(truncatingIfNeeded: coeffs[Self.cbOffset + i])
        }

        dequantAndRender()

        cacheWriteIdx += 1
        if cacheWriteIdx == Self.cacheSize {
            cacheWriteIdx = 1
        }
        cacheCount += 1
        let cacheBase = cacheWriteIdx * Self.cacheEntrySize
        for i in 0..<Self.cacheEntrySize {
            cache[cacheBase + i] = cacheEntry[i]
        }
        cachePixelGen?[cacheWriteIdx] = 0
    }

    private func decodeChromaDCDelta(_ bs: inout MVSBitReader, baseline: Int) throws -> Int {
        let bit = try bs.readBit()
        if baseline != 0 {
            return Self.truncInt8(baseline >= 0 ? baseline + bit : baseline - bit)
        }
        if bit != 0 {
            return (try bs.readBit() != 0) ? -1 : 1
        }
        return 0
    }

    // MARK: - Cache

    private func loadCacheAndRender(_ idx: Int) throws -> Bool {
        if idx <= 0 || idx >= Self.cacheSize || idx > cacheCount {
            try fail("invalid cache slot \(idx)")
        }

        if cachePixels == nil {
            cachePixels = [UInt32](repeating: 0, count: (Self.cacheSize + 1) * 64)
            cachePixelGen = [UInt32](repeating: 0, count: Self.cacheSize + 1)
        }

        let pixelBase = idx * 64
        if cachePixelGen![idx] == quantGen {
            cachePixels!.withUnsafeBufferPointer { src in
                tileBuf.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress! + pixelBase, count: 64)
                }
            }
        } else {
            for i in 0..<192 { coeffs[i] = 0 }
            let base = idx * Self.cacheEntrySize
            for i in 0..<Self.cacheEntryY {
                coeffs[i] = Int16(cache[base + i])
            }
            for i in 0..<Self.cacheEntryCr {
                coeffs[Self.crOffset + i] = Int16(cache[base + Self.cacheEntryY + i])
            }
            for i in 0..<Self.cacheEntryCb {
                coeffs[Self.cbOffset + i] = Int16(cache[base + Self.cacheEntryY + Self.cacheEntryCr + i])
            }

            dequantAndRender()

            tileBuf.withUnsafeBufferPointer { src in
                cachePixels!.withUnsafeMutableBufferPointer { dst in
                    (dst.baseAddress! + pixelBase).update(from: src.baseAddress!, count: 64)
                }
            }
            cachePixelGen![idx] = quantGen
        }

        cacheLastIdx = idx
        return true
    }

    // MARK: - Dequantize + IDCT + Color Conversion

    private func dequantAndRender() {
        let yFlat = transformPlane(plane: 0, quant: lumaQuant, out: &ySpatial)
        if yFlat >= 0 {
            let v = UInt8(yFlat)
            for i in 0..<64 { ySpatial[i] = v }
        }

        let cbFlat = transformPlane(plane: Self.cbOffset, quant: chromaQuant, out: &cbSpatial)
        let crFlat = transformPlane(plane: Self.crOffset, quant: chromaQuant, out: &crSpatial)

        let tables = Self.colorTables

        if cbFlat >= 0 && crFlat >= 0 {
            let rAdd = tables.crR[crFlat]
            let gAdd = (tables.cbG[cbFlat] + tables.crG[crFlat]) >> 16
            let bAdd = tables.cbB[cbFlat]
            for i in 0..<64 {
                let yVal = Int(ySpatial[i])
                tileBuf[i] = Self.packBGRA(
                    r: Self.clamp255(yVal + rAdd),
                    g: Self.clamp255(yVal + gAdd),
                    b: Self.clamp255(yVal + bAdd)
                )
            }
            return
        }

        if cbFlat >= 0 {
            let v = UInt8(cbFlat)
            for i in 0..<64 { cbSpatial[i] = v }
        }
        if crFlat >= 0 {
            let v = UInt8(crFlat)
            for i in 0..<64 { crSpatial[i] = v }
        }

        for i in 0..<64 {
            let yVal = Int(ySpatial[i])
            let cb = Int(cbSpatial[i])
            let cr = Int(crSpatial[i])
            tileBuf[i] = Self.packBGRA(
                r: Self.clamp255(yVal + tables.crR[cr]),
                g: Self.clamp255(yVal + ((tables.cbG[cb] + tables.crG[cr]) >> 16)),
                b: Self.clamp255(yVal + tables.cbB[cb])
            )
        }
    }

    private func transformPlane(plane: Int, quant: [Int], out: inout [UInt8]) -> Int {
        let zz = Self.zigzag
        var ac = 0
        for i in 1..<64 {
            let n = zz[i]
            let value = Int(coeffs[plane + i])
            ac |= value
            dqBuf[n] = value * quant[n]
        }
        let dc = Int(coeffs[plane]) * quant[0]
        if ac == 0 {
            return Self.idctFlat(dc)
        }
        dqBuf[0] = dc
        idct8x8(out: &out)
        return -1
    }

    @inline(__always)
    private static func rangeLimit(_ v: Int) -> UInt8 {
        let masked = v & 0x3FF
        if masked < 128 { return UInt8(masked + 128) }
        if masked < 512 { return 255 }
        if masked < 896 { return 0 }
        return UInt8(masked - 896)
    }

    @inline(__always)
    private static func idctFlat(_ dc: Int) -> Int {
        Int(rangeLimit(((dc << 2) + (1 << 4)) >> 5))
    }

    /// Integer port of libjpeg's `jpeg_idct_islow`, bit-exact with `mvs-idct.js`.
    private func idct8x8(out: inout [UInt8]) {
        let constBits = 13
        let pass1Bits = 2
        let fix_0_298631336 = 2446
        let fix_0_390180644 = 3196
        let fix_0_541196100 = 4433
        let fix_0_765366865 = 6270
        let fix_0_899976223 = 7373
        let fix_1_175875602 = 9633
        let fix_1_501321110 = 12299
        let fix_1_847759065 = 15137
        let fix_1_961570560 = 16069
        let fix_2_053119869 = 16819
        let fix_2_562915447 = 20995
        let fix_3_072711026 = 25172

        dqBuf.withUnsafeBufferPointer { block in
            idctWorkspace.withUnsafeMutableBufferPointer { ws in
                let b = block.baseAddress!
                let w = ws.baseAddress!

                // Pass 1: columns
                let shift1 = constBits - pass1Bits
                let round1 = 1 << (shift1 - 1)
                for c in 0..<8 {
                    if b[c + 8] == 0 && b[c + 16] == 0 && b[c + 24] == 0 &&
                        b[c + 32] == 0 && b[c + 40] == 0 && b[c + 48] == 0 && b[c + 56] == 0 {
                        let dc = b[c] << pass1Bits
                        w[c] = dc; w[c + 8] = dc; w[c + 16] = dc; w[c + 24] = dc
                        w[c + 32] = dc; w[c + 40] = dc; w[c + 48] = dc; w[c + 56] = dc
                        continue
                    }

                    var z2 = b[c + 16]
                    var z3 = b[c + 48]
                    var z1 = (z2 + z3) * fix_0_541196100
                    var tmp2 = z1 - z3 * fix_1_847759065
                    var tmp3 = z1 + z2 * fix_0_765366865

                    z2 = b[c]
                    z3 = b[c + 32]
                    var tmp0 = (z2 + z3) << constBits
                    var tmp1 = (z2 - z3) << constBits

                    let tmp10 = tmp0 + tmp3
                    let tmp13 = tmp0 - tmp3
                    let tmp11 = tmp1 + tmp2
                    let tmp12 = tmp1 - tmp2

                    tmp0 = b[c + 56]
                    tmp1 = b[c + 40]
                    tmp2 = b[c + 24]
                    tmp3 = b[c + 8]

                    z1 = tmp0 + tmp3
                    z2 = tmp1 + tmp2
                    z3 = tmp0 + tmp2
                    var z4 = tmp1 + tmp3
                    let z5 = (z3 + z4) * fix_1_175875602

                    tmp0 *= fix_0_298631336
                    tmp1 *= fix_2_053119869
                    tmp2 *= fix_3_072711026
                    tmp3 *= fix_1_501321110
                    z1 *= -fix_0_899976223
                    z2 *= -fix_2_562915447
                    z3 = z3 * -fix_1_961570560 + z5
                    z4 = z4 * -fix_0_390180644 + z5

                    tmp0 += z1 + z3
                    tmp1 += z2 + z4
                    tmp2 += z2 + z3
                    tmp3 += z1 + z4

                    w[c]      = (tmp10 + tmp3 + round1) >> shift1
                    w[c + 56] = (tmp10 - tmp3 + round1) >> shift1
                    w[c + 8]  = (tmp11 + tmp2 + round1) >> shift1
                    w[c + 48] = (tmp11 - tmp2 + round1) >> shift1
                    w[c + 16] = (tmp12 + tmp1 + round1) >> shift1
                    w[c + 40] = (tmp12 - tmp1 + round1) >> shift1
                    w[c + 24] = (tmp13 + tmp0 + round1) >> shift1
                    w[c + 32] = (tmp13 - tmp0 + round1) >> shift1
                }

                // Pass 2: rows
                let shift2 = constBits + pass1Bits + 3
                let round2 = 1 << (shift2 - 1)
                out.withUnsafeMutableBufferPointer { outBuf in
                    let o = outBuf.baseAddress!
                    var r = 0
                    while r < 64 {
                        var z2 = w[r + 2]
                        var z3 = w[r + 6]
                        var z1 = (z2 + z3) * fix_0_541196100
                        var tmp2 = z1 - z3 * fix_1_847759065
                        var tmp3 = z1 + z2 * fix_0_765366865

                        var tmp0 = (w[r] + w[r + 4]) << constBits
                        var tmp1 = (w[r] - w[r + 4]) << constBits

                        let tmp10 = tmp0 + tmp3
                        let tmp13 = tmp0 - tmp3
                        let tmp11 = tmp1 + tmp2
                        let tmp12 = tmp1 - tmp2

                        tmp0 = w[r + 7]
                        tmp1 = w[r + 5]
                        tmp2 = w[r + 3]
                        tmp3 = w[r + 1]

                        z1 = tmp0 + tmp3
                        z2 = tmp1 + tmp2
                        z3 = tmp0 + tmp2
                        var z4 = tmp1 + tmp3
                        let z5 = (z3 + z4) * fix_1_175875602

                        tmp0 *= fix_0_298631336
                        tmp1 *= fix_2_053119869
                        tmp2 *= fix_3_072711026
                        tmp3 *= fix_1_501321110
                        z1 *= -fix_0_899976223
                        z2 *= -fix_2_562915447
                        z3 = z3 * -fix_1_961570560 + z5
                        z4 = z4 * -fix_0_390180644 + z5

                        tmp0 += z1 + z3
                        tmp1 += z2 + z4
                        tmp2 += z2 + z3
                        tmp3 += z1 + z4

                        o[r]     = Self.rangeLimit((tmp10 + tmp3 + round2) >> shift2)
                        o[r + 7] = Self.rangeLimit((tmp10 - tmp3 + round2) >> shift2)
                        o[r + 1] = Self.rangeLimit((tmp11 + tmp2 + round2) >> shift2)
                        o[r + 6] = Self.rangeLimit((tmp11 - tmp2 + round2) >> shift2)
                        o[r + 2] = Self.rangeLimit((tmp12 + tmp1 + round2) >> shift2)
                        o[r + 5] = Self.rangeLimit((tmp12 - tmp1 + round2) >> shift2)
                        o[r + 3] = Self.rangeLimit((tmp13 + tmp0 + round2) >> shift2)
                        o[r + 4] = Self.rangeLimit((tmp13 - tmp0 + round2) >> shift2)
                        r += 8
                    }
                }
            }
        }
    }

    // MARK: - Framebuffer Tile Blit & Copy

    @inline(__always)
    private func putTile(fb: UnsafeMutablePointer<UInt32>, tileX: Int, tileY: Int, tileW: Int, tileH: Int) {
        guard tileW > 0, tileH > 0 else { return }
        let stride = fbWidth
        var dst = tileY * stride + tileX
        tileBuf.withUnsafeBufferPointer { tile in
            let srcBase = tile.baseAddress!
            if tileW == 8 {
                for row in 0..<tileH {
                    (fb + dst).update(from: srcBase + row * 8, count: 8)
                    dst += stride
                }
            } else {
                for row in 0..<tileH {
                    (fb + dst).update(from: srcBase + row * 8, count: tileW)
                    dst += stride
                }
            }
        }
    }

    @inline(__always)
    private func copyTile(fb: UnsafeMutablePointer<UInt32>, srcX: Int, srcY: Int,
                          dstX: Int, dstY: Int, tileW: Int, tileH: Int) {
        guard srcX >= 0, srcY >= 0, tileW > 0, tileH > 0 else { return }
        let stride = fbWidth
        let copyPixels = min(tileW, stride - srcX)
        guard copyPixels > 0 else { return }
        let copyBytes = copyPixels * 4
        var src = srcY * stride + srcX
        var dst = dstY * stride + dstX
        for row in 0..<tileH {
            guard srcY + row < fbHeight else { break }
            memmove(fb + dst, fb + src, copyBytes)
            src += stride
            dst += stride
        }
    }

    // MARK: - Rice & Huffman Entropy Decoding

    @inline(__always)
    private func readLeadingOnes(_ bs: inout MVSBitReader) throws -> Int {
        var count = 0
        while try bs.readBit() == 1 {
            count += 1
            if count > 1024 {
                try fail("MVS unary overflow")
            }
        }
        return count
    }

    private func decodeDCRice(_ bs: inout MVSBitReader) throws -> Int {
        let n = try readLeadingOnes(&bs)
        if n == 0 {
            if try bs.readBit() == 0 { return 0 }
            return (try bs.readBit() != 0) ? -1 : 1
        }
        if n == 1 {
            let mag = 2 + (try bs.readBits(1))
            return (try bs.readBit() != 0) ? -mag : mag
        }
        if n == 2 {
            let mag = 4 + (try bs.readBits(2))
            return (try bs.readBit() != 0) ? -mag : mag
        }
        let mag = ((n << 3) | (try bs.readBits(3))) - 16
        return (try bs.readBit() != 0) ? -mag : mag
    }

    private func decodeACRiceStandard(_ bs: inout MVSBitReader) throws -> Int {
        let n = try readLeadingOnes(&bs)
        if n == 0 {
            let mag = 2 + (try bs.readBits(1))
            return (try bs.readBit() != 0) ? -mag : mag
        }
        if n == 1 {
            let mag = 4 + (try bs.readBits(2))
            return (try bs.readBit() != 0) ? -mag : mag
        }
        let mag = ((n << 3) | (try bs.readBits(3))) - 8
        return (try bs.readBit() != 0) ? -mag : mag
    }

    private func decodeACRiceNearDC(_ bs: inout MVSBitReader) throws -> Int {
        let n = try readLeadingOnes(&bs)
        if n <= 3 {
            let mag = 2 + n * 4 + (try bs.readBits(2))
            return (try bs.readBit() != 0) ? -mag : mag
        }
        let mag = 18 + (n - 4) * 8 + (try bs.readBits(3))
        return (try bs.readBit() != 0) ? -mag : mag
    }

    @inline(__always)
    private static func quantStep(zigzagPos: Int, threshold: Int) -> Int {
        if zigzagPos <= 5 {
            if threshold > 14 { return 2 }
            if zigzagPos < threshold { return 8 }
            return 16
        }
        if threshold > 14 && zigzagPos < threshold { return 2 }
        if threshold > 14 { return 8 }
        if zigzagPos < threshold { return 8 }
        return 16
    }

    private struct ACResult {
        var value: Int
        var eob: Bool
        var skip: Int
    }

    private func decodeACCoefficient(_ bs: inout MVSBitReader, zigzagPos: Int, threshold: Int) throws -> ACResult {
        if try bs.readBit() == 1 {
            let raw = (zigzagPos <= 5) ? try decodeACRiceNearDC(&bs) : try decodeACRiceStandard(&bs)
            return ACResult(value: raw * Self.quantStep(zigzagPos: zigzagPos, threshold: threshold), eob: false, skip: 0)
        }
        let mode = try bs.readBits(2)
        switch mode {
        case 0:
            return ACResult(value: 0, eob: false, skip: 0)
        case 1:
            if try bs.readBit() == 0 {
                return ACResult(value: 0, eob: true, skip: 0)
            }
            let ext = try bs.readBits(2)
            if ext < 3 {
                return ACResult(value: 0, eob: false, skip: ext + 3)
            }
            var runLength = 6
            while true {
                let chunk = try bs.readBits(3)
                runLength += chunk
                if chunk < 7 { break }
                if runLength + zigzagPos >= 64 { break }
            }
            return ACResult(value: 0, eob: false, skip: runLength)
        case 2:
            return ACResult(value: Self.quantStep(zigzagPos: zigzagPos, threshold: threshold), eob: false, skip: 0)
        default:
            return ACResult(value: -Self.quantStep(zigzagPos: zigzagPos, threshold: threshold), eob: false, skip: 0)
        }
    }

    @inline(__always)
    private func decodeHuffmanSymbol(_ bs: inout MVSBitReader) throws -> Int {
        let table = Self.acHuffman
        if bs.remainingBits >= 8 {
            let peek = bs.peek8()
            let fast = table.fast8[peek]
            if fast != 0 {
                bs.consume(Int(fast >> 8))
                return Int(fast & 0xFF)
            }
        }
        var code = 0
        for len in 1...16 {
            code = (code << 1) | (try bs.readBit())
            let maxC = table.maxCode[len]
            if maxC >= 0 && code <= maxC {
                let idx = table.valPtr[len] + (code - table.minCode[len])
                return Int(table.values[idx])
            }
        }
        try fail("Huffman invalid code")
    }

    private func decodeHuffmanAC(_ bs: inout MVSBitReader, offset: Int, limit: Int) throws {
        var k = 0
        while k < limit {
            let symbol = try decodeHuffmanSymbol(&bs)
            let runLength = symbol >> 4
            let valueBits = symbol & 0x0F

            if valueBits == 0 {
                if runLength != 15 { break } // EOB
                k += 16 // ZRL
                continue
            }

            k += runLength
            let raw = try bs.readBits(valueBits)
            let value: Int
            if raw < (1 << (valueBits - 1)) {
                value = raw - (1 << valueBits) + 1
            } else {
                value = raw
            }
            coeffs[offset + min(k + 1, 63)] = Int16(truncatingIfNeeded: value)
            k += 1
        }
    }
}

// MARK: - 64-Bit MSB-First Bitstream Reader

private struct MVSBitReader {
    private let base: UnsafePointer<UInt8>
    private let byteCount: Int
    private var byteIndex = 0
    private var reservoir: UInt64 = 0
    private var reservoirBits = 0

    init(base: UnsafePointer<UInt8>, byteCount: Int) {
        self.base = base
        self.byteCount = byteCount
    }

    var remainingBits: Int {
        reservoirBits + (byteCount - byteIndex) * 8
    }

    @inline(__always)
    private mutating func refill() {
        while reservoirBits <= 56 && byteIndex < byteCount {
            reservoir = (reservoir << 8) | UInt64(base[byteIndex])
            byteIndex += 1
            reservoirBits += 8
        }
    }

    @inline(__always)
    mutating func readBit() throws -> Int {
        if reservoirBits == 0 {
            guard byteIndex < byteCount else {
                throw VNCError.protocol(.invalidData)
            }
            refill()
        }
        reservoirBits -= 1
        return Int((reservoir >> reservoirBits) & 1)
    }

    @inline(__always)
    mutating func readBits(_ count: Int) throws -> Int {
        if count == 0 { return 0 }
        if reservoirBits < count {
            refill()
            guard reservoirBits >= count else {
                throw VNCError.protocol(.invalidData)
            }
        }
        reservoirBits -= count
        let mask: UInt64 = (count == 64) ? ~0 : ((1 &<< UInt64(count)) &- 1)
        return Int((reservoir >> reservoirBits) & mask)
    }

    @inline(__always)
    mutating func peek8() -> Int {
        if reservoirBits < 8 { refill() }
        return Int((reservoir >> (reservoirBits - 8)) & 0xFF)
    }

    @inline(__always)
    mutating func consume(_ count: Int) {
        reservoirBits -= count
    }
}
