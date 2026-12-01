const http = require('http');
const dgram = require('dgram');
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn } = require('child_process');

const PORT = Number(process.env.XUPERRELAY_PORT || 8765);
const VERSION = 1;
const SESSION_IDLE_MS = 10 * 60 * 1000;
const SESSION_MAX_MS = 3 * 60 * 60 * 1000;
const SEGMENT_SECONDS = 2;
const HEADER_WHITELIST = [
  'content-auth',
  'content-license',
  'user-agent',
  'app',
  'app-version',
  'referer',
  'origin',
  'cookie'
];

const sessions = new Map();
const workRoot = path.join(os.tmpdir(), 'xuperrelay');

function log(message) {
  const stamp = new Date().toISOString().slice(11, 19);
  console.log(`[${stamp}] ${message}`);
}

function lanAddresses() {
  const result = [];
  const interfaces = os.networkInterfaces();
  Object.keys(interfaces).forEach((name) => {
    (interfaces[name] || []).forEach((entry) => {
      if (!entry.internal && entry.family === 'IPv4') {
        result.push(entry.address);
      }
    });
  });
  return result;
}

function findFfmpeg() {
  const candidates = [];
  if (process.env.FFMPEG) {
    candidates.push(process.env.FFMPEG);
  }
  const execDir = path.dirname(process.execPath);
  if (!/node(\.exe)?$/i.test(path.basename(process.execPath))) {
    candidates.push(path.join(execDir, 'ffmpeg.exe'));
  }
  candidates.push(path.join(__dirname, 'ffmpeg.exe'));
  if (process.env.LOCALAPPDATA) {
    candidates.push(path.join(process.env.LOCALAPPDATA, 'XuperRelay', 'ffmpeg.exe'));
  }
  for (const candidate of candidates) {
    try {
      if (candidate && fs.statSync(candidate).isFile()) {
        return candidate;
      }
    } catch (error) {
      continue;
    }
  }
  return null;
}

function cleanHeaders(raw) {
  if (!raw || typeof raw !== 'object') {
    return '';
  }
  const lines = [];
  HEADER_WHITELIST.forEach((key) => {
    const match = Object.keys(raw).find((name) => name.toLowerCase() === key);
    if (!match) {
      return;
    }
    const value = raw[match];
    if (typeof value !== 'string' || value.length === 0) {
      return;
    }
    lines.push(`${match}: ${value.replace(/[\r\n]+/g, ' ').trim()}`);
  });
  return lines.length > 0 ? lines.join('\r\n') + '\r\n' : '';
}

function readBody(request, limitBytes) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    request.on('data', (chunk) => {
      size += chunk.length;
      if (size > limitBytes) {
        reject(new Error('cuerpo demasiado grande'));
        request.destroy();
        return;
      }
      chunks.push(chunk);
    });
    request.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    request.on('error', reject);
  });
}

function sendJson(response, status, payload) {
  const body = JSON.stringify(payload);
  response.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(body)
  });
  response.end(body);
}

function removeSession(id) {
  const session = sessions.get(id);
  if (!session) {
    return;
  }
  sessions.delete(id);
  try {
    session.process.kill();
  } catch (error) {
    void error;
  }
  try {
    fs.rmSync(session.directory, { recursive: true, force: true });
  } catch (error) {
    void error;
  }
  log(`sesion ${id} cerrada`);
}

function touchSession(session) {
  session.lastTouch = Date.now();
}

