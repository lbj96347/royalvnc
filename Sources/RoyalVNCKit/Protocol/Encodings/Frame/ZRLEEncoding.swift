#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
    final class ZRLEEncoding: VNCFrameEncoding {
		let encodingType = VNCFrameEncodingType.zrle.rawValue

		static let tileSize: UInt16 = 64

		let zStream: ZlibStream

		var bytesPerPixel: Int
		private var tilePixels = [UInt32](repeating: 0, count: 64 * 64)
		private var palette = [UInt32](repeating: 0, count: 128)

		init(zStream: ZlibStream) {
			self.zStream = zStream
			self.bytesPerPixel = 4
		}

		static func supportsPixelFormat(_ pixelFormat: VNCProtocol.PixelFormat) -> Bool {
			pixelFormat.bitsPerPixel == 32 &&
			pixelFormat.depth == 24 &&
			pixelFormat.trueColor == true
		}
	}
}

extension VNCProtocol.ZRLEEncoding {
	func decodeRectangle(_ rectangle: VNCProtocol.Rectangle,
						 framebuffer: VNCFramebuffer,
						 connection: NetworkConnectionReading,
						 logger: VNCLogger) async throws {
		guard framebuffer.destinationProperties.bytesPerPixel == framebuffer.sourceProperties.bytesPerPixel,
			  framebuffer.destinationProperties.bitsPerPixel == framebuffer.sourceProperties.bitsPerPixel else {
			throw VNCError.protocol(.zrleUnsupportedBitsPerPixel(bitsPerPixel: framebuffer.sourceProperties.bitsPerPixel))
		}

		let currentBytesPerPixel = framebuffer.sourceProperties.bytesPerPixel
		guard currentBytesPerPixel == 4 else {
			throw VNCError.protocol(.zrleUnsupportedBitsPerPixel(bitsPerPixel: framebuffer.sourceProperties.bitsPerPixel))
		}
		self.bytesPerPixel = currentBytesPerPixel

		let compressedData = try await VNCProtocol.ZlibEncoding.retrieveCompressedData(connection: connection,
																					   logger: logger)
		let decompressedData = try zStream.decompressedData(compressedData: compressedData)

		let fbWidth = Int(framebuffer.size.width)
		let fbHeight = Int(framebuffer.size.height)
		let rectX = Int(rectangle.xPosition)
		let rectY = Int(rectangle.yPosition)
		let rectW = Int(rectangle.width)
		let rectH = Int(rectangle.height)
		guard rectW >= 0, rectH >= 0, rectX + rectW <= fbWidth, rectY + rectH <= fbHeight else {
			throw VNCError.protocol(.invalidData)
		}

		let tileLimit = Int(Self.tileSize)

		framebuffer.allocator.lockReadWrite()
		do {
			let surface = framebuffer.surfaceAddress.assumingMemoryBound(to: UInt32.self)
			try decompressedData.withUnsafeBytes { rawBuf in
				guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
					if rectW > 0 && rectH > 0 { throw VNCError.protocol(.noData) }
					return
				}
				var reader = ZRLEByteReader(base: base, count: decompressedData.count)

				var tileY = rectY
				let endY = rectY + rectH
				let endX = rectX + rectW

				while tileY < endY {
					let tileH = min(tileLimit, endY - tileY)
					var tileX = rectX

					while tileX < endX {
						let tileW = min(tileLimit, endX - tileX)
						let tilePixelCount = tileW * tileH
						let subencoding = try reader.readUInt8()

						if subencoding == 0 {
							// Raw 24-bit CPIXELs directly into framebuffer rows
							for row in 0..<tileH {
								let dstRow = surface + (tileY + row) * fbWidth + tileX
								for col in 0..<tileW {
									dstRow[col] = try reader.readCPixelBGRA()
								}
							}
						} else if subencoding == 1 {
							// Solid tile
							let solid = try reader.readCPixelBGRA()
							for row in 0..<tileH {
								let dstRow = surface + (tileY + row) * fbWidth + tileX
								for col in 0..<tileW {
									dstRow[col] = solid
								}
							}
						} else if subencoding >= 2 && subencoding <= 16 {
							// Packed palette tile
							let palSize = Int(subencoding)
							for i in 0..<palSize {
								palette[i] = try reader.readCPixelBGRA()
							}
							let bpp = palSize <= 2 ? 1 : (palSize <= 4 ? 2 : 4)
							let mask = (1 << bpp) - 1
							var encoded = try reader.readUInt8()

							for row in 0..<tileH {
								let dstRow = surface + (tileY + row) * fbWidth + tileX
								var shift = 8 - bpp
								for col in 0..<tileW {
									if shift < 0 {
										shift = 8 - bpp
										encoded = try reader.readUInt8()
									}
									let palIdx = (Int(encoded) >> shift) & mask
									dstRow[col] = palette[palIdx]
									shift -= bpp
								}
								if shift < 8 - bpp && row < tileH - 1 {
									encoded = try reader.readUInt8()
								}
							}
						} else if subencoding == 128 {
							// Plain RLE tile
							var idx = 0
							while idx < tilePixelCount {
								let pixel = try reader.readCPixelBGRA()
								let runLen = try reader.readRLELength()
								guard idx + runLen <= tilePixelCount else {
									throw VNCError.protocol(.invalidData)
								}
								for i in 0..<runLen {
									tilePixels[idx + i] = pixel
								}
								idx += runLen
							}
							blitTileBuffer(to: surface, fbWidth: fbWidth, tileX: tileX, tileY: tileY, tileW: tileW, tileH: tileH)
						} else if subencoding >= 130 && subencoding <= 255 {
							// Palette RLE tile
							let palSize = Int(subencoding - 128)
							for i in 0..<palSize {
								palette[i] = try reader.readCPixelBGRA()
							}
							var idx = 0
							while idx < tilePixelCount {
								var palIdx = Int(try reader.readUInt8())
								var runLen = 1
								if palIdx >= 128 {
									palIdx -= 128
									runLen = try reader.readRLELength()
								}
								guard palIdx < palSize else {
									throw VNCError.protocol(.zrlePaletteIndexOverflow(paletteIndex: palIdx, paletteSize: UInt8(palSize)))
								}
								guard idx + runLen <= tilePixelCount else {
									throw VNCError.protocol(.zrlePaletteRLELengthOverflow)
								}
								let pixel = palette[palIdx]
								for i in 0..<runLen {
									tilePixels[idx + i] = pixel
								}
								idx += runLen
							}
							blitTileBuffer(to: surface, fbWidth: fbWidth, tileX: tileX, tileY: tileY, tileW: tileW, tileH: tileH)
						} else {
							throw VNCError.protocol(.zrleInvalidSubencoding(subencoding: subencoding))
						}

						tileX += tileLimit
					}
					tileY += tileLimit
				}

				guard reader.offset == decompressedData.count else {
					throw VNCError.protocol(.invalidData)
				}
			}
			framebuffer.allocator.unlockReadWrite()
		} catch {
			framebuffer.allocator.unlockReadWrite()
			throw error
		}

