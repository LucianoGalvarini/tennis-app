import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

import 'analysis.dart';
import 'pipeline.dart';

Color sideColor(StrokeSide? s) => switch (s) {
  StrokeSide.forehand => const Color(0xFF2E7D32),
  StrokeSide.backhand => const Color(0xFF1565C0),
  null => Colors.grey,
};

/// Plays the analysed video with skeleton, ball trail and wall marks drawn on
/// top, and stats below that count up as the video plays.
class ResultsScreen extends StatefulWidget {
  final Session session;
  const ResultsScreen(this.session, {super.key});
  @override
  State<ResultsScreen> createState() => _ResultsScreenState();
}

class _ResultsScreenState extends State<ResultsScreen>
    with SingleTickerProviderStateMixin {
  late final VideoPlayerController _c;
  late final Ticker _ticker;
  final _frame = ValueNotifier<int>(0);
  // video_player reports position every 100 ms; interpolate in between so
  // the overlay moves every frame.
  Duration _lastPos = Duration.zero;
  final _sinceLast = Stopwatch();
  double _speed = 1;

  @override
  void initState() {
    super.initState();
    _c = VideoPlayerController.file(File(widget.session.video.path))
      ..addListener(_onVideo)
      ..setLooping(true)
      ..initialize().then((_) {
        if (mounted) setState(() {});
        _c.play();
      });
    _ticker = createTicker(_onTick)..start();
  }

  void _onVideo() {
    if (_c.value.position != _lastPos) {
      _lastPos = _c.value.position;
      _sinceLast
        ..reset()
        ..start();
    }
  }

  void _onTick(Duration _) {
    var us = _lastPos.inMicroseconds.toDouble();
    if (_c.value.isPlaying) us += _sinceLast.elapsedMicroseconds * _speed;
    final v = widget.session.video;
    _frame.value = (us * v.fps / 1e6).floor().clamp(0, v.count - 1);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _c.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    return Scaffold(
      appBar: AppBar(title: const Text('Resultados')),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.5,
              ),
              child: _c.value.isInitialized
                  ? AspectRatio(
                      aspectRatio: _c.value.aspectRatio,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          VideoPlayer(_c),
                          ValueListenableBuilder(
                            valueListenable: _frame,
                            builder: (_, f, _) =>
                                CustomPaint(painter: _OverlayPainter(s, f)),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox(
                      height: 200,
                      child: Center(child: CircularProgressIndicator()),
                    ),
            ),
            Row(
              children: [
                IconButton(
                  icon: Icon(
                    _c.value.isPlaying ? Icons.pause : Icons.play_arrow,
                  ),
                  onPressed: () => setState(
                    () => _c.value.isPlaying ? _c.pause() : _c.play(),
                  ),
                ),
                Expanded(
                  child: VideoProgressIndicator(_c, allowScrubbing: true),
                ),
                TextButton(
                  onPressed: () {
                    _speed = _speed == 1 ? 0.5 : (_speed == 0.5 ? 0.25 : 1);
                    _c.setPlaybackSpeed(_speed);
                    setState(() {});
                  },
                  child: Text('${_speed}x'),
                ),
              ],
            ),
            Expanded(
              child: ValueListenableBuilder(
                valueListenable: _frame,
                builder: (_, f, _) => _LiveStats(s, f),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

const _bones = [
  (5, 6), (5, 7), (7, 9), (6, 8), (8, 10), (5, 11), (6, 12), //
  (11, 12), (11, 13), (13, 15), (12, 14), (14, 16),
];

class _OverlayPainter extends CustomPainter {
  final Session s;
  final int f;
  _OverlayPainter(this.s, this.f);

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / s.video.width, sy = size.height / s.video.height;
    Offset at(double x, double y) => Offset(x * sx, y * sy);

    final pose = poseAt(s.poses, f.toDouble());
    if (pose != null) {
      final bone = Paint()
        ..color = Colors.white
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      for (final (a, b) in _bones) {
        if (pose[a].$3 > 0.3 && pose[b].$3 > 0.3) {
          canvas.drawLine(
            at(pose[a].$1, pose[a].$2),
            at(pose[b].$1, pose[b].$2),
            bone,
          );
        }
      }
      for (final k in pose.skip(5)) {
        if (k.$3 > 0.3) {
          canvas.drawCircle(at(k.$1, k.$2), 3, Paint()..color = Colors.white);
        }
      }
    }

    // Ball trail over the last 12 frames, yellow (old) to red (now).
    final track = s.rally.track;
    const trail = 12;
    for (var j = max(0, f - trail); j < f && j + 1 < track.length; j++) {
      final a = track[j], b = track[j + 1];
      if (a == null || b == null) continue;
      final age = (f - j) / trail;
      canvas.drawLine(
        at(a.x, a.y),
        at(b.x, b.y),
        Paint()
          ..color = Color.lerp(
            Colors.red,
            Colors.yellow,
            age,
          )!.withValues(alpha: 1 - age * 0.7)
          ..strokeWidth = 4
          ..strokeCap = StrokeCap.round,
      );
    }
    final ball = f < track.length ? track[f] : null;
    if (ball != null) {
      canvas.drawCircle(
        at(ball.x, ball.y),
        max(10, (ball.size ?? 0) * sx * 0.8),
        Paint()
          ..color = const Color(0xFF3D5AFE)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5,
      );
    }

    // Numbered marks where each shot hit the wall (camera is assumed still).
    for (final (i, st) in s.rally.strokes.indexed) {
      if (st.impactT > f) break;
      final c = at(st.impactX, st.impactY);
      canvas.drawCircle(
        c,
        10,
        Paint()..color = Colors.white.withValues(alpha: 0.85),
      );
      canvas.drawCircle(
        c,
        10,
        Paint()
          ..color = sideColor(st.side)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      _label(canvas, '${i + 1}', c, size: 10);
    }
  }

  @override
  bool shouldRepaint(_OverlayPainter old) => old.f != f;
}

/// Stats for the strokes whose wall impact has already happened at frame [f].
class _LiveStats extends StatelessWidget {
  final Session s;
  final int f;
  const _LiveStats(this.s, this.f);

  @override
  Widget build(BuildContext context) {
    final all = s.rally.strokes;
    if (all.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'No se detectaron golpes. Probá con la cámara fija al costado, '
          'buena luz y la pelota visible en todo el recorrido.',
        ),
      );
    }
    final done = all.where((e) => e.impactT <= f).toList();
    final fh = done.where((e) => e.side == StrokeSide.forehand);
    final bh = done.where((e) => e.side == StrokeSide.backhand);
    String avg(Iterable<Stroke> x) => x.isEmpty
        ? '--'
        : (x.map((e) => e.speedKmh).reduce((a, b) => a + b) / x.length)
              .round()
              .toString();
    final peak = done.isEmpty
        ? '--'
        : done.map((e) => e.speedKmh).reduce(max).round().toString();
    final last = done.isEmpty ? '--' : done.last.speedKmh.round().toString();
    final top = all.map((e) => e.speedKmh).reduce(max) * 1.15;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Tile('golpes', '${done.length}'),
            _Tile('drive / revés', '${fh.length} / ${bh.length}'),
            _Tile(
              'velocidad',
              '$last km/h',
              sub: 'máx $peak\ndrive ${avg(fh)} · revés ${avg(bh)}',
            ),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _Panel(
                'velocidad por golpe',
                SizedBox(
                  height: 120,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: _BarsPainter(done, all.length, top),
                  ),
                ),
              ),
            ),
            Expanded(
              child: _Panel(
                'dónde pegó',
                SizedBox(
                  height: 120,
                  width: double.infinity,
                  child: CustomPaint(painter: _PlacementPainter(done)),
                ),
              ),
            ),
          ],
        ),
        const _Legend(),
        Text(
          'Ritmo: un golpe cada ${s.rally.periodSec.toStringAsFixed(2)} s',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _Tile extends StatelessWidget {
  final String label, value;
  final String? sub;
  const _Tile(this.label, this.value, {this.sub});
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Expanded(
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: t.labelSmall),
              FittedBox(child: Text(value, style: t.headlineSmall)),
              if (sub != null) Text(sub!, style: t.labelSmall),
            ],
          ),
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  final String title;
  final Widget child;
  const _Panel(this.title, this.child);
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.labelSmall),
          const SizedBox(height: 6),
          child,
        ],
      ),
    ),
  );
}

