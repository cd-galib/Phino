"""Configure generated Android project manifest, network config, Gradle SDK, and native helpers for PHINO."""

from pathlib import Path
import struct
import xml.etree.ElementTree as ET
import zlib

ANDROID_NS = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", ANDROID_NS)

REQUIRED_PERMISSIONS = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_WIFI_STATE",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.CHANGE_NETWORK_STATE",
    "android.permission.CHANGE_WIFI_MULTICAST_STATE",
    "android.permission.WAKE_LOCK",
    "android.permission.NEARBY_WIFI_DEVICES",
    "android.permission.ACCESS_FINE_LOCATION",
    "android.permission.ACCESS_COARSE_LOCATION",
    "android.permission.READ_EXTERNAL_STORAGE",
    "android.permission.WRITE_EXTERNAL_STORAGE",
    "android.permission.MANAGE_EXTERNAL_STORAGE",
    "android.permission.READ_MEDIA_IMAGES",
    "android.permission.READ_MEDIA_VIDEO",
    "android.permission.READ_MEDIA_AUDIO",
]

NETWORK_SECURITY_CONFIG_XML = """<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <base-config cleartextTrafficPermitted="true">
        <trust-anchors>
            <certificates src="system" />
        </trust-anchors>
    </base-config>
</network-security-config>
"""

KTS_COMPILE_SDK_PATCH = """
subprojects {
    afterEvaluate {
        if (plugins.hasPlugin("com.android.library")) {
            val androidExt = extensions.findByName("android")
            if (androidExt != null) {
                try {
                    val getSdk = androidExt.javaClass.getMethod("getCompileSdk")
                    val current = (getSdk.invoke(androidExt) as? Int) ?: 0
                    if (current < 36) {
                        androidExt.javaClass
                            .getMethod("setCompileSdk", Int::class.javaObjectType)
                            .invoke(androidExt, 36)
                    }
                } catch (_: Throwable) {
                    try {
                        androidExt.javaClass
                            .getMethod("compileSdkVersion", Int::class.javaPrimitiveType)
                            .invoke(androidExt, 36)
                    } catch (_: Throwable) {
                    }
                }
            }
        }
    }
}
"""

GROOVY_COMPILE_SDK_PATCH = """
subprojects {
    afterEvaluate { project ->
        if (project.plugins.hasPlugin('com.android.library')) {
            project.android {
                if ((compileSdk ?: 0) < 36) {
                    compileSdk 36
                }
            }
        }
    }
}
"""

