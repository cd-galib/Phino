"""Configure generated Android project manifest for PHINO file sharing."""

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


def main() -> None:
    manifest = Path("android/app/src/main/AndroidManifest.xml")
    if not manifest.exists():
        raise FileNotFoundError(f"Expected generated manifest at {manifest}")
    configure_manifest(manifest)
    print(f"Configured {manifest}")


if __name__ == "__main__":
    main()