function createSession(payload, hostHeader) {
  const ffmpeg = findFfmpeg();
  if (!ffmpeg) {
    return { status: 503, error: 'falta ffmpeg.exe junto a XuperRelay.exe' };
  }
  const source = typeof payload.src === 'string' ? payload.src.trim() : '';
  if (!/^https?:\/\//i.test(source)) {
    return { status: 400, error: 'fuente no valida' };
  }
  if (sessions.size >= 4) {
    return { status: 429, error: 'demasiadas sesiones activas' };
  }
  const start = Number(payload.start);
  const offset = Number.isFinite(start) && start > 1 ? Math.floor(start) : 0;
  const id = crypto.randomBytes(6).toString('hex');
  const directory = path.join(workRoot, id);
  fs.mkdirSync(directory, { recursive: true });

  const headers = cleanHeaders(payload.headers);
  const audio = typeof payload.audio === 'string' ? payload.audio.toLowerCase() : '';
  const args = ['-hide_banner', '-nostdin', '-loglevel', 'warning', '-y'];
  if (headers.length > 0) {
    args.push('-headers', headers);
  }
  args.push('-reconnect', '1', '-reconnect_streamed', '1', '-reconnect_delay_max', '5');
  if (offset > 0) {
    args.push('-ss', String(offset));
  }
  args.push('-i', source);
  args.push('-map', '0:v:0');
  if (/^[a-z]{2,3}$/.test(audio)) {
    args.push('-map', `0:a:m:language:${audio}?`);
    args.push('-map', '0:a:0?');
  } else {
    args.push('-map', '0:a:0?');
  }
  args.push('-sn', '-dn');
  args.push('-c:v', 'libx264');
  args.push('-preset', 'veryfast');
  args.push('-tune', 'zerolatency');
  args.push('-profile:v', 'baseline');
  args.push('-level', '3.0');
  args.push('-pix_fmt', 'yuv420p');
  args.push('-vf', 'scale=-2:432:force_original_aspect_ratio=decrease:force_divisible_by=2');
  args.push('-b:v', '850k', '-maxrate', '1100k', '-bufsize', '2200k');
  args.push('-g', '48', '-keyint_min', '48', '-sc_threshold', '0');
  args.push('-c:a', 'aac', '-b:a', '96k', '-ac', '2', '-ar', '44100');
  args.push('-f', 'hls');
  args.push('-hls_time', String(SEGMENT_SECONDS));
  args.push('-hls_playlist_type', 'event');
  args.push('-hls_list_size', '0');
  args.push('-hls_flags', 'temp_file+independent_segments');
  args.push('-hls_segment_filename', path.join(directory, 'seg%04d.ts'));
  args.push(path.join(directory, 'index.m3u8'));

  const child = spawn(ffmpeg, args, { windowsHide: true });
  child.stdout.on('data', (data) => process.stdout.write(String(data)));
  child.stderr.on('data', (data) => process.stdout.write(String(data)));
  child.on('error', (error) => log(`ffmpeg: ${error.message}`));
  child.on('exit', (code) => {
    log(`ffmpeg ${id} termino con codigo ${code}`);
    const session = sessions.get(id);
    if (session) {
      session.exited = true;
    }
  });

  const session = {
    id,
    directory,
    playlist: path.join(directory, 'index.m3u8'),
    process: child,
    startedAt: Date.now(),
    lastTouch: Date.now(),
    exited: false
  };
  sessions.set(id, session);
  log(`sesion ${id} desde ${offset}s (${source.slice(0, 80)})`);
  const host = hostHeader || `${lanAddresses()[0] || '127.0.0.1'}:${PORT}`;
  return {
    status: 200,
    session,
    playlist: `http://${host}/s/${id}/index.m3u8`,
    offset
  };
}

function waitForPlaylist(session, deadline) {
  return new Promise((resolve) => {
    const timer = setInterval(() => {
      const ready = fs.existsSync(session.playlist);
      if (ready || Date.now() > deadline || session.exited) {
        clearInterval(timer);
        resolve(ready);
      }
    }, 100);
  });
}

async function handleSession(request, response) {
  let payload;
  try {
    const text = await readBody(request, 16384);
    payload = JSON.parse(text || '{}');
  } catch (error) {
    sendJson(response, 400, { ok: false, error: error.message });
    return;
  }
  const created = createSession(payload, request.headers.host);
  if (created.status !== 200) {
    sendJson(response, created.status, { ok: false, error: created.error });
    return;
  }
  touchSession(created.session);
  const ready = await waitForPlaylist(created.session, Date.now() + 20000);
  if (!ready) {
    removeSession(created.session.id);
    sendJson(response, 502, { ok: false, error: 'ffmpeg no genero la lista' });
    return;
  }
  sendJson(response, 200, {
    ok: true,
    id: created.session.id,
    playlist: created.playlist,
    offset: created.offset,
    segment: SEGMENT_SECONDS
  });
}

function serveFile(response, filePath, contentType) {
  let stat;
  try {
    stat = fs.statSync(filePath);
  } catch (error) {
    response.writeHead(404);
    response.end();
    return;
  }
  if (!stat.isFile()) {
    response.writeHead(404);
    response.end();
    return;
  }
  response.writeHead(200, {
    'Content-Type': contentType,
    'Content-Length': stat.size,
    'Cache-Control': 'no-store',
    'Access-Control-Allow-Origin': '*'
  });
  fs.createReadStream(filePath).pipe(response);
}

