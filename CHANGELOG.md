# Changelog

Versions follow [Semantic Versioning](https://semver.org). Dates are year-month-day.

## [0.3.0] - Unreleased

### Fixed

- Saved routes are restored when AudioRouter starts, without opening the panel, and again
  when an app is relaunched, a device comes back or the Mac wakes up.
- Correct pitch and channels on mono, multichannel and multi-stream outputs, including
  Bluetooth headsets during a call.
- Routing to a device with a built-in microphone never plays or opens that microphone.
- A crash risk when listing devices with more than one output stream.
- AudioRouter no longer keeps the Mac awake while a routed app is paused.
- Unplugging a device no longer makes the app jump to full volume on the speakers.
- Changing the volume keeps the left/right balance.
- Boosting above 100% no longer clips.
- CPU use with the panel closed no longer grows each time you open it, nor memory day by day.
- Apps no longer sound much quieter than they should when the Mac's default output has more
  than two channels, like an HDMI receiver.
- If a device stops working, a muted app stays muted and a turned down app stays turned down,
  instead of playing at full volume on the default output.
- Short sounds are no longer mistaken for a device that doesn't respond.
- Unmuting an app after dragging its volume to zero goes back to the volume it had.

### Changed

- Each app's volume and mute are remembered.
- The panel explains the audio recording permission before macOS asks for it, and says when
  it's missing. Without it, apps are left playing normally instead of going silent.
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
