import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:file_saver/file_saver.dart';
import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'device_speech.dart';
import 'board.dart';
import 'board_controller.dart';
import 'board_view.dart';
import 'gemini.dart';
import 'settings.dart';
import 'whisper_stub.dart' if (dart.library.js_interop) 'whisper_web.dart';
import 'engine_switch.dart';
import 'logic.dart';
import 'app_theme.dart';
import 'glass.dart';
import 'ask_notes.dart';
import 'minimal_notes.dart';
import 'listening_session.dart';
import 'auto_notes.dart';
import 'draft_history.dart';
import 'local_draft.dart';
import 'pro_access.dart';
import 'revenuecat_backend.dart';
import 'live_transcript.dart';
import 'stats.dart';

void main() => runApp(const VoinoApp());

/// Whether a non-manual generate (e.g. on stop) is redundant. Live LOCAL
/// notes use the same transcript and must NOT suppress the final AI pass:
/// skipping requires the AI-or-consent question to be settled for this
/// exact transcript.
bool shouldSkipAutoGenerate({
  required bool boardEdited,
  required String src,
  required String lastSource,
  required String aiSettledSource,
}) {
  if (boardEdited) return true;
  return src == lastSource && aiSettledSource == src;
}

/// Confirm text for Clear. When archiving the current note would push the
/// oldest saved note out of a full Recent notes list, say so up front.
String clearConfirmText({required bool willEvict, String? oldestTitle}) {
  const base =
      'Clear everything: transcript, notes, board and drawings? The current note moves to Recent notes on this device.';
  if (willEvict && oldestTitle != null) {
    return "$base Recent notes is full, so the oldest one, '$oldestTitle', will be removed to make room.";
  }
  return base;
}

class VoinoApp extends StatelessWidget {
  const VoinoApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Voino',
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(),
    home: const Home(),
  );
}

/// Plain-language note for the common microphone failures, so a first-time
/// visitor is not left staring at a raw error code.
String notesActionLabel({required bool busy, required bool hasNotes, required bool stale}) {
  if (busy) return 'Working...';
  if (!hasNotes) return 'Make board';
  return stale ? 'Update notes' : 'Notes up to date';
}

String friendlyMicNote(String raw) {
  final e = raw.toLowerCase();
  if (e.contains('not-allowed') ||
      e.contains('not_allowed') ||
      e.contains('notallowed') ||
      e.contains('denied') ||
      e.contains('blocked')) {
    return 'Microphone is blocked. Allow it for this site (lock icon in the browser address bar), then tap the mic again. Typing also works.';
  }
  if (e.contains('audio-capture') ||
      e.contains('audio_capture') ||
      e.contains('microphone_unavailable') ||
      e.contains('no microphone') ||
      e.contains('notfound')) {
    return 'No microphone answered. Check that a mic is connected and allowed for this site, then tap again. Typing also works.';
  }
  return raw;
}