MAIN_ACTIVITY_TEMPLATE = """{package_line}

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Collections
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {{
    companion object {{
        private const val CHANNEL = "com.galib.phino/network"
    }}

    private var wifiNetwork: Network? = null
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {{
        super.configureFlutterEngine(flutterEngine)
        registerWifiMonitor()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler {{ call, result ->
            when (call.method) {{
                "bindToWifi" -> {{
                    result.success(bindProcessToWifi())
                }}
                "unbindNetwork" -> {{
                    unbindProcessNetwork()
                    result.success(true)
                }}
                "acquireMulticastLock" -> {{
                    result.success(acquireMulticastLock())
                }}
                "releaseMulticastLock" -> {{
                    releaseMulticastLock()
                    result.success(true)
                }}
                "acquireWifiLock" -> {{
                    result.success(acquireWifiLock())
                }}
                "releaseWifiLock" -> {{
                    releaseWifiLock()
                    result.success(true)
                }}
                "getLocalIps" -> {{
                    result.success(collectLocalIps())
                }}
                "saveToDownloads" -> {{
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType")
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {{
                        result.success(null)
                    }} else {{
                        ioExecutor.execute {{
                            val saved = saveToPublicDownloads(sourcePath, fileName, mimeType)
                            runOnUiThread {{ result.success(saved) }}
                        }}
                    }}
                }}
                "openContentUri" -> {{
                    val uriStr = call.argument<String>("uri")
                    val mimeType = call.argument<String>("mimeType")
                    if (uriStr.isNullOrBlank()) {{
                        result.success(false)
                    }} else {{
                        result.success(openUri(uriStr, mimeType))
                    }}
                }}
                else -> result.notImplemented()
            }}
        }}
    }}

    private fun connectivityManager(): ConnectivityManager? {{
        return applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    }}

    private fun registerWifiMonitor() {{
        val cm = connectivityManager() ?: return
        if (wifiCallback != null) return
        try {{
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()
            val callback = object : ConnectivityManager.NetworkCallback() {{
                override fun onAvailable(network: Network) {{
                    wifiNetwork = network
                }}

                override fun onLost(network: Network) {{
                    if (wifiNetwork == network) {{
                        wifiNetwork = null
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && cm.boundNetworkForProcess == network) {{
                            cm.bindProcessToNetwork(null)
                        }}
                    }}
                }}
            }}
            cm.registerNetworkCallback(request, callback)
            wifiCallback = callback
        }} catch (_: Exception) {{
        }}
    }}

    private fun findWifiNetwork(cm: ConnectivityManager): Network? {{
        wifiNetwork?.let {{ net ->
            val caps = cm.getNetworkCapabilities(net)
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {{
                return net
            }}
        }}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {{
            val active = cm.activeNetwork
            val caps = if (active != null) cm.getNetworkCapabilities(active) else null
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {{
                wifiNetwork = active
                return active
            }}
        }}
        return null
    }}

    private fun bindProcessToWifi(): Boolean {{
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        val cm = connectivityManager() ?: return false
        val wifi = findWifiNetwork(cm) ?: return false
        return try {{
            cm.bindProcessToNetwork(wifi)
        }} catch (_: Exception) {{
            false
        }}
    }}

    private fun unbindProcessNetwork() {{
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val cm = connectivityManager() ?: return
        try {{
            cm.bindProcessToNetwork(null)
        }} catch (_: Exception) {{
        }}
    }}

    private fun acquireMulticastLock(): Boolean {{
        return try {{
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return false
            if (multicastLock == null) {{
                multicastLock = wm.createMulticastLock("phino_discovery").apply {{
                    setReferenceCounted(false)
                }}
            }}
            if (multicastLock?.isHeld == false) {{
                multicastLock?.acquire()
            }}
            true
        }} catch (_: Exception) {{
            false
        }}
    }}

    private fun releaseMulticastLock() {{
        try {{
            if (multicastLock?.isHeld == true) {{
                multicastLock?.release()
            }}
        }} catch (_: Exception) {{
        }}
    }}

    private fun acquireWifiLock(): Boolean {{
        return try {{
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return false
            if (wifiLock == null) {{
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {{
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                }} else {{
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }}
                wifiLock = wm.createWifiLock(mode, "phino_host").apply {{
                    setReferenceCounted(false)
                }}
            }}
            if (wifiLock?.isHeld == false) {{
                wifiLock?.acquire()
            }}
            true
        }} catch (_: Exception) {{
            false
        }}
    }}

    private fun releaseWifiLock() {{
        try {{
            if (wifiLock?.isHeld == true) {{
                wifiLock?.release()
            }}
        }} catch (_: Exception) {{
        }}
    }}

    private fun collectLocalIps(): List<Map<String, String>> {{
        val results = mutableListOf<Map<String, String>>()
        val seen = mutableSetOf<String>()

        fun addIp(ip: String?, iface: String) {{
            if (ip.isNullOrBlank() || !seen.add(ip)) return
            results.add(mapOf("ip" to ip, "iface" to iface))
        }}

        val cm = connectivityManager()
        if (cm != null) {{
            val wifiNet = findWifiNetwork(cm)
            if (wifiNet != null) {{
                val lp = cm.getLinkProperties(wifiNet)
                val ifaceName = lp?.interfaceName ?: "wifi"
                lp?.linkAddresses?.forEach {{ link ->
                    val addr = link.address
                    if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {{
                        addIp(addr.hostAddress, ifaceName)
                    }}
                }}
            }}
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {{
                val active = cm.activeNetwork
                if (active != null && active != wifiNet) {{
                    val caps = cm.getNetworkCapabilities(active)
                    val isCellular = caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true &&
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true
                    if (!isCellular) {{
                        val lp = cm.getLinkProperties(active)
                        val ifaceName = lp?.interfaceName ?: "network"
                        lp?.linkAddresses?.forEach {{ link ->
                            val addr = link.address
                            if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {{
                                addIp(addr.hostAddress, ifaceName)
                            }}
                        }}
                    }}
                }}
            }}
        }}

        try {{
            val interfaces = NetworkInterface.getNetworkInterfaces()
            if (interfaces != null) {{
                for (nic in Collections.list(interfaces)) {{
                    if (!nic.isUp || nic.isLoopback) continue
                    val ifaceName = nic.name ?: "lan"
                    for (addr in Collections.list(nic.inetAddresses)) {{
                        if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {{
                            addIp(addr.hostAddress, ifaceName)
                        }}
                    }}
                }}
            }}
        }} catch (_: Exception) {{
        }}

        return results
    }}

    private fun resolveMimeType(fileName: String, fallback: String?): String {{
        val ext = fileName.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty()) {{
            val detected = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!detected.isNullOrBlank()) return detected
        }}
        return if (!fallback.isNullOrBlank()) fallback else "application/octet-stream"
    }}

    private fun saveToPublicDownloads(
        sourcePath: String,
        fileName: String,
        mimeType: String?
    ): Map<String, String>? {{
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val src = File(sourcePath)
        if (!src.exists() || !src.isFile) return null

        val resolver = applicationContext.contentResolver
        val resolvedMime = resolveMimeType(fileName, mimeType)
        val relativeDir = "${{Environment.DIRECTORY_DOWNLOADS}}/Phino"
        val values = ContentValues().apply {{
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, resolvedMime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativeDir)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }}

        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return null
        return try {{
            resolver.openOutputStream(uri)?.use {{ out ->
                FileInputStream(src).use {{ input ->
                    input.copyTo(out, DEFAULT_BUFFER_SIZE)
                }}
            }} ?: throw IllegalStateException("Failed to open output stream")

            val publishValues = ContentValues().apply {{
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }}
            resolver.update(uri, publishValues, null, null)
            mapOf(
                "uri" to uri.toString(),
                "displayPath" to "Downloads/Phino/$fileName"
            )
        }} catch (_: Exception) {{
            try {{
                resolver.delete(uri, null, null)
            }} catch (_: Exception) {{
            }}
            null
        }}
    }}

    private fun openUri(uriString: String, mimeType: String?): Boolean {{
        return try {{
            val uri = Uri.parse(uriString)
            val resolvedMime = applicationContext.contentResolver.getType(uri) ?: mimeType ?: "*/*"
            val intent = Intent(Intent.ACTION_VIEW).apply {{
                setDataAndType(uri, resolvedMime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }}
            startActivity(intent)
            true
        }} catch (_: Exception) {{
            false
        }}
    }}

    override fun onDestroy() {{
        releaseWifiLock()
        releaseMulticastLock()
        unbindProcessNetwork()
        wifiCallback?.let {{ cb ->
            try {{
                connectivityManager()?.unregisterNetworkCallback(cb)
            }} catch (_: Exception) {{
            }}
        }}
        wifiCallback = null
        ioExecutor.shutdown()
        super.onDestroy()
    }}
}}
"""


