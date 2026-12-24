import Foundation

/// 16 kHz to 24 kHz mono Int16, the only rate the service takes. Linear
/// interpolation, continuous across chunks.
nonisolated struct PCMUpsampler {
    private var previous: Int16?
    /// Next output's position after `previous`, in thirds of an input sample.
    private var position = 0
    private var oddByte: UInt8?

    mutating func process(_ pcm: Data) -> Data {
        var bytes = Data()
        if let oddByte { bytes.append(oddByte) }
        bytes.append(pcm)
        oddByte = bytes.count.isMultiple(of: 2) ? nil : bytes.popLast()

        var samples = previous.map { [$0] } ?? []
        samples.reserveCapacity(bytes.count / 2 + 1)
        bytes.withUnsafeBytes { raw in
            for offset in stride(from: 0, to: raw.count - 1, by: 2) {
                samples.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            }
        }
        guard let last = samples.last else { return Data() }
        var output: [Int16] = []
        output.reserveCapacity(samples.count * 3 / 2 + 1)
        while position / 3 + 1 < samples.count {
            let first = Int(samples[position / 3]), second = Int(samples[position / 3 + 1])
            output.append(Int16(first + (second - first) * (position % 3) / 3).littleEndian)
            position += 2
        }
        position -= (samples.count - 1) * 3
        previous = last
        return output.withUnsafeBytes { Data($0) }
    }
}
