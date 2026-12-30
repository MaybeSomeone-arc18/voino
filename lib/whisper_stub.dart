/// Non-web platforms: the browser engines are not available (Android uses the
/// device recognizer).
class WhisperEngine {
  static bool get supported => false;

  static bool get tinyAsr => false;

  static void setLanguage(String choice) {}

  static Future<void> start({
    required void Function(String text) onText,
    required void Function(int percent) onProgress,
    required void Function(String message) onError,
    void Function(String partial)? onPartial,
    void Function(String surgeriesJson)? onRecover,
    void Function(String status)? onStatus,
  }) async =>
      throw UnsupportedError('The browser speech engines are only available on web.');

  static void useCloud(bool on) {}

  static Future<void> stop() async {}
}
