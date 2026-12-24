import AppKit
import AVFoundation

/// Stands in for "some app playing music": 1 kHz on the left, 500 Hz on the right.
/// SIGUSR1 pauses it and SIGUSR2 resumes it, so its audio object stays alive in between.
@main
struct TonePlayer {
    @MainActor static func main() throws {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        nonisolated(unsafe) var frame = 0
        let source = AVAudioSourceNode(format: format) { @Sendable _, _, count, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for index in 0..<Int(count) {
                let time = Double(frame + index) / 48_000
                for (channel, buffer) in buffers.enumerated() {
                    let tone = sin(2 * .pi * (channel == 0 ? 1000 : 500) * time)
                    buffer.mData!.assumingMemoryBound(to: Float.self)[index] = Float(tone) * 0.25
                }
            }
            frame += Int(count)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.start()

        signal(SIGUSR1, SIG_IGN)
        signal(SIGUSR2, SIG_IGN)
        let pause = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        pause.setEventHandler { engine.stop() }
        pause.resume()
        let resume = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        resume.setEventHandler { try? engine.start() }
        resume.resume()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        withExtendedLifetime((pause, resume)) { app.run() }
    }
}
