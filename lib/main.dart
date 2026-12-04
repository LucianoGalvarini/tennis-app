import 'dart:math';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import 'pipeline.dart';
import 'results.dart';

void main() => runApp(MaterialApp(
      title: 'Tenis CV',
      theme: ThemeData(colorSchemeSeed: const Color(0xFF2E7D32), useMaterial3: true),
      home: const HomeScreen(),
    ));

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _distance = TextEditingController(text: '8');
  bool _rightHanded = true;
  bool _loading = false;

  Future<void> _pick(ImageSource source) async {
    final distance = double.tryParse(_distance.text.replaceAll(',', '.'));
    if (distance == null || distance <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Ingresá la distancia a la pared en metros')));
      return;
    }
    final file = await ImagePicker().pickVideo(source: source);
    if (file == null || !mounted) return;
    setState(() => _loading = true);
    try {
      // The picker's copy lives in cache, which Android may clear while we
      // still need it for playback: keep our own copy.
      final path = '${(await getApplicationDocumentsDirectory()).path}/video.mp4';
      await file.saveTo(path);
      final info = await openVideo(path);
      if (!mounted) return;
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => TargetScreen(info, distance, _rightHanded)));
    } catch (e, st) {
      debugPrint('tenis error: $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('No se pudo abrir el video: $e')));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Tenis CV')),
        body: ListView(padding: const EdgeInsets.all(20), children: [
          const Text(
              'Filmá peloteando contra una pared con el celular quieto, al costado tuyo. '
              'Medí la distancia desde donde pegás hasta la pared.'),
          const SizedBox(height: 20),
          TextField(
            controller: _distance,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
                labelText: 'Distancia a la pared (m)', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 16),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: true, label: Text('Diestro')),
              ButtonSegment(value: false, label: Text('Zurdo')),
            ],
            selected: {_rightHanded},
            onSelectionChanged: (s) => setState(() => _rightHanded = s.first),
          ),
          const SizedBox(height: 24),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else ...[
            FilledButton.icon(
                onPressed: () => _pick(ImageSource.camera),
                icon: const Icon(Icons.videocam),
                label: const Text('Grabar video')),
            const SizedBox(height: 8),
            OutlinedButton.icon(
                onPressed: () => _pick(ImageSource.gallery),
                icon: const Icon(Icons.video_library),
                label: const Text('Elegir de la galería')),
          ],
        ]),
      );
}

/// User taps the 4 corners of the area they aim at (TL, TR, BR, BL).
class TargetScreen extends StatefulWidget {
  final VideoInfo info;
  final double distance;
  final bool rightHanded;
  const TargetScreen(this.info, this.distance, this.rightHanded, {super.key});
  @override
  State<TargetScreen> createState() => _TargetScreenState();
}

class _TargetScreenState extends State<TargetScreen> {
  final _pts = <Point<double>>[];
  static const _names = ['arriba-izq', 'arriba-der', 'abajo-der', 'abajo-izq'];

  @override
  Widget build(BuildContext context) {
    final v = widget.info;
    return Scaffold(
      appBar: AppBar(title: const Text('Zona objetivo')),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(_pts.length < 4
              ? 'Tocá la esquina ${_names[_pts.length]} de la zona de la pared a la que apuntás (opcional).'
              : 'Zona marcada.'),
        ),
        Expanded(
          child: Center(
            child: AspectRatio(
              aspectRatio: v.width / v.height,
              child: LayoutBuilder(builder: (context, box) {
                final k = v.width / box.maxWidth;
                return GestureDetector(
                  onTapUp: _pts.length >= 4
                      ? null
                      : (d) => setState(() => _pts.add(
                          Point(d.localPosition.dx * k, d.localPosition.dy * k))),
                  child: CustomPaint(
                    foregroundPainter: _QuadPainter(_pts, 1 / k),
                    child: Image.memory(v.firstFrame, fit: BoxFit.fill),
                  ),
                );
              }),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            TextButton(
                onPressed: _pts.isEmpty ? null : () => setState(_pts.clear),
                child: const Text('Borrar')),
            const Spacer(),
            FilledButton(
              onPressed: _pts.isEmpty || _pts.length == 4
                  ? () => Navigator.pushReplacement(
                      context,
                      MaterialPageRoute(
                          builder: (_) => AnalysisScreen(v, widget.distance,
                              widget.rightHanded, _pts.isEmpty ? null : [..._pts])))
                  : null,
              child: Text(_pts.isEmpty ? 'Analizar sin zona' : 'Analizar'),
            ),
          ]),
        ),
      ]),
    );
  }
}

class _QuadPainter extends CustomPainter {
  final List<Point<double>> pts;
  final double scale;
  _QuadPainter(this.pts, this.scale);

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = Colors.greenAccent
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke;
    final o = [for (final q in pts) Offset(q.x * scale, q.y * scale)];
    for (var i = 0; i < o.length; i++) {
      canvas.drawCircle(o[i], 6, p);
      if (i > 0) canvas.drawLine(o[i - 1], o[i], p);
    }
    if (o.length == 4) canvas.drawLine(o[3], o[0], p);
  }

  @override
  bool shouldRepaint(_QuadPainter old) => true;
}

class AnalysisScreen extends StatefulWidget {
  final VideoInfo info;
  final double distance;
  final bool rightHanded;
  final List<Point<double>>? quad;
  const AnalysisScreen(this.info, this.distance, this.rightHanded, this.quad,
      {super.key});
  @override
  State<AnalysisScreen> createState() => _AnalysisScreenState();
}

class _AnalysisScreenState extends State<AnalysisScreen> {
  String _stage = 'Preparando…';
  double _progress = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    try {
      final r = await runAnalysis(widget.info,
          wallDistanceM: widget.distance,
          rightHanded: widget.rightHanded,
          targetQuad: widget.quad,
          onProgress: (s, p) => mounted
              ? setState(() {
                  _stage = s;
                  _progress = p;
                })
              : null);
      if (!mounted) return;
      Navigator.pushReplacement(
          context, MaterialPageRoute(builder: (_) => ResultsScreen(r)));
    } catch (e, st) {
      debugPrint('tenis error: $e\n$st');
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Analizando')),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: _error != null
                ? Text('Error: $_error', style: const TextStyle(color: Colors.red))
                : Column(mainAxisSize: MainAxisSize.min, children: [
                    LinearProgressIndicator(value: _progress),
                    const SizedBox(height: 12),
                    Text('$_stage ${(_progress * 100).round()}%'),
                  ]),
          ),
        ),
      );
}
