const $ = s => document.querySelector(s);
const id = location.pathname.split('/').pop();
const COLORS = {forehand: '#c6f432', backhand: '#4da3ff', null: '#8a94a6'};
const NAMES = {forehand: 'Drive', backhand: 'Revés', null: '¿?'};
const CORNERS = ['abajo a la izquierda (fondo cercano)', 'abajo a la derecha (fondo cercano)',
                 'arriba a la derecha (fondo lejano)', 'arriba a la izquierda (fondo lejano)'];
// COCO skeleton without the face.
const BONES = [[5, 6], [5, 7], [7, 9], [6, 8], [8, 10], [5, 11], [6, 12], [11, 12], [11, 13], [13, 15], [12, 14], [14, 16]];

let job = null, result = null, calibrating = false, pts = [];

async function api(url, init) {
  const r = await (init && init.method === 'POST' ? modFetch : fetch)(url, init);
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(body.detail || 'Error ' + r.status);
  return body;
}

// ------------------------------------------------------------------ polling

async function poll() {
  job = await api('/api/jobs/' + id);
  $('#title').textContent = job.title;
  const running = job.status !== 'done';
  $('#progress').classList.toggle('hidden', !running);
  $('#stage').textContent = job.stage;
  $('#bar').style.width = Math.round(job.progress * 100) + '%';
  $('#jobErr').textContent = job.error || '';
  // Calibration is possible as soon as the video is downloaded.
  if (isModerator() && job.meta && !job.calibration && !calibrating && !sessionStorage.getItem('skip-' + id)) openCalib();
  if (job.status === 'done' && !result) await loadResult();
  if (job.status !== 'done' && job.status !== 'error') setTimeout(poll, 1500);
}

// ------------------------------------------------------------------ calibration

function openCalib() {
  calibrating = true; pts = job.calibration ? job.calibration.map(p => [...p]) : [];
  $('#lefty').checked = !job.right_handed;
  $('#calib').classList.remove('hidden');
  $('#frame').src = `/api/jobs/${id}/frame.jpg?${Date.now()}`;
  $('#frame').onload = drawCalib;
  drawCalib();
}

function closeCalib() { calibrating = false; $('#calib').classList.add('hidden'); }

function drawCalib() {
  const c = $('#calibCanvas'), img = $('#frame');
  if (!job.meta) return;
  c.width = job.meta.width; c.height = job.meta.height;
  const g = c.getContext('2d'), lw = c.width / 400;
  g.clearRect(0, 0, c.width, c.height);
  g.strokeStyle = g.fillStyle = '#c6f432'; g.lineWidth = lw * 1.5;
  g.beginPath(); pts.forEach(([x, y], i) => i ? g.lineTo(x, y) : g.moveTo(x, y));
  if (pts.length === 4) g.closePath();
  g.stroke();
  pts.forEach(([x, y]) => { g.beginPath(); g.arc(x, y, lw * 4, 0, 7); g.fill(); });
  $('#calibHint').textContent = pts.length < 4
    ? `Tocá la esquina ${CORNERS[pts.length]} de la cancha de dobles (${pts.length + 1}/4).`
    : 'Listo. Guardá la calibración para medir velocidades.';
  $('#calibSave').disabled = pts.length !== 4;
}

$('#calibCanvas').onclick = e => {
  if (pts.length >= 4) return;
  const r = e.target.getBoundingClientRect();
  pts.push([(e.clientX - r.left) * job.meta.width / r.width, (e.clientY - r.top) * job.meta.height / r.height]);
  drawCalib();
};
$('#calibReset').onclick = () => { pts = []; drawCalib(); };
$('#calibSkip').onclick = () => saveCalib(null);
$('#calibSave').onclick = () => saveCalib(pts);
$('#recalib').onclick = () => { openCalib(); $('#calib').scrollIntoView({behavior: 'smooth'}); };

async function saveCalib(corners) {
  $('#calibErr').textContent = '';
  try {
    job = await api(`/api/jobs/${id}/calibration`, {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({corners, right_handed: !$('#lefty').checked})});
    if (!corners) sessionStorage.setItem('skip-' + id, '1');
    closeCalib();
    if (job.status === 'done') await loadResult();
  } catch (x) { $('#calibErr').textContent = x.message; }
}

// ------------------------------------------------------------------ results

async function loadResult() {
  result = await api(`/api/jobs/${id}/result`);
  const m = result.meta, v = $('#video');
  $('#stage2').style.aspectRatio = `${m.width} / ${m.height}`;
  // Fit in the viewport: portrait iPhone videos would otherwise be taller than the screen.
  $('#stage2').style.maxWidth = `calc(78vh * ${m.width / m.height})`;
  $('#overlay').width = m.width; $('#overlay').height = m.height;
  if (!v.src) v.src = `/api/jobs/${id}/video`;
  $('#results').classList.remove('hidden');
  renderStats();
  draw();
}

