// PHINO - File Sharing App | by Galib
// Built with Flutter — Android, iOS & Desktop
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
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

// Local WiFi server & discovery ports | by Galib
const int kServerPort = 8765;
const int kDiscoveryPort = 8766;
final String _kAppSessionId =
    '${identityHashCode(Object())}_${DateTime.now().microsecondsSinceEpoch}';

// App entry point | by Galib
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
// Network & File Helpers
// ─────────────────────────────────────────────
class _AndroidNetworkBridge {
  static const MethodChannel _channel = MethodChannel('com.galib.phino/network');

  static Future<bool> bindToWifi() async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>('bindToWifi');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> unbindNetwork() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('unbindNetwork');
    } catch (_) {}
  }

  static Future<void> acquireMulticastLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('acquireMulticastLock');
    } catch (_) {}
  }

  static Future<void> releaseMulticastLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('releaseMulticastLock');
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

class _ParsedEndpoint {
  final String host;
  final int port;

  const _ParsedEndpoint({required this.host, required this.port});

  String get baseUrl => host.contains(':') ? 'http://[$host]:$port' : 'http://$host:$port';
}

class _DiscoveredPeer {
  final String ip;
  final int port;
  final String device;
  final int fileCount;
  final DateTime lastSeen;

  const _DiscoveredPeer({
    required this.ip,
    required this.port,
    required this.device,
    required this.fileCount,
    required this.lastSeen,
  });
}

class _SharedFileEntry {
  final String name;
  final int size;
  final String? path;
  final Uint8List? bytes;

  const _SharedFileEntry({
    required this.name,
    required this.size,
    this.path,
    this.bytes,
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

bool _isPrivateLanHost(String host) {
  final lower = host.toLowerCase();
  if (_isPrivateIpv4(lower)) return true;
  if (lower.startsWith('127.') || lower == 'localhost' || lower.endsWith('.local')) {
    return true;
  }
  if (lower.startsWith('fe80:') || lower.startsWith('fc') || lower.startsWith('fd')) {
    return true;
  }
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
        _scoreIpEntry(candidate, wifiIpHint) < _scoreIpEntry(existing, wifiIpHint)) {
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
    ..sort((a, b) => _scoreIpEntry(a, wifiIpHint).compareTo(_scoreIpEntry(b, wifiIpHint)));
  return sorted;
}

_ParsedEndpoint? _parseEndpoint(String rawInput) {
  final trimmed = rawInput.trim();
  if (trimmed.isEmpty) return null;

  final withScheme =
      trimmed.contains('://') ? trimmed : 'http://$trimmed';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty) return null;

  final port = uri.hasPort && uri.port > 0 && uri.port <= 65535
      ? uri.port
      : kServerPort;
  return _ParsedEndpoint(host: uri.host, port: port);
}

Dio _createLocalDio({
  Duration receiveTimeout = const Duration(minutes: 30),
}) {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: receiveTimeout,
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      client.findProxy = (uri) => 'DIRECT';
      return client;
    },
  );
  return dio;
}

