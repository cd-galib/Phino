// PHINO - File Sharing Host & Web Portal | by Galib
// Built with Flutter — Android, iOS & Desktop
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:open_filex/open_filex.dart' as open_filex;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart' as shelf_router;

// Default local HTTP server port | by Galib
const int kServerPort = 8765;

void main() {
  runApp(const FileShareApp());
}

class FileShareApp extends StatelessWidget {
  const FileShareApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PHINO',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF6C63FF),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF0F0F1A),
        cardColor: const Color(0xFF1C1C2E),
      ),
      home: const SplashScreen(),
    );
  }
}

// ─────────────────────────────────────────────
// Android Native Helpers
// ─────────────────────────────────────────────
class _AndroidNetworkBridge {
  static const MethodChannel _channel = MethodChannel('com.galib.phino/network');

  static Future<void> unbindNetwork() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('unbindNetwork');
    } catch (_) {}
  }

  static Future<void> acquireWifiLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('acquireWifiLock');
    } catch (_) {}
  }

  static Future<void> releaseWifiLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('releaseWifiLock');
    } catch (_) {}
  }

  static Future<List<_LocalIpEntry>> getLocalIps() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('getLocalIps');
      if (raw == null) return const [];
      final entries = <_LocalIpEntry>[];
      for (final item in raw) {
        if (item is Map) {
          final ip = '${item['ip'] ?? ''}'.trim();
          final iface = '${item['iface'] ?? 'lan'}'.trim();
          if (ip.isNotEmpty) {
            entries.add(_LocalIpEntry(ip: ip, iface: iface));
          }
        }
      }
      return entries;
    } catch (_) {
      return const [];
    }
  }

  static Future<Map<String, String>?> saveToDownloads({
    required String sourcePath,
    required String fileName,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'saveToDownloads',
        <String, dynamic>{
          'sourcePath': sourcePath,
          'fileName': fileName,
        },
      );
      if (raw == null) return null;
      final uri = raw['uri']?.toString();
      final displayPath = raw['displayPath']?.toString();
      if (uri == null || uri.isEmpty) return null;
      return <String, String>{
        'uri': uri,
        'displayPath': displayPath ?? 'Downloads/Phino/$fileName',
      };
    } catch (_) {
      return null;
    }
  }

  static Future<bool> openContentUri(String uri) async {
    if (!Platform.isAndroid) return false;
    try {
      final opened = await _channel.invokeMethod<bool>(
        'openContentUri',
        <String, dynamic>{'uri': uri},
      );
      return opened ?? false;
    } catch (_) {
      return false;
    }
  }
}

class _LocalIpEntry {
  final String ip;
  final String iface;

  const _LocalIpEntry({required this.ip, required this.iface});
}

class _SharedFileEntry {
  final String id;
  final String name;
  final int size;
  final String? path;
  final Uint8List? bytes;

  const _SharedFileEntry({
    required this.id,
    required this.name,
    required this.size,
    this.path,
    this.bytes,
  });
}

class _ReceivedFileEntry {
  final String name;
  final int size;
  final String displayPath;
  final String? filePath;
  final String? contentUri;

  const _ReceivedFileEntry({
    required this.name,
    required this.size,
    required this.displayPath,
    this.filePath,
    this.contentUri,
  });
}

bool _isPrivateIpv4(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return false;
  final a = int.tryParse(parts[0]);
  final b = int.tryParse(parts[1]);
  final c = int.tryParse(parts[2]);
  final d = int.tryParse(parts[3]);
  if (a == null || b == null || c == null || d == null) return false;
  if (a == 10) return true;
  if (a == 192 && b == 168) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  return false;
}

bool _isUsableLocalIpv4(String ip) {
  final parsed = InternetAddress.tryParse(ip);
  if (parsed == null || parsed.type != InternetAddressType.IPv4) return false;
  if (parsed.isLoopback || ip == '0.0.0.0') return false;
  return true;
}

int _scoreIpEntry(_LocalIpEntry entry, String? wifiIpHint) {
  final lower = entry.iface.toLowerCase();
  int score = _isPrivateIpv4(entry.ip) ? 0 : 40;

  if (wifiIpHint != null && entry.ip == wifiIpHint) {
    score -= 25;
  }
  if (lower.startsWith('wlan') ||
      lower.startsWith('wifi') ||
      lower.startsWith('ap') ||
      lower.startsWith('swlan') ||
      lower.startsWith('wl')) {
    score -= 20;
  } else if (lower.startsWith('en') ||
      lower.startsWith('eth') ||
      lower.startsWith('rndis')) {
    score -= 10;
  }

  if (lower.startsWith('rmnet') ||
      lower.startsWith('ccmni') ||
      lower.startsWith('pdp') ||
      lower.startsWith('tun') ||
      lower.startsWith('tap') ||
      lower.startsWith('ppp') ||
      lower.startsWith('wg') ||
      lower.startsWith('v4-') ||
      lower.startsWith('dummy')) {
    score += 60;
  }

  if (entry.ip.startsWith('169.254.')) {
    score += 35;
  }
  return score;
}

