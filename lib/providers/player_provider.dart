import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/lrc_line.dart';
import '../models/song.dart';
import '../services/audio_engine.dart';
import '../services/chords.dart';
import '../services/lrc_parser.dart';
import '../services/media_library.dart';
import '../services/saf_storage.dart';
import '../utils/duration_format.dart';
import '../utils/playlist_sort.dart';
import '../utils/tags.dart';
import '../utils/text_fold.dart';

/// "artist|title" — matches a Song regardless of playlist position or
/// sort order. Used to key the per-song duration/lyric-offset caches.
String _songKey(Song s) => '${s.artist}|${s.title}';

/// One entry of the cyclic sort toggle (desktop's _SORT_MODES,
/// audio_player.py). key == 'random' reshuffles every time it's applied.
typedef _SortMode = ({String key, bool reverse, String label});

const _sortModes = <_SortMode>[
  (key: 'artist', reverse: false, label: 'Artista A-Z'),
  (key: 'artist', reverse: true, label: 'Artista Z-A'),
  (key: 'song', reverse: false, label: 'Título A-Z'),
  (key: 'song', reverse: true, label: 'Título Z-A'),
  (key: 'random', reverse: false, label: 'Aleatorio'),
];

class PlayerProvider extends ChangeNotifier {
  final AudioEngine _engine = AudioEngine();

  /// SAF tree on Android, filesystem path elsewhere. Null until the user
  /// picks a folder (or a previous grant is restored).
  MediaLibrary? _library;

  List<Song> _playlist = [];
  int _currentIndex = -1;
  PlaybackStatus _status = PlaybackStatus.stopped;
  bool _isLoading = false;
  String _statusText = 'Listo';
  Uint8List? _coverBytes;

  List<LrcLine> _lyrics = [];
  bool _lyricsLoading = false;
  int _currentLyricIndex = -1;

  /// Lets the muted vocals stem through during blank/instrumental lyric
  /// lines (see LrcLine.isBlankForAutoUnmute). On by default, like desktop.
  bool _autoUnmuteEnabled = true;

  /// Multiplies the base lyrics font size (desktop: 20-100px absolute,
  /// mobile: a relative scale since screen sizes vary far more).
  static const minLyricsScale = 0.6;
  static const maxLyricsScale = 2.5;
  double _lyricsScale = 1.0;
  Timer? _lyricsScalePersist;

  /// Position updates at ~10 Hz. Exposed as a ValueNotifier so only the
  /// progress bar listens to it — the rest of the tree rebuilds via
  /// notifyListeners() only on real state changes.
  final ValueNotifier<Duration> positionNotifier = ValueNotifier(Duration.zero);
  Duration _duration = Duration.zero;
  StreamSubscription<Duration>? _positionSub;
  bool _repeatMode = false;

  /// Guards against interleaved playSong calls from rapid taps.
  int _playToken = 0;

  /// -1 = "Sin orden" (freshly loaded folder, desktop's default state).
  int _sortModeIndex = -1;
  String _searchQuery = '';

  /// "M:SS" durations, keyed by "artist|title", filled in the first time
  /// each song is played (duration isn't known until the stems are
  /// decoded — see PLAN_ACTUALIZACION.md §6.1). Persisted across app
  /// restarts.
  final Map<String, String> _durationCache = {};

  /// Per-song lyric timing offset in integer centiseconds (same unit
  /// desktop uses when rewriting .lrc timestamps, to avoid float rounding
  /// — see seconds_to_lrc_ts in lyrics_sync_editor.py). Applied only in
  /// memory; the .lrc file itself is never modified.
  final Map<String, int> _lyricOffsetCs = {};
  int _currentLyricOffsetCs = 0;

  /// Playback queue: songs that play before the playlist advances, in FIFO
  /// order (desktop's `play_queue`). Holds the same [Song] objects the
  /// playlist holds, so sorting or filtering the playlist doesn't disturb
  /// it — only removing a song does, and [_resolveQueue] handles that.
  List<Song> _playQueue = [];

