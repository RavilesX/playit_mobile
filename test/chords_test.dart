import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:playit_mobile/services/chords.dart';

Uint8List _bytes(Object json) =>
    Uint8List.fromList(utf8.encode(jsonEncode(json)));

List<Chord> _c(List<(num, String)> raw) => [
  for (final (t, l) in raw) (start: t.toDouble(), label: l),
];

void main() {
  group('parseChordsBytes', () {
    test('null si falta, está corrupto o no es un objeto', () {
      expect(parseChordsBytes(null), isNull);
      expect(
        parseChordsBytes(Uint8List.fromList(utf8.encode('{roto'))),
        isNull,
      );
      expect(parseChordsBytes(_bytes([1, 2])), isNull);
      expect(parseChordsBytes(_bytes({'chords': []})), isNull);
    });

    test('descarta entradas mal formadas y ordena por tiempo', () {
      final chart = parseChordsBytes(
        _bytes({
          'key': 'G',
          'mode': 'major',
          'duration': 8,
          'chords': [
            [5.0, 'D'],
            ['x', 'C'],
            [1.0],
            [-1, 'E'],
            [0.0, 'G'],
            [2.0, ''],
            'basura',
          ],
        }),
      )!;
      expect(chart.chords, _c([(0, 'G'), (5, 'D')]));
      expect(chart.key, 'G');
      expect(chart.duration, 8.0);
    });
  });

  test('chordIndexAt en los bordes', () {
    final c = _c([(0, 'G'), (2.5, 'C'), (5, 'D')]);
    for (final (t, expected) in [
      (-0.1, -1),
      (0.0, 0),
      (2.49, 0),
      (2.5, 1),
      (4.99, 1),
      (5.0, 2),
      (999.0, 2),
    ]) {
      expect(chordIndexAt(c, t), expected, reason: 't=$t');
    }
    expect(chordIndexAt(const [], 3), -1);
  });

  test('hideShortChords', () {
    // A dura 0.3 s: se oculta y G sigue hasta C
    expect(
      hideShortChords(_c([(0, 'G'), (2, 'A'), (2.3, 'C'), (5, 'D')]), 8),
      _c([(0, 'G'), (2.3, 'C'), (5, 'D')]),
    );
    // G-A-G corto: queda un solo G continuo
    expect(
      hideShortChords(_c([(0, 'G'), (2, 'A'), (2.3, 'G'), (4, 'C')]), 6),
      _c([(0, 'G'), (4, 'C')]),
    );
    // Último acorde corto al final de la canción: también fuera
    expect(hideShortChords(_c([(0, 'G'), (5.7, 'C')]), 6), _c([(0, 'G')]));
    // Sin duración conocida el último se respeta
    expect(
      hideShortChords(_c([(0, 'G'), (5.7, 'C')]), 0),
      _c([(0, 'G'), (5.7, 'C')]),
    );
    // "No ocultar"
    expect(
      hideShortChords(_c([(0, 'G'), (2, 'A'), (2.3, 'C')]), 6, 0),
      _c([(0, 'G'), (2, 'A'), (2.3, 'C')]),
    );
  });

  test('formatChord / formatKey en ambas notaciones', () {
    expect(formatChord('F#m'), 'F#m');
    expect(formatChord('F#m', latin: true), 'Fa#m');
    expect(formatChord('Bb', latin: true), 'Sib');
    expect(formatChord('G', latin: true), 'Sol');
    expect(formatChord('Bdim', latin: true), 'Sidim');
    expect(formatChord('N'), '—');
    expect(formatKey('E', 'minor', latin: true), 'Mim');
    expect(formatKey('', 'major'), '');
  });

  test('guitarVoicing', () {
    expect(guitarVoicing('C'), [-1, 3, 2, 0, 1, 0]); // abierta
    expect(guitarVoicing('F'), [1, 3, 3, 2, 1, 1]); // cejilla forma Mi
    expect(guitarVoicing('Bb'), [-1, 1, 3, 3, 3, 1]); // cejilla forma La
    expect(guitarVoicing('F#m'), [2, 4, 4, 2, 2, 2]);
    expect(guitarVoicing('Gbm'), [2, 4, 4, 2, 2, 2]);
    expect(guitarVoicing('Bdim'), [-1, 2, 3, 4, 3, -1]);
    expect(guitarVoicing('Caug'), [8, -1, 10, 9, 9, 8]);
    expect(guitarVoicing('Em'), [0, 2, 2, 0, 0, 0]);
    expect(guitarVoicing('G7'), [3, 2, 0, 0, 0, 1]);
    expect(guitarVoicing('F#m7'), [2, 4, 2, 2, 2, 2]);
    expect(guitarVoicing('Bbmaj7'), [-1, 1, 3, 2, 3, 1]);
    expect(guitarVoicing('F#m7b5'), [2, -1, 2, 2, 1, -1]);
    expect(guitarVoicing('Bdim7'), [-1, 2, 3, 1, 3, -1]);
    expect(guitarVoicing('N'), isNull);
    expect(guitarVoicing(''), isNull);
    // Todo acorde que puede venir en chords.json tiene diagrama
    for (final root in [
      'C',
      'C#',
      'Db',
      'D',
      'Eb',
      'E',
      'F',
      'F#',
      'G',
      'Ab',
      'A',
      'Bb',
      'B',
    ]) {
      for (final q in [
        '',
        'm',
        'dim',
        'aug',
        '7',
        'maj7',
        'm7',
        'm7b5',
        'dim7',
      ]) {
        final frets = guitarVoicing(root + q);
        expect(frets, isNotNull, reason: root + q);
        expect(frets!.length, 6);
        expect(frets.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(14));
      }
    }
  });
}
