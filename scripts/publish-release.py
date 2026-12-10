"""Publish the signed artifacts, then prepare both updater feeds from their metadata."""

import hashlib
import json
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path


SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def gh(*args):
    return subprocess.run(["gh", *args], check=True, text=True, capture_output=True).stdout


def prepare_assets(assets, version, build):
    apk = assets / f"Orbit-{version}.apk"
    archive = assets / f"Orbit-{version}.zip"
    disk = assets / f"Orbit-{version}.dmg"
    if not all(path.is_file() for path in (apk, archive, disk)):
        raise ValueError("One or more release assets are missing")
    attrs = dict(re.findall(r'([\w:]+)="([^"]+)"', (assets / "sparkle-signature.txt").read_text()))
    length = int(attrs["length"])
    if length != archive.stat().st_size:
        raise ValueError("Sparkle signature length differs from the Mac archive")
    with apk.open("rb") as file:
        digest = hashlib.file_digest(file, "sha256").hexdigest()
    metadata = {
        "version": version, "build": build, "apk_sha256": digest,
        "sparkle_signature": attrs["sparkle:edSignature"], "zip_bytes": length,
        "date": format_datetime(datetime.now(timezone.utc)),
    }
    manifest = assets / "orbit-update.json"
    manifest.write_text(json.dumps(metadata, indent=2) + "\n")
    return apk, archive, disk, manifest


def release_assets(tag, version, build, assets):
    try:
        release = json.loads(gh("release", "view", tag, "--json", "isDraft"))
    except subprocess.CalledProcessError as error:
        if "release not found" not in error.stderr.lower():
            raise
        release = None
    if release is None or release["isDraft"]:
        paths = [str(path) for path in prepare_assets(assets, version, build)]
        if release is None:
            gh("release", "create", tag, "--verify-tag", "--draft", "--title", f"Orbit {version}",
               "--generate-notes")
        gh("release", "upload", tag, "--clobber", *paths)
        gh("release", "edit", tag, "--draft=false", "--latest")
    else:
        gh("release", "download", tag, "--pattern", "orbit-update.json", "--dir", str(assets), "--clobber")
    metadata = json.loads((assets / "orbit-update.json").read_text())
    if (metadata["version"], metadata["build"]) != (version, build):
        raise ValueError("Published update metadata does not match this tag")
    return metadata


def write_feeds(feeds, base, metadata):
    version, build = metadata["version"], metadata["build"]
    android = feeds / "android.json"
    installed_build = json.loads(android.read_text())["versionCode"]
    if build > installed_build:
        update = {
            "versionCode": build, "versionName": version, "minSdk": 29,
            "url": f"{base}/Orbit-{version}.apk", "sha256": metadata["apk_sha256"],
        }
        android.write_text(json.dumps(update, indent=2) + "\n")

    appcast = feeds / "appcast.xml"
    tree = ET.parse(appcast)
    channel = tree.find("channel")
    if channel is None:
        raise ValueError("The Sparkle appcast is missing its channel")
    build_tag = f"{{{SPARKLE}}}version"
    if any(int(item.findtext(build_tag, "0")) == build for item in channel.findall("item")):
        return
    item = ET.SubElement(channel, "item")
    for key, value in (
        ("title", f"Version {version}"), ("pubDate", metadata["date"]),
        (build_tag, str(build)), (f"{{{SPARKLE}}}shortVersionString", version),
        (f"{{{SPARKLE}}}minimumSystemVersion", "15.0"),
    ):
        ET.SubElement(item, key).text = value
    ET.SubElement(item, "enclosure", {
        "url": f"{base}/Orbit-{version}.zip", "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": metadata["sparkle_signature"], "length": str(metadata["zip_bytes"]),
    })
    ET.indent(tree)
    tree.write(appcast, encoding="utf-8", xml_declaration=True)


def main(version, build, assets, feeds):
    build = int(build)
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or build < 1000:
        raise ValueError("Expected a release version and a production build number")
    tag = f"v{version}"
    repository = os.environ["GITHUB_REPOSITORY"]
    metadata = release_assets(tag, version, build, Path(assets))
    write_feeds(Path(feeds), f"https://github.com/{repository}/releases/download/{tag}", metadata)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except subprocess.CalledProcessError as error:
        sys.exit(error.stderr)
