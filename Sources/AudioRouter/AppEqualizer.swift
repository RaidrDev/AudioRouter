import Foundation

/// Raises or lowers the sound around one frequency and leaves the rest alone.
struct BandFilter: Equatable {
    /// One octave wide, like the distance between bands.
    static let q = 2.0.squareRoot()

    // A filter that changes nothing.
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var isFlat = true

    init() {}

    /// The bilinear transform of (s² + s·g/Q + 1) / (s² + s/(g·Q) + 1), with g² the gain at the
    /// centre: opposite gains are exact inverses. Both poles are inside the unit circle for any gain.
    init(frequency: Double, gain: Double, sampleRate: Double) {
        // A headset during a call can run at 16 kHz, and then half of the bands don't exist.
        guard gain != 0, frequency < sampleRate * 0.49 else { return }
        let g = pow(10, gain / 40), w = 2 * .pi * frequency / sampleRate
        let width = sin(w) / (2 * Self.q), scale = 1 / (1 + width / g)
        b0 = (1 + width * g) * scale
        b1 = -2 * cos(w) * scale
        b2 = (1 - width * g) * scale
        a1 = b1
        a2 = (1 - width / g) * scale
        isFlat = false
    }

    /// Its gain at a frequency, in dB.
    func response(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * .pi * frequency / sampleRate
        func power(_ c0: Double, _ c1: Double, _ c2: Double) -> Double {
            let re = c0 + c1 * cos(w) + c2 * cos(2 * w), im = c1 * sin(w) + c2 * sin(2 * w)
            return re * re + im * im
        }
        return 10 * log10(power(b0, b1, b2) / power(1, a1, a2))
    }
}

/// Ten filters in a row for left and right.
///
/// The main thread works the filters out and hands them over through three slots: one it writes, one
/// the audio thread reads, and one in between that they swap with a single atomic exchange. Neither
/// ever waits, and a set of filters is never seen half written.
///
/// Changing the filters under a signal clicks, and could even make them unstable. So the new set
/// starts from where the old one is, both run for a moment, and the sound crosses from one to the other.
final class AppEqualizer: @unchecked Sendable {
    private static let bandCount = EqualizerSettings.frequencies.count
    private static let fadeTime = 0.01
    /// Marks the slot in between as not read yet.
    private static let isNew: UInt32 = 4

    /// What a filter remembers of the last two samples.
    private struct Memory {
        var l1 = 0.0, l2 = 0.0, r1 = 0.0, r2 = 0.0
    }

    private struct Chain {
        let filters: UnsafeMutablePointer<BandFilter>
        let memory: UnsafeMutablePointer<Memory>
        var isFlat = true

        init() {
            filters = .allocate(capacity: AppEqualizer.bandCount)
            filters.initialize(repeating: BandFilter(), count: AppEqualizer.bandCount)
            memory = .allocate(capacity: AppEqualizer.bandCount)
            memory.initialize(repeating: Memory(), count: AppEqualizer.bandCount)
        }

        func deallocate() {
            filters.deallocate()
            memory.deallocate()
        }
    }

    private let sampleRate: Double
    private let slots: UnsafeMutablePointer<BandFilter>
    private let middle: UnsafeMutablePointer<UInt32>

    // Only touched by the main thread.
    private var writeSlot: UInt32 = 0
    /// One gain in dB per band.
    var gains = EqualizerSettings.flat {
        didSet { if gains != oldValue { publish() } }
    }

