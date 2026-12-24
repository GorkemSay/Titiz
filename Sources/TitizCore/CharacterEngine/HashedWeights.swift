import Foundation

/// Weights of a trained model, addressed by feature hashes instead of names.
///
/// File layout (little-endian): magic (`4B`), version (`UInt16`), bits (`UInt16`), limit (`Float32`), zero (`UInt32`),
/// then `2^bits` `Int8` weights, stored as `limit * (q / 127)^2` with the sign of `q`.
struct HashedWeights: Sendable {
    private static let headerSize = 16

    private let data: Data
    private let mask: UInt64
    /// The weight of every stored byte.
    private let weights: [Double]

    static func loadBundled(_ name: String, magic: String) throws -> HashedWeights {
        guard let url = Bundle.module.url(forResource: name, withExtension: "bin") else {
            throw CharacterEngineResourceError.missingResource(name: name, extension: "bin")
        }
        return try HashedWeights(data: Data(contentsOf: url, options: .mappedIfSafe), magic: magic, name: name)
    }

    init(data: Data, magic: String, name: String) throws {
        func invalid(_ reason: String) -> CharacterEngineResourceError {
            .invalidResourceFormat(name: "\(name).bin", reason: reason)
        }
        guard data.count > Self.headerSize, data.prefix(4).elementsEqual(magic.utf8) else {
            throw invalid("Unexpected header.")
        }
        let (version, bits, limit) = data.withUnsafeBytes { raw in
            (
                UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self)),
                UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 6, as: UInt16.self)),
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            )
        }
        guard version == 1, (1...30).contains(bits), limit.isFinite, limit > 0,
              data.count == Self.headerSize + 1 << Int(bits)
        else { throw invalid("Unsupported version or truncated payload.") }
        self.data = data
        self.mask = (1 << UInt64(bits)) - 1
        self.weights = (0...255).map {
            let stored = Double(Int8(bitPattern: UInt8($0))) / 127
            return Double(limit) * stored * abs(stored)
        }
    }

    /// Calls `body` with a function that returns the weight of a feature hash.
    func read<Result>(_ body: ((UInt64) -> Double) -> Result) -> Result {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Result in
            body { feature in
                let byte: UInt8 = raw[Self.headerSize + Int(feature & mask)]
                return weights[Int(byte)]
            }
        }
    }

    static func mix(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var h = (a ^ (b &* 0x9E3779B97F4A7C15)) &* 0xBF58476D1CE4E5B9
        h ^= h >> 29
        h = h &* 0x94D049BB133111EB
        return h ^ (h >> 32)
    }
}