String _sanitizeFileName(String rawName, int fallbackIndex) {
  final normalized = rawName.replaceAll('\\', '/');
  var base = p.basename(normalized).trim();
  base = base.replaceAll(RegExp(r'[\x00-\x1F\x7F<>:"/\\|?*]'), '_');
  base = base.replaceAll(RegExp(r'^\.+'), '');
  if (base.isEmpty || base == '.' || base == '..') {
    return 'file_$fallbackIndex';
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

String _formatDioError(Object error) {
  if (error is TimeoutException) {
    return 'Connection timed out. Check both devices are on the same Wi-Fi/hotspot and turn off VPN.';
  }
  if (error is DioException) {
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.sendTimeout) {
      return 'Connection timed out. Make sure both devices are on the same Wi-Fi or hotspot.';
    }
    final inner = error.error;
    if (inner is SocketException) {
      final msg = inner.message.toLowerCase();
      if (msg.contains('refused')) {
        return 'Connection refused. Make sure the sender tapped "Start Sharing".';
      }
      if (msg.contains('unreachable') || msg.contains('no route')) {
        return 'Host unreachable. Connect both devices to the same Wi-Fi or hotspot.';
      }
      return 'Network error: ${inner.message}';
    }
    if (error.response != null) {
      return 'Server returned HTTP ${error.response?.statusCode ?? ''}.';
    }
    return 'Could not connect: ${error.message ?? 'unknown network error'}';
  }
  return 'Could not connect. Check the IP address and Wi-Fi connection.';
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

// ─────────────────────────────────────────────
// Splash Screen with Animation
// ─────────────────────────────────────────────
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with TickerProviderStateMixin {
  late AnimationController _scaleController;
  late AnimationController _fadeController;
  late AnimationController _slideController;
  late AnimationController _pulseController;

  late Animation<double> _scaleAnim;
  late Animation<double> _fadeAnim;
  late Animation<Offset> _slideAnim;
  late Animation<double> _pulseAnim;

  @override
  void initState() {
    super.initState();

    _scaleController = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 800));
    _scaleAnim =
        CurvedAnimation(parent: _scaleController, curve: Curves.elasticOut);

    _fadeController = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 600));
    _fadeAnim = CurvedAnimation(parent: _fadeController, curve: Curves.easeIn);

    _slideController = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 700));
    _slideAnim = Tween<Offset>(begin: const Offset(0, 0.5), end: Offset.zero)
        .animate(CurvedAnimation(
            parent: _slideController, curve: Curves.easeOutCubic));

    _pulseController = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 1200))
      ..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.6, end: 1.0).animate(
        CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut));

    _fadeController.forward();
    Future.delayed(const Duration(milliseconds: 200), () {
      if (mounted) _scaleController.forward();
    });
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) _slideController.forward();
    });

    Future.delayed(const Duration(milliseconds: 2400), () {
      if (mounted) {
        Navigator.of(context).pushReplacement(
          PageRouteBuilder(
            transitionDuration: const Duration(milliseconds: 500),
            pageBuilder: (_, __, ___) => const HomePage(),
            transitionsBuilder: (_, animation, __, child) {
              return FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween<Offset>(
                          begin: const Offset(0, 0.05), end: Offset.zero)
                      .animate(animation),
                  child: child,
                ),
              );
            },
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _scaleController.dispose();
    _fadeController.dispose();
    _slideController.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F0F1A),
      body: FadeTransition(
        opacity: _fadeAnim,
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedBuilder(
                animation: _pulseAnim,
                builder: (_, child) {
                  return Container(
                    width: 160,
                    height: 160,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF6C63FF)
                              .withValues(alpha: 0.3 * _pulseAnim.value),
                          blurRadius: 60 * _pulseAnim.value,
                          spreadRadius: 20 * _pulseAnim.value,
                        ),
                      ],
                    ),
                    child: child,
                  );
                },
                child: ScaleTransition(
                  scale: _scaleAnim,
                  child: Container(
                    width: 140,
                    height: 140,
                    decoration: BoxDecoration(
                      color: const Color(0xFF1C1C2E),
                      borderRadius: BorderRadius.circular(36),
                      border: Border.all(
                          color: const Color(0xFF6C63FF).withValues(alpha: 0.4),
                          width: 2),
                    ),
                    child: const Center(
                      child: Icon(Icons.swap_horiz_rounded,
                          color: Color(0xFF6C63FF), size: 72),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 36),
              SlideTransition(
                position: _slideAnim,
                child: FadeTransition(
                  opacity: _slideController,
                  child: const Column(
                    children: [
                      Text(
                        'PHINO',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 42,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 6,
                        ),
                      ),
                      SizedBox(height: 8),
                      Text(
                        'Share files. Instantly.',
                        style: TextStyle(
                          color: Color(0xFF6C63FF),
                          fontSize: 15,
                          fontWeight: FontWeight.w400,
                          letterSpacing: 1.5,
                        ),
                      ),
                      SizedBox(height: 6),
                      Text(
                        'Developed by Galib',
                        style: TextStyle(
                          color: Colors.white24,
                          fontSize: 12,
                          letterSpacing: 1,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 80),
              SlideTransition(
                position: _slideAnim,
                child: FadeTransition(
                  opacity: _slideController,
                  child: AnimatedBuilder(
                    animation: _pulseController,
                    builder: (_, __) {
                      return Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: List.generate(3, (i) {
                          final delay = i * 0.3;
                          final val =
                              (_pulseController.value - delay).clamp(0.0, 1.0);
                          return Container(
                            margin: const EdgeInsets.symmetric(horizontal: 5),
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFF6C63FF)
                                  .withValues(alpha: 0.3 + 0.7 * val),
                            ),
                          );
                        }),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _selectedTab = 0;
  String _deviceModel = '';

  @override
  void initState() {
    super.initState();
    _loadDeviceModel();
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F0F1A),
        title: Row(
          children: [
            const Icon(Icons.swap_horiz_rounded,
                color: Color(0xFF6C63FF), size: 28),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('PHINO',
                    style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 18,
                        letterSpacing: 1.2)),
                if (_deviceModel.isNotEmpty)
                  Text(_deviceModel,
                      style: const TextStyle(
                          color: Color(0xFF6C63FF),
                          fontSize: 11,
                          fontWeight: FontWeight.w500)),
                const Text('Developed by Galib',
                    style: TextStyle(color: Colors.white38, fontSize: 10)),
              ],
            ),
          ],
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(50),
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF1C1C2E),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                _TabButton(
                  label: 'Send',
                  icon: Icons.upload_rounded,
                  selected: _selectedTab == 0,
                  onTap: () => setState(() => _selectedTab = 0),
                ),
                _TabButton(
                  label: 'Receive',
                  icon: Icons.download_rounded,
                  selected: _selectedTab == 1,
                  onTap: () => setState(() => _selectedTab = 1),
                ),
              ],
            ),
          ),
        ),
      ),
      body: IndexedStack(
        index: _selectedTab,
        children: [
          SendTab(deviceModel: _deviceModel),
          const ReceiveTab(),
        ],
      ),
    );
  }
}

