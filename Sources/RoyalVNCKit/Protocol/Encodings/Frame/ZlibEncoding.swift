#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
    struct ZlibEncoding: VNCFrameEncoding {
		let encodingType = VNCFrameEncodingType.zlib.rawValue

		let zStream: ZlibStream
    }
}

extension VNCProtocol.ZlibEncoding {
    func decodeRectangle(_ rectangle: VNCProtocol.Rectangle,
                         framebuffer: VNCFramebuffer,
                         connection: NetworkConnectionReading,
                         logger: VNCLogger) async throws {
		let compressedData = try await Self.retrieveCompressedData(connection: connection,
																   logger: logger)

        let bytesPerPixel = framebuffer.sourceProperties.bytesPerPixel

		let totalRAWBytes = rectangle.width <= 0 && rectangle.height <= 0
			? UInt(0)
			: UInt(Int(rectangle.width) * Int(rectangle.height) * bytesPerPixel)

		guard totalRAWBytes > 0 else {
			throw VNCError.protocol(.noData)
		}

		let rawPointer: UnsafeRawPointer
		do {
			rawPointer = try zStream.decompressedPointer(compressedData: compressedData,
														 uncompressedSize: totalRAWBytes)
		} catch {
			throw VNCError.protocol(.frameDecode(encodingType: encodingType, underlyingError: error))
		}

		let region = rectangle.region
		framebuffer.update(region: region, pointer: rawPointer, byteCount: Int(totalRAWBytes))
		framebuffer.didUpdate(region: region)
    }
}

extension VNCProtocol.ZlibEncoding {
	static func retrieveCompressedData(connection: NetworkConnectionReading,
									   logger: VNCLogger) async throws -> Data {
		let compressedBytesToRead = Int(try await connection.readUInt32())

		guard compressedBytesToRead > 0 else {
			logger.logDebug("Nothing to Zlib download, skipping")

			return .init()
		}

		let chunkSize = 1024 * 64

		let compressedData = try await connection.readBuffered(length: compressedBytesToRead,
															   minimumChunkSize: 1,
															   maximumChunkSize: chunkSize)

		guard !compressedData.isEmpty else {
			throw VNCError.protocol(.noData)
		}

		guard compressedData.count == compressedBytesToRead else {
			throw VNCError.protocol(.invalidData)
		}

		return compressedData
	}
}