  /// Free-form comma-separated tags per song, keyed by "artist|title"
  /// (desktop keeps them on the playlist dict as `song['tags']`). Naming a
  /// stem here mutes it when the song is consumed from the queue — see
  /// [_applyTagMutes]. Unlike desktop, these survive app restarts.
  final Map<String, String> _songTags = {};

  bool _spectrumEnabled = false;

  /// Current song's `chords.json`, null when it has none. Display settings
  /// mirror desktop's Opciones → Acordes.
  ChordChart? _chords;
  List<Chord> _visibleChords = const [];
  bool _chordsEnabled = true;
  bool _chordsLatin = false;
  double _chordMinSeconds = defaultChordMinSeconds;

  /// Small LRU-ish caches (insertion-ordered maps, oldest evicted first) so
  /// re-visiting a nearby song doesn't re-read its cover/lyrics over
  /// SAF/disk, and so adjacent songs can be preloaded in the background.
  static const _coverCacheSize = 12;
  static const _lyricsCacheSize = 20;
  final _coverCache = <String, Uint8List?>{};
  final _lyricsCache = <String, List<LrcLine>>{};
  final _chordsCache = <String, ChordChart?>{};

  Timer? _playbackStateDebounce;

  /// True while a [RemoteProvider] elsewhere has taken control of a desktop
  /// PC — two audio sources at once is the worst outcome for someone
  /// rehearsing, so local playback is stopped and locked out for the
  /// duration of that remote session.
  bool _remoteLocked = false;

  List<Song> get playlist => _playlist;
  int get currentIndex => _currentIndex;
  PlaybackStatus get status => _status;
  bool get isLoading => _isLoading;
  String get statusText => _statusText;
  Uint8List? get coverBytes => _coverBytes;
  List<LrcLine> get lyrics => _lyrics;

  /// True from the moment a song is selected until its lyrics have been
  /// read (or confirmed absent). While true, the UI should stay quiet
  /// instead of claiming "no lyrics" — [lyrics] is empty here too, but
  /// only because loading hasn't reached the .lrc file yet, not because
  /// there isn't one.
  bool get lyricsLoading => _lyricsLoading;
  int get currentLyricIndex => _currentLyricIndex;
  Duration get position => positionNotifier.value;
  Duration get duration => _duration;
  AudioEngine get engine => _engine;
  bool get repeatMode => _repeatMode;
  bool get remoteLocked => _remoteLocked;

  /// Called by [RemoteScreen] as its [RemoteProvider] connects/disconnects.
  /// Locking stops whatever the phone was playing; unlocking just lets local
  /// playback be started again.
  void setRemoteLocked(bool locked) {
    if (_remoteLocked == locked) return;
    _remoteLocked = locked;
    if (locked) {
      unawaited(stop());
    } else {
      notifyListeners();
    }
  }

  bool get autoUnmuteEnabled => _autoUnmuteEnabled;
  double get lyricsScale => _lyricsScale;
  String get sortModeLabel =>
      _sortModeIndex < 0 ? 'Sin orden' : _sortModes[_sortModeIndex].label;
  String get searchQuery => _searchQuery;

  /// Current song's lyric offset in whole 0.5s steps (e.g. -1 = 0.5s
  /// earlier, 2 = 1s later). 0 when there's no current song.
  double get currentLyricOffsetSeconds => _currentLyricOffsetCs / 100.0;

  /// Indices into [playlist] matching the current search query (folded,
  /// accent/case-insensitive over artist + title), in playlist order. All
  /// indices when the query is empty.
  List<int> get visiblePlaylistIndices {
    if (_searchQuery.isEmpty) {
      return List.generate(_playlist.length, (i) => i);
    }
    final needle = foldText(_searchQuery);
    return [
      for (var i = 0; i < _playlist.length; i++)
        if (foldText(_playlist[i].artist).contains(needle) ||
            foldText(_playlist[i].title).contains(needle))
          i,
    ];
  }

