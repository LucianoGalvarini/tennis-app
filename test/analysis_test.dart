import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:tenis_app/analysis.dart';

/// Synthetic rally: ball oscillates between racket (low, large) and wall
/// (high, small) with a 1.5 s period, plus a static fake ball on the wall.
List<List<Ball>> fakeRally({double fps = 30, double seconds = 20}) {
  final period = 1.5 * fps;
  return [
    for (var i = 0; i < fps * seconds; i++)
      () {
        // 0 at racket, 1 at wall (triangle wave: ball flies at constant speed).
        final ph = (i % period) / period;
        final d = ph < 0.5 ? ph * 2 : 2 - ph * 2;
        return [
          Ball(900 - 400 * d, 800 - 400 * d, 30 - 15 * d, 0.6),
          const Ball(200, 300, 14, 0.7), // graffiti mark
        ];
      }()
  ];
}

void main() {
  test('finds one stroke per rally with sane speed', () {
    final r = analyzeRally(fakeRally(),
        fps: 30, width: 1920, height: 1080, wallDistanceM: 8);
    expect(r.periodSec, closeTo(1.5, 0.1));
    // 20 s / 1.5 s = 13 rallies; the first and last may be cut off.
    expect(r.strokes.length, inInclusiveRange(11, 13));
    // 8 m in 0.75 s ~ 38 km/h plus lateral legs.
    for (final s in r.strokes) {
      expect(s.speedKmh, inInclusiveRange(35, 60));
      expect(s.impactT - s.t, closeTo(22.5, 2));
    }
  });

  test('static detections are dropped', () {
    final f = dropStatic(fakeRally(seconds: 3), cell: 30, minRun: 30);
    expect(f.every((b) => b.every((x) => x.x != 200)), isTrue);
    expect(f.every((b) => b.length == 1), isTrue);
  });

  test('homography maps quad corners to unit square', () {
    final q = [
      const Point(100.0, 50.0),
      const Point(500.0, 80.0),
      const Point(520.0, 300.0),
      const Point(90.0, 280.0)
    ];
    final h = homographyToUnit(q);
    final c = applyHomography(h, 520, 300);
    expect(c.x, closeTo(1, 1e-9));
    expect(c.y, closeTo(1, 1e-9));
    expect(applyHomography(h, 100, 50).x, closeTo(0, 1e-9));
  });

  test('forehand/backhand by hitting shoulder side', () {
    // Right-hander, right shoulder at larger x.
    expect(classifySide(400, 200, 300, true), StrokeSide.forehand);
    expect(classifySide(100, 200, 300, true), StrokeSide.backhand);
    expect(classifySide(100, 200, 300, false), StrokeSide.forehand);
  });
}
