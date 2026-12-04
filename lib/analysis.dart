// Pure-Dart rally analysis: ball tracking, stroke/impact detection, speed,
// placement and forehand/backhand. Follows the approach of
// https://github.com/collidingScopes/tennis-cv (steps 5-9).
import 'dart:math';

const ballDiameterM = 0.067;

/// One ball detection in frame pixel coordinates.
class Ball {
  final double x, y, size, conf;
  const Ball(this.x, this.y, this.size, this.conf);
}

/// Tracked ball position. [size] is null when the tracker coasted.
class TrackPoint {
  final double x, y;
  final double? size;
  const TrackPoint(this.x, this.y, this.size);
}

enum StrokeSide { forehand, backhand }

class Stroke {
  /// Fractional frame index of racket contact and wall impact.
  final double t, impactT;
  final double ballX, ballY;

  /// Wall impact in frame pixels, for drawing the mark on the video.
  final double impactX, impactY;
  final double speedKmh;

  /// Impact position in the target area, 0..1 on both axes.
  final Point<double> placement;
  StrokeSide? side;
  Stroke(this.t, this.impactT, this.ballX, this.ballY, this.impactX,
      this.impactY, this.speedKmh, this.placement);
}

class RallyResult {
  final List<Stroke> strokes;
  final double periodSec;
  final List<TrackPoint?> track;
  const RallyResult(this.strokes, this.periodSec, this.track);
}

/// Drops detections that sit in the same spot for [minRun]+ frames:
/// a moving ball cannot do that, so it is scenery.
List<List<Ball>> dropStatic(List<List<Ball>> frames,
    {required double cell, required int minRun}) {
  int key(Ball b) => (b.x ~/ cell) * 100000 + (b.y ~/ cell);
  final seen = <int, List<int>>{};
  for (var i = 0; i < frames.length; i++) {
    for (final k in {for (final b in frames[i]) key(b)}) {
      (seen[k] ??= []).add(i);
    }
  }
  final bad = <(int, int)>{};
  seen.forEach((k, idx) {
    var s = 0;
    for (var j = 1; j <= idx.length; j++) {
      if (j == idx.length || idx[j] - idx[j - 1] > 2) {
        if (idx[j - 1] - idx[s] + 1 >= minRun) {
          for (var m = s; m < j; m++) {
            bad.add((idx[m], k));
          }
        }
        s = j;
      }
    }
  });
  return [
    for (var i = 0; i < frames.length; i++)
      [for (final b in frames[i]) if (!bad.contains((i, key(b)))) b]
  ];
}

/// Constant-velocity Kalman filter on one axis.
class _Kf {
  double p, v = 0, p00 = 100, p01 = 0, p11 = 100;
  _Kf(this.p);

  void predict(double q) {
    p += v;
    final n00 = p00 + 2 * p01 + p11 + q / 4, n01 = p01 + p11 + q / 2;
    p11 += q;
    p00 = n00;
    p01 = n01;
  }

  void update(double z, double r) {
    final s = p00 + r, k0 = p00 / s, k1 = p01 / s, e = z - p;
    p += k0 * e;
    v += k1 * e;
    p11 -= k1 * p01;
    p01 *= 1 - k0;
    p00 *= 1 - k0;
  }
}

/// Ball tracker: nearest-to-prediction association, asymmetric start/keep
/// thresholds, coasting up to [maxCoast] frames, killed when out of frame.
List<TrackPoint?> trackBall(List<List<Ball>> frames,
    {required double width,
    required double height,
    double startConf = 0.35,
    double keepConf = 0.1,
    int maxCoast = 8}) {
  final out = List<TrackPoint?>.filled(frames.length, null);
  final q = pow(width * 0.015, 2).toDouble(), r = pow(width * 0.004, 2).toDouble();
  final gate = width * 0.08;
  _Kf? kx, ky;
  var miss = 0;
  for (var i = 0; i < frames.length; i++) {
    Ball? pick;
    if (kx != null) {
      kx.predict(q);
      ky!.predict(q);
      var best = gate * (1 + miss * 0.5);
      for (final b in frames[i]) {
        final d = sqrt(pow(b.x - kx.p, 2) + pow(b.y - ky.p, 2));
        if (b.conf >= keepConf && d < best) {
          best = d;
          pick = b;
        }
      }
      if (pick == null) {
        miss++;
        final outside = kx.p < 0 || kx.p > width || ky.p < 0 || ky.p > height;
        if (miss > maxCoast || outside) {
          kx = ky = null;
        } else {
          out[i] = TrackPoint(kx.p, ky.p, null);
          continue;
        }
      }
    }
    if (kx == null) {
      for (final b in frames[i]) {
        if (b.conf >= startConf && (pick == null || b.conf > pick.conf)) pick = b;
      }
      if (pick == null) continue;
      kx = _Kf(pick.x);
      ky = _Kf(pick.y);
    } else {
      kx.update(pick!.x, r);
      ky!.update(pick.y, r);
    }
    miss = 0;
    out[i] = TrackPoint(kx.p, ky.p, pick.size);
  }
  return out;
}