Future<List<_LocalIpEntry>> _discoverLocalIps() async {
  String? wifiIpHint;
  try {
    final hint = await NetworkInfo().getWifiIP();
    if (hint != null && _isUsableLocalIpv4(hint)) {
      wifiIpHint = hint.trim();
    }
  } catch (_) {}

  final byIp = <String, _LocalIpEntry>{};

  void register(String ip, String iface) {
    final cleanIp = ip.trim();
    if (!_isUsableLocalIpv4(cleanIp)) return;
    final candidate = _LocalIpEntry(ip: cleanIp, iface: iface);
    final existing = byIp[cleanIp];
    if (existing == null ||
        _scoreIpEntry(candidate, wifiIpHint) <
            _scoreIpEntry(existing, wifiIpHint)) {
      byIp[cleanIp] = candidate;
    }
  }

  final nativeEntries = await _AndroidNetworkBridge.getLocalIps();
  for (final e in nativeEntries) {
    register(e.ip, e.iface);
  }

  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    for (final nic in interfaces) {
      for (final addr in nic.addresses) {
        register(addr.address, nic.name);
      }
    }
  } catch (_) {}

  if (wifiIpHint != null) {
    register(wifiIpHint, 'wifi');
  }

  final sorted = byIp.values.toList()
    ..sort((a, b) =>
        _scoreIpEntry(a, wifiIpHint).compareTo(_scoreIpEntry(b, wifiIpHint)));
  return sorted;
}

String _sanitizeFileName(String rawName, String fallbackPrefix) {
  final normalized = rawName.replaceAll('\\', '/');
  var base = p.basename(normalized).trim();
  base = base.replaceAll(RegExp(r'[\x00-\x1F\x7F<>:"/\\|?*]'), '_');
  base = base.replaceAll(RegExp(r'^\.+'), '');
  if (base.isEmpty || base == '.' || base == '..') {
    return '${fallbackPrefix}_${DateTime.now().millisecondsSinceEpoch}';
  }
  return base;
}

String _contentDispositionHeader(String fileName) {
  final asciiFallback = fileName
      .replaceAll(RegExp(r'[^\x20-\x7E]'), '_')
      .replaceAll('"', '_')
      .replaceAll('\\', '_');
  final encoded = Uri.encodeComponent(fileName);
  return 'attachment; filename="$asciiFallback"; filename*=UTF-8\'\'$encoded';
}

Future<Directory> _resolveDownloadDir() async {
  Directory? baseDir;
  if (Platform.isAndroid) {
    try {
      baseDir = await getExternalStorageDirectory();
    } catch (_) {}
  } else {
    try {
      baseDir = await getDownloadsDirectory();
    } catch (_) {}
  }
  baseDir ??= await getApplicationDocumentsDirectory();
  final target = Directory(p.join(baseDir.path, 'Phino'));
  if (!await target.exists()) {
    await target.create(recursive: true);
  }
  return target;
}

Future<String> _uniqueFilePath(String directoryPath, String fileName) async {
  final ext = p.extension(fileName);
  final stem = p.basenameWithoutExtension(fileName);
  var candidate = p.join(directoryPath, fileName);
  var counter = 1;
  while (await File(candidate).exists()) {
    candidate = p.join(directoryPath, '$stem ($counter)$ext');
    counter++;
  }
  return candidate;
}

