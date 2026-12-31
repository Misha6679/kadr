import Foundation

enum Loudness {
    /// Громкие участки в секундах. nil — разница между тихим и громким меньше 10 дБ, о паузах судить нельзя.
    static func active(_ samples: [Float], rate: Double) -> [Range<Double>]? {
        // Гул и ветер ниже 150 Гц убираем двумя простыми фильтрами.
        let keep = Float(exp(-2 * Double.pi * 150 / rate))
        var sound = samples
        for _ in 0..<2 {
            var input: Float = 0, output: Float = 0
            for index in sound.indices {
                let value = sound[index]
                output = keep * (output + value - input)
                input = value
                sound[index] = output
            }
        }
        let hop = Int((rate * 0.01).rounded()), size = 3 * hop
        let step = Double(hop) / rate            // при 22050 это не ровно 0,01: за минуту набежало бы 0,14 с
        guard sound.count > size else { return nil }
        let count = (sound.count - size) / hop + 1
        var levels = [Double](repeating: -90, count: count)
        for index in 0..<count {
            var sum: Float = 0
            for place in index * hop..<index * hop + size { sum += sound[place] * sound[place] }
            levels[index] = max(-90, 10 * log10(Double(sum) / Double(size) + 1e-12))
        }
        // Там, где звука в файле нет вовсе, стоят нули: в оценку фона они не идут.
        let real = levels.filter { $0 > -90 }.sorted()
        guard real.count >= 100 else { return nil }
        let quiet = real[real.count / 10], loud = real[(real.count - 1) * 98 / 100]
        guard loud - quiet >= 10 else { return nil }
        let rise = quiet + max(5, 0.4 * (loud - quiet)), fall = quiet + max(3.5, 0.28 * (loud - quiet))
        let smooth = levels.indices.map { index -> Double in
            let part = levels[max(0, index - 2)...min(count - 1, index + 2)]
            return part.reduce(0, +) / Double(part.count)
        }
        var found: [(from: Int, to: Int)] = []
        var index = 0
        while index < count {
            guard smooth[index] >= rise else { index += 1; continue }
            var from = index
            while from > 0, smooth[from - 1] >= fall { from -= 1 }
            while index < count, smooth[index] >= fall { index += 1 }
            if let last = found.last, from - last.to < 35 {
                found[found.count - 1].to = index      // пауза короче 0,35 с — это ещё фраза
            } else {
                found.append((from, index))
            }
        }
        let end = Double(samples.count) / rate
        var result: [Range<Double>] = []
        for piece in found where piece.to - piece.from >= 15 {   // короче 0,15 с — щелчок
            var from = max(0, Double(piece.from) * step + 0.015 - 0.10)
            let to = min(end, Double(piece.to) * step + 0.015 + 0.20)
            if let last = result.last, from < last.upperBound {
                from = (from + last.upperBound) / 2
                result[result.count - 1] = last.lowerBound..<from
            }
            result.append(from..<max(from, to))
        }
        return result
    }
}