/// Fills NaN gaps by linear interpolation; edges hold the nearest value.
List<double> _fill(List<double> a) {
  final known = [for (var i = 0; i < a.length; i++) if (!a[i].isNaN) i];
  if (known.isEmpty) return a;
  final o = [...a];
  for (var i = 0; i < o.length; i++) {
    if (!o[i].isNaN) continue;
    final nxt = known.indexWhere((k) => k > i);
    if (nxt <= 0) {
      o[i] = a[known[nxt == 0 ? 0 : known.length - 1]];
    } else {
      final k0 = known[nxt - 1], k1 = known[nxt];
      o[i] = a[k0] + (a[k1] - a[k0]) * (i - k0) / (k1 - k0);
    }
  }
  return o;
}

List<double> _z(List<double> a) {
  final m = a.reduce((x, y) => x + y) / a.length;
  final sd = sqrt(a.map((x) => (x - m) * (x - m)).reduce((x, y) => x + y) / a.length);
  return [for (final x in a) sd == 0 ? 0 : (x - m) / sd];
}

double _median(List<double> a) {
  final s = [...a]..sort();
  return s.isEmpty ? double.nan : s[s.length ~/ 2];
}

/// First autocorrelation peak of [sig], in frames.
double rallyPeriod(List<double> sig, double fps) {
  final n = sig.length;
  final m = sig.reduce((x, y) => x + y) / n;
  double ac(int l) {
    var s = 0.0;
    for (var i = 0; i + l < n; i++) {
      s += (sig[i] - m) * (sig[i + l] - m);
    }
    return s / (n - l);
  }

  final lo = max(2, (0.4 * fps).round()), hi = min(n - 2, (4 * fps).round());
  for (var l = lo; l < hi; l++) {
    final c = ac(l);
    if (c > 0 && c > ac(l - 1) && c >= ac(l + 1)) return l.toDouble();
  }
  return 1.5 * fps;
}

/// Local maxima of [s], greedily kept at least [minSep] frames apart.
List<int> _peaks(List<double> s, double minSep) {
  final c = [
    for (var i = 1; i < s.length - 1; i++)
      if (s[i] > s[i - 1] && s[i] >= s[i + 1]) i
  ]..sort((a, b) => s[b].compareTo(s[a]));
  final kept = <int>[];
  for (final i in c) {
    if (kept.every((k) => (k - i).abs() >= minSep)) kept.add(i);
  }
  return kept..sort();
}

/// Sub-frame turning point from a parabola through 3 samples.
double _subFrame(List<double> s, int i) {
  final a = s[i - 1], b = s[i], c = s[i + 1], den = a - 2 * b + c;
  return i + (den == 0 ? 0 : (0.5 * (a - c) / den).clamp(-0.5, 0.5));
}

double _at(List<double> a, double t) {
  final i = t.floor().clamp(0, a.length - 1), j = min(i + 1, a.length - 1);
  return a[i] + (a[j] - a[i]) * (t - i);
}

/// 3x3 homography mapping the 4 [quad] corners (TL, TR, BR, BL) to the unit square.
List<double> homographyToUnit(List<Point<double>> quad) {
  const dst = [Point(0.0, 0.0), Point(1.0, 0.0), Point(1.0, 1.0), Point(0.0, 1.0)];
  final m = <List<double>>[];
  for (var k = 0; k < 4; k++) {
    final x = quad[k].x, y = quad[k].y, u = dst[k].x, v = dst[k].y;
    m.add([x, y, 1, 0, 0, 0, -u * x, -u * y, u]);
    m.add([0, 0, 0, x, y, 1, -v * x, -v * y, v]);
  }
  for (var c = 0; c < 8; c++) {
    var p = c;
    for (var r = c + 1; r < 8; r++) {
      if (m[r][c].abs() > m[p][c].abs()) p = r;
    }
    final t = m[c];
    m[c] = m[p];
    m[p] = t;
    for (var r = 0; r < 8; r++) {
      if (r == c) continue;
      final f = m[r][c] / m[c][c];
      for (var k = c; k < 9; k++) {
        m[r][k] -= f * m[c][k];
      }
    }
  }
  return [for (var r = 0; r < 8; r++) m[r][8] / m[r][r], 1];
}

