import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../constants/app_colors.dart';
import '../providers/player_provider.dart';
import '../services/audio_engine.dart';
import '../services/chords.dart';

/// Chord carousel above the lyrics (desktop's ChordCarouselWidget): key on
/// top, guitar diagram of the current chord on the left, previous / current /
/// next cards, and a bar that fills until the next change. Collapses to
/// nothing when the song has no `chords.json` or chords are turned off.
///
/// Follows [PlayerProvider.positionNotifier] itself, so chord changes never
/// go through notifyListeners() (see CLAUDE.md on keeping position out of it).
class ChordCarousel extends StatefulWidget {
  final double height;
  const ChordCarousel({super.key, this.height = 88});

  @override
  State<ChordCarousel> createState() => _ChordCarouselState();
}

class _ChordCarouselState extends State<ChordCarousel> {
  // ponytail: fixed guess at what SoLoud's position runs ahead of the
  // speaker (2048-frame mix buffer ≈ 46 ms plus the Android audio path).
  // Calibration knob: raise it if chords show before they're heard.
  static const _outputLatency = 0.05;

  /// Position poll interval in AudioEngine; a change closer than this gets
  /// its own timer so it isn't shown up to 100 ms late.
  static const _pollInterval = 0.1;

  PlayerProvider? _provider;
  double _t = 0;
  Timer? _edge;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final p = context.read<PlayerProvider>();
    if (p == _provider) return;
    _provider?.positionNotifier.removeListener(_onPosition);
    _provider = p..positionNotifier.addListener(_onPosition);
    _t = _secondsNow();
  }

  @override
  void dispose() {
    _edge?.cancel();
    _provider?.positionNotifier.removeListener(_onPosition);
    super.dispose();
  }

  double _secondsNow() => math.max(
    0,
    _provider!.positionNotifier.value.inMicroseconds / 1e6 - _outputLatency,
  );

  void _onPosition() {
    final p = _provider!;
    final t = _secondsNow();
    if (t != _t) setState(() => _t = t);
    _edge?.cancel();
    if (p.status != PlaybackStatus.playing) return;
    final chords = p.visibleChords;
    final next = chordIndexAt(chords, t) + 1;
    if (next >= chords.length) return;
    final wait = chords[next].start - t;
    if (wait >= _pollInterval) return;
    _edge = Timer(Duration(microseconds: (wait * 1e6).round()), () {
      if (mounted && p.status == PlaybackStatus.playing) {
        setState(() => _t = chords[next].start);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<PlayerProvider>();
    final chords = provider.visibleChords;
    final chart = provider.chords;
    if (chords.isEmpty || chart == null) return const SizedBox.shrink();

    final latin = provider.chordsLatin;
    final idx = chordIndexAt(chords, _t);
    String label(int i) => i >= 0 && i < chords.length
        ? formatChord(chords[i].label, latin: latin)
        : '';
    final current = idx >= 0 ? chords[idx].label : '';
    double progress = 0;
    if (idx >= 0) {
      final end = idx + 1 < chords.length
          ? chords[idx + 1].start
          : chart.duration;
      final span = end - chords[idx].start;
      if (span > 0) {
        progress = ((_t - chords[idx].start) / span).clamp(0.0, 1.0);
      }
    }

    final h = widget.height;
    final u = h / 112; // design units, laid out for 112 px like desktop
    final keyText = formatKey(chart.key, chart.mode, latin: latin);

    return LayoutBuilder(
      builder: (context, constraints) => Center(
        child: Container(
          width: math.min(constraints.maxWidth, h * 5),
          height: h,
          padding: EdgeInsets.all(10 * u),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF081E33), Color(0xFF16172E), Color(0xFF2B1039)],
            ),
            borderRadius: BorderRadius.circular(14 * u),
            border: Border.all(color: const Color(0x7D608FC2)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 18 * u,
                child: keyText.isEmpty
                    ? null
                    : Text(
                        '♪  Tonalidad: $keyText',
                        style: TextStyle(
                          color: const Color(0xFFA1B5D8),
                          fontSize: 12 * u,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
              ),
              SizedBox(height: 4 * u),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: 68 * u,
                      child: CustomPaint(
                        painter: _FretboardPainter(guitarVoicing(current), u),
                      ),
                    ),
                    SizedBox(width: 8 * u),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _card(label(idx - 1), false, u),
                                SizedBox(width: 7 * u),
                                _card(label(idx), true, u),
                                SizedBox(width: 7 * u),
                                _card(label(idx + 1), false, u),
                              ],
                            ),
                          ),
                          SizedBox(height: 6 * u),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(2 * u),
                            child: LinearProgressIndicator(
                              value: progress,
                              minHeight: math.max(3, 4 * u),
                              backgroundColor: const Color(0x28FFFFFF),
                              color: const Color(0xFFD75CE9),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _card(String text, bool current, double u) => Expanded(
    child: Container(
      alignment: Alignment.center,
      padding: EdgeInsets.symmetric(horizontal: 4 * u),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11 * u),
        gradient: current
            ? const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF8D279D), Color(0xFF392457)],
              )
            : null,
        color: current ? null : const Color(0xD7212241),
        border: Border.all(
          color: current ? const Color(0xFFDF65EF) : const Color(0x87725FA6),
          width: current ? math.max(1.5, 2 * u) : 1,
        ),
      ),
      // "C#dim" on a narrow card: shrink instead of clipping.
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          text,
          maxLines: 1,
          style: TextStyle(
            color: current ? Colors.white : const Color(0xFFB6A2D2),
            fontSize: (current ? 30 : 21) * u,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    ),
  );
}

