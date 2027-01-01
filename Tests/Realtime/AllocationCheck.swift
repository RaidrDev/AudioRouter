import CoreAudio
import Darwin
import Foundation

/// Asks malloc whether rendering ever calls it. Built with optimizations, as in a release: without
/// them Swift allocates in every loop, and a sanitizer's malloc doesn't tell.
@main
struct AllocationCheck {
    typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    /// Atomic because the optimizer takes for granted that nothing in libc changes a plain variable.
    static let calls = AtomicCell(UInt32(0))
    static let log: Logger = { _, _, _, _, _, _ in AllocationCheck.calls.increment() }

    static func main() {
        // Nothing else runs in this process, so all there is comes from here.
        let logger = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger")!.assumingMemoryBound(to: Logger?.self)
        func allocations(_ body: () -> Void) -> UInt32 {
            let before = calls.count
            logger.pointee = log
            body()
            logger.pointee = nil
            return calls.count - before
        }
        // It returns memory of its own. A plain malloc and free would be optimized away.
        guard allocations({ free(getcwd(nil, 0)) }) > 0 else { fatalError("malloc isn't telling") }

        AudioRenderer.warmUp
        let frames = 512, buffers = 10_000, rate = 48_000.0
        let input = list(frames), output = list(frames)
        let samples = input[0].mData!.assumingMemoryBound(to: Float.self)
        for index in 0..<2 * frames { samples[index] = Float(sin(Double(index / 2) * 0.1)) }
        let renderer = AudioRenderer(layout: TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2), stereoPair: .standard, sampleRate: rate, gain: 1)

        for preset in [EqualizerPreset.flat, .bass, .voice, .flat, .night] {
            renderer.equalizer.gains = preset.gains
            var found = allocations { for _ in 0..<5 { renderer.render(input: input, output: output) } } // The change itself.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            found += allocations { for _ in 0..<buffers { renderer.render(input: input, output: output) } }
            let busy = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
            let share = busy / (Double(buffers * frames) / rate) * 100
            print("\(preset): \(found) allocations, \(String(format: "%.2f", share)) % of a core")
            guard found == 0 else { exit(1) }
        }
    }

    static func list(_ frames: Int) -> UnsafeMutableAudioBufferListPointer {
        let list = AudioBufferList.allocate(maximumBuffers: 1), data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        data.initialize(repeating: 0, count: 2 * frames)
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: data)
        return list
    }
}
