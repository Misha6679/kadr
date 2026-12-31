import Accelerate
import Foundation

struct Rhythm: Codable, Equatable {
    var bpm: Double
    var beats: [Double]       // секунды файла
    var confidence: Double    // 0...1
}

/// Поиск ударов: огибающая атак -> период по автокорреляции -> расстановка динамическим программированием.
enum BeatFinder {
    private static let bandCount = 24

    /// nil — ритма нет или звук короче пяти секунд. Частота любая, рассчитано на 22050.
    static func find(_ samples: [Float], rate: Double) -> Rhythm? {
        let size = 1 << Int(log2(rate * 0.046).rounded())
        let hop = Int((rate / 100).rounded())
        let fps = rate / Double(hop)
        guard samples.count > size else { return nil }
        let count = (samples.count - size) / hop + 1
        guard count >= Int(fps * 5), let flux = attacks(samples, rate, size, hop, count) else { return nil }

        // Атаки относительно соседней секунды: громкий припев не заглушает тихий куплет.
        var sums = [Double](repeating: 0, count: count + 1)
        for index in 0..<count { sums[index + 1] = sums[index] + Double(flux[index]) }
        let reach = Int((fps / 2).rounded())
        var onset = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let from = max(0, index - reach), to = min(count, index + reach + 1)
            let mean = (sums[to] - sums[from]) / Double(to - from)
            onset[index] = max(0, flux[index] - Float(mean))
        }
        var level: Float = 0
        vDSP_rmsqv(onset, 1, &level, vDSP_Length(count))
        guard level > 0 else { return nil }
        for index in 0..<count { onset[index] /= level }

        // Период: от 200 до 60 ударов в минуту, при равных — ближе к 120.
        let shortest = Int(fps * 60 / 200), longest = Int(fps.rounded(.up))
        let limit = min(count - 1, 4 * longest + 1)
        let echo = correlation(onset, limit)
        func near(_ lag: Int) -> Double {
            lag + 1 <= limit ? max(echo[lag - 1], echo[lag], echo[lag + 1]) : 0
        }
        var best = shortest
        var top = -Double.infinity
        for lag in shortest...longest {
            let octaves: Double = log2(60 * fps / Double(lag) / 120) / 0.9
            let match: Double = echo[lag] + 0.5 * near(2 * lag) + 0.25 * near(4 * lag)
            let score: Double = match * exp(-0.5 * octaves * octaves)
            if score > top { top = score; best = lag }
        }
        let confidence = min(1, echo[best])
        guard confidence >= max(0.15, 5 / Double(count).squareRoot()) else { return nil }
        var period = peak(echo, best)
        // Медленную сетку делим пополам: иначе до ближайшего удара бывает дальше допуска.
        if 60 * fps / period < 80 { period /= 2 }