/// Guitar diagram: 6 strings, a 4-fret window, × / ○ above the nut, and a bar
/// when the shape is a barre. Empty box for "no chord".
class _FretboardPainter extends CustomPainter {
  final List<int>? frets;
  final double u;
  _FretboardPainter(this.frets, this.u);

  @override
  void paint(Canvas canvas, Size size) {
    final area = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(area, Radius.circular(10 * u)),
      Paint()..color = const Color(0xC8232548),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(area.deflate(0.5), Radius.circular(10 * u)),
      Paint()
        ..style = PaintingStyle.stroke
        ..color = const Color(0x87766EB6),
    );
    final f = frets;
    if (f == null) return;

    final x0 = area.left + 14 * u, x1 = area.right - 8 * u;
    final xstep = (x1 - x0) / 5;
    final y0 = area.top + 16 * u;
    final fstep = (area.bottom - 6 * u - y0) / 4;
    final pressed = f.where((v) => v > 0);
    final start = pressed.isEmpty || pressed.reduce(math.max) <= 4
        ? 1
        : pressed.reduce(math.min);

    final string = Paint()..color = const Color(0xFF99A8C7);
    for (var i = 0; i < 6; i++) {
      final x = x0 + i * xstep;
      canvas.drawLine(Offset(x, y0), Offset(x, y0 + 4 * fstep), string);
    }
    for (var i = 0; i < 5; i++) {
      final y = y0 + i * fstep;
      final nut = i == 0 && start == 1;
      canvas.drawLine(
        Offset(x0, y),
        Offset(x1, y),
        Paint()
          ..color = const Color(0xFFD0C8EF)
          ..strokeWidth = nut ? math.max(2, 3 * u) : 1,
      );
    }
    if (start > 1) {
      final tp = TextPainter(
        text: TextSpan(
          text: '$start',
          style: TextStyle(color: const Color(0xFFC7B1EA), fontSize: 9 * u),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
        canvas,
        Offset(
          (x0 - area.left - 2 * u - tp.width) / 2,
          y0 + (fstep - tp.height) / 2,
        ),
      );
    }

    final dot = math.min(xstep, fstep) * 0.36;
    final first = f.indexWhere((v) => v >= 0);
    // Barre: first played string and high E on the same fret, no open
    // strings (open G starts and ends on 3 but isn't one).
    final barre =
        first >= 0 && f[first] > 0 && f[first] == f[5] && !f.contains(0)
        ? f[first]
        : 0;
    final fill = Paint()..color = const Color(0xFFDF61EF);
    if (barre > 0) {
      final y = y0 + (barre - start + 0.5) * fstep;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(
            x0 + first * xstep - dot,
            y - dot,
            x0 + 5 * xstep + dot,
            y + dot,
          ),
          Radius.circular(dot),
        ),
        fill,
      );
    }
    final markY = y0 - 8 * u;
    final mark = 3.2 * u;
    for (var i = 0; i < 6; i++) {
      final x = x0 + i * xstep;
      final v = f[i];
      if (v == -1) {
        final p = Paint()
          ..color = const Color(0xFF9BA7BF)
          ..strokeWidth = 1.2;
        canvas.drawLine(
          Offset(x - mark, markY - mark),
          Offset(x + mark, markY + mark),
          p,
        );
        canvas.drawLine(
          Offset(x - mark, markY + mark),
          Offset(x + mark, markY - mark),
          p,
        );
      } else if (v == 0) {
        canvas.drawCircle(
          Offset(x, markY),
          mark,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.3
            ..color = const Color(0xFFD6B8F4),
        );
      } else if (v != barre) {
        canvas.drawCircle(Offset(x, y0 + (v - start + 0.5) * fstep), dot, fill);
      }
    }
  }

  @override
  bool shouldRepaint(_FretboardPainter old) =>
      old.u != u || old.frets?.join() != frets?.join();
}

/// Opciones → Acordes: show/hide, notation, and the quick-change threshold.
Future<void> showChordSettingsSheet(BuildContext context) {
  final provider = context.read<PlayerProvider>();
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.black,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => ChangeNotifierProvider<PlayerProvider>.value(
      value: provider,
      child: const _ChordSettingsSheet(),
    ),
  );
}

class _ChordSettingsSheet extends StatelessWidget {
  const _ChordSettingsSheet();

  @override
  Widget build(BuildContext context) {
    final p = context.watch<PlayerProvider>();
    const label = TextStyle(color: Colors.white70, fontSize: 13);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              activeThumbColor: AppColors.accentPurple,
              title: const Text(
                'Mostrar acordes',
                style: TextStyle(color: Colors.white),
              ),
              subtitle: const Text(
                'Lee el chords.json que genera PlayIt Desktop',
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
              value: p.chordsEnabled,
              onChanged: p.setChordsEnabled,
            ),
            const SizedBox(height: 8),
            const Text('Notación', style: label),
            const SizedBox(height: 6),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Americana (C, Am)')),
                ButtonSegment(value: true, label: Text('Latina (Do, Lam)')),
              ],
              selected: {p.chordsLatin},
              onSelectionChanged: p.chordsEnabled
                  ? (s) => p.setChordsLatin(s.first)
                  : null,
            ),
            const SizedBox(height: 14),
            const Text('Ocultar cambios rápidos', style: label),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final s in chordMinChoices)
                  ChoiceChip(
                    label: Text(
                      s == 0
                          ? 'No ocultar'
                          : 'Menos de ${s.toString().replaceAll(RegExp(r'\.0$'), '')} s',
                    ),
                    selected: p.chordMinSeconds == s,
                    selectedColor: AppColors.accentPurple,
                    onSelected: p.chordsEnabled
                        ? (_) => p.setChordMinSeconds(s)
                        : null,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