function handleMedia(response, id, file) {
  const session = sessions.get(id);
  if (!session) {
    response.writeHead(404);
    response.end();
    return;
  }
  touchSession(session);
  if (file === 'index.m3u8') {
    serveFile(response, session.playlist, 'application/vnd.apple.mpegurl');
    return;
  }
  if (/^seg[0-9]{4,6}\.ts$/.test(file)) {
    serveFile(response, path.join(session.directory, file), 'video/mp2t');
    return;
  }
  response.writeHead(404);
  response.end();
}

function statusPage() {
  const names = lanAddresses();
  const rows = names.map((address) => `<li>http://${address}:${PORT}</li>`).join('');
  return `<!doctype html><meta charset="utf-8"><title>XuperRelay</title>
<body style="font-family:Segoe UI,sans-serif;background:#111;color:#eee;padding:24px">
<h1>XuperRelay activo</h1><p>ffmpeg: ${findFfmpeg() ? 'listo' : 'no encontrado'}</p>
<p>En el iPad, abre el reproductor y toca <b>Reproductor 2</b>.</p><ul>${rows}</ul></body>`;
}

const server = http.createServer((request, response) => {
  const parsed = new URL(request.url, `http://${request.headers.host || 'localhost'}`);
  const route = parsed.pathname;
  if (request.method === 'GET' && route === '/') {
    const body = statusPage();
    response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
    response.end(body);
    return;
  }
  if (request.method === 'GET' && route === '/health') {
    sendJson(response, 200, {
      ok: true,
      app: 'xuperrelay',
      version: VERSION,
      name: os.hostname(),
      port: PORT,
      ffmpeg: Boolean(findFfmpeg()),
      sessions: sessions.size
    });
    return;
  }
  if (request.method === 'POST' && (route === '/session' || route === '/sessions')) {
    handleSession(request, response);
    return;
  }
  const match = route.match(/^\/s\/([a-f0-9]{12})\/([A-Za-z0-9.]+)$/);
  if (match) {
    handleMedia(response, match[1], match[2]);
    return;
  }
  const keep = route.match(/^\/s\/([a-f0-9]{12})\/keepalive$/);
  if (keep && request.method === 'POST') {
    const session = sessions.get(keep[1]);
    if (session) {
      touchSession(session);
    }
    sendJson(response, session ? 200 : 404, { ok: Boolean(session) });
    return;
  }
  const drop = route.match(/^\/s\/([a-f0-9]{12})$/);
  if (drop && request.method === 'DELETE') {
    removeSession(drop[1]);
    sendJson(response, 200, { ok: true });
    return;
  }
  response.writeHead(404);
  response.end();
});

const discovery = dgram.createSocket({ type: 'udp4', reuseAddr: true });
discovery.on('message', (message, remote) => {
  if (message.slice(0, 10).toString() !== 'XUPERRELAY') {
    return;
  }
  const reply = Buffer.from(JSON.stringify({
    app: 'xuperrelay',
    name: os.hostname(),
    port: PORT,
    version: VERSION,
    ffmpeg: Boolean(findFfmpeg())
  }));
  discovery.send(reply, remote.port, remote.address);
});
discovery.on('error', (error) => log(`descubrimiento: ${error.message}`));
discovery.bind(PORT, () => {
  try {
    discovery.setBroadcast(true);
  } catch (error) {
    void error;
  }
});

setInterval(() => {
  const now = Date.now();
  sessions.forEach((session) => {
    if (now - session.lastTouch > SESSION_IDLE_MS || now - session.startedAt > SESSION_MAX_MS) {
      removeSession(session.id);
    }
  });
}, 30000).unref();

try {
  fs.mkdirSync(workRoot, { recursive: true });
  fs.readdirSync(workRoot).forEach((entry) => {
    const full = path.join(workRoot, entry);
    try {
      if (Date.now() - fs.statSync(full).mtimeMs > 6 * 60 * 60 * 1000) {
        fs.rmSync(full, { recursive: true, force: true });
      }
    } catch (error) {
      void error;
    }
  });
} catch (error) {
  void error;
}

process.on('SIGINT', () => {
  sessions.forEach((session) => removeSession(session.id));
  process.exit(0);
});

server.listen(PORT, () => {
  log(`XuperRelay ${VERSION} escuchando en el puerto ${PORT}`);
  log(`ffmpeg: ${findFfmpeg() || 'NO ENCONTRADO'}`);
  lanAddresses().forEach((address) => log(`red local: http://${address}:${PORT}`));
  log('En el iPad: reproductor > opciones > Reproductor 2');
  log('Si Windows pregunta por el firewall, permite el acceso en redes privadas');
});
