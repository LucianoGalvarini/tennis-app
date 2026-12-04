> **Reemplazada (3/12/2026):** el proyecto pasó a una web que analiza VODs de Kick después de la transmisión. Ver el [README](../README.md).

# Propuesta: Tennis AI Live (partidos de tenis analizados en vivo para Kick)

Estado: **propuesta v2, pendiente de aprobación.** No se hicieron cambios de arquitectura todavía.
Fecha: 2026-12-03.

Cambio respecto de la v1: el objetivo ya no es el frontón sino **un partido real entre dos jugadores, en cancha, analizado en tiempo real** y transmitido por Kick con estadísticas superpuestas.

---

## 1. Qué cambia al pasar del frontón al partido

| Aspecto | Frontón (v1) | Partido (v2) |
|---|---|---|
| Cámara | Al costado del jugador, cerca | **Detrás de una línea de fondo, elevada** (atada al alambrado a 2-3 m), viendo toda la cancha. Es la toma de SwingVision y de la TV |
| Referencia espacial | Distancia a la pared medida con cinta | **Las líneas de la cancha**, de medidas reglamentarias (23,77 × 10,97 m). Dan una homografía imagen → suelo en metros |
| Pelota | Grande y cerca | **Muy chica del lado lejano** (pocos píxeles a 1080p) y con desenfoque. Es el problema más difícil del proyecto |
| Jugadores | 1 | **2**: el cercano se ve grande y el lejano chico |
| Eventos | Golpe y pared | Golpe (de cada jugador), **pique**, red, fuera, saque, fin del punto |
| Velocidad | Distancia conocida / tiempo | Posición en metros entre golpe y pique (sobre el suelo) / tiempo |
| Estadísticas | Golpes, racha | Golpes por jugador, drive/revés, peloteos, saques, mapa de piques, dentro/fuera, distancia recorrida |

---

## 2. Auditoría del código actual

App Flutter para Android (~1.500 líneas) que analiza un video grabado. Funciona en el emulador y en un Galaxy A32.

### 2.1 Qué se reutiliza, qué cambia y qué deja de hacer falta

| Componente | Decisión | Motivo |
|---|---|---|
| Kalman de velocidad constante, umbrales asimétricos, asociación por cercanía a la predicción, coasting, corte fuera de cuadro (`trackBall`) | **Reutilizar la lógica, portada a Python** | Es lo mismo que necesita un partido. Se porta porque el motor corre en Windows junto a OBS (§4) |
| Filtro de pelotas estáticas (`dropStatic`) | **Reutilizar** | En una cancha hay pelotas quietas en el suelo y carteles |
| Homografía de 4 puntos (`homographyToUnit`) | **Reutilizar y generalizar** a imagen → cancha en metros | Es la base de la calibración con las líneas |
| Drive/revés por hombros (`classifySide`) | **Reutilizar** para el jugador cercano | El lejano necesita otro criterio (§5) |
| Interpolación de pose cada N frames, overlay de esqueleto y estela (`results.dart`) | **Reutilizar el diseño**, rehecho en HTML/canvas | OBS consume un Browser Source |
| Tests con rally sintético | **Portar a pytest** con un rally de partido sintético | — |
| Señal de proximidad (tamaño + altura de la pelota), período por autocorrelación, impactos en la pared, velocidad con distancia a la pared | **Eliminar** | Suponen un frontón y la cámara al costado |
| Detección de golpes por lotes (necesita el clip completo) | **Reescribir en streaming** | En vivo no existe "el clip completo" |
| `pipeline.dart`, `MainActivity.kt`, plugin `ultralytics_yolo` | **Congelar, no borrar** | Sirven para revisar videos grabados en el celular. El plugin no corre en Windows |
| Modelos YOLO26n oficiales | Pose y personas: **sirven**. Pelota: **no sirve** para el lado lejano | Ver §5 |

### 2.2 Limitaciones medidas

- El A32 tarda ~200 ms por modelo: el celular no alcanza para el vivo.
- El detector genérico de pelota ya fallaba en el frontón. A distancia de cancha es peor.
- No hay noción de confianza: la app muestra números aunque el tracking sea malo.

---

## 3. Hardware y montaje

PC de escritorio: Ryzen 5 7600X, **Radeon RX 7600 (8 GB)**, 31 GB de RAM, Windows 11. Sin cámara ni OBS instalados.

**Problema físico (decisión abierta, §9):** la PC con GPU está en una casa y el partido en un club. Opciones:
- a) **Celular en la cancha envía video por SRT a la PC de casa**, que corre OBS y el motor y transmite a Kick. Hace falta buena subida móvil (≥8 Mbps para 1080p60) y suma ~0,5-2 s de latencia. A los espectadores no les afecta, el stream ya tiene ese retraso.
- b) **Notebook con GPU en la cancha** con webcam o celular por USB. Todo es local y no depende de los datos móviles. Hay que comprar o medir la notebook.
- c) **Grabar en la cancha y analizar después.** No es en vivo. Lo menciono solo como plan de respaldo.

---

## 4. Arquitectura

