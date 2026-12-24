import AppKit
import AVFoundation

/// Stands in for "some app playing music": 1 kHz on the left, 500 Hz on the right.
/// SIGUSR1 pauses it and SIGUSR2 resumes it, so its audio object stays alive in between.
/// SIGHUP makes it play digital silence, or sound again, like a paused player that keeps its
/// output open. SIGWINCH does the same, fading in 20 ms.
@main
struct TonePlayer {
    @MainActor static func main() throws {
        nonisolated(unsafe) let engine = AVAudioEngine() // Only used on the main thread.
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        nonisolated(unsafe) var frame = 0
        nonisolated(unsafe) var volume = 1.0, target = 1.0, step = 1.0 // A test player can do without atomics.
        let source = AVAudioSourceNode(format: format) { @Sendable _, _, count, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for index in 0..<Int(count) {
                volume = target > volume ? min(target, volume + step) : max(target, volume - step)
                let time = Double(frame + index) / 48_000
                for (channel, buffer) in buffers.enumerated() {
                    let tone = sin(2 * .pi * (channel == 0 ? 1000 : 500) * time)
                    buffer.mData!.assumingMemoryBound(to: Float.self)[index] = Float(tone * volume) * 0.25
                }
            }
            frame += Int(count)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.start()

        // The engine stops itself when the output's channel count or sample rate changes, for
        // example with a new default output. Like any player, carry on there, unless it's paused.
        nonisolated(unsafe) var isPaused = false
        let change = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            if !isPaused { try? engine.start() }
        }

        signal(SIGUSR1, SIG_IGN)
        signal(SIGUSR2, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        let pause = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        pause.setEventHandler { isPaused = true; engine.stop() }
        pause.resume()
        let resume = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        resume.setEventHandler { isPaused = false; try? engine.start() }
        resume.resume()

        let cut = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        cut.setEventHandler { step = 1; target = 1 - target }
        cut.resume()
        let fade = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
        fade.setEventHandler { step = 1 / 960; target = 1 - target }
        fade.resume()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        withExtendedLifetime((pause, resume, cut, fade, change)) { app.run() }
    }
}
