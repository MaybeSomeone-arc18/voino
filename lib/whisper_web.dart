import 'dart:js_interop';

// Two on-device engines live behind this class:
//  * TinyASR (web/tinyasr.js, Apache-2.0) - English from the en-ru-uk pack and
//    Hindi from the hi-mr-ur pack (Devanagari), both in WebAssembly. Preferred.
//  * Whisper tiny (web/whisper.js) - the fallback, and the route the Gemini
//    cloud engine uses (setCloud(true)). Hindi there is romanized.
// The microphone pipeline lives in JavaScript for both, so Dart only chooses
// the engine and receives text.
@JS('voinoWhisper')
external JSObject? get _ns;

@JS('voinoWhisper.supported')
external bool get _supported;

@JS('voinoWhisper.start')
external JSPromise<JSAny?> _start(JSFunction onText, JSFunction onProgress, JSFunction onError, JSFunction onPartial, JSFunction onStats, JSFunction onRecover);

@JS('voinoWhisper.setCloud')
external void _setCloud(bool on);

@JS('voinoWhisper.stop')
external JSPromise<JSAny?> _stop();

@JS('voinoTinyAsr')
external JSObject? get _tinyNs;

@JS('voinoTinyAsr.supported')
external bool get _tinySupported;

@JS('voinoTinyAsr.setLanguage')
external void _tinySetLanguage(JSString choice);

@JS('voinoTinyAsr.start')
external JSPromise<JSAny?> _tinyStart(JSFunction onText, JSFunction onProgress, JSFunction onError, JSFunction onPartial, JSFunction onStats, JSFunction onRecover, JSFunction onStatus);

@JS('voinoTinyAsr.stop')
external JSPromise<JSAny?> _tinyStop();

/// Web speech: TinyASR on-device by default, Whisper tiny as the fallback, and
/// the Gemini cloud route when [useCloud] is on.
class WhisperEngine {
  static bool _cloud = false;
  static bool _tinyActive = false;
  static String _language = 'auto'; // 'auto' | 'hi_IN' | 'en_IN'

  /// True when the browser can run the TinyASR engine at all (WebAssembly,
  /// AudioWorklet, DecompressionStream, Cache API).
  static bool get tinyAsr => _tinyNs != null && _tinySupported;

  static bool get supported => tinyAsr || (_ns != null && _supported);

  /// The listening-language setting, applied to the next on-device session:
  /// 'auto' lets the engine pick English or Hindi from the first seconds of
  /// speech; 'hi_IN'/'en_IN' pin it.
  static void setLanguage(String choice) {
    _language = choice;
    if (tinyAsr) _tinySetLanguage(choice.toJS);
  }

  static void useCloud(bool on) {
    _cloud = on;
    if (_ns != null) _setCloud(on);
  }

  static Future<void> start({
    required void Function(String text) onText,
    required void Function(int percent) onProgress,
    required void Function(String message) onError,
    void Function(String partial)? onPartial,
    void Function(String surgeriesJson)? onRecover,
    void Function(String status)? onStatus,
  }) async {
    final text = ((JSString t) => onText(t.toDart)).toJS;
    final progress = ((JSNumber p) => onProgress(p.toDartInt)).toJS;
    final error = ((JSString m) => onError(m.toDart)).toJS;
    final partial = ((JSString t) => onPartial?.call(t.toDart)).toJS;
    final stats = ((JSNumber ms, JSNumber secs, JSBoolean isFinal) {}).toJS;
    final recover = ((JSString j) => onRecover?.call(j.toDart)).toJS;
    final status = ((JSString s) => onStatus?.call(s.toDart)).toJS;

    if (!_cloud && tinyAsr) {
      try {
        _tinySetLanguage(_language.toJS);
        await _tinyStart(text, progress, error, partial, stats, recover, status).toDart;
        _tinyActive = true;
        return;
      } catch (_) {
        // The model could not load (offline first run, no wasm memory, a broken
        // pack): fall through to Whisper tiny rather than leaving the mic dead.
        _tinyActive = false;
      }
    }
    await _start(text, progress, error, partial, stats, recover).toDart;
  }

  static Future<void> stop() async {
    if (_tinyActive) {
      _tinyActive = false;
      await _tinyStop().toDart;
    }
    await _stop().toDart;
  }
}