  void setSearchQuery(String query) {
    _searchQuery = query;
    notifyListeners();
  }

  // ── Cola de reproducción ──────────────────────────────────────────────

  /// Queued songs in the order they'll play, before the playlist's own
  /// order resumes.
  List<Song> get playQueue => List.unmodifiable(_playQueue);

  bool isQueued(Song song) => _playQueue.contains(song);

  /// Comma-separated tags of [song] (empty when it has none).
  String tagsOf(Song song) => _songTags[_songKey(song)] ?? '';

  /// Queues [song] if it isn't already, removes it if it is — the single
  /// action behind the playlist's "Agregar/Quitar de la cola" (desktop's
  /// `_toggle_queue`). Queuing the same song twice is deliberately a no-op
  /// rather than a second entry.
  void toggleQueue(Song song) {
    if (!_playQueue.remove(song)) _playQueue.add(song);
    notifyListeners();
    unawaited(_persistQueue());
  }

  void removeFromQueue(Song song) {
    if (!_playQueue.remove(song)) return;
    notifyListeners();
    unawaited(_persistQueue());
  }

  void clearQueue() {
    if (_playQueue.isEmpty) return;
    _playQueue = [];
    notifyListeners();
    unawaited(_persistQueue());
  }

  /// Replaces [song]'s tags with [tags] (absolute, like the desktop's tag
  /// cell: the caller sends the whole list, not one addition).
  void setTags(Song song, String tags) {
    final key = _songKey(song);
    final clean = tags.trim();
    if (clean.isEmpty) {
      if (_songTags.remove(key) == null) return;
    } else {
      if (_songTags[key] == clean) return;
      _songTags[key] = clean;
    }
    notifyListeners();
    unawaited(_persistQueue());
  }

  /// Adds one tag to [song], keeping the existing ones. Duplicates (folded,
  /// so "Voz" and "voz" are the same tag) are ignored.
  void addTag(Song song, String tag) {
    final clean = tag.trim();
    if (clean.isEmpty) return;
    final current = splitTags(tagsOf(song));
    if (current.any((t) => foldText(t) == foldText(clean))) return;
    setTags(song, [...current, clean].join(', '));
  }

  void removeTag(Song song, String tag) {
    final kept = splitTags(
      tagsOf(song),
    ).where((t) => foldText(t) != foldText(tag)).toList();
    setTags(song, kept.join(', '));
  }

  Future<void> _persistQueue() async {
    final prefs = await SharedPreferences.getInstance();
    // Stored by "artist|title", not by index: the playlist gets re-sorted
    // and re-scanned, and only the identity of the song survives that.
    await prefs.setStringList('play_queue', _playQueue.map(_songKey).toList());
    await prefs.setString('song_tags', jsonEncode(_songTags));
  }

  /// Queue read back from storage, waiting for a playlist to resolve
  /// against. Cleared once [_resolveQueue] has consumed it.
  List<String> _savedQueueKeys = const [];

  /// Re-points the queue at the songs actually present in the playlist,
  /// dropping what's gone (desktop's `_purge_queue`, which runs after every
  /// playlist mutation for the same reason). A rescan builds new [Song]
  /// objects, so the queue is rebuilt by key, not carried over.
  void _resolveQueue() {
    // A scan that found nothing (unreadable folder, revoked SAF grant) is
    // not the user emptying their queue: hold the restored keys until a
    // playlist actually shows up, instead of dropping them for good.
    if (_playlist.isEmpty && _playQueue.isEmpty) return;
    final keys = _playQueue.isEmpty
        ? _savedQueueKeys
        : _playQueue.map(_songKey).toList();
    _savedQueueKeys = const [];
    final byKey = {for (final s in _playlist) _songKey(s): s};
    _playQueue = [
      for (final key in keys)
        if (byKey[key] != null) byKey[key]!,
    ];
  }

  bool get spectrumEnabled => _spectrumEnabled;

