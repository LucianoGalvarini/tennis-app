# Tenis CV

Análisis de partidos de tenis con visión por computadora.

- **Web (actual):** un moderador pega el link del VOD de Kick cuando termina la transmisión, o sube el video del iPhone. El servidor descarga el video, detecta la pelota y los jugadores en cada frame y analiza al jugador del lado de la cámara: golpes, drive/revés, peloteos y velocidad estimada. La página muestra el video con trayectoria, esqueleto y etiquetas de golpe, y las stats al costado.
- **App Flutter (congelada):** la primera versión, para Android, analiza un video grabado contra la pared. Sigue en `lib/` y `android/`.

## Web

| Ruta | Contenido |
|---|---|
| `server/tenis/analysis.py` | Tracking de la pelota, golpes, drive/revés, velocidad, peloteos (con tests) |
| `server/tenis/vision.py` | YOLO26n (pelota, personas) y YOLO26n-pose en ONNX Runtime con DirectML (GPU AMD) |
| `server/tenis/jobs.py` | Descarga con yt-dlp, conversión con ffmpeg, inferencia y cálculo de stats |
| `server/tenis/app.py` | API FastAPI y páginas |
| `server/static/` | Web: inicio, calibración de la cancha y resultados |
| `server/models/` | Modelos ONNX |

Correr (crea el entorno en `%USERPROFILE%\.tenis-cv\venv` la primera vez):

```powershell
server\run.ps1
```

Abre en http://127.0.0.1:8000. Los análisis se guardan en `%USERPROFILE%\.tenis-cv\data`.

Tests:

```powershell
cd server; ~\.tenis-cv\venv\Scripts\python.exe -m pytest tests
```

### Cómo grabar

- Cámara fija detrás de la línea de fondo, a la altura de la cabeza o más arriba, con la cancha entera en cuadro.
- Para medir velocidades, calibrá la cancha: tocá las 4 esquinas de la cancha de dobles en el primer frame.

### Límites conocidos

- La velocidad es estimada: distancia del golpe a la devolución sobre el tiempo, sin la pelota en 3D. Sin calibrar no se muestra.
- El modelo de pelota es genérico (COCO). Pierde la pelota cuando está lejos y es chica, sobre todo del lado del rival.
- No detecta piques ni si la pelota entró.
- El análisis tarda más o menos lo mismo que dura el video.
- El servidor escucha solo en esta PC (127.0.0.1). Para que un moderador lo use desde otro lado hace falta hostearlo o un túnel.

## App Flutter

| Ruta | Contenido |
|---|---|
| `lib/analysis.dart` | Tracking de la pelota, golpes, impactos, velocidad y drive/revés (Dart puro, con tests) |
| `lib/pipeline.dart` | Inferencia YOLO26n (pelota) y YOLO26n-pose sobre cada frame |
| `lib/results.dart` | Reproductor con overlays y stats en vivo |
| `android/.../MainActivity.kt` | Decodificación de frames (por índice o en orden con MediaCodec) |

```powershell
flutter test
flutter build apk --release
```