class _TabButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _TabButton({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: selected ? const Color(0xFF6C63FF) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white, size: 18),
              const SizedBox(width: 6),
              Text(label,
                  style: const TextStyle(
                      color: Colors.white, fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
// SEND TAB
// ─────────────────────────────────────────────
class SendTab extends StatefulWidget {
  final String deviceModel;

  const SendTab({super.key, this.deviceModel = ''});

  @override
  State<SendTab> createState() => _SendTabState();
}

class _SendTabState extends State<SendTab> {
  List<_SharedFileEntry> _selectedFiles = [];
  HttpServer? _server;
  RawDatagramSocket? _beaconSocket;
  Timer? _beaconTimer;
  bool _isServing = false;
  bool _isStarting = false;
  bool _hasError = false;
  List<_LocalIpEntry> _localIps = [];
  String _myIp = '';
  String _statusMessage = 'Select files to share';

  @override
  void dispose() {
    _stopServer(updateUi: false);
    super.dispose();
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

      final entries = <_SharedFileEntry>[];
      int skipped = 0;

      for (final f in result.files) {
        if (f.path != null && f.path!.isNotEmpty) {
          final diskFile = File(f.path!);
          if (await diskFile.exists()) {
            final len = await diskFile.length();
            entries.add(_SharedFileEntry(
              name: f.name,
              size: len,
              path: f.path,
            ));
            continue;
          }
        }
        if (f.bytes != null) {
          entries.add(_SharedFileEntry(
            name: f.name,
            size: f.bytes!.length,
            bytes: f.bytes,
          ));
          continue;
        }
        skipped++;
      }

      if (entries.isEmpty) {
        if (mounted) {
          setState(() {
            _hasError = true;
            _statusMessage =
                'Could not read the selected file(s). Please try picking them again.';
          });
        }
        return;
      }

      await _stopServer();
      if (!mounted) return;
      setState(() {
        _selectedFiles = entries;
        _isServing = false;
        _hasError = false;
        _statusMessage = skipped > 0
            ? '${entries.length} file(s) ready ($skipped unreadable skipped). Tap "Start Sharing".'
            : '${entries.length} file(s) selected. Tap "Start Sharing".';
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

  Future<void> _refreshIps({bool allowPermissionPrompt = false}) async {
    var ips = await _discoverLocalIps();
    if (ips.isEmpty && allowPermissionPrompt) {
      await _requestDiscoveryPermissions();
      ips = await _discoverLocalIps();
    }
    if (!mounted) return;
    setState(() {
      _localIps = ips;
      _myIp = ips.isNotEmpty ? ips.first.ip : '';
    });
  }

  void _sendDiscoveryBeacon() {
    final socket = _beaconSocket;
    if (socket == null || !_isServing) return;

    final payload = jsonEncode(<String, dynamic>{
      'app': 'PHINO',
      'session': _kAppSessionId,
      'port': kServerPort,
      'device': widget.deviceModel.isNotEmpty ? widget.deviceModel : 'PHINO Sender',
      'files': _selectedFiles.length,
      'ips': _localIps.map((e) => e.ip).toList(),
    });
    final bytes = utf8.encode(payload);

    final targets = <String>{'255.255.255.255'};
    for (final entry in _localIps) {
      final parts = entry.ip.split('.');
      if (parts.length == 4) {
        targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
      }
    }

    for (final target in targets) {
      final addr = InternetAddress.tryParse(target);
      if (addr == null) continue;
      try {
        socket.send(bytes, addr, kDiscoveryPort);
      } catch (_) {}
    }
  }

  Future<void> _startBroadcastBeacon() async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      _beaconSocket = socket;
      _sendDiscoveryBeacon();
      _beaconTimer?.cancel();
      _beaconTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _sendDiscoveryBeacon(),
      );
    } catch (_) {}
  }

  Future<void> _startServer() async {
    if (_selectedFiles.isEmpty || _isStarting) return;
    setState(() {
      _isStarting = true;
      _hasError = false;
      _statusMessage = 'Starting local server...';
    });

    await _stopServer(updateUi: false);

    try {
      final router = shelf_router.Router();

      router.get('/ping', (shelf.Request req) {
        return shelf.Response.ok(
          jsonEncode(<String, dynamic>{
            'app': 'PHINO',
            'device': widget.deviceModel,
            'files': _selectedFiles.length,
          }),
          headers: const {'Content-Type': 'application/json; charset=utf-8'},
        );
      });

      router.get('/list', (shelf.Request req) {
        final list = _selectedFiles
            .map((f) => <String, dynamic>{'name': f.name, 'size': f.size})
            .toList();
        return shelf.Response.ok(
          jsonEncode(list),
          headers: const {'Content-Type': 'application/json; charset=utf-8'},
        );
      });

      router.get('/file/<index>', (shelf.Request req, String index) async {
        final i = int.tryParse(index);
        if (i == null || i < 0 || i >= _selectedFiles.length) {
          return shelf.Response.notFound('File not found');
        }
        final file = _selectedFiles[i];

        if (file.path != null) {
          final diskFile = File(file.path!);
          if (!await diskFile.exists()) {
            return shelf.Response.notFound('File no longer exists');
          }
          final actualLen = await diskFile.length();
          final stream = diskFile.openRead();
          return shelf.Response.ok(
            stream,
            headers: <String, String>{
              'Content-Type': 'application/octet-stream',
              'Content-Disposition': _contentDispositionHeader(file.name),
              'Content-Length': '$actualLen',
            },
            context: const <String, Object>{
              'shelf.io.buffer_output': false,
            },
          );
        }

        if (file.bytes != null) {
          return shelf.Response.ok(
            file.bytes!,
            headers: <String, String>{
              'Content-Type': 'application/octet-stream',
              'Content-Disposition': _contentDispositionHeader(file.name),
              'Content-Length': '${file.bytes!.length}',
            },
          );
        }

        return shelf.Response.notFound('File unavailable');
      });

      final handler = const shelf.Pipeline()
          .addMiddleware(shelf.logRequests())
          .addHandler(router.call);

      final server = await shelf_io.serve(
        handler,
        InternetAddress.anyIPv4,
        kServerPort,
        shared: true,
      );
      server.idleTimeout = const Duration(minutes: 5);
      _server = server;

      await _refreshIps(allowPermissionPrompt: true);
      if (!mounted) {
        await _stopServer(updateUi: false);
        return;
      }

      setState(() {
        _isServing = true;
        _isStarting = false;
        _hasError = _myIp.isEmpty;
        _statusMessage = _myIp.isNotEmpty
            ? 'Sharing ${_selectedFiles.length} file(s) on port $kServerPort'
            : 'Server running, but no Wi-Fi/Hotspot IP detected. Connect to Wi-Fi or turn on Hotspot and tap Refresh.';
      });

      await _startBroadcastBeacon();
    } catch (e) {
      await _stopServer(updateUi: false);
      if (mounted) {
        setState(() {
          _isServing = false;
          _isStarting = false;
          _hasError = true;
          _statusMessage = 'Failed to start server on port $kServerPort: $e';
        });
      }
    }
  }

  Future<void> _stopServer({bool updateUi = true}) async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    try {
      _beaconSocket?.close();
    } catch (_) {}
    _beaconSocket = null;

    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;

    if (updateUi && mounted) {
      setState(() {
        _isServing = false;
        _isStarting = false;
        _hasError = false;
        _statusMessage = _selectedFiles.isEmpty
            ? 'Select files to share'
            : '${_selectedFiles.length} file(s) selected. Tap "Start Sharing".';
      });
    }
  }

  void _copyIp(String ip) {
    Clipboard.setData(ClipboardData(text: ip));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied $ip'),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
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
                    const Text('Selected Files',
                        style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w500)),
                    const Spacer(),
                    if (_selectedFiles.isNotEmpty)
                      Text('${_selectedFiles.length} file(s)',
                          style: const TextStyle(
                              color: Color(0xFF6C63FF), fontSize: 12)),
                  ],
                ),
                const SizedBox(height: 12),
                if (_selectedFiles.isEmpty)
                  const Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Column(children: [
                        Icon(Icons.insert_drive_file_outlined,
                            color: Colors.white24, size: 48),
                        SizedBox(height: 8),
                        Text('No files selected',
                            style: TextStyle(color: Colors.white38)),
                      ]),
                    ),
                  )
                else
                  ..._selectedFiles.map((f) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(children: [
                          const Icon(Icons.insert_drive_file_rounded,
                              color: Color(0xFF6C63FF), size: 28),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(f.name,
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w600),
                                      overflow: TextOverflow.ellipsis),
                                  Text(_formatBytes(f.size),
                                      style: const TextStyle(
                                          color: Colors.white54, fontSize: 11)),
                                ]),
                          ),
                        ]),
                      )),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: (_isServing || _isStarting) ? null : _pickFiles,
                    icon: const Icon(Icons.folder_open_rounded),
                    label: const Text('Browse Files (Multiple)'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF6C63FF),
                      side: const BorderSide(color: Color(0xFF6C63FF)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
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
                Row(children: [
                  Icon(
                    _isServing
                        ? Icons.wifi_tethering_rounded
                        : Icons.wifi_tethering_off_rounded,
                    color: _hasError
                        ? Colors.orangeAccent
                        : (_isServing
                            ? const Color(0xFF00E676)
                            : Colors.white38),
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(_statusMessage,
                        style: TextStyle(
                            color: _hasError
                                ? Colors.orangeAccent
                                : (_isServing
                                    ? const Color(0xFF00E676)
                                    : Colors.white54),
                            fontSize: 13)),
                  ),
                ]),
                if (_isServing) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                        color: const Color(0xFF0F0F1A),
                        borderRadius: BorderRadius.circular(8)),
                    child: Row(children: [
                      const Icon(Icons.link, color: Colors.white38, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                            _myIp.isNotEmpty ? _myIp : 'No IP detected',
                            style: TextStyle(
                                color: _myIp.isNotEmpty
                                    ? Colors.white70
                                    : Colors.orangeAccent,
                                fontFamily: 'monospace',
                                fontSize: 16)),
                      ),
                      IconButton(
                        tooltip: 'Refresh IP',
                        icon: const Icon(Icons.refresh_rounded,
                            color: Colors.white54, size: 18),
                        onPressed: () async {
                          await _refreshIps(allowPermissionPrompt: true);
                          _sendDiscoveryBeacon();
                        },
                      ),
                      if (_myIp.isNotEmpty)
                        IconButton(
                          tooltip: 'Copy IP',
                          icon: const Icon(Icons.copy,
                              color: Color(0xFF6C63FF), size: 18),
                          onPressed: () => _copyIp(_myIp),
                        ),
                    ]),
                  ),
                  if (_localIps.length > 1) ...[
                    const SizedBox(height: 10),
                    const Text('Other detected addresses (tap to copy):',
                        style: TextStyle(color: Colors.white38, fontSize: 11)),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: _localIps.map((entry) {
                        return ActionChip(
                          backgroundColor: const Color(0xFF0F0F1A),
                          side: BorderSide(
                            color: entry.ip == _myIp
                                ? const Color(0xFF6C63FF)
                                : Colors.white12,
                          ),
                          label: Text(
                            '${entry.ip} (${entry.iface})',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontFamily: 'monospace',
                              fontSize: 11,
                            ),
                          ),
                          onPressed: () => _copyIp(entry.ip),
                        );
                      }).toList(),
                    ),
                  ],
                  const SizedBox(height: 6),
                  const Text(
                      'Share this IP with the receiver (port 8765). Nearby receivers will also detect you automatically.',
                      style: TextStyle(color: Colors.white38, fontSize: 11)),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 54,
            child: ElevatedButton.icon(
              onPressed: (_selectedFiles.isEmpty || _isStarting)
                  ? null
                  : (_isServing ? () => _stopServer() : _startServer),
              icon: _isStarting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : Icon(_isServing ? Icons.stop_rounded : Icons.share_rounded),
              label: Text(
                  _isStarting
                      ? 'Starting...'
                      : (_isServing ? 'Stop Sharing' : 'Start Sharing'),
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold)),
              style: ElevatedButton.styleFrom(
                backgroundColor:
                    _isServing ? Colors.redAccent : const Color(0xFF6C63FF),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 16),
          const _InfoBox(
            icon: Icons.info_outline_rounded,
            text:
                'Both devices must be on the same Wi-Fi or personal hotspot. No internet connection is required.',
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────
// RECEIVE TAB
// ─────────────────────────────────────────────
class ReceiveTab extends StatefulWidget {
  const ReceiveTab({super.key});

  @override
  State<ReceiveTab> createState() => _ReceiveTabState();
}

class _ReceiveTabState extends State<ReceiveTab> {
  final TextEditingController _ipController = TextEditingController();
  final Dio _dio = _createLocalDio();
  final Map<String, _DiscoveredPeer> _nearbyPeers = {};

  RawDatagramSocket? _discoverySocket;
  Timer? _peerCleanupTimer;
  _ParsedEndpoint? _connectedEndpoint;

  List<Map<String, dynamic>> _fileList = [];
  bool _isConnecting = false;
  bool _isConnected = false;
  bool _hasError = false;
  bool _isDownloadingAll = false;
  String _statusMessage = '';
  final Map<int, double> _progress = {};
  final Map<int, String> _savedPaths = {};
  final Map<int, String> _savedUris = {};
  final Map<int, String> _savedLabels = {};

  @override
  void initState() {
    super.initState();
    _startDiscoveryListener();
  }

  @override
  void dispose() {
    _peerCleanupTimer?.cancel();
    try {
      _discoverySocket?.close();
    } catch (_) {}
    _discoverySocket = null;
    _AndroidNetworkBridge.releaseMulticastLock();
    _AndroidNetworkBridge.unbindNetwork();
    _ipController.dispose();
    _dio.close(force: true);
    super.dispose();
  }

  Future<void> _startDiscoveryListener() async {
    await _AndroidNetworkBridge.acquireMulticastLock();
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        kDiscoveryPort,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      _discoverySocket = socket;

      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null) return;
        try {
          final decoded = jsonDecode(utf8.decode(datagram.data));
          if (decoded is! Map || decoded['app'] != 'PHINO') return;
          if (decoded['session'] == _kAppSessionId) return;

          final senderIp = datagram.address.address;
          if (!_isUsableLocalIpv4(senderIp)) return;

          final portRaw = decoded['port'];
          final port = portRaw is int ? portRaw : kServerPort;
          final deviceRaw = '${decoded['device'] ?? 'PHINO Sender'}'.trim();
          final device = deviceRaw.isNotEmpty ? deviceRaw : 'PHINO Sender';
          final filesRaw = decoded['files'];
          final fileCount = filesRaw is int ? filesRaw : 0;

          if (!mounted) return;
          setState(() {
            _nearbyPeers[senderIp] = _DiscoveredPeer(
              ip: senderIp,
              port: port,
              device: device,
              fileCount: fileCount,
              lastSeen: DateTime.now(),
            );
          });
        } catch (_) {}
      });

      _peerCleanupTimer = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!mounted || _nearbyPeers.isEmpty) return;
        final cutoff = DateTime.now().subtract(const Duration(seconds: 8));
        final expired = _nearbyPeers.entries
            .where((e) => e.value.lastSeen.isBefore(cutoff))
            .map((e) => e.key)
            .toList();
        if (expired.isNotEmpty) {
          setState(() {
            for (final key in expired) {
              _nearbyPeers.remove(key);
            }
          });
        }
      });
    } catch (_) {}
  }

  Future<Response<dynamic>> _getWithLanRouting(_ParsedEndpoint endpoint) async {
    final useWifiBind = _isPrivateLanHost(endpoint.host);
    bool boundToWifi = false;
    if (useWifiBind) {
      boundToWifi = await _AndroidNetworkBridge.bindToWifi();
    }

    try {
      return await _dio.get<dynamic>(
        '${endpoint.baseUrl}/list',
        options: Options(receiveTimeout: const Duration(seconds: 8)),
      );
    } catch (firstError) {
      if (boundToWifi) {
        await _AndroidNetworkBridge.unbindNetwork();
        return await _dio.get<dynamic>(
          '${endpoint.baseUrl}/list',
          options: Options(receiveTimeout: const Duration(seconds: 8)),
        );
      }
      rethrow;
    }
  }

  Future<void> _connect() async {
    final endpoint = _parseEndpoint(_ipController.text);
    if (endpoint == null) {
      setState(() {
        _hasError = true;
        _isConnected = false;
        _statusMessage = 'Enter a valid IP address (e.g. 192.168.1.5).';
      });
      return;
    }

    FocusScope.of(context).unfocus();
    setState(() {
      _isConnecting = true;
      _fileList = [];
      _isConnected = false;
      _hasError = false;
      _connectedEndpoint = null;
      _statusMessage = 'Connecting to ${endpoint.host}:${endpoint.port}...';
      _progress.clear();
      _savedPaths.clear();
      _savedUris.clear();
      _savedLabels.clear();
    });

    try {
      final response = await _getWithLanRouting(endpoint);
      final rawData =
          response.data is String ? jsonDecode(response.data as String) : response.data;
      if (rawData is! List) {
        throw const FormatException('Unexpected response from sender');
      }
      final list = rawData
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();

      if (!mounted) return;
      setState(() {
        _fileList = list;
        _connectedEndpoint = endpoint;
        _isConnected = true;
        _isConnecting = false;
        _hasError = false;
        _statusMessage = 'Connected! ${list.length} file(s) ready.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isConnecting = false;
        _isConnected = false;
        _hasError = true;
        _statusMessage = _formatDioError(e);
      });
    }
  }

  Future<void> _downloadFile(int index) async {
    final endpoint = _connectedEndpoint ?? _parseEndpoint(_ipController.text);
    if (endpoint == null || index < 0 || index >= _fileList.length) return;
    if (_progress.containsKey(index)) return;

    final rawName = '${_fileList[index]['name'] ?? 'file_$index'}';
    final safeName = _sanitizeFileName(rawName, index);
    final dir = await _resolveDownloadDir();
    final savePath = await _uniqueFilePath(dir.path, safeName);

    if (!mounted) return;
    setState(() {
      _progress[index] = 0.0;
      _savedPaths.remove(index);
      _savedUris.remove(index);
      _savedLabels.remove(index);
      _hasError = false;
    });

    try {
      await _dio.download(
        '${endpoint.baseUrl}/file/$index',
        savePath,
        onReceiveProgress: (received, total) {
          if (!mounted) return;
          if (total > 0) {
            setState(() => _progress[index] = (received / total).clamp(0.0, 1.0));
          } else {
            setState(() => _progress[index] = -1.0);
          }
        },
      );

      String? contentUri;
      String displayLabel = savePath;
      if (Platform.isAndroid) {
        final saved = await _AndroidNetworkBridge.saveToDownloads(
          sourcePath: savePath,
          fileName: p.basename(savePath),
        );
        if (saved != null) {
          contentUri = saved['uri'];
          displayLabel = saved['displayPath'] ?? 'Downloads/Phino/$safeName';
          try {
            await File(savePath).delete();
          } catch (_) {}
        }
      }

      if (!mounted) return;
      setState(() {
        _progress[index] = 1.0;
        if (contentUri != null) {
          _savedUris[index] = contentUri;
        } else {
          _savedPaths[index] = savePath;
        }
        _savedLabels[index] = displayLabel;
      });
    } catch (e) {
      try {
        final partial = File(savePath);
        if (await partial.exists()) {
          await partial.delete();
        }
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        _progress.remove(index);
        _hasError = true;
        _statusMessage = 'Download failed for "$safeName": ${_formatDioError(e)}';
      });
    }
  }

  Future<void> _downloadAll() async {
    if (_isDownloadingAll || _fileList.isEmpty) return;
    setState(() => _isDownloadingAll = true);
    try {
      for (int i = 0; i < _fileList.length; i++) {
        if (!_savedPaths.containsKey(i) && !_savedUris.containsKey(i)) {
          await _downloadFile(i);
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isDownloadingAll = false);
      }
    }
  }

  Future<void> _openDownloaded(int index) async {
    final uri = _savedUris[index];
    if (uri != null) {
      final opened = await _AndroidNetworkBridge.openContentUri(uri);
      if (!opened && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'No app found to open this file. Saved at ${_savedLabels[index] ?? 'Downloads/Phino'}',
            ),
          ),
        );
      }
      return;
    }

    final path = _savedPaths[index];
    if (path != null) {
      final res = await open_filex.OpenFilex.open(path);
      if (res.type != open_filex.ResultType.done && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(res.message)),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final peers = _nearbyPeers.values.toList()
      ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (peers.isNotEmpty) ...[
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.radar_rounded,
                          color: Color(0xFF00E676), size: 18),
                      SizedBox(width: 8),
                      Text(
                        'Nearby Senders Found',
                        style: TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ...peers.map((peer) {
                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0F0F1A),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                            color: const Color(0xFF6C63FF)
                                .withValues(alpha: 0.35)),
                      ),
                      child: ListTile(
                        dense: true,
                        leading: const Icon(Icons.phone_android_rounded,
                            color: Color(0xFF6C63FF)),
                        title: Text(peer.device,
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600)),
                        subtitle: Text(
                          '${peer.ip} • ${peer.fileCount} file(s)',
                          style: const TextStyle(
                              color: Colors.white54,
                              fontFamily: 'monospace',
                              fontSize: 12),
                        ),
                        trailing: const Icon(Icons.arrow_forward_rounded,
                            color: Color(0xFF00E676)),
                        onTap: _isConnecting
                            ? null
                            : () {
                                _ipController.text = peer.port == kServerPort
                                    ? peer.ip
                                    : '${peer.ip}:${peer.port}';
                                _connect();
                              },
                      ),
                    );
                  }),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],
          _Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Enter Sender\'s IP',
                    style: TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                        fontWeight: FontWeight.w500)),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _ipController,
                      keyboardType: TextInputType.url,
                      textInputAction: TextInputAction.go,
                      autocorrect: false,
                      enableSuggestions: false,
                      onSubmitted: (_) {
                        if (!_isConnecting) _connect();
                      },
                      style: const TextStyle(
                          color: Colors.white,
                          fontFamily: 'monospace',
                          fontSize: 16),
                      decoration: InputDecoration(
                        hintText: '192.168.1.5',
                        hintStyle: const TextStyle(color: Colors.white24),
                        filled: true,
                        fillColor: const Color(0xFF0F0F1A),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 14),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  ElevatedButton(
                    onPressed: _isConnecting ? null : _connect,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF6C63FF),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    child: _isConnecting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                                strokeWidth: 2, color: Colors.white))
                        : const Text('Connect'),
                  ),
                ]),
                if (_statusMessage.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(_statusMessage,
                      style: TextStyle(
                          fontSize: 12,
                          color: _hasError
                              ? Colors.redAccent
                              : (_isConnected
                                  ? const Color(0xFF00E676)
                                  : Colors.white54))),
                ],
              ],
            ),
          ),
          if (_fileList.isNotEmpty) ...[
            const SizedBox(height: 16),
            Row(children: [
              Text('${_fileList.length} File(s) Available',
                  style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 13,
                      fontWeight: FontWeight.w500)),
              const Spacer(),
              TextButton.icon(
                onPressed: _isDownloadingAll ? null : _downloadAll,
                icon: const Icon(Icons.download_for_offline_rounded, size: 16),
                label: Text(_isDownloadingAll ? 'Downloading...' : 'Download All'),
                style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFF6C63FF)),
              ),
            ]),
            const SizedBox(height: 8),
            ..._fileList.asMap().entries.map((entry) {
              final i = entry.key;
              final file = entry.value;
              final prog = _progress[i];
              final isSaved =
                  _savedPaths.containsKey(i) || _savedUris.containsKey(i);
              final savedLabel = _savedLabels[i];

              return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                    color: const Color(0xFF1C1C2E),
                    borderRadius: BorderRadius.circular(12)),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const Icon(Icons.insert_drive_file_rounded,
                            color: Color(0xFF6C63FF), size: 28),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('${file['name'] ?? 'file_$i'}',
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w600),
                                    overflow: TextOverflow.ellipsis),
                                Text(_formatBytes(file['size']),
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 11)),
                              ]),
                        ),
                        if (isSaved)
                          IconButton(
                            tooltip: 'Open file',
                            icon: const Icon(Icons.open_in_new_rounded,
                                color: Color(0xFF00E676), size: 22),
                            onPressed: () => _openDownloaded(i),
                          )
                        else
                          IconButton(
                            tooltip: 'Download',
                            icon: const Icon(Icons.download_rounded,
                                color: Color(0xFF6C63FF), size: 22),
                            onPressed:
                                prog != null ? null : () => _downloadFile(i),
                          ),
                      ]),
                      if (prog != null && !isSaved) ...[
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                            value: prog >= 0 ? prog : null,
                            backgroundColor: Colors.white12,
                            color: const Color(0xFF6C63FF),
                            borderRadius: BorderRadius.circular(4)),
                        if (prog >= 0) ...[
                          const SizedBox(height: 4),
                          Text('${(prog * 100).toStringAsFixed(0)}%',
                              style: const TextStyle(
                                  color: Colors.white54, fontSize: 11)),
                        ],
                      ],
                      if (isSaved)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            savedLabel != null
                                ? 'Saved to $savedLabel'
                                : 'Downloaded',
                            style: const TextStyle(
                                color: Color(0xFF00E676), fontSize: 12),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ]),
              );
            }),
          ],
          const SizedBox(height: 16),
          const _InfoBox(
            icon: Icons.wifi_rounded,
            text:
                'Tap a nearby sender above or ask the sender for their IP, enter it, and tap Connect.',
          ),
        ],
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
          borderRadius: BorderRadius.circular(16)),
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
        border:
            Border.all(color: const Color(0xFF6C63FF).withValues(alpha: 0.3)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: const Color(0xFF6C63FF), size: 18),
        const SizedBox(width: 10),
        Expanded(
            child: Text(text,
                style: const TextStyle(
                    color: Colors.white54, fontSize: 12, height: 1.5))),
      ]),
    );
  }
}