  ChordChart? get chords => _chords;

  /// The current song's chords with [chordMinSeconds] applied — what the
  /// carousel shows. Empty when there are none or the feature is off.
  List<Chord> get visibleChords => _chordsEnabled ? _visibleChords : const [];
  bool get chordsEnabled => _chordsEnabled;
  bool get chordsLatin => _chordsLatin;
  double get chordMinSeconds => _chordMinSeconds;

  void _refilterChords() {
    final c = _chords;
    _visibleChords = c == null
        ? const []
        : hideShortChords(c.chords, c.duration, _chordMinSeconds);
  }

  Future<void> setChordsEnabled(bool enabled) async {
    _chordsEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('chords_enabled', enabled);
  }

  Future<void> setChordsLatin(bool latin) async {
    _chordsLatin = latin;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('chords_latin', latin);
  }

  Future<void> setChordMinSeconds(double seconds) async {
    _chordMinSeconds = seconds;
    _refilterChords();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('chord_min_s', seconds);
  }

  Future<void> toggleSpectrum() async {
    _spectrumEnabled = !_spectrumEnabled;
    await _engine.setVisualizationEnabled(_spectrumEnabled);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('spectrum_enabled', _spectrumEnabled);
  }

  void toggleRepeat() {
    _repeatMode = !_repeatMode;
    notifyListeners();
    _schedulePersistPlaybackState();
  }

  Future<void> toggleAutoUnmute() async {
    _autoUnmuteEnabled = !_autoUnmuteEnabled;
    _applyAutoUnmute();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_unmute_enabled', _autoUnmuteEnabled);
  }

  void setLyricsScale(double scale) {
    final clamped = scale.clamp(minLyricsScale, maxLyricsScale).toDouble();
    if (clamped == _lyricsScale) return;
    _lyricsScale = clamped;
    notifyListeners();
    _persistLyricsScale();
  }

