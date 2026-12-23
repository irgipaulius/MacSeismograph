<p align="center"><img src="Resources/AppIcon-1024.png" width="160" alt="MacSeismograph icon"></p>

# MacSeismograph

A lightweight native macOS app that reads the built-in Apple Silicon MacBook accelerometer (~805 Hz via IOKit HID) and turns your laptop into a live seismograph.

It displays real-time raw and noise-cancelled vibration waveforms, a scrolling spectrogram, frequency band energy bars, live display-rate FPS in the status bar, an experimental lid-scratch/rub detector, three real-time noise-cancellation layers, and an 8-second labeled CSV recorder.

## Important Hardware Note (Fanless vs. Fan-Cooled MacBooks)

MacSeismograph has **never been tested on a MacBook with a fan**. It has only been tested on a fanless MacBook (MacBook Air). On MacBook Pro models with active cooling, internal fan vibration may show up in the seismograph readings and affect scratch detection accuracy.

## Requirements

- **Apple Silicon MacBook** with the built-in Apple SPU accelerometer
- **macOS 14.2 or later** (needed for CoreAudio Process Tap used in Layer 1 speaker cancellation)
- **Xcode Command Line Tools** (`xcode-select --install`) — full Xcode is not required

## Build & Run

```bash
git clone https://github.com/irgipaulius/MacSeismograph.git
cd MacSeismograph
./build.sh
open MacSeismograph.app
```

`build.sh` compiles the Swift sources directly with `swiftc` and ad-hoc signs `MacSeismograph.app`.

## Permissions

- **System Audio Recording** (optional): Requested only when you turn on **Layer 1 (Speaker Reference Cancellation)** so the app can capture system audio output via CoreAudio Process Tap and subtract speaker vibrations from the accelerometer signal. The live seismograph, CSV recorder, and Layers 2–3 work without granting this permission.

## How It Works

### Live Seismograph
- Reads 3-axis acceleration from `AppleSPUHIDDevice` at ~805 Hz on a dedicated background `CFRunLoop` thread (non-exclusive HID open).
- Removes gravity and plots raw vs. cleaned linear acceleration magnitude, a scrolling FFT spectrogram, and frequency-band energy bars synced to your display's refresh rate (`CADisplayLink`), with live FPS shown in the status bar.

### Three Noise-Cancellation Layers
1. **Layer 1 — Speaker Reference Cancellation**: Captures global system audio with a CoreAudio Process Tap, applies a 4th-order 320 Hz Butterworth anti-alias filter, downsamples to ~805 Hz, and runs a 128-tap NLMS adaptive filter to subtract speaker-induced chassis vibration.
2. **Layer 2 — Own-Haptics Cancellation**: Feeds a known synthesized Force Touch trackpad test waveform into a second 128-tap NLMS adaptive filter to cancel self-generated haptic vibration.
3. **Layer 3 — Background Noise Reduction**: Records a 5-second still baseline and applies an STFT Wiener filter to lower steady ambient vibration floor.

### Experimental Scratch / Rub Detector & CSV Recorder
- Tracks 30–300 Hz band energy, crest factor, 2–6 Hz amplitude modulation, and duty cycle to separate fingernail scratching or fingertip rubbing on the lid from idle noise, typing, taps, and desk bumps.
- Includes one-click (or keys `1`–`7`) 8-second labeled CSV recording saved to `~/Documents/MacSeismograph/recordings/`.

## Beta / Accuracy Note

The scratch/rub detector is experimental. In testing on a fanless MacBook, it catches roughly **92%** of lid scratches while producing about **12%** false triggers during idle noise.

## Credits

- **spank** (`taigrr/spank`, MIT License): for documenting the Apple Silicon SPU IOKit HID accelerometer discovery and report format.
- **nospeaker** (MIT License): for the Force Touch trackpad actuator tone-synthesis technique used in the Layer 2 test haptic signal.

See [NOTICE](NOTICE) and [LICENSE](LICENSE) for full details.

## License

MIT License — Copyright (c) 2026 Paulius Jacinkevicius. See [LICENSE](LICENSE).