def configure_network_security_config(base_dir: Path = Path(".")) -> Path:
    """Write network_security_config.xml permitting local HTTP cleartext traffic."""
    config_path = base_dir / "android/app/src/main/res/xml/network_security_config.xml"
    config_path.parent.mkdir(parents=True, exist_ok=True)
    config_path.write_text(NETWORK_SECURITY_CONFIG_XML, encoding="utf-8")
    return config_path


def configure_manifest(manifest_path: Path) -> None:
    """Ensure AndroidManifest.xml sets app label, cleartext HTTP, and permissions."""
    tree = ET.parse(manifest_path)
    root = tree.getroot()

    name_attr = f"{{{ANDROID_NS}}}name"
    existing = {
        elem.attrib.get(name_attr)
        for elem in root.findall("uses-permission")
        if elem.attrib.get(name_attr)
    }

    insert_idx = 0
    for perm in REQUIRED_PERMISSIONS:
        if perm not in existing:
            el = ET.Element("uses-permission", {name_attr: perm})
            root.insert(insert_idx, el)
            insert_idx += 1

    app = root.find("application")
    if app is None:
        raise RuntimeError("Missing <application> element in AndroidManifest.xml")

    app.set(f"{{{ANDROID_NS}}}label", "PHINO")
    app.set(f"{{{ANDROID_NS}}}usesCleartextTraffic", "true")
    app.set(f"{{{ANDROID_NS}}}requestLegacyExternalStorage", "true")
    app.set(f"{{{ANDROID_NS}}}networkSecurityConfig", "@xml/network_security_config")

    ET.indent(tree, space="    ")
    tree.write(manifest_path, encoding="utf-8", xml_declaration=True)


def insert_before_eval_depends(content: str, patch: str) -> str:
    """Insert subproject patch before any evaluationDependsOn block."""
    lines = content.splitlines(keepends=True)
    for idx, line in enumerate(lines):
        if "evaluationDependsOn" in line:
            insert_at = idx
            if idx > 0 and "subprojects" in lines[idx - 1]:
                insert_at = idx - 1
            lines.insert(insert_at, patch.strip() + "\n\n")
            return "".join(lines)
    return f"{patch.strip()}\n\n{content}"


