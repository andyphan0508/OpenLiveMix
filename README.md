# OpenLiveMix

Live video mixer for macOS (Swift, SwiftUI, Metal/Core Image, AVFoundation), modelled on how vMix works.

## Build & run

```bash
./build-app.sh && open build/OpenLiveMix.app
```

Always open the `.app` bundle, so macOS can ask for camera and microphone access. If a camera shows black after a rebuild (the ad-hoc signature changed), reset its permission: `tccutil reset Camera com.openlivemix.app` (and `Microphone`). Quit the app before you rebuild.

Self-test (headless, writes PNG snapshots of Program):

```bash
swift build && .build/debug/OpenLiveMix --selftest /tmp
```

## How it works

- **Render engine**: one 30 fps clock renders Program (1920×1080) and Preview (960×540) through a single Metal `CIContext` into IOSurface pixel buffers. Views, the external output, the recorder and the streamer all read the same buffer.
- **Inputs**: camera, microphone/audio interface, video file (looping, audio routed into the mixer), image, color, title.
- **Switching**: Preview → Program with Cut / Fade / Wipe / Slide, 4 overlay channels (fade in/out), Fade to Black. Shortcuts: ⌘↩ Cut, ⇧⌘↩ Fade, ⌘B FTB, ⌘1–4 overlay the Preview input.
- **Titles / graphics**: text, box and ticker elements. Presets: Lower Third, News Ticker, Scoreboard. Templates export and import as JSON. A title is re-rendered only when its text changes; a ticker only moves its cached strip.
- **Live data**: Data Sources poll CSV/JSON from a file or URL (Google Sheets: *Publish to web → CSV*). Put tokens in title text:
  `{{Sheet.Score}}` is the current row, `{{Sheet.Score[2]}}` is row 2, `{{Sheet.Headline[*]}}` is all rows (for tickers).
- **Audio mixer**: per-input strips (volume, mute, meter) → master → record/stream; headphone toggle to monitor locally.
- **Projects** (File menu, like vMix presets): New ⌘N, Open ⌘O, Open Last ⇧⌘O, Save ⌘S, Save As ⇧⌘S. A `.olmproj` is plain JSON: inputs (file paths, device ids, title designs, fader/mute), data sources (with current row), Program/Preview, overlays, transition duration, master volume. Missing media is looked up next to the project file, so copying the folder to another Mac works; anything still missing is listed and the rest loads.
- **Output**: Record (H.264 + AAC .mov in ~/Movies), Stream (RTMP via HaishinKit), External fullscreen on any display.

## Web API (vMix-style), port 8088

```
http://127.0.0.1:8088/api/?Function=SetText&Input=3&SelectedName=Headline.Text&Value=Hello
http://127.0.0.1:8088/api/?Function=Fade&Input=2&Duration=500
http://127.0.0.1:8088/api/?Function=OverlayInput1In&Input=Lower%20Third
http://127.0.0.1:8088/api/            (state XML)
```

Functions: Cut, Fade, Wipe, Slide, CutDirect/ActiveInput, PreviewInput, FadeToBlack, OverlayInputN / OverlayInputNIn / OverlayInputNOut, OverlayInputAllOff, SetText, SetVolume, SetMasterVolume, Audio/AudioOn/AudioOff, Play/Pause/PlayPause/Restart, DataSourceNextRow/PreviousRow/SelectRow (Value=SourceName[,row]), Start/StopRecording, Start/StopStreaming. `Input` accepts a number, a name or a key.

The API listens on localhost only. Tick **API LAN** in the bottom bar to accept control from other machines, such as Companion or a phone. In LAN mode there is no password.
