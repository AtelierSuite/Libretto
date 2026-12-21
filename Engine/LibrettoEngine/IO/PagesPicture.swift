import Foundation

struct PagesPicture {
    static let dataFields = [11, 12, 13, 15, 16, 17]

    static func assets(in image: ProtoMessage) -> [UInt64] {
        dataFields.compactMap { image.reference($0) }
    }

    let data: Data
    let fileExtension: String
    let width: Int
    let height: Int

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        func word(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        if bytes.count >= 33, bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
           bytes[8..<16].elementsEqual([0, 0, 0, 13, 73, 72, 68, 82]), word(16) == 0, word(20) == 0,
           bytes.suffix(8).elementsEqual([73, 69, 78, 68, 174, 66, 96, 130]) {
            fileExtension = "png"
            width = word(18)
            height = word(22)
        } else if bytes.count >= 14, bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8), bytes.last == 59 {
            fileExtension = "gif"
            width = Int(bytes[6]) | Int(bytes[7]) << 8
            height = Int(bytes[8]) | Int(bytes[9]) << 8
        } else if bytes.starts(with: [255, 216, 255]), bytes.suffix(2).elementsEqual([255, 217]) {
            var offset = 2
            while offset + 9 < bytes.count, bytes[offset] == 255 {
                if bytes[offset + 1] == 255 { offset += 1; continue }
                let size = word(offset + 2)
                guard size >= 2, size <= bytes.count - offset - 2 else { return nil }
                if (192...195).contains(bytes[offset + 1]) { break }
                offset += size + 2
            }
            guard offset + 9 < bytes.count, bytes[offset] == 255, (192...195).contains(bytes[offset + 1]),
                  word(offset + 2) >= 8 else { return nil }
            fileExtension = "jpeg"
            height = word(offset + 5)
            width = word(offset + 7)
        } else { return nil }
        guard width > 0, height > 0, width <= 100_000_000 / height else { return nil }
        self.data = data
    }

    var size: ProtoMessage {
        var size = ProtoMessage()
        size.set(1, .fixed32(Float(width).bitPattern))
        size.set(2, .fixed32(Float(height).bitPattern))
        return size
    }

    // Pages stores the SHA-1 of the original bytes in each DataInfo.
    var digest: [UInt8] {
        var bytes = [UInt8](data)
        let bits = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        withUnsafeBytes(of: bits.bigEndian) { bytes.append(contentsOf: $0) }
        var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]
        func rotate(_ x: UInt32, _ n: Int) -> UInt32 { x << n | x >> (32 - n) }
        var words = [UInt32](repeating: 0, count: 80)
        for start in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let index = start + i * 4
                words[i] = bytes[index..<(index + 4)].reduce(UInt32.zero) { $0 << 8 | UInt32($1) }
            }
            for i in 16..<80 {
                words[i] = rotate(words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16], 1)
            }
            var (a, b, c, d, e) = (state[0], state[1], state[2], state[3], state[4])
            for i in 0..<80 {
                let f: UInt32
                switch i {
                case 0..<20: f = ((b & c) | (~b & d)) &+ 0x5a827999
                case 20..<40: f = (b ^ c ^ d) &+ 0x6ed9eba1
                case 40..<60: f = ((b & c) | (b & d) | (c & d)) &+ 0x8f1bbcdc
                default: f = (b ^ c ^ d) &+ 0xca62c1d6
                }
                (a, b, c, d, e) = (rotate(a, 5) &+ f &+ e &+ words[i], a, rotate(b, 30), c, d)
            }
            for (index, value) in [a, b, c, d, e].enumerated() { state[index] &+= value }
        }
        return state.flatMap { withUnsafeBytes(of: $0.bigEndian) { Array($0) } }
    }
}
