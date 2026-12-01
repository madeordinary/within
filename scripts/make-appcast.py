"""Create and verify the signed Sparkle feed for a final, stapled Within disk image."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET


def main():
    root = Path(__file__).resolve().parents[1]
    info = plistlib.loads((root / "Info.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    tag = f"v{version}-build{build}"
    release = root / "build" / "release" / tag
    dmg = release / "Within.dmg"
    tools = root / ".build" / "artifacts" / "within" / "Sparkle" / "bin"
    account = ["--account", info["CFBundleIdentifier"]]
    public_key = subprocess.check_output([tools / "generate_keys", *account, "-p"], text=True).strip()
    if public_key != info["SUPublicEDKey"]:
        raise SystemExit("The update signing key does not match Within's embedded public key.")
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True)
    subprocess.run(["xcrun", "stapler", "validate", dmg], check=True)
    signer = [tools / "sign_update", *account]
    signature = subprocess.check_output([*signer, "-p", dmg], text=True).strip()
    subprocess.run([*signer, "--verify", dmg, signature], check=True)

    ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    ET.register_namespace("sparkle", ns)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Within"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Within {version} (build {build})"
    ET.SubElement(item, f"{{{ns}}}version").text = build
    ET.SubElement(item, f"{{{ns}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{ns}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {
        "url": f"https://github.com/madeordinary/within/releases/download/{tag}/Within.dmg",
        "length": str(dmg.stat().st_size), "type": "application/octet-stream",
        f"{{{ns}}}edSignature": signature,
    })
    with tempfile.TemporaryDirectory(dir=release) as scratch:
        feed = Path(scratch) / "appcast.xml"
        ET.indent(rss)
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        subprocess.run([*signer, feed], check=True)
        subprocess.run([*signer, "--verify", feed], check=True)
        os.replace(feed, release / "appcast.xml")


if __name__ == "__main__":
    main()
