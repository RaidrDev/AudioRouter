# AudioRouter by RaidrDev

A macOS menu bar app that sends each app's audio to a different output: your
browser on the speakers and your music on the headphones, at the same time.
Free and open source.

<!-- version on offer, written by site-src/build.py -->
> **This describes version 0.3.0, which isn't out yet.** The download is still 0.2.1: the [changelog](CHANGELOG.md) says what each one has. The help and privacy pages will be online with the new version.
<!-- end -->

![The AudioRouter panel: output devices at the top, and below them each app with the device it plays on](docs/screenshot.png)

**[Download](https://audiorouter-app.vercel.app)** · [Descargar en español](https://audiorouter-app.vercel.app/es/) · <!--[-->Help<!--](https://audiorouter-app.vercel.app/help/)--> · <!--[-->Privacy<!--](https://audiorouter-app.vercel.app/privacy/)--> · [What's new](CHANGELOG.md)

Requires macOS 14.4 or later, on Apple Silicon or Intel.

## What it does

- **Sends each app to the output you choose** and remembers it when you restart
  the app or your Mac.
- **Volume for each app**, from mute to 150%, on its own device or on whichever
  output your Mac is using.
- **Set apps up before they play**, with Add App.
- **Handles devices that disconnect.** After two seconds of silence, the app plays on the
  Mac's default output, which may be the speakers, at its volume but never above 100%.
  When the device is back, so is the app. To stay silent or use another output instead,
  choose it beforehand under "When a Device Is Disconnected", in the panel's settings menu.
- **Your outputs in one place**: change the default one and the volume of each
  device that allows it.
- **Updates itself**, with signed updates and after asking you.
- **Speaks English and Spanish.**

It doesn't route microphones, play one app on several devices at once, or have an
equalizer. Apps it routes play in stereo.

## Two things to try first

- <!--[-->Spotify on the headphones, Chrome on the speakers<!--](https://audiorouter-app.vercel.app/help/#two-outputs)-->
  (<!--[-->en español<!--](https://audiorouter-app.vercel.app/es/ayuda/#dos-salidas)-->)
- <!--[-->Turn down or mute one app<!--](https://audiorouter-app.vercel.app/help/#one-app-volume)-->
  (<!--[-->en español<!--](https://audiorouter-app.vercel.app/es/ayuda/#volumen-de-una-app)-->)

## Install

1. Download the disk image, drag AudioRouter to Applications and open it.
2. Click the speaker icon in the menu bar and pick an output next to an app that's
   playing, or add one that isn't.
3. macOS asks to let AudioRouter record system audio. Say yes: to play an app's
   sound somewhere else, it has to read it first. It's never saved or sent.

If you said no, turn it on in System Settings → Privacy & Security → Screen &
System Audio Recording → System Audio Recording Only. To uninstall, quit it from
its settings menu and move it to the Trash; the
<!--[-->help page<!--](https://audiorouter-app.vercel.app/help/#uninstall)--> covers the rest.

## How it works

AudioRouter captures an app's audio with Core Audio's **process taps**
(`AudioHardwareCreateProcessTap`, macOS 14.4+) and plays it on the device you
choose through a private aggregate device. There are no kernel extensions or
virtual audio drivers.

Audio capture uses public APIs only. Asking for the permission and knowing whether
you granted it has no public API, so for that it uses two private functions from
macOS (`TCCAccessRequest` and `TCCAccessPreflight`). If they disappear, macOS
handles the permission by itself.

Process taps aren't dependable inside the App Sandbox, so AudioRouter isn't on the
Mac App Store. It's signed with a Developer ID and notarized by Apple.

**Privacy:** no accounts and no analytics. It only goes online to look for updates.

**Alternatives:** [SoundSource](https://rogueamoeba.com/soundsource/) is paid and does
far more, with effects and support behind it.
[FineTune](https://github.com/ronitsingh10/FineTune) and
[Background Music](https://github.com/kyleneideck/BackgroundMusic) are free and open
source.

## Building from source

```bash
git clone https://github.com/RaidrDev/AudioRouter.git
cd AudioRouter
brew install xcodegen
xcodegen generate
open AudioRouter.xcodeproj
```

Then hit Run (⌘R) in Xcode. A copy you build yourself asks for the audio permission
separately from the one you download. `project.yml` is the source of truth for the
Xcode project (via [XcodeGen](https://github.com/yonaskolb/XcodeGen)) — the
`.xcodeproj` itself isn't committed.

### Tests

```bash
xcodebuild test -project AudioRouter.xcodeproj -scheme AudioRouter CODE_SIGNING_ALLOWED=NO
```

The tests use fake devices and synthetic audio, so they never touch your Mac's
sound or permissions. CI also routes a real app with real process taps between
two loopback devices, in a throwaway virtual machine
([`Tests/Integration`](Tests/Integration)). `scripts/sync-strings.sh` keeps the
translations in step with the code, and `scripts/snapshots.sh` renders the panel and lists
what VoiceOver finds in it.

### Website

The pages in `site/` are generated from `site-src/`: edit there and run
`python3 site-src/build.py`. `node scripts/browser.mjs audit <url> <folder>` checks
layout, contrast, speed and links on phone and desktop sizes.

### Releasing

See [docs/RELEASING.md](docs/RELEASING.md). `./release.sh dry-run` builds and checks a
disk image without any signing keys.

## Contributing

Issues and pull requests are welcome. This is a side project built to scratch
a personal itch, so response times may vary, but feedback is genuinely
wanted — especially bug reports with your macOS version and the devices
involved.

## License

[MIT](LICENSE)
