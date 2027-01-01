# Changelog

Versions follow [Semantic Versioning](https://semver.org). Dates are year-month-day.

## [0.5.0] - Unreleased

### Added

- Redesigned the menu bar as a compact mixer with one row per app, segmented LED meters
  in dB, a native translucent background and Liquid Glass controls on macOS 26 and later.
- Open the dedicated Settings window from the gear in the panel. Choose the theme,
  one of four menu bar icons and the panel size in General.
- Scroll over volume sliders to adjust them. In the app list, scroll horizontally to
  change volume and vertically to browse apps. Scroll over the menu bar icon to adjust
  the default output.
- Click an app or device's volume percentage to edit it in place. The maximum boost for
  an app has increased from 150% to 200%.
- Equalizer for each app, with ten bands from 31 Hz to 16 kHz, six presets and a switch to
  compare with the original sound. While it's off or flat, the sound isn't touched.
- Profiles: save the outputs, volumes, mutes and equalizers of your apps, with the locked
  microphone if there is one, and bring them back with one click.
- Link a profile to an output device to apply it whenever that device connects. Short
  dropouts and waking from sleep don't undo what you've changed since. The Profiles
  section explains what a profile saves.
- Volume and mute for outputs that have none of their own, like most HDMI and DisplayPort
  monitors and many USB DACs. AudioRouter turns down the apps playing on them and remembers
  the volume of each device. At 100% it doesn't touch the sound.
- Optionally, the keyboard's volume keys control those outputs too. It's off by default,
  in Settings → Microphone & Shortcuts, and takes the Accessibility permission. Without it,
  the sliders in the panel work all the same.

### Fixed

- On macOS 26, a routed app that froze for a moment could now and then stay mute for about ten
  seconds. AudioRouter now notices within a couple of seconds, as it already did most times.
- On macOS 26, a routed app that plays silence for a few seconds could stay mute for up to
  half a minute when its sound came back. After silences of up to about 25 seconds,
  AudioRouter now tries to bring it back within about 10.
- On macOS 26, a very short freeze can leave recurring gaps in some or all of a tap's audio
  buffers, causing crackling. AudioRouter detects those patterns and rebuilds the route.
  Isolated brief cuts don't count as recurring gaps.
- Changing the volume of an app that plays on an output it picked itself no longer moves it to the
  default output.

### Changed

- The privacy pages explain how the website uses Cloudflare Web Analytics.

## [0.4.1] - 2026-12-30

### Added

- When a new version is available, the menu bar icon gets a dot and the panel an "Update
  Available" row. Automatic checks no longer open a window for it, unless the update is
  critical.

### Fixed

- The update window no longer opens hidden behind other windows.

## [0.4.0] - 2026-12-30

### Added

- Lock the Mac's input to your preferred microphone from the menu bar. A Mac or USB mic can
  keep Bluetooth playback in stereo during calls that use the system input. Apps that open
  the headset mic directly can still trigger call mode.
- Mute or unmute the microphone from the panel or with a global shortcut you enable in
  settings. Some devices don't support mute.

### Fixed

- On macOS 26, AudioRouter tries to restore sound when a routed app comes back silent after
  a pause.
- If an output fails to stop during a pause, AudioRouter replaces the route so it can play
  again on that device.

## [0.3.0] - 2026-12-24

### Added

- Volume and mute for any app, without choosing a device for it. It follows the system's
  default output wherever it goes.
- Add App: set up an app before it plays. Apps you've set up stay in the list while closed.
- "When a Device Is Disconnected", in the settings menu: play on the system default, on
  another device, or stay silent until it's back.
- Apps return to their device by themselves when it's reconnected. Short dropouts are
  waited out in silence, and an unstable connection doesn't make the sound jump around.
- VoiceOver labels for every control, and volume sliders that work with the arrow keys.
- Try Again, when an app couldn't be routed.

### Fixed

- Saved routes are restored when AudioRouter starts, without opening the panel, and again
  when an app is relaunched, a device comes back or the Mac wakes up.
- Correct pitch and channels on mono, multichannel and multi-stream outputs, including
  Bluetooth headsets during a call.
- Routing to a device with a built-in microphone never plays or opens that microphone.
- A crash risk when listing devices with more than one output stream.
- AudioRouter no longer keeps the Mac awake while a routed app is paused.
- Unplugging a device no longer makes the app jump to full volume on the speakers. A boost
  above 100% isn't carried over either, and the panel says so.
- Changing the volume keeps the left/right balance.
- Boosting above 100% no longer clips.
- CPU use with the panel closed no longer grows each time you open it, nor memory day by day.
- Apps no longer sound much quieter than they should when the Mac's default output has more
  than two channels, like an HDMI receiver.
- If a device stops working, a muted app stays muted and a turned down app stays turned down,
  instead of playing at full volume on the default output. If macOS fails to silence it at
  first, AudioRouter keeps trying.
- On macOS 26, an app no longer stays silent after it freezes for a moment. AudioRouter notices
  and brings the sound back in a second or two, or in up to half a minute after a long freeze.
  Meanwhile the panel says that it's waiting for sound.
- Short sounds are no longer mistaken for a device that doesn't respond.
- Unmuting an app after dragging its volume to zero goes back to the volume it had.

### Changed

- A shorter panel: updates, help and quitting are now in the settings menu, at the top.
- App volume sliders mark where 100% is.
- Each app's volume and mute are remembered.
- The panel explains the audio recording permission before macOS asks for it, and says when
  it's missing. Without it, apps are left playing normally instead of going silent.
- Choosing System Default keeps the app's volume.
- Clicking anywhere on an output's name makes it the default one.
- Outputs whose volume can't be set from the Mac no longer show a fake 100% slider.
- Updated Sparkle to 2.11.1, which includes security fixes for the updater.

## [0.2.1] - 2026-08-02

### Added

- Launch at Login, in the settings menu.

## [0.2.0] - 2026-08-02

### Added

- Volume and mute for every output device, not just the active one.

### Changed

- New panel design.

## [0.1.1] - 2026-08-02

First version with its source published.

- Send each app's audio to a different output device, with its own volume and level meter.
- Change the default output and the sound effects volume from the same panel.
- Automatic updates, signed and notarized.