		framebuffer.didUpdate(region: rectangle.region)
	}

	@inline(__always)
	private func blitTileBuffer(to surface: UnsafeMutablePointer<UInt32>, fbWidth: Int,
								tileX: Int, tileY: Int, tileW: Int, tileH: Int) {
		tilePixels.withUnsafeBufferPointer { src in
			let base = src.baseAddress!
			for row in 0..<tileH {
				(surface + (tileY + row) * fbWidth + tileX).update(from: base + row * tileW, count: tileW)
			}
		}
	}
}

private struct ZRLEByteReader {
	let base: UnsafePointer<UInt8>
	let count: Int
	private(set) var offset = 0

	@inline(__always)
	mutating func readUInt8() throws -> UInt8 {
		guard offset < count else { throw VNCError.protocol(.noData) }
		let b = base[offset]
		offset += 1
		return b
	}

	@inline(__always)
	mutating func readCPixelBGRA() throws -> UInt32 {
		guard offset + 3 <= count else { throw VNCError.protocol(.noData) }
		let b0 = UInt32(base[offset])
		let b1 = UInt32(base[offset + 1])
		let b2 = UInt32(base[offset + 2])
		offset += 3
		return b0 | (b1 << 8) | (b2 << 16) | 0xFF00_0000
	}

	@inline(__always)
	mutating func readRLELength() throws -> Int {
		var length = 0
		while true {
			let b = Int(try readUInt8())
			length += b
			if b != 255 { break }
		}
		return length + 1
	}
}
