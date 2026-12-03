import Foundation

/// Creates CueCode's original 96-second, 120 BPM practice click locally.
/// No downloaded recording or binary media asset is required by the project.
enum PracticeMedia {
    static func ensure(at destination: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { return }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        let sampleRate = 48_000
        let seconds = 96
        let samplesPerBeat = sampleRate / 2
        let beats = seconds * 2
        let payloadBytes = UInt32(sampleRate * seconds * MemoryLayout<Int16>.size)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent("Practice-\(UUID().uuidString).wav.partial")
        guard manager.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        defer { try? file.close() }

        var header = Data()
        header.append(contentsOf: "RIFF".utf8)
        append(UInt32(36) + payloadBytes, to: &header)
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16), to: &header)                 // PCM format chunk length
        append(UInt16(1), to: &header)                 // Uncompressed PCM
        append(UInt16(1), to: &header)                 // Mono
        append(UInt32(sampleRate), to: &header)
        append(UInt32(sampleRate * 2), to: &header)      // Bytes per second
        append(UInt16(2), to: &header)                 // Block alignment
        append(UInt16(16), to: &header)                // Bits per sample
        header.append(contentsOf: "data".utf8)
        append(payloadBytes, to: &header)
        try file.write(contentsOf: header)

        // Two half-second buffers are reused; only the click itself needs trig.
        let regular = beat(samples: samplesPerBeat, sampleRate: sampleRate, accent: false)
        let accent = beat(samples: samplesPerBeat, sampleRate: sampleRate, accent: true)
        for index in 0..<beats {
            try file.write(contentsOf: index.isMultiple(of: 4) ? accent : regular)
        }
        try file.synchronize()
        try file.close()
        // The finished WAV appears in one move; interrupted generation leaves
        // no partial Practice.wav for the next launch to mistake for a good file.
        try manager.moveItem(at: temporary, to: destination)
    }

    private static func beat(samples: Int, sampleRate: Int, accent: Bool) -> Data {
        var data = Data(capacity: samples * 2)
        let clickSamples = Int(Double(sampleRate) * 0.030)
        let frequency = accent ? 1_100.0 : 780.0
        let amplitude = accent ? 0.10 : 0.075
        for index in 0..<samples {
            var value = 0.0
            if index < clickSamples {
                let time = Double(index) / Double(sampleRate)
                let attack = min(1.0, time / 0.0015)
                let release = max(0.0, 1.0 - Double(index) / Double(clickSamples))
                let envelope = attack * exp(-time * 140.0) * release
                value = sin(2.0 * Double.pi * frequency * time) * envelope * amplitude
            }
            let pcm = Int16((value * Double(Int16.max)).rounded())
            append(UInt16(bitPattern: pcm), to: &data)
        }
        return data
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}
