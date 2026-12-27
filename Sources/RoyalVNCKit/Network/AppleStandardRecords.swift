import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#else
@_implementationOnly import CryptoSwift
#endif

/// One instance per direction. The owner serializes reads/writes and installs keys only at FBU boundaries.
/// Failures poison the channel; neither unverified plaintext nor a cleartext downgrade may escape.
final class AppleStandardRecords {
    private var key: [UInt8]
    private var iv: [UInt8]
    private var sequence: UInt64 = 0
    private var failed = false
    private var scratch = [UInt8](repeating: 0, count: 65520)

    init(key: Data, iv: Data) throws {
        guard key.count == 16, iv.count == 16 else { throw AppleStandardError.invalidMessage }
        self.key = Array(key); self.iv = Array(iv)
    }

    func rekey(key: Data, iv: Data) throws {
        guard !failed, key.count == 16, iv.count == 16 else { throw AppleStandardError.integrity }
        self.key = Array(key); self.iv = Array(iv)
    }

    func seal(_ body: Data) throws -> Data {
        do {
            guard !failed, sequence <= UInt32.max, body.count <= 65498 else { throw AppleStandardError.integrity }
            #if canImport(CommonCrypto)
            let padCount = (16 - (2 + body.count + 20) % 16) % 16
            let signedCount = 2 + body.count + padCount
            let plainCount = signedCount + 20
            scratch[0] = UInt8((body.count >> 8) & 0xFF)
            scratch[1] = UInt8(body.count & 0xFF)
            if !body.isEmpty {
                body.copyBytes(to: &scratch[2], count: body.count)
            }
            if padCount > 0 {
                for i in 0..<padCount { scratch[2 + body.count + i] = 0 }
            }
            var sha = CC_SHA1_CTX()
            CC_SHA1_Init(&sha)
            var seqBE = UInt32(sequence).bigEndian
            withUnsafeBytes(of: &seqBE) { _ = CC_SHA1_Update(&sha, $0.baseAddress, 4) }
            scratch.withUnsafeBufferPointer { buf in
                _ = CC_SHA1_Update(&sha, buf.baseAddress, CC_LONG(signedCount))
            }
            scratch.withUnsafeMutableBufferPointer { buf in
                _ = CC_SHA1_Final(buf.baseAddress! + signedCount, &sha)
            }
            var output = Data(count: 2 + plainCount)
            var moved = 0
            let status: CCCryptorStatus = output.withUnsafeMutableBytes { outRaw in
                let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress!
                outPtr[0] = UInt8((plainCount >> 8) & 0xFF)
                outPtr[1] = UInt8(plainCount & 0xFF)
                return scratch.withUnsafeBufferPointer { plainBuf in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            key, 16, iv,
                            plainBuf.baseAddress, plainCount,
                            outPtr + 2, plainCount, &moved)
                }
            }
            guard status == kCCSuccess, moved == plainCount else { throw AppleStandardError.integrity }
            output.copyBytes(to: &iv, from: (2 + plainCount - 16)..<(2 + plainCount))
            sequence += 1
            return output
            #else
            var plain = AppleStandardWire.be(UInt16(body.count)) + body
            plain += Data(repeating: 0, count: (16 - (plain.count + 20) % 16) % 16)
            plain += Data((AppleStandardWire.be(UInt32(sequence)) + plain).sha1())
            let encrypted = try AES(key: key, blockMode: CBC(iv: iv), padding: .noPadding).encrypt(Array(plain))
            iv = Array(encrypted.suffix(16)); sequence += 1
            return AppleStandardWire.be(UInt16(encrypted.count)) + Data(encrypted)
            #endif
        } catch { failed = true; throw error }
    }

    func open(_ ciphertext: Data) throws -> Data {
        do {
            guard !failed, sequence <= UInt32.max, ciphertext.count >= 32,
                  ciphertext.count <= 65520, ciphertext.count % 16 == 0 else { throw AppleStandardError.integrity }
            #if canImport(CommonCrypto)
            let cipherCount = ciphertext.count
            var moved = 0
            let status: CCCryptorStatus = ciphertext.withUnsafeBytes { cipherRaw in
                scratch.withUnsafeMutableBufferPointer { plainBuf in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            key, 16, iv,
                            cipherRaw.baseAddress, cipherCount,
                            plainBuf.baseAddress, cipherCount, &moved)
                }
            }
            guard status == kCCSuccess, moved == cipherCount else { throw AppleStandardError.integrity }
            let signedCount = cipherCount - 20
            var expected = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            var sha = CC_SHA1_CTX()
            CC_SHA1_Init(&sha)
            var seqBE = UInt32(sequence).bigEndian
            withUnsafeBytes(of: &seqBE) { _ = CC_SHA1_Update(&sha, $0.baseAddress, 4) }
            scratch.withUnsafeBufferPointer { buf in
                _ = CC_SHA1_Update(&sha, buf.baseAddress, CC_LONG(signedCount))
            }
            _ = CC_SHA1_Final(&expected, &sha)
            var difference: UInt8 = 0
            for i in 0..<20 {
                difference |= expected[i] ^ scratch[signedCount + i]
            }
            guard difference == 0 else { throw AppleStandardError.integrity }
            let count = Int(scratch[0]) * 256 + Int(scratch[1])
            guard count <= signedCount - 2, signedCount - 2 - count < 16 else { throw AppleStandardError.integrity }
            ciphertext.copyBytes(to: &iv, from: (cipherCount - 16)..<cipherCount)
            sequence += 1
            return count == 0 ? Data() : scratch.withUnsafeBufferPointer {
                Data(bytes: $0.baseAddress! + 2, count: count)
            }
            #else
            let plain = Data(try AES(key: key, blockMode: CBC(iv: iv), padding: .noPadding).decrypt(Array(ciphertext)))
            let signed = Data(plain.dropLast(20))
            let expected = Data((AppleStandardWire.be(UInt32(sequence)) + signed).sha1())
            let actual = Data(plain.suffix(20))
            var difference: UInt8 = 0
            for (a,b) in zip(expected, actual) { difference |= a ^ b }
            guard difference == 0 else { throw AppleStandardError.integrity }
            let count = Int(signed[0]) * 256 + Int(signed[1])
            guard count <= signed.count - 2, signed.count - 2 - count < 16 else { throw AppleStandardError.integrity }
            iv = Array(ciphertext.suffix(16)); sequence += 1
            return Data(signed.dropFirst(2).prefix(count))
            #endif
        } catch { failed = true; throw error }
    }

    static func unwrap(_ payload: Data, key: Data) throws -> (Data, Data) {
        guard payload.count == 36, key.count == 16, AppleStandardWire.u32(payload, 0) == 1 else { throw AppleStandardError.invalidMessage }
        #if canImport(CommonCrypto)
        var unwrapped = [UInt8](repeating: 0, count: 32)
        var moved = 0
        let status: CCCryptorStatus = payload.withUnsafeBytes { payloadRaw in
            key.withUnsafeBytes { keyRaw in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        keyRaw.baseAddress, 16, nil,
                        payloadRaw.baseAddress! + 4, 32,
                        &unwrapped, 32, &moved)
            }
        }
        guard status == kCCSuccess, moved == 32 else { throw AppleStandardError.invalidMessage }
        return (Data(unwrapped[0..<16]), Data(unwrapped[16..<32]))
        #else
        let cipher = try AES(key: Array(key), blockMode: ECB(), padding: .noPadding)
        return (Data(try cipher.decrypt(Array(payload[4..<20]))), Data(try cipher.decrypt(Array(payload[20..<36]))))
        #endif
    }
}