String _formatBytes(dynamic bytes) {
  final b = (bytes is int) ? bytes : int.tryParse('$bytes') ?? 0;
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) {
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _escapeHtml(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

String _buildWebPortalHtml(String deviceName) {
  final safeDevice =
      _escapeHtml(deviceName.isNotEmpty ? deviceName : 'Hosted Device');
  return '''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>PHINO — $safeDevice</title>
  <link rel="icon" type="image/png" href="/favicon.ico" />
  <style>
    :root {
      --bg: #0f0f1a;
      --card: #1c1c2e;
      --surface: #121222;
      --accent: #6c63ff;
      --accent-soft: rgba(108, 99, 255, 0.14);
      --green: #00e676;
      --text: #f5f6fa;
      --muted: #9aa0b8;
      --border: rgba(255, 255, 255, 0.08);
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.5;
      padding: 20px 14px 48px;
    }
    .container {
      max-width: 760px;
      margin: 0 auto;
      display: flex;
      flex-direction: column;
      gap: 16px;
    }
    .header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 14px 18px;
      background: var(--card);
      border-radius: 16px;
      border: 1px solid var(--border);
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 12px;
    }
    .logo-badge {
      width: 42px;
      height: 42px;
      border-radius: 12px;
      background: #f6f8f5;
      display: flex;
      align-items: center;
      justify-content: center;
      overflow: hidden;
      flex-shrink: 0;
    }
    .logo-badge img {
      width: 34px;
      height: 34px;
      object-fit: contain;
    }
    .brand h1 {
      margin: 0;
      font-size: 18px;
      letter-spacing: 1.2px;
    }
    .brand small {
      display: block;
      color: var(--green);
      font-size: 12px;
    }
    .card {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 18px;
    }
    .card-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      margin-bottom: 12px;
      flex-wrap: wrap;
    }
    .card-title {
      margin: 0;
      font-size: 15px;
      font-weight: 600;
    }
    .muted {
      color: var(--muted);
      font-size: 13px;
    }
    .btn {
      appearance: none;
      border: 0;
      border-radius: 10px;
      padding: 9px 14px;
      font-size: 13px;
      font-weight: 600;
      cursor: pointer;
      color: #fff;
      background: var(--accent);
      text-decoration: none;
      display: inline-flex;
      align-items: center;
      gap: 6px;
    }
    .btn:disabled {
      opacity: 0.5;
      cursor: not-allowed;
    }
    .btn-ghost {
      background: var(--surface);
      border: 1px solid var(--border);
      color: var(--text);
    }
    .btn-green {
      background: #00b85c;
      color: #08180e;
    }
    .file-list {
      display: flex;
      flex-direction: column;
      gap: 10px;
    }
    .file-row {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 12px 14px;
    }
    .file-meta {
      min-width: 0;
      flex: 1;
    }
    .file-name {
      font-weight: 600;
      font-size: 14px;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }
    .file-size {
      font-size: 12px;
      color: var(--muted);
      margin-top: 2px;
    }
    .drop-zone {
      border: 2px dashed rgba(108, 99, 255, 0.5);
      background: var(--accent-soft);
      border-radius: 14px;
      padding: 24px 16px;
      text-align: center;
      cursor: pointer;
      transition: border-color 0.15s ease, background 0.15s ease;
    }
    .drop-zone.dragover {
      border-color: var(--green);
      background: rgba(0, 230, 118, 0.12);
    }
    .drop-zone p {
      margin: 0 0 10px;
      font-size: 14px;
      font-weight: 600;
    }
    .upload-actions {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      margin-top: 12px;
      flex-wrap: wrap;
    }
    .progress-track {
      width: 100%;
      height: 6px;
      border-radius: 999px;
      background: rgba(255, 255, 255, 0.1);
      overflow: hidden;
      margin-top: 8px;
    }
    .progress-fill {
      height: 100%;
      width: 0%;
      background: var(--accent);
      transition: width 0.12s linear;
    }
    .status-ok {
      color: var(--green);
      font-size: 12px;
      font-weight: 600;
    }
    .status-err {
      color: #ff6b6b;
      font-size: 12px;
      font-weight: 600;
    }
    .empty {
      padding: 18px;
      text-align: center;
      background: var(--surface);
      border-radius: 12px;
      color: var(--muted);
      font-size: 13px;
    }
  </style>
</head>
<body>
  <div class="container">
    <header class="header">
      <div class="brand">
        <div class="logo-badge"><img src="/favicon.ico" alt="PHINO" /></div>
        <div>
          <h1>PHINO</h1>
          <small>Connected to $safeDevice</small>
        </div>
      </div>
      <button class="btn btn-ghost" type="button" onclick="refreshAll()">Refresh</button>
    </header>

    <section class="card">
      <div class="card-head">
        <div>
          <h2 class="card-title">Shared Files</h2>
          <div class="muted" id="sharedSummary">Loading shared files...</div>
        </div>
        <button class="btn" id="downloadAllBtn" type="button" onclick="downloadAll()" style="display:none;">Download All</button>
      </div>
      <div id="sharedList" class="file-list"></div>
    </section>

    <section class="card">
      <div class="card-head">
        <div>
          <h2 class="card-title">Upload Files to $safeDevice</h2>
          <div class="muted">Files sent here are saved directly onto the hosted device.</div>
        </div>
      </div>

      <div id="dropZone" class="drop-zone" onclick="document.getElementById('fileInput').click()">
        <p>Tap to choose files or drag &amp; drop here</p>
        <span class="muted">Supports multiple files of any type</span>
        <input id="fileInput" type="file" multiple style="display:none" />
      </div>

      <div id="queueWrap" style="display:none; margin-top: 12px;">
        <div id="uploadQueue" class="file-list"></div>
        <div class="upload-actions">
          <span class="muted" id="uploadHint">Ready to upload</span>
          <div style="display:flex; gap:8px;">
            <button class="btn btn-ghost" type="button" id="clearQueueBtn" onclick="clearQueue()">Clear</button>
            <button class="btn btn-green" type="button" id="uploadBtn" onclick="startUpload()">Upload to Device</button>
          </div>
        </div>
      </div>
    </section>

    <section class="card">
      <div class="card-head">
        <div>
          <h2 class="card-title">Uploaded to $safeDevice</h2>
          <div class="muted" id="receivedSummary">No files uploaded yet in this session.</div>
        </div>
      </div>
      <div id="receivedList" class="file-list"></div>
    </section>
  </div>

  <script>
    let sharedFiles = [];
    let selectedQueue = [];
    let isUploading = false;

    function formatSize(bytes) {
      const b = Number(bytes) || 0;
      if (b < 1024) return b + ' B';
      if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB';
      if (b < 1024 * 1024 * 1024) return (b / (1024 * 1024)).toFixed(1) + ' MB';
      return (b / (1024 * 1024 * 1024)).toFixed(2) + ' GB';
    }

    async function loadSharedFiles() {
      try {
        const res = await fetch('/api/files', { cache: 'no-store' });
        sharedFiles = await res.json();
        renderSharedFiles();
      } catch (err) {
        document.getElementById('sharedSummary').textContent = 'Could not reach host.';
      }
    }

    function renderSharedFiles() {
      const listEl = document.getElementById('sharedList');
      const summaryEl = document.getElementById('sharedSummary');
      const dlAllBtn = document.getElementById('downloadAllBtn');
      listEl.innerHTML = '';

      if (!sharedFiles.length) {
        summaryEl.textContent = '0 files shared right now';
        dlAllBtn.style.display = 'none';
        const empty = document.createElement('div');
        empty.className = 'empty';
        empty.textContent = 'No shared files yet. You can still upload files to the hosted device below.';
        listEl.appendChild(empty);
        return;
      }

      summaryEl.textContent = sharedFiles.length + ' file(s) ready to download';
      dlAllBtn.style.display = sharedFiles.length > 1 ? 'inline-flex' : 'none';

      for (const item of sharedFiles) {
        const row = document.createElement('div');
        row.className = 'file-row';

        const meta = document.createElement('div');
        meta.className = 'file-meta';

        const name = document.createElement('div');
        name.className = 'file-name';
        name.textContent = item.name;

        const size = document.createElement('div');
        size.className = 'file-size';
        size.textContent = formatSize(item.size);

        meta.appendChild(name);
        meta.appendChild(size);

        const link = document.createElement('a');
        link.className = 'btn';
        link.href = '/file/' + encodeURIComponent(item.id);
        link.setAttribute('download', item.name);
        link.textContent = 'Download';

        row.appendChild(meta);
        row.appendChild(link);
        listEl.appendChild(row);
      }
    }

    function downloadAll() {
      sharedFiles.forEach((item, idx) => {
        setTimeout(() => {
          const a = document.createElement('a');
          a.href = '/file/' + encodeURIComponent(item.id);
          a.setAttribute('download', item.name);
          document.body.appendChild(a);
          a.click();
          a.remove();
        }, idx * 400);
      });
    }

    async function loadReceivedFiles() {
      try {
        const res = await fetch('/api/received', { cache: 'no-store' });
        const list = await res.json();
        const wrap = document.getElementById('receivedList');
        const summary = document.getElementById('receivedSummary');
        wrap.innerHTML = '';

        if (!list.length) {
          summary.textContent = 'No files uploaded yet in this session.';
          return;
        }
        summary.textContent = list.length + ' file(s) saved on hosted device';

        for (const item of list) {
          const row = document.createElement('div');
          row.className = 'file-row';
          const meta = document.createElement('div');
          meta.className = 'file-meta';

          const name = document.createElement('div');
          name.className = 'file-name';
          name.textContent = item.name;

          const sub = document.createElement('div');
          sub.className = 'file-size';
          sub.textContent = formatSize(item.size) + ' • ' + item.savedTo;

          meta.appendChild(name);
          meta.appendChild(sub);
          row.appendChild(meta);

          const badge = document.createElement('span');
          badge.className = 'status-ok';
          badge.textContent = 'Saved ✓';
          row.appendChild(badge);
          wrap.appendChild(row);
        }
      } catch (_) {}
    }

    function addFilesToQueue(fileList) {
      if (isUploading) return;
      for (const file of fileList) {
        selectedQueue.push({ file, progress: 0, state: 'pending', message: '' });
      }
      renderQueue();
    }

    function clearQueue() {
      if (isUploading) return;
      selectedQueue = [];
      document.getElementById('fileInput').value = '';
      renderQueue();
    }

    function renderQueue() {
      const wrap = document.getElementById('queueWrap');
      const queueEl = document.getElementById('uploadQueue');
      const hint = document.getElementById('uploadHint');
      queueEl.innerHTML = '';

      if (!selectedQueue.length) {
        wrap.style.display = 'none';
        return;
      }
      wrap.style.display = 'block';
      hint.textContent = selectedQueue.length + ' file(s) selected';

      selectedQueue.forEach((entry, idx) => {
        const row = document.createElement('div');
        row.className = 'file-row';
        row.style.flexDirection = 'column';
        row.style.alignItems = 'stretch';

        const top = document.createElement('div');
        top.style.display = 'flex';
        top.style.justifyContent = 'space-between';
        top.style.gap = '10px';

        const meta = document.createElement('div');
        meta.className = 'file-meta';

        const name = document.createElement('div');
        name.className = 'file-name';
        name.textContent = entry.file.name;

        const size = document.createElement('div');
        size.className = 'file-size';
        size.textContent = formatSize(entry.file.size);

        meta.appendChild(name);
        meta.appendChild(size);

        const status = document.createElement('span');
        status.id = 'q-status-' + idx;
        if (entry.state === 'done') {
          status.className = 'status-ok';
          status.textContent = 'Uploaded ✓';
        } else if (entry.state === 'error') {
          status.className = 'status-err';
          status.textContent = entry.message || 'Failed';
        } else if (entry.state === 'uploading') {
          status.className = 'muted';
          status.textContent = entry.progress + '%';
        } else {
          status.className = 'muted';
          status.textContent = 'Ready';
        }

        top.appendChild(meta);
        top.appendChild(status);
        row.appendChild(top);

        const track = document.createElement('div');
        track.className = 'progress-track';
        const fill = document.createElement('div');
        fill.className = 'progress-fill';
        fill.id = 'q-fill-' + idx;
        fill.style.width = entry.progress + '%';
        if (entry.state === 'done') fill.style.background = '#00e676';
        if (entry.state === 'error') fill.style.background = '#ff6b6b';
        track.appendChild(fill);
        row.appendChild(track);

        queueEl.appendChild(row);
      });
    }

    function uploadSingleFile(entry, idx) {
      return new Promise((resolve) => {
        const xhr = new XMLHttpRequest();
        xhr.open('POST', '/api/upload?name=' + encodeURIComponent(entry.file.name), true);
        xhr.setRequestHeader('Content-Type', 'application/octet-stream');

        xhr.upload.onprogress = (ev) => {
          if (ev.lengthComputable && ev.total > 0) {
            const pct = Math.min(100, Math.round((ev.loaded / ev.total) * 100));
            entry.progress = pct;
            const fill = document.getElementById('q-fill-' + idx);
            const status = document.getElementById('q-status-' + idx);
            if (fill) fill.style.width = pct + '%';
            if (status) status.textContent = pct + '%';
          }
        };

        xhr.onload = () => {
          if (xhr.status >= 200 && xhr.status < 300) {
            entry.state = 'done';
            entry.progress = 100;
          } else {
            entry.state = 'error';
            entry.message = 'HTTP ' + xhr.status;
          }
          renderQueue();
          resolve();
        };

        xhr.onerror = () => {
          entry.state = 'error';
          entry.message = 'Connection error';
          renderQueue();
          resolve();
        };

        entry.state = 'uploading';
        xhr.send(entry.file);
      });
    }

    async function startUpload() {
      if (isUploading || !selectedQueue.length) return;
      isUploading = true;
      document.getElementById('uploadBtn').disabled = true;
      document.getElementById('clearQueueBtn').disabled = true;
      document.getElementById('uploadHint').textContent = 'Uploading...';

      for (let i = 0; i < selectedQueue.length; i++) {
        if (selectedQueue[i].state === 'done') continue;
        await uploadSingleFile(selectedQueue[i], i);
      }

      isUploading = false;
      document.getElementById('uploadBtn').disabled = false;
      document.getElementById('clearQueueBtn').disabled = false;
      document.getElementById('uploadHint').textContent = 'Finished uploading';
      await loadReceivedFiles();
    }

    function refreshAll() {
      loadSharedFiles();
      loadReceivedFiles();
    }

    const inputEl = document.getElementById('fileInput');
    inputEl.addEventListener('change', (e) => {
      if (e.target.files && e.target.files.length) {
        addFilesToQueue(e.target.files);
      }
    });

    const dropZone = document.getElementById('dropZone');
    ['dragenter', 'dragover'].forEach((evt) => {
      dropZone.addEventListener(evt, (e) => {
        e.preventDefault();
        dropZone.classList.add('dragover');
      });
    });
    ['dragleave', 'drop'].forEach((evt) => {
      dropZone.addEventListener(evt, (e) => {
        e.preventDefault();
        dropZone.classList.remove('dragover');
      });
    });
    dropZone.addEventListener('drop', (e) => {
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length) {
        addFilesToQueue(e.dataTransfer.files);
      }
    });

    refreshAll();
    setInterval(refreshAll, 5000);
  </script>
</body>
</html>
''';
}

// ─────────────────────────────────────────────
// Splash Screen (Zoom & Fade Out Logo)
// ─────────────────────────────────────────────
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scaleAnim;
  late final Animation<double> _opacityAnim;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1700),
    );

    _scaleAnim = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(begin: 0.85, end: 1.0)
            .chain(CurveTween(curve: Curves.easeOut)),
        weight: 35,
      ),
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: 2.3)
            .chain(CurveTween(curve: Curves.easeInCubic)),
        weight: 65,
      ),
    ]).animate(_controller);

    _opacityAnim = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(begin: 0.0, end: 1.0)
            .chain(CurveTween(curve: Curves.easeOut)),
        weight: 20,
      ),
      TweenSequenceItem(
        tween: ConstantTween<double>(1.0),
        weight: 25,
      ),
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: 0.0)
            .chain(CurveTween(curve: Curves.easeInQuad)),
        weight: 55,
      ),
    ]).animate(_controller);

    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        Navigator.of(context).pushReplacement(
          PageRouteBuilder(
            transitionDuration: const Duration(milliseconds: 350),
            pageBuilder: (_, __, ___) => const HomePage(),
            transitionsBuilder: (_, animation, __, child) {
              return FadeTransition(opacity: animation, child: child);
            },
          ),
        );
      }
    });

    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F0F1A),
      body: Center(
        child: AnimatedBuilder(
          animation: _controller,
          builder: (_, child) {
            return Opacity(
              opacity: _opacityAnim.value.clamp(0.0, 1.0),
              child: Transform.scale(
                scale: _scaleAnim.value,
                child: child,
              ),
            );
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 148,
                height: 148,
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: const Color(0xFFF6F8F5),
                  borderRadius: BorderRadius.circular(38),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF6C63FF).withValues(alpha: 0.28),
                      blurRadius: 48,
                      spreadRadius: 8,
                    ),
                  ],
                ),
                child: Image.asset(
                  'assets/logo.png',
                  fit: BoxFit.contain,
                ),
              ),
              const SizedBox(height: 28),
              const Text(
                'PHINO',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 36,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 6,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Local Wi-Fi File Host',
                style: TextStyle(
                  color: Color(0xFF6C63FF),
                  fontSize: 14,
                  letterSpacing: 1.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
// Unified Host Page
// ─────────────────────────────────────────────
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final List<_SharedFileEntry> _sharedFiles = [];
  final List<_ReceivedFileEntry> _receivedFiles = [];

  HttpServer? _server;
  Uint8List? _logoBytes;
  bool _isHosting = false;
  bool _isStarting = false;
  bool _hasError = false;
  String _deviceModel = '';
  List<_LocalIpEntry> _localIps = [];
  String _primaryIp = '';
  String _statusMessage = 'Tap Host to start sharing and receiving via browser';
  int _nextFileSeq = 0;

  @override
  void initState() {
    super.initState();
    _loadDeviceModel();
    _loadLogoAsset();
  }

  @override
  void dispose() {
    _stopHost(updateUi: false);
    super.dispose();
  }

  Future<void> _loadDeviceModel() async {
    final info = DeviceInfoPlugin();
    String model = '';
    try {
      if (Platform.isAndroid) {
        final android = await info.androidInfo;
        model = android.model;
      } else if (Platform.isIOS) {
        final ios = await info.iosInfo;
        model = ios.name;
      } else {
        model = Platform.localHostname;
      }
    } catch (_) {}
    if (mounted) setState(() => _deviceModel = model);
  }

  Future<void> _loadLogoAsset() async {
    try {
      final data = await rootBundle.load('assets/logo.png');
      _logoBytes = data.buffer.asUint8List();
    } catch (_) {}
  }

  Future<void> _requestDiscoveryPermissions() async {
    if (!Platform.isAndroid) return;
    try {
      await [
        Permission.nearbyWifiDevices,
        Permission.locationWhenInUse,
      ].request();
    } catch (_) {}
  }

  Future<void> _pickFiles() async {
    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (result == null || result.files.isEmpty) return;

      final added = <_SharedFileEntry>[];
      int skipped = 0;

      for (final f in result.files) {
        final id = 'f_${++_nextFileSeq}';
        if (f.path != null && f.path!.isNotEmpty) {
          final diskFile = File(f.path!);
          if (await diskFile.exists()) {
            final len = await diskFile.length();
            added.add(_SharedFileEntry(
              id: id,
              name: f.name,
              size: len,
              path: f.path,
            ));
            continue;
          }
        }
        if (f.bytes != null) {
          added.add(_SharedFileEntry(
            id: id,
            name: f.name,
            size: f.bytes!.length,
            bytes: f.bytes,
          ));
          continue;
        }
        skipped++;
      }

      if (!mounted) return;
      if (added.isEmpty) {
        setState(() {
          _hasError = true;
          _statusMessage =
              'Could not read the selected file(s). Please try picking again.';
        });
        return;
      }

      setState(() {
        _sharedFiles.addAll(added);
        _hasError = false;
        if (!_isHosting) {
          _statusMessage = skipped > 0
              ? '${_sharedFiles.length} file(s) ready ($skipped skipped). Tap Host to begin.'
              : '${_sharedFiles.length} file(s) ready. Tap Host to begin.';
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _hasError = true;
          _statusMessage = 'Could not open file picker: $e';
        });
      }
    }
  }

  void _removeSharedFile(String id) {
    setState(() {
      _sharedFiles.removeWhere((item) => item.id == id);
    });
  }

  void _clearSharedFiles() {
    setState(() {
      _sharedFiles.clear();
    });
  }

  Future<void> _refreshIps({bool allowPermissionPrompt = false}) async {
    var ips = await _discoverLocalIps();
    if (ips.isEmpty && allowPermissionPrompt) {
      await _requestDiscoveryPermissions();
      ips = await _discoverLocalIps();
    }
    if (!mounted) return;
    setState(() {
      _localIps = ips;
      _primaryIp = ips.isNotEmpty ? ips.first.ip : '';
    });
  }

  String _urlForIp(String ip) => 'http://$ip:$kServerPort';

  _SharedFileEntry? _findSharedFile(String key) {
    for (final entry in _sharedFiles) {
      if (entry.id == key) return entry;
    }
    final idx = int.tryParse(key);
    if (idx != null && idx >= 0 && idx < _sharedFiles.length) {
      return _sharedFiles[idx];
    }
    return null;
  }

  Future<shelf.Response> _handleFileUpload(shelf.Request req) async {
    final rawName = req.url.queryParameters['name'] ??
        req.headers['x-file-name'] ??
        'upload';
    final safeName = _sanitizeFileName(rawName, 'upload');
    final dir = await _resolveDownloadDir();
    final savePath = await _uniqueFilePath(dir.path, safeName);
    final outFile = File(savePath);
    final sink = outFile.openWrite();
    int written = 0;

    try {
      await sink.addStream(req.read());
      await sink.flush();
      await sink.close();
      written = await outFile.length();
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await outFile.exists()) {
          await outFile.delete();
        }
      } catch (_) {}
      return shelf.Response.internalServerError(
        body: jsonEncode(<String, dynamic>{
          'ok': false,
          'error': 'Upload interrupted: $e',
        }),
        headers: const {'Content-Type': 'application/json; charset=utf-8'},
      );
    }

    String? contentUri;
    String displayPath = savePath;
    if (Platform.isAndroid) {
      final saved = await _AndroidNetworkBridge.saveToDownloads(
        sourcePath: savePath,
        fileName: p.basename(savePath),
      );
      if (saved != null) {
        contentUri = saved['uri'];
        displayPath = saved['displayPath'] ?? 'Downloads/Phino/$safeName';
        try {
          await outFile.delete();
        } catch (_) {}
      }
    }

    final receivedEntry = _ReceivedFileEntry(
      name: p.basename(savePath),
      size: written,
      displayPath: displayPath,
      filePath: contentUri == null ? savePath : null,
      contentUri: contentUri,
    );

    if (mounted) {
      setState(() {
        _receivedFiles.insert(0, receivedEntry);
      });
    }

    return shelf.Response.ok(
      jsonEncode(<String, dynamic>{
        'ok': true,
        'name': receivedEntry.name,
        'size': receivedEntry.size,
        'savedTo': receivedEntry.displayPath,
      }),
      headers: const {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
      },
    );
  }

  Future<void> _startHost() async {
    if (_isStarting) return;
    setState(() {
      _isStarting = true;
      _hasError = false;
      _statusMessage = 'Starting local host...';
    });

    await _stopHost(updateUi: false);
    await _AndroidNetworkBridge.unbindNetwork();
    await _AndroidNetworkBridge.acquireWifiLock();

    try {
      final router = shelf_router.Router();

      router.get('/', (shelf.Request req) {
        return shelf.Response.ok(
          _buildWebPortalHtml(_deviceModel),
          headers: const {
            'Content-Type': 'text/html; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      });

      router.get('/favicon.ico', (shelf.Request req) {
        final bytes = _logoBytes;
        if (bytes == null) {
          return shelf.Response(204);
        }
        return shelf.Response.ok(
          bytes,
          headers: const {'Content-Type': 'image/png'},
        );
      });

      router.get('/ping', (shelf.Request req) {
        return shelf.Response.ok(
          jsonEncode(<String, dynamic>{
            'app': 'PHINO',
            'device': _deviceModel,
            'port': kServerPort,
            'sharedCount': _sharedFiles.length,
            'receivedCount': _receivedFiles.length,
          }),
          headers: const {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      });

      router.get('/api/files', (shelf.Request req) {
        final list = _sharedFiles
            .map((f) => <String, dynamic>{
                  'id': f.id,
                  'name': f.name,
                  'size': f.size,
                })
            .toList();
        return shelf.Response.ok(
          jsonEncode(list),
          headers: const {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      });

      router.get('/list', (shelf.Request req) {
        final list = _sharedFiles
            .map((f) => <String, dynamic>{
                  'id': f.id,
                  'name': f.name,
                  'size': f.size,
                })
            .toList();
        return shelf.Response.ok(
          jsonEncode(list),
          headers: const {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      });

      router.get('/api/received', (shelf.Request req) {
        final list = _receivedFiles
            .map((f) => <String, dynamic>{
                  'name': f.name,
                  'size': f.size,
                  'savedTo': f.displayPath,
                })
            .toList();
        return shelf.Response.ok(
          jsonEncode(list),
          headers: const {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
          },
        );
      });

      router.get('/file/<key>', (shelf.Request req, String key) async {
        final entry = _findSharedFile(key);
        if (entry == null) {
          return shelf.Response.notFound('File not found');
        }

        if (entry.path != null) {
          final diskFile = File(entry.path!);
          if (!await diskFile.exists()) {
            return shelf.Response.notFound('File no longer exists');
          }
          final actualLen = await diskFile.length();
          return shelf.Response.ok(
            diskFile.openRead(),
            headers: <String, String>{
              'Content-Type': 'application/octet-stream',
              'Content-Disposition': _contentDispositionHeader(entry.name),
              'Content-Length': '$actualLen',
            },
            context: const <String, Object>{
              'shelf.io.buffer_output': false,
            },
          );
        }

        if (entry.bytes != null) {
          return shelf.Response.ok(
            entry.bytes!,
            headers: <String, String>{
              'Content-Type': 'application/octet-stream',
              'Content-Disposition': _contentDispositionHeader(entry.name),
              'Content-Length': '${entry.bytes!.length}',
            },
          );
        }

        return shelf.Response.notFound('File unavailable');
      });

      router.post('/api/upload', _handleFileUpload);
      router.post('/upload', _handleFileUpload);

      final handler = const shelf.Pipeline()
          .addMiddleware(shelf.logRequests())
          .addHandler(router.call);

      final server = await shelf_io.serve(
        handler,
        InternetAddress.anyIPv4,
        kServerPort,
        shared: true,
      );
      server.idleTimeout = const Duration(minutes: 10);
      _server = server;

      await _refreshIps(allowPermissionPrompt: true);
      if (!mounted) {
        await _stopHost(updateUi: false);
        return;
      }

      setState(() {
        _isHosting = true;
        _isStarting = false;
        _hasError = false;
        _statusMessage = _primaryIp.isNotEmpty
            ? 'Hosting active — open the URL below in any browser'
            : 'Hosting on port $kServerPort — connect Wi-Fi or open your hotspot IP :$kServerPort in browser';
      });
    } catch (e) {
      await _stopHost(updateUi: false);
      if (mounted) {
        setState(() {
          _isHosting = false;
          _isStarting = false;
          _hasError = true;
          _statusMessage = 'Failed to host on port $kServerPort: $e';
        });
      }
    }
  }

  Future<void> _stopHost({bool updateUi = true}) async {
    await _AndroidNetworkBridge.releaseWifiLock();
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;

    if (updateUi && mounted) {
      setState(() {
        _isHosting = false;
        _isStarting = false;
        _hasError = false;
        _statusMessage = _sharedFiles.isEmpty
            ? 'Tap Host to start sharing and receiving via browser'
            : '${_sharedFiles.length} file(s) ready. Tap Host to begin.';
      });
    }
  }

  void _copyUrl(String url) {
    Clipboard.setData(ClipboardData(text: url));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied $url'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  Future<void> _openReceivedFile(_ReceivedFileEntry entry) async {
    if (entry.contentUri != null) {
      final opened = await _AndroidNetworkBridge.openContentUri(entry.contentUri!);
      if (!opened && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved at ${entry.displayPath}')),
        );
      }
      return;
    }

    if (entry.filePath != null) {
      final res = await open_filex.OpenFilex.open(entry.filePath!);
      if (res.type != open_filex.ResultType.done && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(res.message)),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final primaryUrl = _primaryIp.isNotEmpty ? _urlForIp(_primaryIp) : '';

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F0F1A),
        title: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: const Color(0xFFF6F8F5),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Image.asset('assets/logo.png', fit: BoxFit.contain),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'PHINO',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                    letterSpacing: 1.2,
                  ),
                ),
                if (_deviceModel.isNotEmpty)
                  Text(
                    _deviceModel,
                    style: const TextStyle(
                      color: Color(0xFF6C63FF),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                const Text(
                  'Developed by Galib',
                  style: TextStyle(color: Colors.white38, fontSize: 10),
                ),
              ],
            ),
          ],
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        'Shared Files',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      if (_sharedFiles.isNotEmpty) ...[
                        Text(
                          '${_sharedFiles.length} file(s)',
                          style: const TextStyle(
                            color: Color(0xFF6C63FF),
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: _clearSharedFiles,
                          child: const Text(
                            'Clear',
                            style: TextStyle(
                              color: Colors.white54,
                              fontSize: 12,
                              decoration: TextDecoration.underline,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (_sharedFiles.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Center(
                        child: Column(
                          children: [
                            Icon(
                              Icons.folder_copy_outlined,
                              color: Colors.white24,
                              size: 40,
                            ),
                            SizedBox(height: 8),
                            Text(
                              'No files added yet — optional if only receiving from browser',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.white38, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    )
                  else
                    ..._sharedFiles.map(
                      (f) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.insert_drive_file_rounded,
                              color: Color(0xFF6C63FF),
                              size: 26,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    f.name,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  Text(
                                    _formatBytes(f.size),
                                    style: const TextStyle(
                                      color: Colors.white54,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: 'Remove',
                              icon: const Icon(
                                Icons.close_rounded,
                                color: Colors.white38,
                                size: 18,
                              ),
                              onPressed: () => _removeSharedFile(f.id),
                            ),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _pickFiles,
                      icon: const Icon(Icons.add_rounded),
                      label: Text(
                        _sharedFiles.isEmpty
                            ? 'Add Files to Share'
                            : 'Add More Files',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF6C63FF),
                        side: const BorderSide(color: Color(0xFF6C63FF)),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        _isHosting
                            ? Icons.wifi_tethering_rounded
                            : Icons.wifi_tethering_off_rounded,
                        color: _hasError
                            ? Colors.redAccent
                            : (_isHosting
                                ? const Color(0xFF00E676)
                                : Colors.white38),
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _statusMessage,
                          style: TextStyle(
                            color: _hasError
                                ? Colors.redAccent
                                : (_isHosting
                                    ? const Color(0xFF00E676)
                                    : Colors.white54),
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_isHosting) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0F0F1A),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: const Color(0xFF6C63FF).withValues(alpha: 0.4),
                        ),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.public_rounded,
                            color: Color(0xFF00E676),
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: SelectableText(
                              primaryUrl.isNotEmpty
                                  ? primaryUrl
                                  : 'http://<device-ip>:$kServerPort',
                              style: TextStyle(
                                color: primaryUrl.isNotEmpty
                                    ? Colors.white
                                    : Colors.orangeAccent,
                                fontFamily: 'monospace',
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Refresh IP',
                            icon: const Icon(
                              Icons.refresh_rounded,
                              color: Colors.white54,
                              size: 18,
                            ),
                            onPressed: () =>
                                _refreshIps(allowPermissionPrompt: true),
                          ),
                          if (primaryUrl.isNotEmpty)
                            IconButton(
                              tooltip: 'Copy URL',
                              icon: const Icon(
                                Icons.copy_rounded,
                                color: Color(0xFF6C63FF),
                                size: 18,
                              ),
                              onPressed: () => _copyUrl(primaryUrl),
                            ),
                        ],
                      ),
                    ),
                    if (_localIps.length > 1) ...[
                      const SizedBox(height: 10),
                      const Text(
                        'Other addresses (tap to copy):',
                        style: TextStyle(color: Colors.white38, fontSize: 11),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: _localIps.map((entry) {
                          final url = _urlForIp(entry.ip);
                          return ActionChip(
                            backgroundColor: const Color(0xFF0F0F1A),
                            side: BorderSide(
                              color: entry.ip == _primaryIp
                                  ? const Color(0xFF6C63FF)
                                  : Colors.white12,
                            ),
                            label: Text(
                              '$url (${entry.iface})',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontFamily: 'monospace',
                                fontSize: 11,
                              ),
                            ),
                            onPressed: () => _copyUrl(url),
                          );
                        }).toList(),
                      ),
                    ],
                    if (primaryUrl.isEmpty) ...[
                      const SizedBox(height: 8),
                      const Text(
                        'If hosting via mobile hotspot, open http://192.168.43.1:8765 (or your hotspot gateway IP:8765) in your browser.',
                        style: TextStyle(
                          color: Colors.orangeAccent,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton.icon(
                      onPressed: _isStarting
                          ? null
                          : (_isHosting ? () => _stopHost() : _startHost),
                      icon: _isStarting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              _isHosting
                                  ? Icons.stop_rounded
                                  : Icons.cast_connected_rounded,
                            ),
                      label: Text(
                        _isStarting
                            ? 'Starting...'
                            : (_isHosting ? 'Stop Hosting' : 'Host'),
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _isHosting
                            ? Colors.redAccent
                            : const Color(0xFF6C63FF),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        elevation: 0,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (_receivedFiles.isNotEmpty) ...[
              const SizedBox(height: 16),
              _Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          'Received from Browser',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${_receivedFiles.length} file(s)',
                          style: const TextStyle(
                            color: Color(0xFF00E676),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    ..._receivedFiles.map(
                      (item) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.download_done_rounded,
                              color: Color(0xFF00E676),
                              size: 24,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.name,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  Text(
                                    '${_formatBytes(item.size)} • ${item.displayPath}',
                                    style: const TextStyle(
                                      color: Colors.white54,
                                      fontSize: 11,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: 'Open',
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                color: Color(0xFF6C63FF),
                                size: 20,
                              ),
                              onPressed: () => _openReceivedFile(item),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 16),
            const _InfoBox(
              icon: Icons.devices_rounded,
              text:
                  'Tap Host, then enter the shown http://IP:8765 address in any browser on the same Wi-Fi or hotspot to download shared files or upload files back to this device.',
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
// Reusable Widgets
// ─────────────────────────────────────────────
class _Card extends StatelessWidget {
  final Widget child;

  const _Card({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF1C1C2E),
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }
}

class _InfoBox extends StatelessWidget {
  final IconData icon;
  final String text;

  const _InfoBox({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF6C63FF).withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFF6C63FF).withValues(alpha: 0.3),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: const Color(0xFF6C63FF), size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: 12,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
