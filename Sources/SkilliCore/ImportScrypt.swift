import CryptoKit
import Foundation

/// Bytes nobody should find in memory later: zeroed as they go.
final class SecretBytes {
    fileprivate let bytes: UnsafeMutableRawBufferPointer

    init(count: Int) {
        bytes = .allocate(byteCount: count, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
    }

    /// The only way in: the bytes last as long as `body`.
    func read<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(bytes)) }
    }

    deinit {
        // `memset_s` is never optimised away.
        if let base = bytes.baseAddress { memset_s(base, bytes.count, 0, bytes.count) }
        bytes.deallocate()
    }
}

/// The scrypt key derivation (RFC 7914), as Raycast's exports use it:
/// CryptoKit has none. Everything it works in is zeroed before it returns.
enum ImportScrypt {
    /// `n` a power of two above 1. With `n` 16384 and `r` 8: 16 MB of
    /// memory, a few tens of milliseconds as shipped.
    static func key(passphrase: Data, salt: Data, n: Int, r: Int, p: Int, length: Int) -> SecretBytes {
        precondition(n > 1 && n & (n - 1) == 0 && r > 0 && p > 0 && length > 0)
        let password = SymmetricKey(data: passphrase)
        let blockSize = 128 * r
        let blocks = SecretBytes(count: blockSize * p)
        let memory = SecretBytes(count: blockSize * n)
        let scratch = SecretBytes(count: blockSize)
        let key = SecretBytes(count: length)
        defer { withExtendedLifetime((blocks, memory, scratch)) {} }
        salt.withUnsafeBytes { pbkdf2(password, salt: $0, into: blocks.bytes) }
        let words = blockSize / 4
        let v = memory.bytes.bindMemory(to: UInt32.self).baseAddress!
        let y = scratch.bytes.bindMemory(to: UInt32.self).baseAddress!
        let all = blocks.bytes.bindMemory(to: UInt32.self).baseAddress!
        for index in 0..<p { mix(all + index * words, v: v, y: y, n: n, r: r) }
        pbkdf2(password, salt: UnsafeRawBufferPointer(blocks.bytes), into: key.bytes)
        return key
    }

    /// PBKDF2-HMAC-SHA256 with one iteration, all scrypt asks of it.
    private static func pbkdf2(_ password: SymmetricKey, salt: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) {
        var index: UInt32 = 1
        var done = 0
        while done < output.count {
            var mac = HMAC<SHA256>(key: password)
            mac.update(data: salt)
            withUnsafeBytes(of: index.bigEndian) { mac.update(data: $0) }
            mac.finalize().withUnsafeBytes { block in
                let count = min(block.count, output.count - done)
                output.baseAddress!.advanced(by: done).copyMemory(from: block.baseAddress!, byteCount: count)
                done += count
            }
            index += 1
        }
    }

    /// scryptROMix: `x` in place, `v` holding its `n` states. Words are
    /// little-endian, as every Mac is.
    private static func mix(_ x: UnsafeMutablePointer<UInt32>, v: UnsafeMutablePointer<UInt32>, y: UnsafeMutablePointer<UInt32>, n: Int, r: Int) {
        let words = 32 * r
        var index = 0
        while index < n {
            (v + index * words).update(from: x, count: words)
            blockMix(x, y, r)
            index += 1
        }
        index = 0
        while index < n {
            let other = v + (Int(x[words - 16]) & (n - 1)) * words
            var word = 0
            while word < words {
                x[word] ^= other[word]
                word += 1
            }
            blockMix(x, y, r)
            index += 1
        }
    }

    /// scryptBlockMix: `x` in place, by way of `y`.
    private static func blockMix(_ x: UnsafeMutablePointer<UInt32>, _ y: UnsafeMutablePointer<UInt32>, _ r: Int) {
        var previous = x + (2 * r - 1) * 16
        var block = 0
        while block < 2 * r {
            // Even blocks first, then the odd ones.
            let to = y + (block / 2 + (block & 1) * r) * 16
            salsa(previous, x + block * 16, to)
            previous = to
            block += 1
        }
        x.update(from: y, count: 32 * r)
    }

    /// Salsa20/8 of `a` xor `b`.
    private static func salsa(_ a: UnsafeMutablePointer<UInt32>, _ b: UnsafeMutablePointer<UInt32>, _ out: UnsafeMutablePointer<UInt32>) {
        let i0 = a[0] ^ b[0], i1 = a[1] ^ b[1], i2 = a[2] ^ b[2], i3 = a[3] ^ b[3]
        let i4 = a[4] ^ b[4], i5 = a[5] ^ b[5], i6 = a[6] ^ b[6], i7 = a[7] ^ b[7]
        let i8 = a[8] ^ b[8], i9 = a[9] ^ b[9], i10 = a[10] ^ b[10], i11 = a[11] ^ b[11]
        let i12 = a[12] ^ b[12], i13 = a[13] ^ b[13], i14 = a[14] ^ b[14], i15 = a[15] ^ b[15]
        var x0 = i0, x1 = i1, x2 = i2, x3 = i3, x4 = i4, x5 = i5, x6 = i6, x7 = i7
        var x8 = i8, x9 = i9, x10 = i10, x11 = i11, x12 = i12, x13 = i13, x14 = i14, x15 = i15
        var round = 0
        while round < 4 {
            quarter(&x0, &x4, &x8, &x12)
            quarter(&x5, &x9, &x13, &x1)
            quarter(&x10, &x14, &x2, &x6)
            quarter(&x15, &x3, &x7, &x11)
            quarter(&x0, &x1, &x2, &x3)
            quarter(&x5, &x6, &x7, &x4)
            quarter(&x10, &x11, &x8, &x9)
            quarter(&x15, &x12, &x13, &x14)
            round += 1
        }
        out[0] = x0 &+ i0; out[1] = x1 &+ i1; out[2] = x2 &+ i2; out[3] = x3 &+ i3
        out[4] = x4 &+ i4; out[5] = x5 &+ i5; out[6] = x6 &+ i6; out[7] = x7 &+ i7
        out[8] = x8 &+ i8; out[9] = x9 &+ i9; out[10] = x10 &+ i10; out[11] = x11 &+ i11
        out[12] = x12 &+ i12; out[13] = x13 &+ i13; out[14] = x14 &+ i14; out[15] = x15 &+ i15
    }

    @inline(__always)
    private static func quarter(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32) {
        b ^= rotated(a &+ d, 7)
        c ^= rotated(b &+ a, 9)
        d ^= rotated(c &+ b, 13)
        a ^= rotated(d &+ c, 18)
    }

    @inline(__always)
    private static func rotated(_ value: UInt32, _ by: UInt32) -> UInt32 {
        (value &<< by) | (value &>> (32 &- by))
    }
}
