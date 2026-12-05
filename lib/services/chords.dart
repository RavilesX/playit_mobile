import 'dart:convert';
import 'dart:typed_data';

/// Chords of a song, read from the `chords.json` PlayIt Desktop writes next
/// to `lyrics.lrc` (desktop's `chords.py`). Mobile only reads: detection runs
/// on the PC (ONNX model over bass + other), never here.
///
/// File shape:
///     {"v": 1, "key": "G", "mode": "major", "duration": 215.3,
///      "chords": [[0.0, "N"], [1.86, "G"], [5.57, "C"]]}
///
/// Each entry is [start second, label]; a chord lasts until the next one
/// starts, the last one until `duration`. Labels are in American notation and
/// already spelled for the key ("Bb" in F major); Latin notation is display
/// only ([formatChord]). "N" = no chord.
///
/// Pure functions, unit-tested.

typedef Chord = ({double start, String label});

const noChord = 'N';

/// Below this a chord change is too fast to move the hand (and is usually a
/// bass embellishment, not a real change) — desktop's DISPLAY_MIN_CHORD_S.
const defaultChordMinSeconds = 0.8;

/// Choices for "Ocultar cambios rápidos" (0 = hide nothing), same as desktop.
const chordMinChoices = [0.0, 0.5, 0.8, 1.0, 1.5];

class ChordChart {
  final String key;
  final String mode;
  final double duration;
  final List<Chord> chords;

  const ChordChart({
    required this.key,
    required this.mode,
    required this.duration,
    required this.chords,
  });
}

/// Parses `chords.json` bytes. Null when missing, corrupt, or chordless.
///
/// Never throws: it runs on every song switch. Malformed entries are dropped
/// instead of rejecting the whole file (it may have been hand-edited), and the
/// result is sorted by time (desktop's `read_chords`).
ChordChart? parseChordsBytes(Uint8List? bytes) {
  if (bytes == null) return null;
  Object? data;
  try {
    data = jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } catch (_) {
    return null;
  }
  if (data is! Map) return null;
  final raw = data['chords'];
  final chords = <Chord>[
    if (raw is List)
      for (final e in raw)
        if (e is List &&
            e.length >= 2 &&
            e[0] is num &&
            (e[0] as num) >= 0 &&
            e[1] is String &&
            (e[1] as String).isNotEmpty)
          (start: (e[0] as num).toDouble(), label: e[1] as String),
  ]..sort((a, b) => a.start.compareTo(b.start));
  if (chords.isEmpty) return null;
  final duration = data['duration'];
  return ChordChart(
    key: data['key'] is String ? data['key'] as String : '',
    mode: data['mode'] == 'minor' ? 'minor' : 'major',
    duration: duration is num ? duration.toDouble() : 0.0,
    chords: chords,
  );
}

/// Drops chords shorter than [minSeconds]: the previous one keeps sounding in
/// their place, and equal neighbours left side by side are merged. Display
/// only — the file is never touched (desktop's `hide_short_chords`).
List<Chord> hideShortChords(
  List<Chord> chords,
  double duration, [
  double minSeconds = defaultChordMinSeconds,
]) {
  final out = <Chord>[];
  for (var i = 0; i < chords.length; i++) {
    final c = chords[i];
    final isLast = i + 1 == chords.length;
    final end = isLast ? duration : chords[i + 1].start;
    // Unknown duration (0): the last chord's length can't be judged, keep it.
    if (end - c.start < minSeconds && (!isLast || duration > c.start)) continue;
    if (out.isEmpty || out.last.label != c.label) out.add(c);
  }
  return out;
}

/// Index of the chord sounding at [t] seconds, -1 before the first one.
/// Stateless, so a seek needs nothing special.
int chordIndexAt(List<Chord> chords, double t) {
  // bisect_right over the start times, minus one.
  var lo = 0, hi = chords.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (chords[mid].start <= t) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo - 1;
}

final _labelRe = RegExp(r'^([A-G])([#b]*)(.*)$');
const _pitchClass = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
const _latin = {
  'C': 'Do',
  'D': 'Re',
  'E': 'Mi',
  'F': 'Fa',
  'G': 'Sol',
  'A': 'La',
  'B': 'Si',
};

/// Qualities `chords.json` can carry: triads and sevenths.
const _qualities = {'', 'm', 'dim', 'aug', '7', 'maj7', 'm7', 'm7b5', 'dim7'};

/// "F#m" → (root: 6, quality: "m"). Null for "no chord" or anything
/// unreadable.
({int root, String quality})? parseChordLabel(String label) {
  final m = _labelRe.firstMatch(label.trim());
  if (m == null) return null;
  final acc = m.group(2)!;
  final root =
      (_pitchClass[m.group(1)]! +
          '#'.allMatches(acc).length -
          'b'.allMatches(acc).length) %
      12;
  final quality = m.group(3)!;
  return _qualities.contains(quality) ? (root: root, quality: quality) : null;
}