    // Only touched by the audio thread.
    private var readSlot: UInt32 = 2
    private var current = Chain()
    private var next = Chain()
    private let fadeFrames: Int
    private var fadeLeft = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        fadeFrames = max(1, Int(sampleRate * Self.fadeTime))
        slots = .allocate(capacity: 3 * Self.bandCount)
        slots.initialize(repeating: BandFilter(), count: 3 * Self.bandCount)
        middle = .allocate(capacity: 1)
        middle.initialize(to: 1)
    }

    deinit {
        slots.deallocate()
        middle.deallocate()
        current.deallocate()
        next.deallocate()
    }

    private func publish() {
        let gains = EqualizerSettings.valid(gains), slot = slots + Int(writeSlot) * Self.bandCount
        for band in 0..<Self.bandCount {
            slot[band] = BandFilter(frequency: EqualizerSettings.frequencies[band], gain: Double(gains[band]), sampleRate: sampleRate)
        }
        writeSlot = ar_atomic_exchange_u32(middle, writeSlot | Self.isNew) & ~Self.isNew
    }

    // MARK: Audio thread. No allocations, locks or waiting from here on.

    /// Takes the latest filters, once any fade is over. Returns false when there's nothing to do in
    /// this buffer: then the sound must be left exactly as it is.
    func beginBuffer(fades: Bool) -> Bool {
        if fadeLeft == 0, ar_atomic_load_u32(middle) & Self.isNew != 0 {
            readSlot = ar_atomic_exchange_u32(middle, readSlot) & ~Self.isNew
            let slot = slots + Int(readSlot) * Self.bandCount
            next.isFlat = true
            for band in 0..<Self.bandCount {
                next.filters[band] = slot[band]
                next.memory[band] = slot[band].isFlat ? Memory() : current.memory[band]
                if !slot[band].isFlat { next.isFlat = false }
            }
            if fades, !(current.isFlat && next.isFlat) { fadeLeft = fadeFrames } else { swap(&current, &next) }
        }
        return fadeLeft > 0 || !current.isFlat
    }

    @inline(__always)
    func process(_ left: inout Float, _ right: inout Float) {
        var (l, r) = Self.run(current, Double(left), Double(right))
        if fadeLeft > 0 {
            let new = Self.run(next, Double(left), Double(right))
            let old = Double(fadeLeft) / Double(fadeFrames)
            l = new.l + (l - new.l) * old
            r = new.r + (r - new.r) * old
            fadeLeft -= 1
            if fadeLeft == 0 { swap(&current, &next) }
        }
        let output = (l: Float(l), r: Float(r))
        // An absurd sample would stay in the filters for good. Forget it and let the sound through.
        guard output.l.isFinite, output.r.isFinite else { return forget() }
        (left, right) = output
    }

    /// After the sound stops, what's left in the filters shrinks towards zero without getting there,
    /// and some processors are very slow with numbers that small. Either side can be the quiet one.
    func endBuffer() {
        for band in 0..<Self.bandCount {
            Self.settle(current.memory + band)
            Self.settle(next.memory + band)
        }
    }

    private static func settle(_ memory: UnsafeMutablePointer<Memory>) {
        if abs(memory.pointee.l1) + abs(memory.pointee.l2) < 1e-15 { (memory.pointee.l1, memory.pointee.l2) = (0, 0) }
        if abs(memory.pointee.r1) + abs(memory.pointee.r2) < 1e-15 { (memory.pointee.r1, memory.pointee.r2) = (0, 0) }
    }

    private func forget() {
        for band in 0..<Self.bandCount {
            current.memory[band] = Memory()
            next.memory[band] = Memory()
        }
    }

    @inline(__always)
    private static func run(_ chain: Chain, _ left: Double, _ right: Double) -> (l: Double, r: Double) {
        var l = left, r = right
        guard !chain.isFlat else { return (l, r) }
        for band in 0..<bandCount {
            let filter = chain.filters + band
            if filter.pointee.isFlat { continue }
            let f = filter.pointee
            var m = chain.memory[band]
            let outL = f.b0 * l + m.l1, outR = f.b0 * r + m.r1
            m.l1 = f.b1 * l - f.a1 * outL + m.l2
            m.l2 = f.b2 * l - f.a2 * outL
            m.r1 = f.b1 * r - f.a1 * outR + m.r2
            m.r2 = f.b2 * r - f.a2 * outR
            chain.memory[band] = m
            (l, r) = (outL, outR)
        }
        return (l, r)
    }
}