def patch_root_gradle(base_dir: Path = Path(".")) -> None:
    """Ensure library subprojects compile against Android API 36+."""
    kts = base_dir / "android/build.gradle.kts"
    groovy = base_dir / "android/build.gradle"

    if kts.exists():
        content = kts.read_text(encoding="utf-8")
        if "setCompileSdk" not in content:
            kts.write_text(insert_before_eval_depends(content, KTS_COMPILE_SDK_PATCH), encoding="utf-8")
        print(f"Configured {kts}")
    elif groovy.exists():
        content = groovy.read_text(encoding="utf-8")
        if "compileSdk 36" not in content:
            groovy.write_text(insert_before_eval_depends(content, GROOVY_COMPILE_SDK_PATCH), encoding="utf-8")
        print(f"Configured {groovy}")


def patch_main_activity(base_dir: Path = Path(".")) -> Path:
    """Install Wi-Fi binding, multicast lock, and Downloads MediaStore helper in MainActivity.kt."""
    kotlin_root = base_dir / "android/app/src/main/kotlin"
    candidates = list(kotlin_root.rglob("MainActivity.kt"))
    if not candidates:
        raise FileNotFoundError(f"Expected generated MainActivity.kt under {kotlin_root}")

    activity_path = candidates[0]
    existing = activity_path.read_text(encoding="utf-8")
    package_line = "package com.galib.phino.fs_by_gal1b"
    for line in existing.splitlines():
        stripped = line.strip()
        if stripped.startswith("package "):
            package_line = stripped
            break

    activity_path.write_text(MAIN_ACTIVITY_TEMPLATE.format(package_line=package_line), encoding="utf-8")
    print(f"Configured {activity_path}")
    return activity_path


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _decode_png_rgba(png_path: Path) -> tuple[int, int, bytearray]:
    """Decode an 8-bit RGB/RGBA PNG into raw RGBA bytes without external libraries."""
    data = png_path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"Unsupported PNG header in {png_path}")

    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break

    if bit_depth != 8 or color_type not in (2, 6):
        raise ValueError(f"Unsupported PNG format bit_depth={bit_depth}, color_type={color_type}")

    bpp = 4 if color_type == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = width * bpp
    recon = bytearray(height * stride)

    src_pos = 0
    for y in range(height):
        flt = raw[src_pos]
        src_pos += 1
        row_off = y * stride
        prev_off = (y - 1) * stride
        for x in range(stride):
            val = raw[src_pos + x]
            a = recon[row_off + x - bpp] if x >= bpp else 0
            b = recon[prev_off + x] if y > 0 else 0
            c = recon[prev_off + x - bpp] if (y > 0 and x >= bpp) else 0
            if flt == 0:
                out = val
            elif flt == 1:
                out = (val + a) & 0xFF
            elif flt == 2:
                out = (val + b) & 0xFF
            elif flt == 3:
                out = (val + ((a + b) >> 1)) & 0xFF
            elif flt == 4:
                out = (val + _paeth(a, b, c)) & 0xFF
            else:
                raise ValueError(f"Unsupported PNG scanline filter {flt}")
            recon[row_off + x] = out
        src_pos += stride

    if bpp == 4:
        return width, height, recon

    rgba = bytearray(width * height * 4)
    for idx in range(width * height):
        s = idx * 3
        d = idx * 4
        rgba[d] = recon[s]
        rgba[d + 1] = recon[s + 1]
        rgba[d + 2] = recon[s + 2]
        rgba[d + 3] = 255
    return width, height, rgba


