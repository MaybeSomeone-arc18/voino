# On-device speech: TinyASR replaces Whisper tiny

The "On-device" engine now runs **TinyASR** (Telegram, Apache-2.0, re-licensed
2026-12-29) in WebAssembly instead of Whisper tiny. Whisper tiny stays in the
build as the fallback, and the Gemini route is untouched.

| | English | Hindi |
| --- | --- | --- |
| pack | `en-ru-uk.tzf` (33.4 MB gz) | `hi-mr-ur.tzf` (31.8 MB gz) |
| output | English | Devanagari, English words kept in Latin script |
| extra | `silero_vad.onnx` 1.9 MB (both), `tinylid.bin` 3.9 MB (only for auto) |

Downloads are one-time, user-visible (a progress line in the mic note), and kept
in the Cache API. Nothing downloads on page load.

## Where it plugs in

`web/tinyasr.js` exposes `window.voinoTinyAsr` with the same shape as
`window.voinoWhisper`, and `lib/whisper_web.dart` picks the engine:

- `useCloud(true)` (the Gemini engine) always goes to `whisper.js`, unchanged.
- otherwise TinyASR starts first; if it throws (no WebAssembly, no
  DecompressionStream, a failed model fetch) the same call falls through to
  `whisper.js`, so the mic never ends up dead.
- the microphone pipeline never touches Dart: it lives in JS (AudioWorklet at
  16 kHz) for both engines, so no Dart-side rewrite was needed.

## Language selection (one language per session)

TinyASR recognizes in exactly one language per session, so a meeting needs a
choice before the first word is committed. What this does:

1. The Settings listening language is the manual switch: `en_IN` pins English,
   `hi_IN` pins Hindi, and both skip detection (no tinylid download, text starts
   immediately).
2. `auto` (the default) runs `tinylid` on the first stretch of speech, at 1 s,
   2 s and 5 s of speech with decreasing confidence bars (0.85 / 0.75 / 0.6,
   the same calibration as TinyASR's own demo). The first confident answer
   creates the session and the audio heard so far is replayed into it.
3. Text is held until that verdict, so a replay can never duplicate or rewrite
   what the user already sees. If the user stops before a verdict, the likeliest
   language is used and the audio is transcribed, not dropped.
4. Once a session is running the language does not change. A meeting that starts
   in English and turns Hindi keeps the English pack until the next session
   (stop, then start again). Mid-meeting switching would mean either rewriting
   committed text or a visible restart, and both are worse in a live meeting.

Trade-off accepted: with `auto` the first ~1 to 5 s of text appears a couple of
seconds late, and a mid-meeting language change is a manual stop and start. In
exchange nothing the user has already read is ever replaced.

## Models

Default sources (override with `window.VOINO_TINYASR = {wasmBase, modelBase}`):

- wasm: `cdn.jsdelivr.net/gh/dkaraush/tinyasr@main/web/`
- packs: `huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/`

To self-host, copy `tinyasr*.wasm` and the `.gz` packs next to the app and point
`wasmBase` / `modelBase` at them.

## Measured (this repo's bench, FLEURS dev clips, read speech)

English, 5 clips, 47.8 s: 6.2% WER against 31.0% for Whisper tiny (the engine
shipped today). Hindi, 5 clips, 48.2 s: 13.5% WER against 660.7% for Whisper
tiny, which loops and romanizes on Hindi.

Full-context decode ran 10x to 30x faster than real time on a single CPU core.
Streaming with live partials is heavier than real time on that same core; on a
phone the gap is smaller but it is the part to check on a real device.