/// Display text: "N" → "—"; in Latin notation "F#m" → "Fa#m".
String formatChord(String label, {bool latin = false}) {
  if (label.isEmpty || label == noChord) return '—';
  if (!latin) return label;
  final m = _labelRe.firstMatch(label);
  if (m == null) return label;
  return _latin[m.group(1)]! + m.group(2)! + m.group(3)!;
}

/// ("G", "major") → "G"; ("E", "minor") → "Em" (or "Mim").
String formatKey(String key, String mode, {bool latin = false}) {
  if (key.isEmpty) return '';
  return formatChord(key + (mode == 'minor' ? 'm' : ''), latin: latin);
}

// Guitar fingerings (low E → high E; -1 = muted, 0 = open). Open shapes for
// the chords that have one; everything else comes from movable barre shapes
// transposed from E (root on 6th string) or A (root on 5th).
const _openVoicings = <(int, String), List<int>>{
  (0, ''): [-1, 3, 2, 0, 1, 0], // C
  (2, ''): [-1, -1, 0, 2, 3, 2], // D
  (2, 'm'): [-1, -1, 0, 2, 3, 1], // Dm
  (7, ''): [3, 2, 0, 0, 0, 3], // G
  (0, '7'): [-1, 3, 2, 3, 1, 0], // C7
  (2, '7'): [-1, -1, 0, 2, 1, 2], // D7
  (7, '7'): [3, 2, 0, 0, 0, 1], // G7
  (11, '7'): [-1, 2, 1, 2, 0, 2], // B7
  (0, 'maj7'): [-1, 3, 2, 0, 0, 0], // Cmaj7
  (2, 'maj7'): [-1, -1, 0, 2, 2, 2], // Dmaj7
  (5, 'maj7'): [-1, -1, 3, 2, 1, 0], // Fmaj7
  (7, 'maj7'): [3, 2, 0, 0, 0, 2], // Gmaj7
  (2, 'm7'): [-1, -1, 0, 2, 1, 1], // Dm7
};

/// quality → [(shape root, frets), ...]; transposed to any root.
const _movable = <String, List<(int, List<int>)>>{
  '': [
    (4, [0, 2, 2, 1, 0, 0]),
    (9, [-1, 0, 2, 2, 2, 0]),
  ],
  'm': [
    (4, [0, 2, 2, 0, 0, 0]),
    (9, [-1, 0, 2, 2, 1, 0]),
  ],
  'dim': [
    (9, [-1, 0, 1, 2, 1, -1]),
  ],
  'aug': [
    (4, [0, -1, 2, 1, 1, 0]),
  ],
  '7': [
    (4, [0, 2, 0, 1, 0, 0]),
    (9, [-1, 0, 2, 0, 2, 0]),
  ],
  'maj7': [
    (4, [0, 2, 1, 1, 0, 0]),
    (9, [-1, 0, 2, 1, 2, 0]),
  ],
  'm7': [
    (4, [0, 2, 0, 0, 0, 0]),
    (9, [-1, 0, 2, 0, 1, 0]),
  ],
  'm7b5': [
    (9, [-1, 0, 1, 0, 1, -1]),
    (7, [3, -1, 3, 3, 2, -1]),
  ],
  'dim7': [
    (0, [-1, 3, 4, 2, 4, -1]),
  ],
};

/// "F#m" → [2, 4, 4, 2, 2, 2]; null for no chord or an unreadable label.
/// Of the movable shapes, picks the lowest position (dropping an octave
/// when it fits) — desktop's `guitar_voicing`.
List<int>? guitarVoicing(String label) {
  if (label.isEmpty || label == noChord) return null;
  final parsed = parseChordLabel(label);
  if (parsed == null) return null;
  final open = _openVoicings[(parsed.root, parsed.quality)];
  if (open != null) return open;
  List<int>? best;
  var bestMax = 1 << 30;
  for (final (base, shape) in _movable[parsed.quality]!) {
    final lowest = shape.where((f) => f >= 0).reduce((a, b) => a < b ? a : b);
    final up = (parsed.root - base) % 12;
    for (final shift in [up, up - 12]) {
      if (lowest + shift < 0) continue;
      final frets = [for (final f in shape) f >= 0 ? f + shift : -1];
      final top = frets.reduce((a, b) => a > b ? a : b);
      if (top < bestMax) {
        best = frets;
        bestMax = top;
      }
    }
  }
  return best;
}