Point<double> applyHomography(List<double> h, double x, double y) {
  final w = h[6] * x + h[7] * y + h[8];
  return Point((h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w);
}

/// Finds strokes and wall impacts and measures each stroke.
RallyResult analyzeRally(List<List<Ball>> detections,
    {required double fps,
    required double width,
    required double height,
    required double wallDistanceM,
    List<Point<double>>? targetQuad}) {
  final clean = dropStatic(detections, cell: width * 0.015, minRun: fps.round());
  final track = trackBall(clean, width: width, height: height);
  if (track.where((p) => p?.size != null).length < fps * 2) {
    return RallyResult(const [], 0, track);
  }

  final xs = _fill([for (final p in track) p?.x ?? double.nan]);
  final ys = _fill([for (final p in track) p?.y ?? double.nan]);
  final ss = _fill([for (final p in track) p?.size ?? double.nan]);
  // Near the racket the ball is low and large; at the wall, high and small.
  final zy = _z(ys), zs = _z(ss);
  final raw = [for (var i = 0; i < ys.length; i++) zy[i] + zs[i]];
  final prox = [
    for (var i = 0; i < raw.length; i++)
      (raw[max(0, i - 1)] + raw[i] + raw[min(raw.length - 1, i + 1)]) / 3
  ];

  final period = rallyPeriod(prox, fps);
  final strokes = _peaks(prox, period / 2);
  var impacts = _peaks([for (final p in prox) -p], period / 2);

  final h = targetQuad == null ? null : homographyToUnit(targetQuad);
  Point<double> place(double x, double y) =>
      h == null ? Point(x / width, y / height) : applyHomography(h, x, y);

  // A wall contact is small: near-player turnarounds sit clearly above the median.
  final wallSize = _median([for (final i in impacts) ss[i]]) * 1.25;
  impacts = [
    for (final i in impacts)
      if (ss[i] <= wallSize &&
          (h == null || _inside(place(xs[i], ys[i]), 0.15)))
        i
  ];

  final out = <Stroke>[];
  final used = <int>{};
  for (final w in impacts) {
    final before = strokes.where((s) => s < w && s > 0 && s < prox.length - 1);
    if (before.isEmpty) continue;
    final s = before.last;
    if (w - s > period || !used.add(s) || w >= prox.length - 1) continue;
    final ts = _subFrame(prox, s), tw = _subFrame(prox, w);
    final xr = _at(xs, ts), yr = _at(ys, ts), xw = _at(xs, tw), yw = _at(ys, tw);
    final dr = ss[s], dw = ss[w];
    // Depth leg is the known wall distance; only lateral legs come from pixels.
    double lat(double pw, double pr, double c) =>
        ballDiameterM * (pw - c) / dw - ballDiameterM * (pr - c) / dr;
    final dist = sqrt(pow(wallDistanceM, 2) +
        pow(lat(xw, xr, width / 2), 2) +
        pow(lat(yw, yr, height / 2), 2));
    final speed = dist / ((tw - ts) / fps) * 3.6;
    out.add(Stroke(ts, tw, xr, yr, xw, yw, speed, place(xw, yw)));
  }
  return RallyResult(out, period / fps, track);
}

bool _inside(Point<double> p, double margin) =>
    p.x >= -margin && p.x <= 1 + margin && p.y >= -margin && p.y <= 1 + margin;

/// Forehand when the contact point is on the hitting-shoulder side of the
/// shoulder midpoint. Shoulder x values are in the same pixel space as [ballX].
StrokeSide classifySide(
    double ballX, double leftShoulderX, double rightShoulderX, bool rightHanded) {
  final mid = (leftShoulderX + rightShoulderX) / 2;
  final dom = (rightHanded ? rightShoulderX : leftShoulderX) - mid;
  return (ballX - mid) * dom >= 0 ? StrokeSide.forehand : StrokeSide.backhand;
}
