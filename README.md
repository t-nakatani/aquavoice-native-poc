# AquaVoice Native PoC

macOS native menu bar PoC for low-latency Japanese dictation.

## Current scope

- SwiftUI `MenuBarExtra` menu bar app
- `AVAudioEngine` microphone capture
- Native resampling to mono 16 kHz PCM16
- Deepgram Nova-3 WebSocket streaming
- Interim transcript display
- First-text and first-final latency display
- `Fn` or `⌥W` hold-to-dictate hotkey
- Bottom-center HUD: compact idle pill, expanded blue recording/input state
- Temporary diagnostic WAV capture and Deepgram file-API replay comparison
- Raw Deepgram realtime response JSONL logging for dropped-word investigation
- Accessibility paste into the active application
- Deepgram API key stored in macOS Keychain and a local 0600 PoC credential file

## Build and run

```sh
cd aquavoice-native-poc
swift build
swift run
```

On first launch, paste the Deepgram key into the menu bar window and save it. The value is stored in Keychain under the service `com.lud.aquavoice-native-poc` and mirrored to `~/Library/Application Support/AquaVoiceNativePoC/deepgram-api-key` with owner-only permissions. The local copy avoids repeated Keychain prompts caused by rebuilding the unsigned SwiftPM executable; it is not written to the project or printed. A signed app bundle should use Keychain-only storage for production.

Grant these macOS permissions when prompted:

- Microphone: audio capture
- Accessibility: `⌥W` global hotkey and paste into the active app

Hold `Fn` (or `⌥W`), speak, and release it. Partial text appears in the menu bar window, then the final text is pasted into the active application. The physical Fn/globe key is handled through macOS `flagsChanged` events rather than ordinary key-down events.

The bottom-center HUD stays as a small dark pill while idle. After the Deepgram WebSocket is connected and microphone capture begins, it expands to show a blue activity indicator and animated waveform. This makes the expanded state a confirmation that audio input has actually started, rather than only showing that the hotkey was pressed.

After hotkey release, the active HUD remains visible for 600 ms while the final streaming result is arriving, then collapses. Audio capture and finalization are not delayed by this visual grace period.

For the current investigation, each dictation is also saved as a 16 kHz mono PCM16 WAV under `~/Library/Application Support/AquaVoiceNativePoC/diagnostics/`. After stopping, that same WAV is sent to Deepgram's file endpoint and shown separately as `同じ録音の再送結果`. The pasted text is still the real-time WebSocket result. Comparing the two reveals whether a missing word is already absent from the captured audio path or is introduced by real-time streaming.

The same directory receives a `realtime-*.jsonl` log containing every incoming Deepgram result, including `is_final`, `speech_final`, transcript text, and timing metadata, plus outgoing audio frame sizes. This is diagnostic-only logging and does not include the API key.

## Latency notes

This PoC intentionally avoids ffmpeg in the capture path. Audio is captured with `AVAudioEngine` and converted in-process. Microphone capture starts immediately on the hotkey, in parallel with the Deepgram WebSocket handshake. PCM frames are buffered briefly until the connection is ready, then sent in order. Some macOS input devices deliver larger tap callbacks than requested, so the converted PCM is explicitly split into 20 ms (640-byte) WebSocket frames before buffering/sending. The diagnostic WAV is written before this split and retains the complete audio stream.

This is a personal PoC. A distributable application should use a short-lived token or a small relay instead of embedding a reusable provider API key in the client.

## Experiment and decision records

The investigation history is preserved in:

- [`docs/EXPERIMENTS.md`](docs/EXPERIMENTS.md): observations, test cases, and changes in measured behavior
- [`docs/DECISIONS.md`](docs/DECISIONS.md): architecture and implementation decisions with their trade-offs
- [`SECURITY.md`](SECURITY.md): secret handling, diagnostic data, and public-repository precautions

The repository contains source code and documentation only. Local API credentials, recordings, realtime logs, and transcripts are intentionally excluded.

## Limitations

- This is an unsigned Swift Package executable, not a distributable signed application.
- macOS Microphone and Accessibility permissions are required.
- The current client talks directly to Deepgram for PoC testing; production use should use short-lived credentials or a relay.
- Diagnostic recording and file replay are investigation features and should be disabled or redesigned before wider distribution.