```
Cámara en cancha ──(USB o SRT)──► OBS Studio ──────────────────────────────► Kick (RTMPS)
                                    │  escena: cámara (con Render Delay)
                                    │        + Browser Source  http://localhost:8765/overlay  (transparente)
                                    │
                                    └─ Virtual Camera (Source: cámara) ──► Motor CV (Python)
                                                                            ├─ Captura (hilo, siempre el último frame)
                                                                            ├─ Inferencia (ONNX Runtime + DirectML, RX 7600)
                                                                            │    · pelota: todos los frames
                                                                            │    · jugadores: cada 2 frames + tracker
                                                                            │    · pose: cada 3 frames, solo alrededor de cada jugador
                                                                            ├─ Modelo de cancha (homografía imagen → metros)
                                                                            ├─ Eventos en streaming: golpe, pique, red, fin de punto
                                                                            ├─ Estado del partido + confianza
                                                                            ├─ SQLite (historial)
                                                                            └─ HTTP + WebSocket :8765  (/overlay, /panel)
```

**Por qué así:**
- **OBS es dueño de la cámara.** Su Virtual Camera en modo "Source" le pasa solo la cámara, sin overlays, al motor ([guía oficial](https://obsproject.com/kb/Virtual-Camera-Guide)). Si el motor se cae, la transmisión sigue. El plan B es la cámara multi-app de Windows 11 ([pureinfotech](https://pureinfotech.com/allow-multiple-apps-use-camera-windows-11/)). Descarto que el motor sea dueño de la cámara y le pase el video a OBS: ahí una caída del motor corta el vivo.
- **Motor en Python + ONNX Runtime/DirectML.** Es el camino a la GPU AMD en Windows ([GPUOpen](https://gpuopen.com/learn/onnx-directlml-execution-provider-guide-part1/)). Las herramientas AMD de Ultralytics son para Linux ([docs](https://docs.ultralytics.com/integrations/amd)).
- **Un proceso y un puerto:** el motor sirve el overlay, el panel y el WebSocket, en HTML/CSS/JS sin frameworks.
- **Sincronización:** el overlay va ~100-200 ms detrás del video. Con el filtro **Render Delay** de OBS se retrasa la cámara ese tiempo para que la estela coincida con la pelota. El panel muestra el valor medido.
- **Degradación controlada:** si la inferencia se atrasa, se descartan frames viejos, después se baja la pose y después los jugadores. La pelota es lo último que se resigna. Sin confianza, el overlay muestra "—".
- **Encender o apagar el análisis no toca OBS.**

---

## 5. Visión por computadora para un partido

### 5.1 Modelos

| Tarea | Fase 1 | Después |
|---|---|---|
| **Pelota** | Probar 2 candidatos con video real: (1) **TrackNet**, una red de heatmaps que mira 3 frames seguidos y fue diseñada para pelotas chicas y rápidas en tenis ([paper](https://arxiv.org/abs/1907.03698), [V4](https://arxiv.org/pdf/2409.14543)); (2) YOLO26 a 1280 px con recorte alrededor de la predicción. Se queda el que gane en recall | Ajuste fino con clips propios: la toma desde el alambrado es más baja que la de TV |
| Jugadores | YOLO26n personas + tracker (ByteTrack) + asignación por lado de cancha. Se descartan las personas fuera de la cancha | — |
| Pose | YOLO26n-pose recortado alrededor de cada jugador | Modelo más grande para el jugador lejano |
| Cancha | **4 clics en las esquinas** una vez, guardados en el perfil de cámara | Detector de los 14 puntos de la cancha ([ejemplo](https://arxiv.org/pdf/2511.04126)) para recalibrar solo |

Sobre los pesos: los papers de TrackNet publican dataset y modelos en sus páginas de proyecto, pero no verifiqué licencias ni descargas. Es la primera tarea de la Fase 1. Proyectos como [ArtLabss/tennis-tracking](https://www.github.com/ArtLabss/tennis-tracking) sirven de referencia.

### 5.2 Eventos

- **Golpe:** la pelota invierte su dirección a lo largo de la cancha cerca de un jugador. Se le asigna a ese jugador.
- **Pique:** mínimo de la trayectoria vertical en la imagen más un cambio brusco de velocidad, entre dos golpes. Su posición pasa a metros con la homografía. Es válido porque el pique **está en el suelo**, que es justo el plano de la homografía.
- **Dentro/fuera:** el pique comparado con las líneas. Solo se marca con margen claro: a menos de ~15 cm de la línea queda como "dudoso".
- **Fin de punto:** la pelota desaparece >2 s, dos piques seguidos del mismo lado o la red.
- **Saque:** el primer golpe del punto, con el jugador detrás de la línea de fondo y el brazo por arriba de la cabeza (pose).
- **Drive/revés:** por hombros para el jugador cercano. Para el lejano, que está de frente a la cámara, el criterio se invierte. Con pose dudosa queda "?".

### 5.3 Qué se puede medir con 1 cámara

| Métrica | Confianza | Presentación |
|---|---|---|
| Golpes por jugador, largo del peloteo, peloteo más largo | **Confiable** con buen tracking | Número normal |
| Posición de los jugadores y **distancia recorrida** | **Confiable**: los pies están en el suelo | Número normal |
| Mapa de piques | **Confiable** del lado cercano, **estimado** del lejano | Puntos sólidos o translúcidos |
| Dentro/fuera | Estimado, solo con margen claro | "OUT" o "dudoso". **No reemplaza a un juez** |
| Velocidad del golpe | **Estimada**: altura del golpe supuesta (~1 m) + posición del pique en metros | Etiqueta "est." |
| Drive/revés, saque | Confiable cerca, estimado lejos | "?" si la pose es dudosa |
| Marcador (puntos, games, sets) | **No automático en el MVP** | Botones en el panel (o el celular como control remoto). El motor propone y vos confirmás (Fase 3) |
| Trayectoria 3D, efecto, altura sobre la red | No medible con 1 cámara | Fase 4 (2 cámaras) |

---

## 6. Calibración

Perfil de cámara persistente:
1. Al crear el perfil: resolución/FPS, **4 esquinas de la cancha** (o de la media cancha visible) y una referencia de altura (la faja de la red, 0,914 m) para estimar la altura de la cámara.
2. Se guarda un frame de referencia.
3. En cada sesión, el motor compara el frame actual con la referencia (puntos ORB + homografía). Si la cámara no se movió, reutiliza el perfil. Si se movió poco, corrige la homografía sola. Si se movió mucho, pide recalibrar. Al estar atada a un alambrado, se mueve con el viento: la corrección automática importa.

---

## 7. Roadmap con criterios de aceptación

Set de evaluación: **3 partidos de 10 minutos** grabados con la cámara en la posición final, con golpes, piques y puntos etiquetados a mano.

### Fase 0 — Montaje y datos (antes del código del motor)
- Decidir la opción de §3, conseguir la cámara y el montaje.
- Grabar el set de evaluación.
- Elegir el detector de pelota (TrackNet vs YOLO de alta resolución) midiendo recall y latencia en la RX 7600.

**Criterio:** detector elegido con recall de la pelota ≥80% del lado cercano y ≥60% del lejano, y ≤15 ms por frame.

### Fase 1 — MVP: primer partido transmitido por Kick
- Motor: captura desde la Virtual Camera, pelota, 2 jugadores con tracking, calibración por 4 clics, detección de golpes por jugador, largo del peloteo.
- Overlay 1920×1080 transparente: golpes por jugador, peloteo actual, peloteo más largo, tiempo de partido, marcador manual. Cada métrica se puede ocultar y la estela es opcional.
- Panel web: calibrar, iniciar/pausar/terminar, encender/apagar análisis, marcador, configuración del overlay.
- Guía de OBS + Kick.

**Criterios:**
- Latencia del frame a la actualización del overlay ≤250 ms (p95), con 1080p60 de entrada.
- Golpes detectados: recall ≥85% y precisión ≥90% en el set de evaluación.
- Golpe asignado al jugador correcto ≥95%.
- Matar el motor no corta la transmisión. El overlay muestra "IA en pausa" a los ≤3 s.
- Partido de prueba de 30 min en Kick sin frames perdidos por culpa del motor.

### Fase 2 — Métricas de partido
- Piques en metros, mapa de piques por jugador, dentro/fuera con margen, velocidad estimada, saques, drive/revés.
- Distancia recorrida por jugador.
- Recalibración automática si la cámara se mueve.
- Historial en SQLite: partido, puntos, golpes con timestamp, tipo, velocidad, confianza e instante en la grabación.

**Criterios:**
- Piques del lado cercano: error ≤30 cm. Del lejano: ≤60 cm.
- Dentro/fuera: 0 errores en los piques marcados con margen claro, en el set de evaluación.
- Drive/revés ≥85% del jugador cercano.
- Distancia recorrida dentro de ±10% de una medición de referencia.

### Fase 3 — Análisis técnico y automatización
- Marcador semiautomático: el motor propone el ganador del punto y vos confirmás.
- Postura en el impacto (rodillas, rotación, punto de contacto) y comparación entre partidos.
- Clips automáticos de los mejores puntos a partir de los timestamps del historial.

**Criterio:** el motor acierta el ganador del punto en ≥85% de los puntos.

### Fase 4 — Expansión
- Segunda cámara del otro lado de la cancha para el jugador lejano, 3D y efecto.
- Dobles.
- Eventos en el chat de Kick y alertas por récords.

---

## 8. Lo que no se hace en el MVP

Piques, dentro/fuera, velocidad, saques, drive/revés, historial, marcador automático, análisis técnico, clips, multicámara. La Fase 1 apunta solo a un partido real en Kick con conteo automático de golpes y peloteos.

---

## 9. Decisiones abiertas

1. **Dónde corre el motor:** el celular envía por SRT a la PC de casa, o una notebook en la cancha (§3).
2. **Qué cámara:** celular, cámara de acción o webcam. Necesita 1080p60 como mínimo y algo de gran angular para ver la cancha completa.
3. **Cómo se monta:** a qué altura y en qué alambrado, en el club donde juegan.
4. **Marcador en el MVP:** manual desde el panel, o sin marcador.
