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

- **Project format** (click the format label, e.g. `1080p30`, in the bottom bar): 720, 1080, 4K UHD, vertical 1080×1920, square; progressive or interlaced; 23.976 / 24 / 25 / 29.97 / 30 / 50 / 59.94 / 60 fps (interlaced up to 30 frames = 60 fields). Interlaced output weaves two fields per frame (top field first, rendered half a frame apart). 720i is not a broadcast standard but is allowed. The format is saved in the project and is locked while recording or streaming.
- **Render engine**: one clock at the project rate renders Program and Preview (half size) through a single Metal `CIContext` into IOSurface pixel buffers. Views, the external output, the recorder and the streamer all read the same buffer.
- **Add Input** (bottom bar): a window with categories on the left (Video, Image, Camera, Audio Input, Screen Capture, Title / Graphics with preset previews, Colour) and the choices on the right; name the input before adding. Several video or image files at once make several inputs.
- **Inputs**: camera, microphone/audio interface, video file (loop on/off, audio routed into the mixer), image, color, title, screen capture (any display; asks for Screen Recording permission on first use).
- **Input Settings** (double-click a tile, or gear → Input Settings…), like vMix:
  - *Position*: X / Y (% of the frame), Z (zoom), rotation, alpha, crop.
  - *Layers*: up to 10 other inputs drawn over this one, each with its own X/Y/Z, rotation, alpha and crop; presets Full, PiP, halves, quad. Layers can nest up to 4 deep (an input with layers can be a layer); cycles are ignored.
  - *Colour*: brightness, contrast, saturation, hue. *Chroma Key*: key colour, tolerance, softness, spill removal.
  - *Audio*: gain, pan, 3-band EQ, compressor, audio-follows-video (muted unless on air).
- **Switching**: Preview → Program with Cut / Fade / Wipe / Slide / Zoom, a manual T-bar, 4 overlay channels (fade in/out), Fade to Black, Snapshot (PNG of Program to ~/Pictures). Shortcuts: ⌘↩ Cut, ⇧⌘↩ Fade, ⌘B FTB, ⌘1–4 overlay the Preview input.
- **Titles / graphics**: text, box and ticker elements. Presets: Lower Third, News Ticker, Scoreboard. Templates export and import as JSON. A title is re-rendered only when its text changes; a ticker only moves its cached strip.
- **Live data**: Data Sources poll CSV, JSON or Excel `.xlsx` from a file or URL (Google Sheets: *Publish to web → CSV*). For Excel the first sheet is used; add `#SheetName` to the path for another one (`scores.xlsx#Results`). The first row is the header. Excel dates arrive as serial numbers, so format them as text in Excel. Put tokens in title text:
  `{{Sheet.Score}}` is the current row, `{{Sheet.Score[2]}}` is row 2, `{{Sheet.Headline[*]}}` is all rows (for tickers).
  Clock tokens: `{{Time}}`, `{{Time:HH:mm:ss}}`, `{{Date:dd/MM/yyyy}}`, `{{CountdownTo:20:00}}`.
- **Audio mixer**: per-input strips with fader, meter, On/Off (mute), **S** (solo), **M** (send to Master) and **EQ** (gain, pan, 3-band EQ, compressor, audio-follows-video). Master feeds recording and streaming. The headphone button monitors Master on this Mac; while any strip is soloed the monitor plays only the soloed strips (Master is unchanged). Pick the monitor output device (e.g. headphones on an audio interface) in the mixer header.
- **Projects** (File menu, like vMix presets): New ⌘N, Open ⌘O, Open Last ⇧⌘O, Save ⌘S, Save As ⇧⌘S. A `.olmproj` is plain JSON: format, inputs (file paths, device ids, title designs, fader/mute, input settings and layers), data sources (with current row), Program/Preview, overlays, transition duration, master volume. Missing media is looked up next to the project file, so copying the folder to another Mac works; anything still missing is listed and the rest loads.
- **Output**: Record to .mov; the gear next to Record sets codec (H.264, HEVC, ProRes 422, ProRes 422 HQ), resolution (project or scaled, keeping the project aspect), frame rate (project or lower; frames are dropped), video bitrate (automatic or fixed Mbps, with a 1.5× peak cap), AAC bitrate and folder (default ~/Movies); Stream (RTMP via HaishinKit), External fullscreen on any display.

## Web API (vMix-style), port 8088

```
http://127.0.0.1:8088/api/?Function=SetText&Input=3&SelectedName=Headline.Text&Value=Hello
http://127.0.0.1:8088/api/?Function=Fade&Input=2&Duration=500
http://127.0.0.1:8088/api/?Function=OverlayInput1In&Input=Lower%20Third
http://127.0.0.1:8088/api/            (state XML)
```

Functions: Cut, Fade, Wipe, Slide, Zoom, SetFader (T-bar 0–255), CutDirect/ActiveInput, PreviewInput, FadeToBlack, OverlayInputN / OverlayInputNIn / OverlayInputNOut, OverlayInputAllOff, SetText, SetVolume, SetMasterVolume, Audio/AudioOn/AudioOff, Play/Pause/PlayPause/Restart, DataSourceNextRow/PreviousRow/SelectRow (Value=SourceName[,row]), Start/StopRecording, Start/StopStreaming, Snapshot (optional path in Value), Solo/SoloOn/SoloOff, AudioBus/AudioBusOn/AudioBusOff (Value=M),
SetPanX / SetPanY / SetZoom / SetRotation / SetAlpha (0–255), SetMultiViewOverlay (Value=layer,input), MultiViewOverlayOn/Off (Value=layer), SetGain (dB), SetBalance (−1…1), AudioAutoOn/Off. `Input` accepts a number, a name or a key.

The API listens on localhost only. Tick **API LAN** in the bottom bar to accept control from other machines, such as Companion or a phone. In LAN mode there is no password.