        let places = follow(onset, period)
        let hits = places.map { strongest(flux, $0) }.sorted()
        // У ровного тона период есть, а атак нет.
        guard places.count >= 8, hits[hits.count / 2] >= 0.05 else { return nil }
        let curve = onset.map(Double.init)
        let beats = places.map { (peak(curve, $0) * Double(hop) + Double(size / 2)) / rate }
        return Rhythm(bpm: 60 * fps / period, beats: beats, confidence: confidence)
    }

    /// Рост громкости за 20 мс, средний по полосам, в десятичных порядках.
    private static func attacks(_ samples: [Float], _ rate: Double, _ size: Int, _ hop: Int, _ count: Int) -> [Float]? {
        let half = size / 2, order = vDSP_Length(size.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(order, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        let highest = min(8000, rate * 0.45)
        var edges: [Int] = []
        for band in 0...bandCount {
            let frequency = 40 * pow(highest / 40, Double(band) / Double(bandCount))
            let bin = Int((frequency * Double(size) / rate).rounded())
            edges.append(max(bin, (edges.last ?? 0) + 1))
        }
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        var frame = [Float](repeating: 0, count: size)
        var real = [Float](repeating: 0, count: half)
        var imaginary = real
        var power = real
        var levels = [Float](repeating: 0, count: count * bandCount)
        samples.withUnsafeBufferPointer { source in
            for index in 0..<count {
                vDSP_vmul(source.baseAddress! + index * hop, 1, window, 1, &frame, 1, vDSP_Length(size))
                real.withUnsafeMutableBufferPointer { re in
                    imaginary.withUnsafeMutableBufferPointer { im in
                        var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                        frame.withUnsafeBytes { bytes in
                            let pairs = bytes.bindMemory(to: DSPComplex.self)
                            vDSP_ctoz(pairs.baseAddress!, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, order, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                    }
                }
                power.withUnsafeBufferPointer { bins in
                    for band in 0..<bandCount {
                        var mean: Float = 0
                        vDSP_meanv(bins.baseAddress! + edges[band], 1, &mean, vDSP_Length(edges[band + 1] - edges[band]))
                        levels[index * bandCount + band] = mean
                    }
                }
            }
        }
        var loudest: Float = 0
        vDSP_maxv(levels, 1, &loudest, vDSP_Length(levels.count))
        guard loudest > 0 else { return nil }
        for index in levels.indices { levels[index] = log10f(levels[index] / loudest + 1e-5) }

        var all = [Float](repeating: 0, count: count)
        for index in 2..<count {
            for band in 0..<bandCount {
                let rise = levels[index * bandCount + band] - levels[(index - 2) * bandCount + band]
                if rise > 0 { all[index] += rise / Float(bandCount) }
            }
        }
        return all
    }

    /// Автокорреляция: 1 при нулевом сдвиге, около 0, если связи нет.
    private static func correlation(_ onset: [Float], _ limit: Int) -> [Double] {
        var mean: Float = 0
        vDSP_meanv(onset, 1, &mean, vDSP_Length(onset.count))
        let floor = Double(mean) * Double(mean)
        return onset.withUnsafeBufferPointer { values in
            (0...limit).map { lag in
                var sum: Float = 0
                let length = values.count - lag
                vDSP_dotpr(values.baseAddress!, 1, values.baseAddress! + lag, 1, &sum, vDSP_Length(length))
                return (Double(sum) / Double(length) - floor) / max(1e-9, 1 - floor)
            }
        }
    }

    /// Цепочка кадров с сильными атаками и почти равными промежутками.
    private static func follow(_ onset: [Float], _ period: Double) -> [Int] {
        let count = onset.count
        let near = max(1, Int((period / 2).rounded())), far = Int((period * 2).rounded())
        let cost: [Double] = (near...far).map { gap in
            let stretch = log(Double(gap) / period)
            return 100 * stretch * stretch
        }
        var total = [Double](repeating: 0, count: count)
        var previous = [Int](repeating: -1, count: count)
        for index in 0..<count {
            var gain = 0.0
            if index >= near {
                for gap in near...min(far, index) {
                    let value = total[index - gap] - cost[gap - near]
                    if value > gain { gain = value; previous[index] = index - gap }
                }
            }
            total[index] = Double(onset[index]) + gain
        }
        let tail = max(0, count - Int(period.rounded(.up)))
        var place = (tail..<count).max { total[$0] < total[$1] } ?? count - 1
        var result: [Int] = []
        while place >= 0 {
            result.append(place)
            place = previous[place]
        }
        return result.reversed()
    }

    private static func strongest(_ values: [Float], _ place: Int) -> Float {
        values[max(0, place - 2)...min(values.count - 1, place + 2)].max() ?? 0
    }

    /// Вершина параболы по трём точкам: точность лучше шага в 10 мс.
    private static func peak(_ values: [Double], _ place: Int) -> Double {
        guard place > 0, place < values.count - 1 else { return Double(place) }
        let a = values[place - 1], b = values[place], c = values[place + 1]
        let bend = a - 2 * b + c
        return Double(place) + (bend < 0 ? clamp(0.5 * (a - c) / bend, -0.5, 0.5) : 0)
    }
}
