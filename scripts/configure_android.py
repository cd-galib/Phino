"""Configure generated Android project manifest, network config, Gradle SDK, and native helpers for PHINO."""

from pathlib import Path
import xml.etree.ElementTree as ET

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


def main(base_dir: Path = Path(".")) -> None:
    manifest = base_dir / "android/app/src/main/AndroidManifest.xml"
    if not manifest.exists():
        raise FileNotFoundError(f"Expected generated manifest at {manifest}")
    config_path = configure_network_security_config(base_dir)
    print(f"Configured {config_path}")
    configure_manifest(manifest)
    print(f"Configured {manifest}")
    patch_root_gradle(base_dir)
    patch_main_activity(base_dir)


if __name__ == "__main__":
    main()
