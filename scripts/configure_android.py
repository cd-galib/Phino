"""Configure generated Android project manifest and Gradle SDK settings for PHINO."""

from pathlib import Path
import xml.etree.ElementTree as ET

ANDROID_NS = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", ANDROID_NS)

REQUIRED_PERMISSIONS = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_WIFI_STATE",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.ACCESS_FINE_LOCATION",
    "android.permission.ACCESS_COARSE_LOCATION",
    "android.permission.READ_EXTERNAL_STORAGE",
    "android.permission.WRITE_EXTERNAL_STORAGE",
    "android.permission.MANAGE_EXTERNAL_STORAGE",
    "android.permission.READ_MEDIA_IMAGES",
    "android.permission.READ_MEDIA_VIDEO",
    "android.permission.READ_MEDIA_AUDIO",
]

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


def patch_root_gradle() -> None:
    """Ensure library subprojects compile against Android API 36+."""
    kts = Path("android/build.gradle.kts")
    groovy = Path("android/build.gradle")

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


def main() -> None:
    manifest = Path("android/app/src/main/AndroidManifest.xml")
    if not manifest.exists():
        raise FileNotFoundError(f"Expected generated manifest at {manifest}")
    configure_manifest(manifest)
    print(f"Configured {manifest}")
    patch_root_gradle()


if __name__ == "__main__":
    main()