const idleStatus =
    'Stop listening or tap Make editable board to create your cards.';

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  final draft = LocalDraft();
  bool draftTouched = false, restoringDraft = false;
  // Set while a capture is open; persisted inside the draft so a crash or
  // kill mid-capture is detectable on the next launch.
  bool draftInterrupted = false, _captureActive = false;
  late final ProAccess pro;
  final stats = Stats();
  bool _sessionCounted = false;
  bool _autoRoutedToGemini = false;
  final _autoNotes = AutoNotes();
  final history = DraftHistory();
  late final ListeningSession deviceSession;
  final title = TextEditingController(), transcript = TextEditingController();
  final speech = SpeechToText();
  bool speechReady = false, listening = false, busy = false;
  late final DeviceSpeech deviceSpeech = DeviceSpeech(speech);
  Settings settings = Settings();
  // device | whisper | gemini. Cloud speech (the browser's own service) is the
  // default on web: it starts instantly, with no model download and no Gemini
  // free-tier quota spent. On-device Whisper and Gemini stay one tap away.
  String engine = 'device';
  bool get _webAsr => engine == 'whisper' || engine == 'gemini';
  int engineSwitches = 0; // bumps the mic animation on each switch
  bool _fellBackToLocal = false;
  String whisperPartial = ''; // live, not yet committed Whisper text
  String micNote = '';
  String view = 'listen'; // listen | notes | board
  String summary = '', noteSource = '';
  String before = '', lastSource = '', status = idleStatus;
  String _aiSettledSource = '';
  // Session-scoped decline latches: saying Cancel to a consent prompt settles it until the
  // note is cleared, so a segment that finalizes after the decline cannot re-open the prompt.
  // A decline is never permission, so unlike consented/proxyConsented these are not persisted.
  bool _aiDeclinedKeys = false, _aiDeclinedProxy = false;
  // Gap-recovery identity guard: a stop-time rewrite may touch the transcript
  // only while the same capture is current and no user edit, Clear, or draft
  // load has changed it since that capture began (see recoveryAllowed).
  int captureSession = 0;
  int transcriptUserRev = 0;
  int revAtCaptureStart = 0;
  final board = BoardController();
  List<CardModel> get cards => board.cards;
  List<Link> get links => board.links;
  List<ShapeModel> get shapes => board.shapes;
  bool get boardEdited => board.edited;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    title.addListener(_draftChanged);
    transcript.addListener(_draftChanged);
    board.addListener(_draftChanged);
    draft.addListener(_draftStatus);
    _restoreDraft();
    stats.appOpened(); // anonymous +1 increments only; no content leaves
    pro = ProAccess(
      android: !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
      backend: RevenueCatBackend(),
    );
    pro.addListener(_proChanged);
    pro.init();
    deviceSession = ListeningSession(
      startEngine: (onWords) async {
        before = transcript.text.trim();
        await speech.listen(
          onResult: (r) => onWords(r.recognizedWords),
          listenOptions: SpeechListenOptions(
            partialResults: true,
            cancelOnError: true,
            listenMode: ListenMode.dictation,
            localeId: deviceSpeech.localeIdFor(settings.speechLang) ??
                (kIsWeb
                    ? defaultCloudLocale(deviceSpeech.availableLocales)
                    : null),
          ),
        );
      },
      stopEngine: () async {
        await speech.stop();
      },
      onWords: (words, newSession) {
        if (mounted && words.trim().isNotEmpty) {
          setState(() => transcript.text = stitchSpeech(before, words));
          _maybeRouteToGemini(words);
          _maybeAutoNotes();
        }
      },
    );
    deviceSession.addListener(_deviceChanged);
    Settings.load(proxyDefault: kIsWeb && defaultProxyUrl() != null).then((v) {
      if (mounted) setState(() => settings = v);
    });
    deviceSpeech
        .initialize(
          onStatus: deviceSession.status,
          onError: (e) {
            deviceSession.error(e.errorMsg);
            if (!deviceSession.requested && mounted)
              _msg(deviceSession.message);
          },
        )
        .then((ok) {
          if (mounted)
            setState(() {
              speechReady = ok;
              if (!ok && WhisperEngine.supported && engine == 'device')
                engine = 'whisper'; // no device recognizer: use Whisper
            });
        });
  }

  void _draftStatus() {
    if (mounted) setState(() {});
  }

  Map<String, dynamic> _draftData() => {
    ...board.toJson(),
    'title': title.text,
    'transcript': transcript.text,
    'summary': summary,
    'source': noteSource,
    'lastSource': lastSource,
    'captureActive': _captureActive,
  };

  void _draftChanged() {
    if (restoringDraft) return;
    draftTouched = true;
    draft.changed(_draftData());
  }

  // Tracks capture open/closed inside the persisted draft. Flushed
  // immediately (not debounced): the flag must reach storage before the
  // renderer can die, or an interrupted session would look like a clean one.
  void _setCaptureActive(bool v) {
    if (v == _captureActive) return;
    _captureActive = v;
    if (v && draftInterrupted) draftInterrupted = false; // new capture supersedes
    if (draft.ready && !restoringDraft) {
      draft.changed(_draftData());
      draft.flush();
    }
    if (mounted) setState(() {});
  }

  Future<void> _restoreDraft() async {
    await history.load();
    final value = await draft.load();
    if (!mounted) return;
    if (draftTouched) {
      _draftChanged();
      return;
    }
    if (value == null) return;
    final parsed = parseBoardJson(jsonEncode(value));
    if (parsed == null) return;
    restoringDraft = true;
    transcriptUserRev++;
    title.text = parsed.title;
    transcript.text = parsed.transcript;
    board.replace(parsed.board);
    setState(() {
      summary = value['summary'] is String ? value['summary'] : '';
      noteSource = value['source'] is String ? value['source'] : '';
      lastSource = value['lastSource'] is String ? value['lastSource'] : '';
      view = 'notes';
    });
    restoringDraft = false;
    if (value['captureActive'] == true) {
      // The previous session ended with a capture still open: crash, kill
      // or power loss. Warn once, then clear the flag in storage.
      _captureActive = false;
      draftInterrupted = true;
      draft.changed(_draftData());
      await draft.flush();
    }
  }

  /// The browser's English speech service mangles Hindi. When real
  /// Devanagari comes back, move the session to the Gemini route, which the
  /// Hinglish benchmark work showed is the strongest free option. Runs once
  /// per session; a manual engine switch resets it.
  void _maybeRouteToGemini(String words) {
    if (_autoRoutedToGemini ||
        !kIsWeb ||
        !WhisperEngine.supported ||
        engine != 'device' ||
        !deviceSession.requested ||
        !hasDevanagari(words)) {
      return;
    }
    _autoRoutedToGemini = true;
    Future(() async {
      if (!mounted || engine != 'device') return;
      await deviceSession.stop();
      if (!mounted) return;
      setState(() {
        engine = 'gemini';
        engineSwitches++;
        micNote = 'Hindi detected: switched to Gemini, it hears Hinglish best.';
      });
      await toggleWhisper();
    });
  }

  void _deviceChanged() {
    if (mounted && engine == 'device') {
      if (deviceSession.active && !_sessionCounted) {
        _sessionCounted = true;
        stats.sessionStarted();
      }
      if (!deviceSession.requested) _sessionCounted = false;
      setState(() {
        listening = deviceSession.requested;
        micNote = deviceSession.message;
      });
      _setCaptureActive(deviceSession.requested);
      // Cloud speech is unreachable: switch to on-device Whisper and start it.
      if (kIsWeb &&
          WhisperEngine.supported &&
          !_fellBackToLocal &&
          deviceSession.message.toLowerCase().contains('network')) {
        _fellBackToLocal = true;
        setState(() {
          engine = 'whisper';
          engineSwitches++;
          listening = false;
          micNote = 'Cloud speech unreachable. Switched to on-device.';
        });
        toggleWhisper();
      }
    }
  }

  void _proChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) pro.refresh();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.inactive)
      draft.flush();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (engine == 'device') {
        deviceSession.stop(note: 'Paused in background. Tap to resume.');
      } else if (listening) {
        WhisperEngine.stop();
        if (mounted)
          setState(() {
            listening = false;
            micNote = 'Paused in background. Tap to resume.';
          });
      }
      _setCaptureActive(false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    deviceSession.removeListener(_deviceChanged);
    deviceSession.dispose();
    speech.cancel();
    pro.removeListener(_proChanged);
    pro.dispose();
    title.removeListener(_draftChanged);
    transcript.removeListener(_draftChanged);
    board.removeListener(_draftChanged);
    draft.removeListener(_draftStatus);
    draft.dispose();
    title.dispose();
    transcript.dispose();
    board.dispose();
    super.dispose();
  }

  Future<bool> requireBoardFiles() async {
    if (!pro.android) return true;
    await pro.refresh();
    if (pro.canUseBoardFiles) return true;
    if (mounted) await openPro();
    return pro.canUseBoardFiles;
  }

  Future<void> copyBoardJson() async {
    if (await requireBoardFiles()) await copy(boardJson(), 'Board JSON');
  }

  Future<void> openPro() async {
    List<ProOffer> offers = [];
    try {
      offers = await pro.offers();
    } catch (_) {
      if (mounted) _msg('Could not load test packages. Free notes still work.');
    }
    if (!mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Test Pro - board files'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Android Test Store only. No real charge. Unlock JSON save, copy and open. Listening, notes, board editing and text export stay free. One local recovery draft. No history or cloud sync.',
            ),
            const SizedBox(height: 12),
            Text(pro.message),
            if (pro.busy) const Text('Checking access...'),
            if (!pro.ready)
              const Text('Build configuration or connection is unavailable.'),
            if (pro.ready && offers.isEmpty)
              const Text('No current test package available.'),
            for (final o in offers)
              TextButton(
                onPressed: pro.busy ? null : () => Navigator.pop(d, o.id),
                child: Text('Test ${o.title} - ${o.price} (sandbox metadata)'),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: !pro.ready || pro.busy
                ? null
                : () => Navigator.pop(d, '__restore'),
            child: const Text('Restore test purchases'),
          ),
        ],
      ),
    );
    if (choice == null) return;
    if (choice == '__restore') {
      await pro.restore();
    } else {
      await pro.buy(choice);
    }
    if (mounted) _msg(pro.message);
  }

  void _msg(String m) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> toggleWhisper() async {
    WhisperEngine.useCloud(engine == 'gemini');
    // On-device: the listening-language setting decides English, Hindi, or
    // "let the engine pick from the first seconds of speech".
    WhisperEngine.setLanguage(settings.speechLang);
    if (listening) {
      setState(() => micNote = 'Finishing transcription...');
      await WhisperEngine.stop();
      setState(() {
        whisperPartial = '';
        listening = false;
        micNote = '';
      });
      _setCaptureActive(false);
      generate(manual: false);
      return;
    }
    setState(() {
      listening = true;
      micNote = 'Loading speech model...';
    });
    captureSession++;
    revAtCaptureStart = transcriptUserRev;
    try {
      await WhisperEngine.start(
        onText: (t) {
          final clean = cleanWhisperText(t);
          if (clean.isNotEmpty && mounted)
            setState(
              () => transcript.text = stitchSpeech(transcript.text, clean),
            );
          // Persist each finalized segment immediately: on a stalled or
          // crashing renderer the 500ms debounce may never fire, and an
          // in-progress capture would be lost up to the last flush.
          draft.flush();
          _maybeAutoNotes();
        },
        onProgress: (p) {
          // A rejected start() renders its error in the catch below; the still-pending
          // pipeline keeps emitting late progress events, and they must not overwrite it.
          if (mounted && listening)
            setState(
              () => micNote = p >= 100
                  ? 'Listening (Whisper)...'
                  : 'Downloading speech model $p% (first time only)',
            );
        },
        onError: (m) => _msg(m),
        onStatus: (s) {
          if (mounted && listening) setState(() => micNote = s);
        },
        onPartial: (t) {
          if (mounted) setState(() => whisperPartial = t);
        },
        onRecover: (payload) {
          // Gap markers whose deferred audio was actually transcribed on stop:
          // rewrite them in one fail-closed pass (recoveryRewrite owns the
          // session/revision/identity checks; null = leave everything as is).
          if (!mounted) return;
          final rewritten = recoveryRewrite(
            transcript.text,
            payload,
            currentSid: captureSession,
            revAtCaptureStart: revAtCaptureStart,
            currentUserRev: transcriptUserRev,
          );
          if (rewritten == null) return;
          setState(() => transcript.text = rewritten);
          draft.flush();
        },
      );
      stats.sessionStarted();
      _setCaptureActive(true);
    } catch (e) {
      if (mounted) {
        final raw = '$e'.replaceFirst('Exception: ', '');
        final friendly = friendlyMicNote(raw);
        setState(() {
          listening = false;
          micNote = friendly == raw
              ? '$raw Try the Cloud mode or type instead.'
              : friendly;
        });
      }
    }
  }

  Future<void> toggleListen() async {
    if (_webAsr) return toggleWhisper();
    if (deviceSession.requested) {
      await deviceSession.stop();
      _autoNotes.reset();
      if (mounted) generate(manual: false);
    } else {
      await deviceSession.start();
    }
  }

  Future<bool> confirm(String q) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          content: Text(q),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('OK'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> generate({bool manual = true}) async {
    final src = transcript.text.trim();
    final revAtGenerate = transcriptUserRev;
    if (src.isEmpty) {
      if (manual) _msg('Speak, paste or type some words first.');
      return;
    }
    if (!manual &&
        shouldSkipAutoGenerate(
          boardEdited: boardEdited,
          src: src,
          lastSource: lastSource,
          aiSettledSource: _aiSettledSource,
        ))
      return;
    final aiEligible =
        (settings.useAi && settings.keys.isNotEmpty) ||
        (settings.useProxy && defaultProxyUrl() != null);
    if (manual &&
        (cards.isNotEmpty || shapes.isNotEmpty) &&
        boardEdited &&
        !await confirm(
          'Replace your edited board with new notes? Export it first if you want to keep it.',
        )) {
      return;
    }
    var useKeys = settings.useAi && settings.keys.isNotEmpty;
    var useProxy = settings.useProxy && defaultProxyUrl() != null;
    // Whatever happens next - AI success, AI failure, or a declined consent -
    // the AI question is settled for this transcript; do not re-ask on the
    // next stop. Manual taps still re-run everything.
    if (aiEligible) _aiSettledSource = src;
    if (useKeys && !settings.consented && !_aiDeclinedKeys) {
      if (await confirm(
        'Send this transcript to Google Gemini with your API key to write a summary? It leaves your device. '
        'On Google\'s free tier, Google may use it to improve its products and human reviewers may read it - '
        'do not send sensitive or confidential discussions there. Choose Cancel to keep the notes on this device instead. '
        'Note: speech recognition itself may already have used your device or browser vendor\'s online service. '
        'You are asked once; reset anytime in Settings.',
      )) {
        settings.consented = true;
        await persistSettings();
      } else {
        useKeys = false;
        _aiDeclinedKeys = true; // declined stays declined for this note; final segments must not re-ask
      }
    }
    if (useProxy && !settings.proxyConsented && !_aiDeclinedProxy) {
      if (await confirm(
        'Send this transcript to the Voino server, which forwards it to Google Gemini to write a summary? '
        'It leaves your device; Voino\'s app code does not store the transcript. On Google\'s free tier, Google may use '
        'it to improve its products and human reviewers may read it - do not send sensitive or confidential discussions there. '
        'Choose Cancel to keep the notes on this device instead. Note: speech recognition itself may already have used '
        'your device or browser vendor\'s online service. You are asked once; reset anytime in Settings.',
      )) {
        settings.proxyConsented = true;
        await persistSettings();
      } else {
        useProxy = false;
        _aiDeclinedProxy = true; // declined stays declined for this note; final segments must not re-ask
      }
    }
    Note n;
    var how = 'Rule-based extract';
    if (useKeys || useProxy) {
      setState(() {
        busy = true;
        status = 'Summarizing with AI...';
      });
      final r = await summarizeWithFallback(
        src,
        title.text,
        keys: settings.keys,
        useKeys: useKeys,
        useProxy: useProxy,
        proxyUrl: defaultProxyUrl(),
      );
      n = r.note;
      how = r.how;
      if (mounted) setState(() => busy = false);
    } else {
      n = makeNotes(src, title.text);
    }
    // Fail closed: if the document revision moved while generation was
    // in flight (Clear, an edit, a restored draft during the consent
    // dialogs or the network wait), these notes describe a document that
    // no longer exists - even if its text happens to match the snapshot.
    // Discard them instead of repopulating the new state.
    if (generationStale(revAtGenerate, transcriptUserRev)) {
      if (manual)
        _msg('The transcript changed while notes were being written - nothing was applied.');
      return;
    }
    _apply(n, src, how);
  }

  void _apply(Note n, String src, String how) {
    stats.boardCreated();
    board.replace(buildBoard(n));
    setState(() {
      summary = n.summary;
      noteSource = how;
      lastSource = src;
      status =
          '${cards.length} editable ${cards.length == 1 ? 'card' : 'cards'} made from your transcript. $how.';
      view = 'notes';
    });
    _draftChanged();
  }

  /// True when the transcript changed after the current notes were made.
  bool get notesStale {
    final src = cleanSpeech(transcript.text.trim());
    return lastSource.isNotEmpty && src.isNotEmpty && src != lastSource;
  }

  /// Refreshes notes from the live transcript while still listening, using
  /// the local extractor: instant, free, and no consent dialogs mid-talk.
  /// The full AI pass runs when listening stops.
  void _maybeAutoNotes() {
    if (!listening || busy) return;
    final src = cleanSpeech(transcript.text.trim());
    if (src.isEmpty || boardEdited || src == lastSource || !_autoNotes.due(src)) return;
    _autoNotes.markRun(src);
    final n = makeNotes(src, title.text);
    setState(() {
      board.replace(buildBoard(n));
      summary = n.summary;
      noteSource = 'Live notes (local). AI summary may run when you stop.';
      lastSource = src;
      status = 'Notes updated while you speak.';
    });
    _draftChanged();
  }

  void _applyHistoryDraft(Map<String, dynamic> value) {
    final parsed = parseBoardJson(jsonEncode(value));
    if (parsed == null) {
      _msg('That recent note could not be opened.');
      return;
    }
    restoringDraft = true;
    transcriptUserRev++;
    title.text = parsed.title;
    transcript.text = parsed.transcript;
    board.replace(parsed.board);
    setState(() {
      summary = value['summary'] is String ? value['summary'] : '';
      noteSource = value['source'] is String ? value['source'] : '';
      lastSource = value['lastSource'] is String ? value['lastSource'] : '';
      board.edited = false;
      view = 'notes';
    });
    restoringDraft = false;
    _draftChanged();
  }

  Future<void> openRecentNotes() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AnimatedBuilder(
        animation: history,
        builder: (ctx, _) => SimpleDialog(
          title: const Text('Recent notes on this device'),
          children: [
            if (history.entries.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(24, 0, 24, 16),
                child: Text('Nothing here yet. Cleared notes are kept here - up to five, on this device only.'),
              )
            else
              for (final e in history.entries)
                ListTile(
                  title: Text(e.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(formatSavedAt(e.savedAt)),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: 'Delete',
                    onPressed: () => history.remove(e.id),
                  ),
                  onTap: () async {
                    Navigator.of(ctx).pop();
                    // Keep the note being replaced: archive the current one
                    // first (archive() skips it when empty or unchanged). If
                    // that would push the oldest saved note out of a full
                    // list, say so before opening.
                    if (history.wouldEvictOnArchive(_draftData()) &&
                        !await confirm(
                          "Opening this keeps your current note in Recent notes. The list is full, so the oldest one, '${history.entries.last.title}', will be removed to make room.",
                        ))
                      return;
                    await history.archive(_draftData());
                    _applyHistoryDraft(e.draft);
                  },
                ),
            if (history.entries.isNotEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(24, 4, 24, 12),
                child: Text('Tap a note to open it - the note you were working on is kept here too. Up to five are kept.',
                    style: TextStyle(fontSize: 12, color: Colors.black54)),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> downloadNotes() async {
    final n = currentNote();
    final name = title.text.trim().isEmpty
        ? 'voino-notes'
        : title.text.trim().replaceAll(RegExp(r'[^A-Za-z0-9-]+'), '-');
    try {
      await FileSaver.instance.saveFile(
        name: name,
        bytes: Uint8List.fromList(utf8.encode(exportText(n))),
        fileExtension: 'txt',
        mimeType: MimeType.text,
      );
      _msg('Notes downloaded');
    } catch (e) {
      _msg('Could not save the file ($e). Use Copy notes instead.');
    }
  }

  Future<void> clearAll() async {
    final willEvict = history.wouldEvictOnArchive(_draftData());
    if (!await confirm(clearConfirmText(
      willEvict: willEvict,
      oldestTitle: willEvict ? history.entries.last.title : null,
    )))
      return;
    await history.archive(_draftData());
    if (listening) {
      if (_webAsr) {
        await WhisperEngine.stop();
      } else {
        await deviceSession.stop();
      }
    }
    board.clear();
    transcriptUserRev++;
    setState(() {
      title.clear();
      transcript.clear();
      before = '';
      summary = '';
      noteSource = '';
      busy = false;
      lastSource = '';
      _aiSettledSource = '';
      _aiDeclinedKeys = false; // a fresh note gets its one fresh ask
      _aiDeclinedProxy = false;
      listening = false;
      micNote = '';
      status = idleStatus;
      view = 'listen';
      _autoRoutedToGemini = false;
      draftInterrupted = false;
      _captureActive = false;
    });
    _autoNotes.reset();
    _draftChanged();
    await draft.flush();
  }

  Note currentNote() => Note(
    title.text.trim().isEmpty ? 'New note' : title.text.trim(),
    cards
        .where((c) => c.type == 'point' || c.type == 'idea')
        .map((c) => c.text)
        .toList(),
    cards.where((c) => c.type == 'action').map((c) => c.text).toList(),
    transcript.text.trim(),
    summary: summary,
  );

  String boardJson() => const JsonEncoder.withIndent('  ').convert({
    'app': 'Voino',
    'version': 1,
    'title': title.text,
    'transcript': transcript.text,
    'cards': cards.map((c) => c.toJson()).toList(),
    'connections': links.map((l) => l.toJson()).toList(),
    'shapes': shapes.map((s) => s.toJson()).toList(),
  });

  Future<void> copy(String text, String what) async {
    await Clipboard.setData(ClipboardData(text: text));
    _msg('$what copied to clipboard');
  }

  @override
  Widget build(BuildContext context) {
    final capture = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: title,
          decoration: const InputDecoration(
            labelText: 'Give it a name',
            border: OutlineInputBorder(),
          ),
        ),
        if (kIsWeb && WhisperEngine.supported) ...[
          const SizedBox(height: 12),
          SegmentedButton<String>(
            segments: [
              const ButtonSegment(value: 'gemini', label: Text('Gemini')),
              const ButtonSegment(
                value: 'whisper',
                label: Text('On-device'),
              ),
              ButtonSegment(
                value: 'device',
                label: const Text('Device speech'),
                enabled: speechReady,
              ),
            ],
            selected: {engine},
            onSelectionChanged: listening
                ? null
                : (v) => setState(() => engine = v.first),
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            FilledButton.icon(
              onPressed:
                  (_webAsr ? WhisperEngine.supported : speechReady)
                  ? toggleListen
                  : null,
              icon: Icon(listening ? Icons.stop : Icons.mic),
              label: Text(
                listening
                    ? 'Stop listening'
                    : (transcript.text.isEmpty
                          ? 'Start speaking'
                          : 'Continue listening'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                micNote.isNotEmpty
                    ? micNote
                    : (_webAsr || speechReady)
                    ? (listening
                          ? 'Listening for words...'
                          : 'Speech available')
                    : 'Type / paste mode (speech unavailable)',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          controller: transcript,
          maxLines: 9,
          onChanged: (_) {
            transcriptUserRev++;
            setState(() {});
          },
          decoration: const InputDecoration(
            labelText: 'What Voino heard (you can fix mistakes)',
            alignLabelWithHint: true,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          children: [
            FilledButton.tonal(
              onPressed: busy ? null : generate,
              child: Text(busy ? 'Working...' : 'Make editable board'),
            ),
            OutlinedButton(onPressed: clearAll, child: const Text('Clear all')),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          "Speech recognition may use the device or browser vendor's online service. Ask permission before recording other people.",
          style: TextStyle(fontSize: 12),
        ),
      ],
    );
    final notes = MinimalNotes(
      showActions: false,
      note: currentNote(),
      source: noteSource,
      capture: capture,
      busy: busy,
      saveStatus: draft.error.isNotEmpty
          ? draft.error
          : !draft.ready
          ? 'Opening local draft...'
          : draft.saved
          ? 'Saved on this device. One draft only, no cloud backup.'
          : 'Saving on this device...',
      onCopy: () => copy(exportText(currentNote()), 'Notes'),
      onBoard: generate,
      onFile: (action) {
        switch (action) {
          case 'recent':
            openRecentNotes();
          case 'notes':
            downloadNotes();
          case 'copy':
            copyBoardJson();
          case 'save':
            downloadBoard();
          case 'open':
            openBoardFile();
          case 'paste':
            importBoard();
        }
      },
    );
    return Scaffold(
      backgroundColor: paper,
      body: Stack(
        children: [
          if (view == 'listen')
            Positioned.fill(
              child: SvgPicture.asset(
                'assets/voino_bg.svg',
                fit: BoxFit.cover,
                alignment: Alignment.topCenter,
              ),
            ),
          if (view != 'listen')
            Positioned.fill(
              child: ColoredBox(
                color: view == 'board'
                    ? paper
                    : paper.withValues(alpha: 0.86),
              ),
            ),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 8, 8, 0),
                  child: VoinoHeader(
                    android: pro.android,
                    active: pro.active,
                    busy: pro.busy,
                    showListen: view != 'listen',
                    onPro: openPro,
                    onListen: () => setState(() => view = 'listen'),
                    onSettings: openSettings,
                    settingsIcon:
                        (settings.useAi && settings.keys.isNotEmpty) ||
                            settings.useProxy
                        ? Icons.auto_awesome
                        : Icons.tune,
                  ),
                ),
                if (listening && view != 'listen')
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: ListeningBanner(
                          onTap: () => setState(() => view = 'listen'),
                        ),
                      ),
                    ),
                  ),
                Expanded(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 350),
                    child: view == 'listen'
                        ? KeyedSubtree(
                            key: const ValueKey('listen'),
                            child: _listenView(),
                          )
                        : KeyedSubtree(
                            key: ValueKey(view),
                            child: ListView(
                              padding: const EdgeInsets.all(16),
                              children: [
                                _tabs(),
                                const SizedBox(height: 16),
                                if (view == 'notes' && draftInterrupted)
                                  Align(
                                    alignment: Alignment.topCenter,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 720,
                                      ),
                                      child: InterruptedCaptureBanner(
                                        onDismiss: () => setState(
                                          () => draftInterrupted = false,
                                        ),
                                      ),
                                    ),
                                  ),
                                if (view == 'board')
                                  _boardSection()
                                else
                                  Align(
                                    alignment: Alignment.topCenter,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 720,
                                      ),
                                      child: notes,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                  ),
                ),
                if (view == 'notes') _notesActions(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _notesActions() => SafeArea(
    top: false,
    child: Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: Colors.white.withValues(alpha: 0.8)),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: double.infinity,
                child: GlassButton(
                  label: 'Ask your notes',
                  ink: ink,
                  onPressed: () => AskNotesSheet.show(context, currentNote()),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: GlassButton(
                      label: 'Copy notes',
                      ink: ink,
                      onPressed: () => copy(exportText(currentNote()), 'Notes'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GlassButton(
                      label: notesActionLabel(
                        busy: busy,
                        hasNotes: summary.isNotEmpty || cards.isNotEmpty,
                        stale: notesStale,
                      ),
                      ink: ink,
                      primary: true,
                      onPressed: busy ? null : generate,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: GlassButton(label: 'Clear', ink: ink, onPressed: clearAll),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GlassButton(
                      label: 'Go to board',
                      ink: ink,
                      onPressed: () => setState(() => view = 'board'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                draft.error.isNotEmpty
                    ? draft.error
                    : !draft.ready
                    ? 'Opening local draft...'
                    : draft.saved
                    ? 'Saved on this device · One draft'
                    : draftTouched
                    ? 'Saving on this device...'
                    : 'One draft saves here · No cloud backup',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: AppColors.muted),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  static const paper = Color(0xFFF4EEE1),
      ink = Color(0xFF2B2A28),
      gold = Color(0xFFC4903F);

  Widget _tabs() => Row(
    mainAxisAlignment: MainAxisAlignment.start,
    children: [
      for (final t in const [
        ['notes', 'Notes'],
        ['board', 'Board'],
      ])
        TextButton(
          onPressed: () => setState(() => view = t[0]),
          child: Text(
            t[1],
            style: TextStyle(
              color: view == t[0] ? ink : Colors.black45,
              fontWeight: view == t[0] ? FontWeight.w600 : FontWeight.w400,
              letterSpacing: 0,
            ),
          ),
        ),
    ],
  );

  Widget _listenView() {
    final canListen = _webAsr
        ? WhisperEngine.supported
        : speechReady;
    return Column(
      children: [
        Expanded(
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned(
                top: 24,
                left: 32,
                right: 32,
                child: Text(
                  'Turn conversations\ninto clarity.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.displaySmall?.copyWith(
                    shadows: [
                      for (var k = 0; k < 3; k++)
                        Shadow(color: paper, blurRadius: 14),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                paper.withValues(alpha: 0),
                paper.withValues(alpha: 0.92),
              ],
              stops: const [0, 0.35],
            ),
          ),
          padding: const EdgeInsets.fromLTRB(24, 40, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (listening) ...[
                LiveTranscript(
                  text: whisperPartial.isEmpty ? transcript.text : '${transcript.text} $whisperPartial',
                ),
                const SizedBox(height: 18),
              ],
              if (kIsWeb && WhisperEngine.supported) ...[
                EngineSwitch(
                  engine: engine,
                  ink: ink,
                  paper: paper,
                  cloudEnabled: speechReady,
                  enabled: !listening,
                  onChanged: (v) => setState(() {
                    engine = v;
                    engineSwitches++;
                    micNote = '';
                    _fellBackToLocal = false;
                    _autoRoutedToGemini = false;
                  }),
                ),
                const SizedBox(height: 14),
              ],
              TweenAnimationBuilder<double>(
                key: ValueKey(engineSwitches),
                tween: Tween(begin: engineSwitches == 0 ? 1.0 : 1.2, end: 1.0),
                duration: const Duration(milliseconds: 500),
                curve: Curves.elasticOut,
                builder: (context, scale, child) => Transform.scale(scale: scale, child: child),
                child: GestureDetector(
                onTap: canListen ? toggleListen : null,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  width: listening ? 88 : 76,
                  height: listening ? 88 : 76,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color:
                        listening &&
                            (_webAsr || deviceSession.active)
                        ? gold
                        : ink,
                    boxShadow: [
                      BoxShadow(
                        color: (listening ? gold : ink).withValues(alpha: 0.3),
                        blurRadius: listening ? 32 : 16,
                      ),
                    ],
                  ),
                  child: Icon(
                    listening ? Icons.stop : Icons.mic_none,
                    color: paper,
                    size: 34,
                  ),
                ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                micNote.isNotEmpty
                    ? micNote
                    : busy
                    ? 'Making sense of it...'
                    : listening
                    ? 'Listening · tap to stop'
                    : !canListen
                    ? 'Speech unavailable · type instead'
                    : transcript.text.isEmpty
                    ? 'Start listening'
                    : 'Continue listening',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  letterSpacing: 0.3,
                  color: ink,
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => setState(() => view = 'notes'),
                    child: const Text(
                      'Type instead',
                      style: const TextStyle(fontSize: 14, color: AppColors.muted),
                    ),
                  ),
                  if (transcript.text.trim().isNotEmpty) ...[
                    TextButton(
                      onPressed: busy ? null : generate,
                      child: const Text(
                        'Done',
                        style: const TextStyle(fontSize: 14, color: AppColors.muted),
                      ),
                    ),
                    TextButton(
                      onPressed: clearAll,
                      child: const Text(
                        'Clear',
                        style: const TextStyle(fontSize: 14, color: AppColors.muted),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> downloadBoard() async {
    if (!await requireBoardFiles()) return;
    if (cards.isEmpty && shapes.isEmpty)
      return _msg('Nothing on the board to download yet.');
    try {
      final name = title.text.trim().isEmpty
          ? 'voino-board'
          : title.text.trim().replaceAll(RegExp(r'[^A-Za-z0-9-]+'), '-');
      await FileSaver.instance.saveFile(
        name: name,
        bytes: Uint8List.fromList(utf8.encode(boardJson())),
        fileExtension: 'json',
        mimeType: MimeType.json,
      );
      _msg('Board saved. Anyone can open it with Open board file.');
    } catch (e) {
      _msg('Could not save the file ($e). Use Copy board JSON instead.');
    }
  }

  Future<void> openBoardFile() async {
    if (!await requireBoardFiles()) return;
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (files.isEmpty) return;
      final bytes = await files.first.readAsBytes();
      if (bytes.length > 2 * 1024 * 1024)
        return _msg('That file is too large to be a Voino board.');
      await _loadBoard(utf8.decode(bytes, allowMalformed: true));
    } catch (e) {
      _msg(
        'Could not open the file ($e). Try Import board JSON and paste it instead.',
      );
    }
  }

  Future<void> importBoard() async {
    if (!await requireBoardFiles()) return;
    if (!mounted) return;
    final ctl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Import board JSON'),
        content: TextField(
          controller: ctl,
          maxLines: 8,
          decoration: const InputDecoration(
            hintText: 'Paste a Voino board JSON',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(d, ctl.text),
            child: const Text('Import'),
          ),
        ],
      ),
    );
    ctl.dispose();
    if (!mounted || raw == null || raw.trim().isEmpty) return;
    await _loadBoard(raw);
  }

  Future<void> _loadBoard(String raw) async {
    final r = parseBoardJson(raw);
    if (r == null) return _msg('That is not a valid Voino board.');
    if ((cards.isNotEmpty || shapes.isNotEmpty) &&
        boardEdited &&
        !await confirm('Replace your current board with the imported one?'))
      return;
    if (!mounted) return;
    board.replace(r.board);
    setState(() {
      if (r.title.isNotEmpty) title.text = r.title;
      if (r.transcript.isNotEmpty) transcript.text = r.transcript;
      summary = '';
      noteSource = 'Imported board';
      status = '${cards.length} cards imported. Everything is editable.';
    });
    _draftChanged();
  }

  Future<void> persistSettings() async {
    try {
      await settings.save();
    } catch (_) {
      if (mounted)
        _msg(
          'Settings could not be saved on this device. Changes apply only to this session.',
        );
    }
  }

  Future<void> openSettings() async {
    final keys = TextEditingController(text: settings.keys.join('\n'));
    var use = settings.useAi;
    var proxy = settings.useProxy;
    var lang = settings.speechLang;
    String? result;
    List<String> parse() => keys.text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    await showDialog<void>(
      context: context,
      builder: (d) => StatefulBuilder(
        builder: (d, setD) => AlertDialog(
          title: const Text('Settings'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: lang,
                  decoration: const InputDecoration(
                    labelText: 'Listening language',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 'auto',
                      child: Text(kIsWeb ? 'Browser default' : 'Phone default'),
                    ),
                    const DropdownMenuItem(
                      value: 'hi_IN',
                      child: Text('Hindi (India)'),
                    ),
                    const DropdownMenuItem(
                      value: 'en_IN',
                      child: Text('English (India)'),
                    ),
                  ],
                  onChanged: (v) => setD(() => lang = v ?? 'auto'),
                ),
                const SizedBox(height: 4),
                Text(
                  kIsWeb
                      ? 'Cloud mode uses this for the browser\'s speech recognizer (closest offered language if it is missing). '
                          'On-device uses it for English or Hindi; Browser default lets the on-device engine pick from your first words.'
                      : 'Used by your phone\'s speech recognizer. If your choice is not offered, the closest language or the phone default is used.',
                  style: const TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Voino works fully offline with local notes. Add your own Gemini API key(s) for AI summaries. '
                  'One key per line; Voino rotates through them. Keys stay on this device and are sent only to Google.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: keys,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    hintText: 'AIza...',
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Use Gemini for summaries'),
                  value: use,
                  onChanged: (v) => setD(() => use = v),
                ),
                if (defaultProxyUrl() != null)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Use Voino\'s hosted summarizer'),
                    subtitle: const Text(
                      'No key needed. Sends the transcript to the Voino server, which forwards it to Gemini. Rate limited; used after your own keys.',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: proxy,
                    onChanged: (v) => setD(() => proxy = v),
                  ),
                if (result != null)
                  Text(result!, style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                setD(() => result = 'Testing...');
                try {
                  await GeminiClient(parse()).summarize(
                    'Voino test. This sentence checks that the key works.',
                  );
                  if (d.mounted) setD(() => result = 'Key works.');
                } catch (e) {
                  if (d.mounted) setD(() => result = 'Test failed: $e');
                }
              },
              child: const Text('Test'),
            ),
            TextButton(
              onPressed: () {
                setState(() {
                  settings.keys = [];
                  settings.useAi = false;
                  settings.consented = false;
                });
                persistSettings();
                Navigator.pop(d);
              },
              child: const Text('Remove keys'),
            ),
            FilledButton(
              onPressed: () {
                final list = parse();
                setState(() {
                  settings.keys = list;
                  settings.useAi = use && list.isNotEmpty;
                  settings.useProxy = proxy;
                  settings.speechLang = lang;
                });
                persistSettings();
                Navigator.pop(d);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    keys.dispose();
  }

  Widget _boardSection() => BoardPanel(
    controller: board,
    onSave: downloadBoard,
    onOpen: openBoardFile,
  );
}

/// Header actions wrap rather than push the settings button off a narrow phone.
class VoinoHeader extends StatelessWidget {
  static const ink = Color(0xFF2B2A28);
  const VoinoHeader({
    super.key,
    required this.android,
    required this.active,
    required this.busy,
    required this.showListen,
    required this.onPro,
    required this.onListen,
    required this.onSettings,
    required this.settingsIcon,
  });
  final bool android, active, busy, showListen;
  final VoidCallback onPro, onListen, onSettings;
  final IconData settingsIcon;
  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 8,
    runSpacing: 0,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SvgPicture.asset(
            'assets/logo/voino-logo.svg',
            height: 26,
            semanticsLabel: 'Voino logo',
          ),
          const SizedBox(width: 10),
          const Text(
            'voino',
            style: TextStyle(
              fontSize: 18,
              letterSpacing: 4,
              fontWeight: FontWeight.w300,
              color: ink,
            ),
          ),
        ],
      ),
      Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (android)
            TextButton(
              onPressed: busy ? null : onPro,
              child: Text(
                active ? 'Test Pro active' : 'Test Pro',
                style: const TextStyle(color: ink),
              ),
            ),
          if (showListen)
            TextButton(
              onPressed: onListen,
              child: const Text('Listen', style: TextStyle(color: ink)),
            ),
          IconButton(
            tooltip: 'Gemini settings',
            onPressed: onSettings,
            icon: Icon(settingsIcon, color: ink, size: 20),
          ),
        ],
      ),
    ],
  );
}
