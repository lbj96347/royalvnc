import Foundation

extension VNCProtocol {
    final class AppleThousandsEncoding: VNCFrameEncoding {
        let encodingType: VNCEncodingType = 1002
        private let stream = ZlibStream()

        private static let rgb555ToBGRA: [UInt32] = {
            var table = [UInt32](repeating: 0xFF00_0000, count: 32_768)
            for word in 0..<32_768 {
                let b5 = UInt32(word & 31)
                let g5 = UInt32((word >> 5) & 31)
                let r5 = UInt32((word >> 10) & 31)
                let b = (b5 << 3) | (b5 >> 2)
                let g = (g5 << 3) | (g5 >> 2)
                let r = (r5 << 3) | (r5 >> 2)
                table[word] = b | (g << 8) | (r << 16) | 0xFF00_0000
            }
            return table
        }()

        func decodeRectangle(_ rectangle: Rectangle, framebuffer: VNCFramebuffer,
                             connection: NetworkConnectionReading, logger: VNCLogger) async throws {
            let w = Int(rectangle.width), h = Int(rectangle.height)
            guard w > 0, h > 0 else { return }
            let fbW = Int(framebuffer.size.width), fbH = Int(framebuffer.size.height)
            let x0 = Int(rectangle.xPosition), y0 = Int(rectangle.yPosition)
            guard x0 + w <= fbW, y0 + h <= fbH, w * h <= 33_554_432,
                  framebuffer.sourceProperties.bytesPerPixel == 4,
                  framebuffer.destinationProperties.bytesPerPixel == 4 else {
                throw AppleStandardError.invalidMessage
            }
            let count = Int(try await connection.readUInt32())
            guard (1...8_388_608).contains(count) else { throw AppleStandardError.invalidMessage }
            let compressed = try await connection.readBuffered(length: count, minimumChunkSize: 1, maximumChunkSize: 65_536)
            let rawWords = try stream.decompressedPointer(compressedData: compressed, uncompressedSize: UInt(w * h * 2))
            let src = rawWords.assumingMemoryBound(to: UInt8.self)

            framebuffer.allocator.lockReadWrite()
            let dstSurface = framebuffer.surfaceAddress.assumingMemoryBound(to: UInt32.self)
            Self.rgb555ToBGRA.withUnsafeBufferPointer { lut in
                let table = lut.baseAddress!
                var srcIdx = 0
                for row in 0..<h {
                    let dstRow = dstSurface + (y0 + row) * fbW + x0
                    for col in 0..<w {
                        let word = (Int(src[srcIdx]) << 8) | Int(src[srcIdx + 1])
                        dstRow[col] = table[word & 0x7FFF]
                        srcIdx += 2
                    }
                }
            }
            framebuffer.allocator.unlockReadWrite()
            framebuffer.didUpdate(region: rectangle.region)
        }
    }
}