class _Legend extends StatelessWidget {
  const _Legend();
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final (s, t) in [
          (StrokeSide.forehand, 'drive'),
          (StrokeSide.backhand, 'revés'),
          (null, 'sin clasificar'),
        ]) ...[
          Icon(Icons.circle, size: 12, color: sideColor(s)),
          Text(' $t   '),
        ],
      ],
    ),
  );
}

void _label(
  Canvas c,
  String text,
  Offset center, {
  Color color = Colors.black,
  double size = 11,
}) {
  final tp = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(color: color, fontSize: size),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  tp.paint(c, center - Offset(tp.width / 2, tp.height / 2));
}

/// Bars for [s]; slots and scale are fixed to the whole session so bars don't jump.
class _BarsPainter extends CustomPainter {
  final List<Stroke> s;
  final int slots;
  final double top;
  _BarsPainter(this.s, this.slots, this.top);

  @override
  void paint(Canvas canvas, Size size) {
    final slot = size.width / slots, h = size.height - 14;
    canvas.drawLine(
      Offset(0, h),
      Offset(size.width, h),
      Paint()..color = Colors.black26,
    );
    for (final (i, e) in s.indexed) {
      final bh = h * e.speedKmh / top;
      canvas.drawRect(
        Rect.fromLTWH(i * slot + slot * 0.15, h - bh, slot * 0.7, bh),
        Paint()..color = sideColor(e.side),
      );
      _label(
        canvas,
        '${e.speedKmh.round()}',
        Offset(i * slot + slot / 2, h - bh - 7),
        size: 9,
      );
      _label(
        canvas,
        '${i + 1}',
        Offset(i * slot + slot / 2, h + 7),
        color: Colors.grey,
        size: 9,
      );
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) => old.s.length != s.length;
}

class _PlacementPainter extends CustomPainter {
  final List<Stroke> s;
  _PlacementPainter(this.s);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = Colors.black54
        ..style = PaintingStyle.stroke,
    );
    for (final (i, e) in s.indexed) {
      final c = Offset(
        e.placement.x.clamp(0, 1) * size.width,
        e.placement.y.clamp(0, 1) * size.height,
      );
      canvas.drawCircle(
        c,
        9,
        Paint()
          ..color = sideColor(e.side)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      _label(canvas, '${i + 1}', c, size: 9);
    }
  }

  @override
  bool shouldRepaint(_PlacementPainter old) => old.s.length != s.length;
}