def _encode_png_rgba(width: int, height: int, rgba: bytearray) -> bytes:
    """Encode raw RGBA bytes as a PNG image."""
    def chunk(ctype: bytes, body: bytes) -> bytes:
        return (
            struct.pack(">I", len(body))
            + ctype
            + body
            + struct.pack(">I", zlib.crc32(ctype + body) & 0xFFFFFFFF)
        )

    stride = width * 4
    raw = bytearray((stride + 1) * height)
    for y in range(height):
        raw[y * (stride + 1)] = 0
        src = y * stride
        dst = y * (stride + 1) + 1
        raw[dst : dst + stride] = rgba[src : src + stride]

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    compressed = zlib.compress(bytes(raw), level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", compressed) + chunk(b"IEND", b"")


def _render_rounded_launcher_icon(
    src_w: int, src_h: int, src_rgba: bytearray, target_size: int
) -> bytes:
    """Downsample RGBA logo centered onto a white rounded-square Android launcher icon."""
    out = bytearray(target_size * target_size * 4)
    margin = target_size * 0.08
    inner_size = target_size - 2.0 * margin
    radius = target_size * 0.22
    half = target_size / 2.0
    box_half = half - 1.0
    inner_half = box_half - radius

    for ty in range(target_size):
        cy = abs((ty + 0.5) - half)
        for tx in range(target_size):
            cx = abs((tx + 0.5) - half)
            dx = max(cx - inner_half, 0.0)
            dy = max(cy - inner_half, 0.0)
            dist = (dx * dx + dy * dy) ** 0.5 - radius
            bg_alpha = max(0.0, min(1.0, 0.5 - dist))

            dst_idx = (ty * target_size + tx) * 4
            if bg_alpha <= 0.0:
                continue

            u0 = (tx - margin) / inner_size * src_w
            u1 = (tx + 1.0 - margin) / inner_size * src_w
            v0 = (ty - margin) / inner_size * src_h
            v1 = (ty + 1.0 - margin) / inner_size * src_h

            sx0 = max(0, min(src_w, int(u0)))
            sx1 = max(0, min(src_w, int(u1 + 0.999)))
            sy0 = max(0, min(src_h, int(v0)))
            sy1 = max(0, min(src_h, int(v1 + 0.999)))

            r_acc = g_acc = b_acc = a_acc = 0.0
            samples = 0
            if sx1 > sx0 and sy1 > sy0:
                for sy in range(sy0, sy1):
                    row_base = sy * src_w * 4
                    for sx in range(sx0, sx1):
                        p = row_base + sx * 4
                        alpha = src_rgba[p + 3] / 255.0
                        r_acc += src_rgba[p] * alpha
                        g_acc += src_rgba[p + 1] * alpha
                        b_acc += src_rgba[p + 2] * alpha
                        a_acc += alpha
                        samples += 1

            if samples > 0 and a_acc > 0.0:
                fg_a = a_acc / samples
                fg_r = r_acc / a_acc
                fg_g = g_acc / a_acc
                fg_b = b_acc / a_acc
            else:
                fg_a = 0.0
                fg_r = fg_g = fg_b = 255.0

            # Composite foreground over white (#FFFFFF) badge background
            out_r = fg_r * fg_a + 255.0 * (1.0 - fg_a)
            out_g = fg_g * fg_a + 255.0 * (1.0 - fg_a)
            out_b = fg_b * fg_a + 255.0 * (1.0 - fg_a)

            out[dst_idx] = max(0, min(255, int(round(out_r))))
            out[dst_idx + 1] = max(0, min(255, int(round(out_g))))
            out[dst_idx + 2] = max(0, min(255, int(round(out_b))))
            out[dst_idx + 3] = max(0, min(255, int(round(bg_alpha * 255.0))))

    return _encode_png_rgba(target_size, target_size, out)


def configure_launcher_icons(base_dir: Path = Path(".")) -> None:
    """Generate Android mipmap launcher icons from assets/logo.png."""
    logo_path = base_dir / "assets/logo.png"
    if not logo_path.exists():
        return

    src_w, src_h, src_rgba = _decode_png_rgba(logo_path)
    res_dir = base_dir / "android/app/src/main/res"
    anydpi_dir = res_dir / "mipmap-anydpi-v26"
    if anydpi_dir.exists():
        for xml_file in anydpi_dir.glob("*.xml"):
            xml_file.unlink()

    densities = {
        "mipmap-mdpi": 48,
        "mipmap-hdpi": 72,
        "mipmap-xhdpi": 96,
        "mipmap-xxhdpi": 144,
        "mipmap-xxxhdpi": 192,
    }
    for folder, size in densities.items():
        icon_bytes = _render_rounded_launcher_icon(src_w, src_h, src_rgba, size)
        target_dir = res_dir / folder
        target_dir.mkdir(parents=True, exist_ok=True)
        (target_dir / "ic_launcher.png").write_bytes(icon_bytes)
        round_icon = target_dir / "ic_launcher_round.png"
        if round_icon.exists():
            round_icon.write_bytes(icon_bytes)
    print(f"Configured Android launcher icons from {logo_path}")


def main(base_dir: Path = Path(".")) -> None:
    manifest = base_dir / "android/app/src/main/AndroidManifest.xml"
    if not manifest.exists():
        raise FileNotFoundError(f"Expected generated manifest at {manifest}")
    configure_launcher_icons(base_dir)
    config_path = configure_network_security_config(base_dir)
    print(f"Configured {config_path}")
    configure_manifest(manifest)
    print(f"Configured {manifest}")
    patch_root_gradle(base_dir)
    patch_main_activity(base_dir)


if __name__ == "__main__":
    main()
