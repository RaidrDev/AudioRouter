# AudioRouter by RaidrDev

A macOS menu bar app that sends each app's audio to a different output: your
browser on the speakers and your music on the headphones, at the same time.
Free and open source.

<!-- version on offer, written by site-src/build.py -->
> **This describes version 0.5.0, which isn't out yet.** The download is still 0.4.1: the [changelog](CHANGELOG.md) says what each one has. The help and privacy pages will be online with the new version.
<!-- end -->

<img src="docs/screenshot.png" width="460" alt="The AudioRouter menu bar mixer with output volume, per-app routing and volume, and segmented level meters">

**[Download](https://audiorouter.raidrdev.com)** · [Descargar en español](https://audiorouter.raidrdev.com/es/) · <!--[-->Help<!--](https://audiorouter.raidrdev.com/help/)--> · <!--[-->Privacy<!--](https://audiorouter.raidrdev.com/privacy/)--> · [What's new](CHANGELOG.md)

Requires macOS 14.4 or later, on Apple Silicon or Intel.

## What it does

- **Sends each app to the output you choose** and remembers it when you restart
  the app or your Mac.
- **Volume for each app**, from mute to 200%, on its own device or on whichever
  output your Mac is using.
- **Set apps up before they play**, with Add App.
- **Handles devices that disconnect.** After two seconds of silence, the app plays on the
  Mac's default output, which may be the speakers, at its volume but never above 100%.
  When the device is back, so is the app. To stay silent or use another output instead,
  choose it beforehand under "When a Device Is Disconnected", in **Settings → General**.
- **Live level meters** show the signal before AudioRouter adjusts the volume. Apps playing
  directly through macOS have no meter signal. Opening the panel never starts a capture.
- **Your outputs in one place**: change the default one and the volume of each
  device.
- **Updates itself**, with signed updates and after asking you.
- **Speaks English and Spanish.**

It doesn't route microphones per app or play one app on several devices at once. Apps it
routes play in stereo.

### Microphone controls

In the panel, choose **Microphone → Lock to…** and select your Mac or USB microphone. AudioRouter
restores it after any change to the default input, including a manual change in
System Settings. Locking a Mac or USB mic helps keep Bluetooth playback in
stereo when calls use the system input. To change the input, choose another
microphone in AudioRouter or select **Follow System Input** to unlock.
An app that opens the headset mic directly can still trigger call mode. If the chosen mic
disconnects, macOS picks the fallback until it returns. After repeated changes,
AudioRouter retries after 30 seconds, one minute and then three times at
five-minute intervals. After that it waits for you to select the mic again,
the available inputs to change or the Mac to wake.

**Mute** affects the current default input, including a fallback, and requires a
device-wide mute control. The menu bar shows a crossed-out mic while that input
is muted. Mute stays with the device when the input changes. To toggle from
another app, choose **Settings → Microphone & Shortcuts → Microphone Mute Shortcut**. It's off by default.
The shortcut reserves the chosen combination while AudioRouter runs. During a
switch back to the locked mic, the shortcut targets that mic. If the switch
fails, AudioRouter also tries to mute the current input. Check the input when
you see the menu bar warning triangle or hear the VoiceOver announcement.
These controls use Core Audio properties and a registered shortcut without
recording the mic or monitoring keystrokes.

When you quit manually, AudioRouter asks whether to unmute any connected
microphones it muted that are still muted. **Quit Muted** leaves them muted.
Shutdown, restart, logout and update relaunches leave mute unchanged without
prompting. After a crash or force quit there is no prompt and the microphone
may stay muted. Reopen AudioRouter,
check the input and choose **Unmute** if needed.

### Monitors and DACs without volume control

Most HDMI and DisplayPort monitors, and many USB DACs, don't let macOS change their volume.
AudioRouter gives them a slider and a mute button anyway: it turns down the sound of every app
on its way to the device, on top of each app's own volume, and remembers the volume of each one.
At 100% it leaves the sound alone. Otherwise apps play through AudioRouter, so it needs the
system audio permission, they play in stereo, and quitting it brings the device back to 100%.
An app that opens for the first time, or a monitor that reconnects, can be heard at full volume
for a moment. An app that plays on several outputs at once isn't turned down. Alert sounds are,
but the first one since macOS started its sound service can begin at full volume, and so can the
sounds of other background services, like a notification. Any of them can lose its first instant.

macOS's volume keys do nothing on these devices. To use them, turn on **Control Monitors and
DACs** in **Settings → Microphone & Shortcuts** and allow AudioRouter under Privacy & Security →
Accessibility. It only receives media keys, never what you type, and only while such a device is
the default output. If you don't allow it, the slider, the mute button and the percentage in the
panel work all the same. Without the system audio permission AudioRouter can't change the sound,
so macOS gets the keys as usual.

It doesn't use DDC/CI, which changes the monitor's own volume: on Apple Silicon that takes a
private API, many monitors, adapters and docks ignore it, and DACs don't have it.

### Equalizer

The sliders icon next to each app opens its equalizer: ten bands from 31 Hz to 16 kHz, up to
12 dB up or down, and presets for voices, bass, treble, films and late nights. The switch turns it
off without losing the bands, and **Reset** puts them back at zero. The icon is blue while it
changes the sound. Each app keeps its own on any output.

Equalizing needs AudioRouter to play the app, as when you change its volume. An app at 100% on the
default output with the equalizer off or flat goes back to macOS the next time it pauses. Bands next
to each other add up, and if a boost would clip, the app is turned down just enough.

### Profiles

Under **Profiles** in the panel, **Save Current…** keeps the output, volume,
mute and equalizer of every app in the list, plus the locked microphone if there is one.
Click a profile to bring it all back. Apps that weren't in the list
when you saved it keep their settings, and closed apps get theirs when they open. If a device
isn't connected, the panel says so and the usual "When a Device Is Disconnected" choice applies
until it's back.

Under **Manage**, rename, update or delete a profile, choose what it does with the microphone,
or pick an output under **Apply When Connected**. The profile is then applied once the device has
been connected for a second and a half, unless you change an app or the microphone lock in the
meantime. A device that comes back within ten seconds, or after the Mac wakes, doesn't apply it
again, so your later changes stay. Neither does one that was already connected when AudioRouter
started. If you're muted, a profile that applies by itself leaves the microphone as it is and the
panel explains why under **Profiles**. Click the profile to change it.

## Two things to try first

- <!--[-->Spotify on the headphones, Chrome on the speakers<!--](https://audiorouter.raidrdev.com/help/#two-outputs)-->
  (<!--[-->en español<!--](https://audiorouter.raidrdev.com/es/ayuda/#dos-salidas)-->)
- <!--[-->Turn down or mute one app<!--](https://audiorouter.raidrdev.com/help/#one-app-volume)-->
  (<!--[-->en español<!--](https://audiorouter.raidrdev.com/es/ayuda/#volumen-de-una-app)-->)

## Install

1. Download the disk image, drag AudioRouter to Applications and open it.
2. Click the AudioRouter icon in the menu bar and pick an output next to an app that's
   playing, or add one that isn't.
3. macOS asks to let AudioRouter record system audio. Say yes: to play an app's
   sound somewhere else, it has to read it first. It's never saved or sent.

If you said no, turn it on in System Settings → Privacy & Security → Screen &
System Audio Recording → System Audio Recording Only. To uninstall, quit it from
the Settings window and move it to the Trash; the
<!--[-->help page<!--](https://audiorouter.raidrdev.com/help/#uninstall)--> covers the rest.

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