function renderStats() {
  const s = result.stats, kmh = x => x == null ? '–' : `${Math.round(x)}<small>km/h</small>`;
  $('#sHits').textContent = s.hits;
  $('#sRallies').textContent = s.rallies;
  $('#sSides').innerHTML = `${s.forehands} · ${s.backhands}` + (s.unclassified ? `<small>${s.unclassified} sin clasificar</small>` : '');
  const tot = Math.max(1, s.forehands + s.backhands);
  $('#splitFh').style.width = (s.forehands / tot * 100) + '%';
  $('#splitBh').style.width = (s.backhands / tot * 100) + '%';
  $('#sAvg').innerHTML = kmh(s.speed_avg);
  $('#sMax').innerHTML = kmh(s.speed_max);
  $('#sLong').innerHTML = s.longest_rally ? `${s.longest_rally}<small>golpes</small>` : '–';
  $('#speedHint').textContent = !result.calibrated
    ? 'Calibrá la cancha para estimar velocidades.'
    : `Velocidad media del tiro hasta la devolución (${s.speed_samples} golpes medidos): estimada, por debajo de la velocidad de salida.`;

  const ul = $('#hits'); ul.innerHTML = '';
  result.hits.forEach((h, i) => {
    const li = document.createElement('li'), b = document.createElement('button');
    const t = Math.floor(h.t), clock = `${Math.floor(t / 60)}:${String(t % 60).padStart(2, '0')}`;
    b.innerHTML = `<span class="t">${clock}</span><span class="sw" style="background:${COLORS[h.side]}"></span>`
      + `<span>${NAMES[h.side]}</span><span class="sp">${h.speed_kmh ? Math.round(h.speed_kmh) + ' km/h' : ''}</span>`;
    b.onclick = () => { $('#video').currentTime = Math.max(0, h.t - 1.5); $('#video').play(); };
    li.append(b); ul.append(li);
  });
}

function draw() {
  const v = $('#video');
  const paint = t => { if (result) render(t); };
  if ('requestVideoFrameCallback' in HTMLVideoElement.prototype) {
    const loop = (_, meta) => { paint(meta.mediaTime); v.requestVideoFrameCallback(loop); };
    v.requestVideoFrameCallback(loop);
    v.addEventListener('seeked', () => paint(v.currentTime));
  } else {
    const loop = () => { paint(v.currentTime); requestAnimationFrame(loop); };
    loop();
  }
}

function render(time) {
  const m = result.meta, g = $('#overlay').getContext('2d'), u = m.width / 640;
  const k = Math.round(time * m.analysis_fps);
  g.clearRect(0, 0, m.width, m.height);
  const near = result.near[k];

  if ($('#tBox').checked && near) {
    g.strokeStyle = 'rgba(255,255,255,.7)'; g.lineWidth = u;
    g.strokeRect(near[0], near[1], near[2] - near[0], near[3] - near[1]);
  }

  if ($('#tPose').checked) {
    const kp = result.poses[k] || result.poses[k - 1] || result.poses[k + 1];
    if (kp) {
      g.strokeStyle = g.fillStyle = 'rgba(255,255,255,.95)'; g.lineWidth = 2.2 * u; g.lineCap = 'round';
      for (const [a, b] of BONES) {
        if (kp[a][2] > .3 && kp[b][2] > .3) { g.beginPath(); g.moveTo(kp[a][0], kp[a][1]); g.lineTo(kp[b][0], kp[b][1]); g.stroke(); }
      }
      for (const p of kp.slice(5)) if (p[2] > .3) { g.beginPath(); g.arc(p[0], p[1], 2.5 * u, 0, 7); g.fill(); }
    }
  }

  if ($('#tTrail').checked) {
    const N = 14;
    for (let j = Math.max(0, k - N); j < k; j++) {
      const a = result.track[j], b = result.track[j + 1];
      if (!a || !b) continue;
      const age = (k - j) / N;
      g.strokeStyle = `rgba(198,244,50,${(1 - age) * .9})`; g.lineWidth = (4 - 2.5 * age) * u;
      g.beginPath(); g.moveTo(a[0], a[1]); g.lineTo(b[0], b[1]); g.stroke();
    }
    const ball = result.track[k];
    if (ball) { g.strokeStyle = '#c6f432'; g.lineWidth = 2 * u; g.beginPath(); g.arc(ball[0], ball[1], 9 * u, 0, 7); g.stroke(); }
  }

  if ($('#tHits').checked) {
    // Label over the player for 1.2 s after each hit.
    const h = result.hits.find(h => time >= h.t && time < h.t + 1.2);
    const box = h && (result.near[h.frame] || near);
    if (box) {
      const text = NAMES[h.side].toUpperCase() + (h.speed_kmh ? `  ${Math.round(h.speed_kmh)} km/h` : '');
      g.font = `800 ${16 * u}px Inter, Segoe UI, sans-serif`;
      const w = g.measureText(text).width + 20 * u, x = (box[0] + box[2]) / 2 - w / 2, y = box[1] - 40 * u;
      g.fillStyle = 'rgba(11,15,20,.85)'; g.beginPath(); g.roundRect(x, y, w, 28 * u, 8 * u); g.fill();
      g.fillStyle = COLORS[h.side]; g.fillRect(x, y, 4 * u, 28 * u);
      g.fillStyle = '#e8edf3'; g.textBaseline = 'middle'; g.fillText(text, x + 12 * u, y + 14 * u);
    }
  }

  // Highlight the current hit in the list.
  const cur = result.hits.findIndex(h => time >= h.t && time < h.t + 1.2);
  [...$('#hits').children].forEach((li, i) => li.classList.toggle('now', i === cur));
}

['#tTrail', '#tPose', '#tBox', '#tHits'].forEach(s => $(s).onchange = () => render($('#video').currentTime));

poll().catch(x => { $('#progress').classList.remove('hidden'); $('#jobErr').textContent = x.message; });
