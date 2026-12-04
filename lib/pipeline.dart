import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show decodeImageFromList;
import 'package:flutter/services.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

import 'analysis.dart';

const _frames = MethodChannel('tenis/frames');
// YOLO letterboxes to 640 anyway: bigger frames only cost encode/decode time.
const _maxSide = 640;
const _batch = 8;
// Pose every Nth frame; the overlay interpolates in between.
const poseStride = 3;

class VideoInfo {
  final String path;
  final int count;
  final double fps;
  final Uint8List firstFrame;
  final double width, height;
  const VideoInfo(this.path, this.count, this.fps, this.firstFrame, this.width, this.height);
}

/// 17 COCO keypoints as (x, y, confidence) in frame pixels.
typedef Pose = List<(double, double, double)>;

class Session {
  final VideoInfo video;
  final RallyResult rally;
  final List<Pose?> poses;
  const Session(this.video, this.rally, this.poses);
}

Future<List<Uint8List>> _read(int start, int count) async =>
    ((await _frames.invokeMethod<List>('frames',
            {'start': start, 'count': count, 'maxSide': _maxSide}))!)
        .cast<Uint8List>();

Future<VideoInfo> openVideo(String path) async {
  final m = (await _frames.invokeMapMethod<String, dynamic>('open', {'path': path}))!;
  if ((m['count'] as int) <= 0) {
    throw Exception('no se pudo leer la duración del video');
  }
  final first = (await _read(0, 1)).first;
  final img = await decodeImageFromList(first);
  return VideoInfo(path, m['count'] as int, (m['fps'] as num).toDouble(), first,
      img.width.toDouble(), img.height.toDouble());
}

List<YOLOResult> _results(Map<String, dynamic> r) => [
      for (final d in (r['detections'] as List? ?? const []))
        YOLOResult.fromMap(d as Map)
    ];

Pose? _bestPose(List<YOLOResult> people) {
  if (people.isEmpty) return null;
  final p = people.reduce((a, b) => a.confidence >= b.confidence ? a : b);
  final kp = p.keypoints, kc = p.keypointConfidences;
  if (kp == null || kp.length < 17) return null;
  return [for (var i = 0; i < 17; i++) (kp[i].x, kp[i].y, kc?[i] ?? 1.0)];
}

/// One pass over the video: ball detection and pose on every frame, while the
/// next batch of frames is decoded in parallel.
Future<Session> runAnalysis(
  VideoInfo v, {
  required double wallDistanceM,
  required bool rightHanded,
  List<Point<double>>? targetQuad,
  required void Function(String stage, double progress) onProgress,
}) async {
  onProgress('Cargando modelos…', 0);
  final ballModel = YOLO(modelPath: 'yolo26n', task: YOLOTask.detect, useMultiInstance: true);
  final poseModel = YOLO(modelPath: 'yolo26n-pose', task: YOLOTask.pose, useMultiInstance: true);
  await Future.wait([ballModel.loadModel(), poseModel.loadModel()]);

  final clock = Stopwatch()..start();
  var waitRead = 0;
  final detections = <List<Ball>>[];
  final poses = <Pose?>[];
  var next = _read(0, min(_batch, v.count));
  for (var start = 0; start < v.count; start += _batch) {
    final t0 = clock.elapsedMilliseconds;
    final cur = await next;
    waitRead += clock.elapsedMilliseconds - t0;
    final ns = start + _batch;
    if (ns < v.count) next = _read(ns, min(_batch, v.count - ns));
    for (final jpg in cur) {
      final withPose = detections.length % poseStride == 0;
      final r = await Future.wait([
        ballModel.predict(jpg, confidenceThreshold: 0.1),
        if (withPose) poseModel.predict(jpg),
      ]);
      detections.add([
        for (final d in _results(r[0]))
          if (d.className == 'sports ball')
            Ball(d.boundingBox.center.dx, d.boundingBox.center.dy,
                (d.boundingBox.width + d.boundingBox.height) / 2, d.confidence)
      ]);
      poses.add(withPose ? _bestPose(_results(r[1])) : null);
    }
    onProgress('Analizando…', detections.length / v.count);
  }
  debugPrint('tenis timing: ${detections.length} frames in ${clock.elapsedMilliseconds} ms, '
      'waiting on decode $waitRead ms, '
      'frames with ball ${detections.where((d) => d.isNotEmpty).length}');

  final rally = analyzeRally(detections,
      fps: v.fps,
      width: v.width,
      height: v.height,
      wallDistanceM: wallDistanceM,
      targetQuad: targetQuad);
  debugPrint('tenis rally: tracked ${rally.track.where((p) => p?.size != null).length} frames, '
      'period ${rally.periodSec.toStringAsFixed(2)} s, strokes ${rally.strokes.length}');

  for (final s in rally.strokes) {
    final kp = poseAt(poses, s.t);
    // COCO keypoints: 5 = left shoulder, 6 = right shoulder.
    if (kp != null) s.side = classifySide(s.ballX, kp[5].$1, kp[6].$1, rightHanded);
  }
  await Future.wait([ballModel.dispose(), poseModel.dispose()]);
  await _frames.invokeMethod('close');
  return Session(v, rally, poses);
}

/// Pose at fractional frame [f], interpolated between the sampled frames.
Pose? poseAt(List<Pose?> poses, double f) {
  final i0 = (f ~/ poseStride) * poseStride, i1 = i0 + poseStride;
  final a = i0 < poses.length ? poses[i0] : null;
  final b = i1 < poses.length ? poses[i1] : null;
  if (a == null || b == null) return a ?? b;
  final t = (f - i0) / poseStride;
  return [
    for (var k = 0; k < a.length; k++)
      (a[k].$1 + (b[k].$1 - a[k].$1) * t, a[k].$2 + (b[k].$2 - a[k].$2) * t,
          min(a[k].$3, b[k].$3))
  ];
}