  /// Debounced: a pinch gesture emits dozens of updates per second and each
  /// one would otherwise hit SharedPreferences.
  void _persistLyricsScale() {
    _lyricsScalePersist?.cancel();
    _lyricsScalePersist = Timer(const Duration(milliseconds: 400), () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('lyrics_scale', _lyricsScale);
    });
  }

  Song? get currentSong =>
      _currentIndex >= 0 && _currentIndex < _playlist.length
      ? _playlist[_currentIndex]
      : null;

  Future<void> initialize() async {
    _positionSub = _engine.positionStream.listen((pos) {
      positionNotifier.value = pos;
      _updateLyricIndex();
      _applyAutoUnmute();
    });

    _engine.setOnComplete(playNext);

    final prefs = await SharedPreferences.getInstance();
    _autoUnmuteEnabled = prefs.getBool('auto_unmute_enabled') ?? true;
    _lyricsScale = prefs.getDouble('lyrics_scale') ?? 1.0;
    _loadJsonStringMap(prefs, 'duration_cache', _durationCache);
    _loadJsonStringMap(prefs, 'song_tags', _songTags);
    _loadJsonIntMap(prefs, 'lyric_offsets', _lyricOffsetCs);
    _restorePlaybackState(prefs);
    // Kept until the library finishes scanning: the songs it names don't
    // exist as objects yet (see _loadLibrary).
    _savedQueueKeys = prefs.getStringList('play_queue') ?? const [];

    _spectrumEnabled = prefs.getBool('spectrum_enabled') ?? false;
    _chordsEnabled = prefs.getBool('chords_enabled') ?? true;
    _chordsLatin = prefs.getBool('chords_latin') ?? false;
    _chordMinSeconds = prefs.getDouble('chord_min_s') ?? defaultChordMinSeconds;
    if (_spectrumEnabled) unawaited(_engine.setVisualizationEnabled(true));

    await _restoreLibrary();
  }

  /// Restores stem volumes, mutes and repeat across app restarts.
  /// The engine defaults (stems unmuted at 1.0) stay in place for a
  /// first-ever launch, when there's nothing saved yet.
  void _restorePlaybackState(SharedPreferences prefs) {
    final volumesRaw = prefs.getString('stem_volumes');
    if (volumesRaw != null) {
      try {
        final decoded = jsonDecode(volumesRaw);
        if (decoded is Map) {
          for (final n in stemNames) {
            final v = decoded[n];
            if (v is num) _engine.setStemVolume(n, v.toDouble());
          }
        }
      } catch (_) {}
    }

    final mutesRaw = prefs.getString('stem_mutes');
    if (mutesRaw != null) {
      try {
        final decoded = jsonDecode(mutesRaw);
        if (decoded is Map) {
          for (final n in stemNames) {
            final v = decoded[n];
            if (v is bool) _engine.setMuted(n, v);
          }
        }
      } catch (_) {}
    }

    _repeatMode = prefs.getBool('repeat_mode') ?? false;
  }

  void _schedulePersistPlaybackState() {
    _playbackStateDebounce?.cancel();
    _playbackStateDebounce = Timer(
      const Duration(milliseconds: 400),
      _persistPlaybackState,
    );
  }

  Future<void> _persistPlaybackState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('stem_volumes', jsonEncode(_engine.stemVolumes));
    await prefs.setString('stem_mutes', jsonEncode(_engine.muteStates));
    await prefs.setBool('repeat_mode', _repeatMode);
  }

  void _loadJsonStringMap(
    SharedPreferences prefs,
    String key,
    Map<String, String> into,
  ) {
    final raw = prefs.getString(key);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final e in decoded.entries) {
          into[e.key] = e.value.toString();
        }
      }
    } catch (_) {}
  }

  void _loadJsonIntMap(
    SharedPreferences prefs,
    String key,
    Map<String, int> into,
  ) {
    final raw = prefs.getString(key);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final e in decoded.entries) {
          if (e.value is int) into[e.key] = e.value as int;
        }
      }
    } catch (_) {}
  }

  Future<void> _restoreLibrary() async {
    if (Platform.isAndroid) {
      final treeUri = await SafStorage().persistedTree();
      if (treeUri != null) {
        _library = SafMediaLibrary(treeUri);
        await _loadLibrary();
      }
    } else {
      final prefs = await SharedPreferences.getInstance();
      final savedPath = prefs.getString('library_path');
      if (savedPath != null && Directory(savedPath).existsSync()) {
        _library = FileMediaLibrary(savedPath);
        await _loadLibrary();
      }
    }
  }

  Future<void> pickLibraryFolder() async {
    if (Platform.isAndroid) {
      // SAF system picker: no storage permissions, grant persists natively
      final treeUri = await SafStorage().pickTree();
      if (treeUri == null) return;
      _library = SafMediaLibrary(treeUri);
    } else {
      final result = await FilePicker.platform.getDirectoryPath(
        dialogTitle: 'Seleccionar carpeta music_library',
      );
      if (result == null) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('library_path', result);
      _library = FileMediaLibrary(result);
    }
    await _loadLibrary();
  }

  Future<void> _loadLibrary() async {
    final lib = _library;
    if (lib == null) return;

    _isLoading = true;
    _statusText = 'Cargando playlist...';
    notifyListeners();

    try {
      final scanned = await lib.scan();
      // Dedup by (artist, title) — a data.json with several song entries,
      // or two folders describing the same song, would otherwise show up
      // twice (desktop keys its playlist the same way).
      final seen = <Song>{};
      _playlist = [
        for (final s in scanned)
          if (seen.add(s)) s,
      ];
      for (final song in _playlist) {
        song.duration = _durationCache[_songKey(song)];
      }
      _coverCache.clear();
      _lyricsCache.clear();
      _chordsCache.clear();
      _statusText = 'Playlist: ${_playlist.length} canciones';
    } catch (e) {
      debugPrint('library scan failed: $e');
      _playlist = [];
      _statusText = 'Error leyendo la carpeta';
    }
    _resolveQueue();
    _currentIndex = -1;
    _sortModeIndex = -1;
    _searchQuery = '';
    _isLoading = false;
    notifyListeners();
  }

  /// Advances the toggle button through the 5 sort modes (desktop's
  /// `_cycle_sort`): Artista A-Z/Z-A, Título A-Z/Z-A, Aleatorio.
  void cycleSort() {
    final next = (_sortModeIndex + 1) % _sortModes.length;
    final mode = _sortModes[next];
    sortPlaylist(mode.key, reverse: mode.reverse);
    _sortModeIndex = next;
  }

  /// Sorts by artist, title, or shuffles ("random"); preserves the
  /// currently playing song's position by identity (desktop's
  /// `sort_playlist`, audio_player.py).
  void sortPlaylist(String key, {bool reverse = false}) {
    if (_playlist.isEmpty) return;

    final idx = _sortModes.indexWhere(
      (m) => m.key == key && m.reverse == reverse,
    );
    if (idx >= 0) _sortModeIndex = idx;

    final current = _currentIndex >= 0 && _currentIndex < _playlist.length
        ? _playlist[_currentIndex]
        : null;

    _playlist = sortedSongs(_playlist, key: key, reverse: reverse);

    if (current != null) _currentIndex = _playlist.indexOf(current);
    notifyListeners();
  }

  Future<void> playSong(int index) async {
    if (_remoteLocked) return;
    final lib = _library;
    if (lib == null || index < 0 || index >= _playlist.length) return;

    final token = ++_playToken;
    await _engine.stop();
    if (token != _playToken) return;

    _currentIndex = index;
    _lyrics = [];
    _lyricsLoading = true;
    _currentLyricIndex = -1;
    _coverBytes = null;
    _chords = null;
    _refilterChords();
    positionNotifier.value = Duration.zero;
    _status = PlaybackStatus.stopped;
    notifyListeners();

    final song = _playlist[index];

    try {
      final bytesList = await Future.wait(
        stemNames.map((n) => lib.read(song.stemRefs[n]!)),
      );
      if (token != _playToken) return;
      if (bytesList.any((b) => b == null)) {
        _statusText = 'Error cargando audio: pistas no encontradas';
        return;
      }
      final stemBytes = {
        for (var i = 0; i < stemNames.length; i++) stemNames[i]: bytesList[i]!,
      };

      final loaded = await _engine.load(song.stemRefs['drums']!, stemBytes);
      if (token != _playToken) return;
      if (!loaded) {
        _statusText = 'Error cargando audio: pistas no encontradas';
        return;
      }

      _duration = _engine.duration;
      _cacheDuration(song, _duration);
      _currentLyricOffsetCs = _lyricOffsetCs[_songKey(song)] ?? 0;
      await _engine.play();
      if (token != _playToken) return;
      _status = PlaybackStatus.playing;
      _statusText = song.displayName;

      _coverBytes = await _readCover(lib, song);
      _lyrics = await _readLyrics(lib, song);
      _chords = await _readChords(lib, song);
      _refilterChords();
      _preloadAdjacent(lib);
    } catch (e) {
      debugPrint('playSong error: $e');
      _statusText = 'Error reproduciendo: $e';
      _status = PlaybackStatus.stopped;
    } finally {
      if (token == _playToken) {
        _lyricsLoading = false;
        notifyListeners();
      }
    }
  }

  Future<Uint8List?> _readCover(MediaLibrary lib, Song song) async {
    if (song.coverRef == null) return null;
    final key = _songKey(song);
    if (_coverCache.containsKey(key)) {
      return _touchCache(_coverCache, key);
    }
    final bytes = await lib.read(song.coverRef!);
    _putCache(_coverCache, key, bytes, _coverCacheSize);
    return bytes;
  }

  Future<List<LrcLine>> _readLyrics(MediaLibrary lib, Song song) async {
    if (song.lyricsRef == null) return [];
    final key = _songKey(song);
    if (_lyricsCache.containsKey(key)) {
      return _touchCache(_lyricsCache, key);
    }
    final parsed = parseLrcBytes(await lib.read(song.lyricsRef!));
    _putCache(_lyricsCache, key, parsed, _lyricsCacheSize);
    return parsed;
  }

  Future<ChordChart?> _readChords(MediaLibrary lib, Song song) async {
    if (song.chordsRef == null) return null;
    final key = _songKey(song);
    if (_chordsCache.containsKey(key)) {
      return _touchCache(_chordsCache, key);
    }
    final parsed = parseChordsBytes(await lib.read(song.chordsRef!));
    _putCache(_chordsCache, key, parsed, _lyricsCacheSize);
    return parsed;
  }

  /// Re-inserts [key] so it counts as most-recently-used.
  V _touchCache<V>(Map<String, V> cache, String key) {
    final value = cache.remove(key) as V;
    cache[key] = value;
    return value;
  }

  void _putCache<V>(Map<String, V> cache, String key, V value, int maxSize) {
    cache[key] = value;
    while (cache.length > maxSize) {
      cache.remove(cache.keys.first);
    }
  }

  /// Background-warms the cover/lyrics cache for the previous and next
  /// songs so skipping feels instant (desktop preloads adjacent songs the
  /// same way — LazyImageManager/LazyLyricsManager in lazy_resources.py).
  void _preloadAdjacent(MediaLibrary lib) {
    if (_playlist.length < 2) return;
    for (final offset in [-1, 1]) {
      final idx =
          (_currentIndex + offset + _playlist.length) % _playlist.length;
      if (idx == _currentIndex) continue;
      final song = _playlist[idx];
      unawaited(_readCover(lib, song));
      unawaited(_readLyrics(lib, song));
      unawaited(_readChords(lib, song));
    }
  }

  Future<void> togglePlayPause() async {
    if (_remoteLocked) return;
    if (_status == PlaybackStatus.playing) {
      await _engine.pause();
      _status = PlaybackStatus.paused;
    } else if (_status == PlaybackStatus.paused) {
      await _engine.play();
      _status = PlaybackStatus.playing;
    } else if (_currentIndex >= 0) {
      await playSong(_currentIndex);
      return;
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _playToken++;
    await _engine.stop();
    _status = PlaybackStatus.stopped;
    positionNotifier.value = Duration.zero;
    // Keep _lyrics: the song stays selected, so discarding them made the
    // lyrics tab claim "Sin letras disponibles" until playback restarted.
    _currentLyricIndex = -1;
    _statusText = 'Detenido';
    notifyListeners();
  }

  Future<void> playNext() async {
    if (_remoteLocked || _playlist.isEmpty) return;
    if (_repeatMode && _currentIndex >= 0) {
      await _replayCurrent();
      return;
    }
    // The queue comes first and is consumed in order; only once it's empty
    // does the playlist's own order resume (desktop's `play_next`).
    while (_playQueue.isNotEmpty) {
      final queued = _playQueue.removeAt(0);
      final index = _playlist.indexOf(queued);
      unawaited(_persistQueue());
      // Dropped from the playlist while it waited in the queue: skip it.
      if (index < 0) continue;
      _applyTagMutes(queued);
      await playSong(index);
      return;
    }
    await playSong((_currentIndex + 1) % _playlist.length);
  }

  /// Mutes the stems the song's tags name, and unmutes the rest — only when
  /// the song is reached through the queue, never on a normal playlist
  /// advance (desktop's `_apply_tag_mutes`). Tags that name no stem leave
  /// the current mix untouched.
  void _applyTagMutes(Song song) {
    final named = stemsNamedBy(tagsOf(song));
    if (named.isEmpty) return;
    for (final stem in stemNames) {
      _engine.setMuted(stem, named.contains(stem));
    }
    _applyAutoUnmute();
    _schedulePersistPlaybackState();
  }

  /// Repeat without reloading the 4 stem files: rewind and play.
  Future<void> _replayCurrent() async {
    await _engine.seek(Duration.zero);
    positionNotifier.value = Duration.zero;
    _currentLyricIndex = -1;
    await _engine.play();
    _status = PlaybackStatus.playing;
    notifyListeners();
  }

  Future<void> playPrevious() async {
    if (_playlist.isEmpty) return;
    await playSong((_currentIndex - 1 + _playlist.length) % _playlist.length);
  }

  Future<void> seekTo(Duration position) async {
    await _engine.seek(position);
    positionNotifier.value = position;
    _updateLyricIndex();
    // Discrete state change: lets the media session refresh its position
    notifyListeners();
  }

  /// Relative seek, clamped to the track — used by the ±5s transport
  /// buttons (desktop's keyboard shortcut, §2.1).
  Future<void> seekBy(Duration delta) async {
    final target = position + delta;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > _duration ? _duration : target);
    await seekTo(clamped);
  }

  void _cacheDuration(Song song, Duration d) {
    if (d <= Duration.zero) return;
    final formatted = formatSongDuration(d);
    if (song.duration == formatted) return;
    song.duration = formatted;
    _durationCache[_songKey(song)] = formatted;
    unawaited(_persistJsonMap('duration_cache', _durationCache));
  }

  /// Shifts the current song's lyrics by 0.5s steps (desktop's
  /// Ctrl+Shift+←/→, §2.4): negative = earlier ("adelantar"), positive =
  /// later ("retrasar"). In-memory only — the .lrc file is never rewritten.
  void adjustLyricOffset(int deltaCs) {
    final song = currentSong;
    if (song == null) return;
    _currentLyricOffsetCs += deltaCs;
    _lyricOffsetCs[_songKey(song)] = _currentLyricOffsetCs;
    _updateLyricIndex(force: true);
    notifyListeners();
    unawaited(_persistJsonMap('lyric_offsets', _lyricOffsetCs));
  }

  Future<void> _persistJsonMap(String key, Map<String, Object> map) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, jsonEncode(map));
  }

  void setStemVolume(String name, double v) {
    _engine.setStemVolume(name, v);
    notifyListeners();
    _schedulePersistPlaybackState();
  }

  void toggleMute(String name) {
    _engine.toggleMute(name);
    _applyAutoUnmute();
    notifyListeners();
    _schedulePersistPlaybackState();
  }

  /// Drives AudioEngine's fade based on whether the active lyric line is
  /// blank/instrumental. Mirrors desktop's `_auto_unmute_ramp`: only takes
  /// effect while vocals is muted and the feature is enabled; before the
  /// first lyric line (currentLyricIndex == -1) it never triggers.
  void _applyAutoUnmute() {
    if (!_autoUnmuteEnabled || !(_engine.muteStates['vocals'] ?? false)) {
      _engine.setAutoUnmuteGain(false);
      return;
    }
    final blank =
        _currentLyricIndex >= 0 &&
        _currentLyricIndex < _lyrics.length &&
        _lyrics[_currentLyricIndex].isBlankForAutoUnmute;
    _engine.setAutoUnmuteGain(blank);
  }

  void _updateLyricIndex({bool force = false}) {
    if (_lyrics.isEmpty) return;
    final offsetSecs = _currentLyricOffsetCs / 100.0;
    final currentSecs = positionNotifier.value.inMilliseconds / 1000.0;
    int newIdx = -1;
    for (int i = 0; i < _lyrics.length; i++) {
      if (currentSecs >= _lyrics[i].timeSeconds + offsetSecs) {
        newIdx = i;
      } else {
        break;
      }
    }
    if (newIdx != _currentLyricIndex || force) {
      _currentLyricIndex = newIdx;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _positionSub?.cancel();
    _playbackStateDebounce?.cancel();
    _lyricsScalePersist?.cancel();
    positionNotifier.dispose();
    _engine.dispose();
    super.dispose();
  }
}
