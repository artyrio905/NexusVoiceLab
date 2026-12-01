import Foundation
import AVFoundation
import CryptoKit

struct LabError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Trial: Sendable {
    let rate: Int
    let run: UInt32
    static let count = 3
    func packet(_ index: Int) -> [UInt8] {
        let id = withUnsafeBytes(of: run.bigEndian) { Array($0) }
        let head: [UInt8] = [0x4e, 0x58, UInt8(index)] + id
        return head + Array(SHA256.hash(data: Data(head)).prefix(11))
    }
}

// One actor owns all access to the modem's process-wide protocol tables.
actor Experiment {
    func makeWave(_ trial: Trial) throws -> Data {
        let h = nx_open(Int32(trial.rate), 38400)
        guard h >= 0 else { throw LabError("Ошибка инициализации модема") }
        defer { nx_close(h) }
        var pcm = [Int16](repeating: 0, count: 38400)
        for i in 0..<Trial.count {
            let frame = trial.packet(i)
            let count = nx_encode(h, frame, nil, 0)
            guard count > 0, count < 1000000 else { throw LabError("Ошибка размера кадра") }
            var samples = [Float](repeating: 0, count: Int(count))
            guard nx_encode(h, frame, &samples, count) == count else { throw LabError("Ошибка кодирования") }
            pcm += samples.map { Int16(clamping: Int(max(-1, min(1, $0)) * 32767)) }
            pcm += [Int16](repeating: 0, count: 38400)
        }
        var wave = Data()
        func tag(_ s: String) { wave.append(contentsOf: s.utf8) }
        func number<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { wave.append(contentsOf: $0) }
        }
        tag("RIFF"); number(UInt32(36 + pcm.count * 2)); tag("WAVE"); tag("fmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1)); number(UInt32(38400))
        number(UInt32(76800)); number(UInt16(2)); number(UInt16(16))
        tag("data"); number(UInt32(pcm.count * 2))
        pcm.withUnsafeBytes { wave.append(contentsOf: $0) } // iPhone ARM64 is little-endian.
        return wave
    }

    func analyze(_ url: URL, trial: Trial, channel: Int, onset: Double?) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let hz = format.sampleRate
        let duration = Double(file.length) / hz
        guard (8000...96000).contains(hz), (0...300).contains(duration), file.length > 0,
              channel < Int(format.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)
        else { throw LabError("Нужна запись до 5 минут, 8–96 кГц, с выбранным каналом") }
        let h = nx_open(Int32(trial.rate), Float(hz))
        guard h >= 0 else { throw LabError("Ошибка инициализации декодера") }
        defer { nx_close(h) }
        var errors: [Int: Int] = [:]
        var firstMatch: [Int: Double] = [:]
        var output = [UInt8](repeating: 0, count: 18)
        var peaks = [Double](repeating: 0, count: 12)
        var block = 0
        var observed: Int64 = 0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: 512)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[channel] else {
                throw LabError("Запись оборвалась")
            }
            let count = Int(buffer.frameLength)
            observed += Int64(count)
            if block.isMultiple(of: 8) {
                for k in peaks.indices {
                    let f = 250.0 * Double(k + 1)
                    let coeff = 2 * cos(2 * Double.pi * f / hz)
                    var a = 0.0, b = 0.0
                    for j in 0..<count {
                        let next = Double(samples[j]) + coeff*a - b
                        b = a; a = next
                    }
                    peaks[k] = max(peaks[k], max(0,a*a + b*b - coeff*a*b) / Double(count*count))
                }
            }
            block += 1
            let n = nx_decode(h, samples, Int32(count), &output)
            let i = Int(output[2])
            if n == 18, i < Trial.count {
                let expected = trial.packet(i)
                guard output.prefix(7) == expected.prefix(7), errors[i] == nil else { continue }
                errors[i] = zip(output.dropFirst(7), expected.dropFirst(7))
                    .reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
                firstMatch[i] = Double(observed) / hz
            }
        }
        let good = errors.values.filter { $0 == 0 }.count
        let ber = errors.isEmpty ? "н/д" : "\(errors.values.reduce(0,+))/\(errors.count * 88)"
        let spectrum = peaks.enumerated().map {
            String(format: "%d Гц %.1f дБ", ($0.offset+1)*250, 10*log10(max($0.element,1e-12)))
        }.joined(separator: ", ")
        let times = firstMatch.sorted { $0.key < $1.key }.map { String(format:"#%d %.3f с",$0.key,$0.value) }
        var delay = "н/д"
        if let onset, let first = firstMatch[0], onset <= first {
            delay = String(format: "%.3f с", first - onset)
        }
        return """
        Серия \(trial.run), \(trial.rate) бит/с, канал \(channel+1), \(hz) Гц.
        Точных кадров \(good)/3. PER \(3-good)/3 при трёх фактически переданных кадрах.
        BER после FEC по распознанным заголовкам (поле данных): \(ber).
        Полезная скорость за всю запись: \(String(format:"%.2f",Double(good*88)/duration)) бит/с.
        Позиции распознавания от начала файла: \(times.joined(separator:", ")).
        Задержка распознавания первого кадра от указанного начала сигнала: \(delay).
        Пиковая мощность спектральных отсчётов: \(spectrum).
        """
    }
}
