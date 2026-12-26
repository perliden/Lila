// LilaSHA256.swift
//
// Dependency-free streaming SHA-256 used for content-addressed cache keys,
// disk envelopes, and structural fingerprints.

import Foundation

/// Incremental SHA-256 hasher. Callers may stream UTF-8 bytes and prefix
/// tokens directly instead of materializing an intermediate string.
struct LilaSHA256Hasher {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var h: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var buffer = [UInt8](repeating: 0, count: 64)
    private var schedule = [UInt32](repeating: 0, count: 64)
    private var bufferCount = 0
    private var totalBytes: UInt64 = 0

    init() {}

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
        update(base, count: bytes.count)
    }

    mutating func update(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard let base = bytes.baseAddress else { return }
        update(base, count: bytes.count)
    }

    mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { update($0) }
    }

    mutating func update(_ bytes: ArraySlice<UInt8>) {
        bytes.withUnsafeBufferPointer { update($0) }
    }

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    mutating func update(_ string: String) {
        let didUseContiguous: Void? = string.utf8.withContiguousStorageIfAvailable { buffer -> Void in
            if let base = buffer.baseAddress {
                update(base, count: buffer.count)
            }
        }
        if didUseContiguous != nil { return }
        for byte in string.utf8 {
            update(byte: byte)
        }
    }

    @inline(__always)
    mutating func update(byte: UInt8) {
        totalBytes &+= 1
        buffer[bufferCount] = byte
        bufferCount += 1
        if bufferCount == 64 {
            buffer.withUnsafeBufferPointer { block in
                if let base = block.baseAddress {
                    compress(base)
                }
            }
            bufferCount = 0
        }
    }

    private mutating func update(_ base: UnsafePointer<UInt8>, count: Int) {
        totalBytes &+= UInt64(count)
        var offset = 0
        if bufferCount > 0 {
            let take = min(64 - bufferCount, count)
            for i in 0..<take {
                buffer[bufferCount + i] = base[offset + i]
            }
            bufferCount += take
            offset += take
            if bufferCount == 64 {
                buffer.withUnsafeBufferPointer { block in
                    if let blockBase = block.baseAddress {
                        compress(blockBase)
                    }
                }
                bufferCount = 0
            }
        }
        while count - offset >= 64 {
            compress(base + offset)
            offset += 64
        }
        let remaining = count - offset
        if remaining > 0 {
            for i in 0..<remaining {
                buffer[i] = base[offset + i]
            }
            bufferCount = remaining
        }
    }

    private mutating func compress(_ block: UnsafePointer<UInt8>) {
        schedule.withUnsafeMutableBufferPointer { w in
            let wb = w.baseAddress!
            for i in 0..<16 {
                let base = i * 4
                wb[i] = (UInt32(block[base]) << 24)
                    | (UInt32(block[base + 1]) << 16)
                    | (UInt32(block[base + 2]) << 8)
                    | UInt32(block[base + 3])
            }
            for i in 16..<64 {
                let s0 = Self.rotateRight(wb[i - 15], 7) ^ Self.rotateRight(wb[i - 15], 18) ^ (wb[i - 15] >> 3)
                let s1 = Self.rotateRight(wb[i - 2], 17) ^ Self.rotateRight(wb[i - 2], 19) ^ (wb[i - 2] >> 10)
                wb[i] = wb[i - 16] &+ s0 &+ wb[i - 7] &+ s1
            }
            h.withUnsafeMutableBufferPointer { hp in
                var a = hp[0], b = hp[1], c = hp[2], d = hp[3]
                var e = hp[4], f = hp[5], g = hp[6], hh = hp[7]
                LilaSHA256Hasher.k.withUnsafeBufferPointer { k in
                    let kb = k.baseAddress!
                    for i in 0..<64 {
                        let s1 = Self.rotateRight(e, 6) ^ Self.rotateRight(e, 11) ^ Self.rotateRight(e, 25)
                        let ch = (e & f) ^ (~e & g)
                        let temp1 = hh &+ s1 &+ ch &+ kb[i] &+ wb[i]
                        let s0 = Self.rotateRight(a, 2) ^ Self.rotateRight(a, 13) ^ Self.rotateRight(a, 22)
                        let maj = (a & b) ^ (a & c) ^ (b & c)
                        let temp2 = s0 &+ maj
                        hh = g
                        g = f
                        f = e
                        e = d &+ temp1
                        d = c
                        c = b
                        b = a
                        a = temp1 &+ temp2
                    }
                }
                hp[0] = hp[0] &+ a
                hp[1] = hp[1] &+ b
                hp[2] = hp[2] &+ c
                hp[3] = hp[3] &+ d
                hp[4] = hp[4] &+ e
                hp[5] = hp[5] &+ f
                hp[6] = hp[6] &+ g
                hp[7] = hp[7] &+ hh
            }
        }
    }

    private mutating func finishBuffer() -> [UInt8] {
        let bitLength = totalBytes &* 8
        var padding: [UInt8] = [0x80]
        let remainder = (bufferCount + 1) % 64
        let zeros = remainder <= 56 ? 56 - remainder : 120 - remainder
        if zeros > 0 {
            padding.append(contentsOf: repeatElement(0, count: zeros))
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            padding.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        for byte in padding {
            buffer[bufferCount] = byte
            bufferCount += 1
            if bufferCount == 64 {
                buffer.withUnsafeBufferPointer { block in
                    if let base = block.baseAddress {
                        compress(base)
                    }
                }
                bufferCount = 0
            }
        }
        var result: [UInt8] = []
        result.reserveCapacity(32)
        for word in h {
            result.append(UInt8((word >> 24) & 0xff))
            result.append(UInt8((word >> 16) & 0xff))
            result.append(UInt8((word >> 8) & 0xff))
            result.append(UInt8(word & 0xff))
        }
        return result
    }

    mutating func finalize() -> [UInt8] {
        finishBuffer()
    }

    mutating func finalizeHex() -> String {
        Self.hexString(finishBuffer())
    }

    static func hexString(_ bytes: [UInt8]) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: bytes.count * 2)
        var index = 0
        for byte in bytes {
            out[index] = digits[Int(byte >> 4)]
            out[index + 1] = digits[Int(byte & 0x0f)]
            index += 2
        }
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func rotateRight(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }
}

extension LilaStableHash {
    static func sha256Hex(_ bytes: some Sequence<UInt8>) -> String {
        var hasher = LilaSHA256Hasher()
        for byte in bytes {
            hasher.update(byte: byte)
        }
        return hasher.finalizeHex()
    }

    static func sha256Hex(_ string: String) -> String {
        var hasher = LilaSHA256Hasher()
        hasher.update(string)
        return hasher.finalizeHex()
    }

    static func sha256Hex(_ data: Data) -> String {
        var hasher = LilaSHA256Hasher()
        hasher.update(data)
        return hasher.finalizeHex()
    }

    static func sha256Hex(_ bytes: [UInt8]) -> String {
        var hasher = LilaSHA256Hasher()
        hasher.update(bytes)
        return hasher.finalizeHex()
    }
}
