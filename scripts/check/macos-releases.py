# Usage: python3 -I scripts/check/macos-releases.py
# Checks each release of MacOSRelease.catalog against Apple's file: its address answers, and the build manifest inside,
# read with range requests, has the version, the build and a virtual Mac. Then prints Apple's newest release when the
# list lacks it, as the line to add. Exits 1 if anything is wrong or missing. Uses the network, so CI doesn't run it
# (ADR-0292).

import io
import pathlib
import plistlib
import re
import sys
import urllib.error
import urllib.request
import zipfile

SOURCE = pathlib.Path(__file__).parents[2] / "Packages/OSMatesCore/Sources/OSMatesDomain/MacOSRelease.swift"
FEED = "https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml"
HOST = "https://updates.cdn-apple.com/"
ENTRY = re.compile(r'apple\(\s*MacOSVersion\(([\d, ]+)\),\s*"(\w+)",\s*"([^"]+)"\s*\)')


class Remote(io.RawIOBase):
    """A file on a server, read with range requests."""

    def __init__(self, url):
        self.url, self.position = url, 0
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as answer:
            self.size = int(answer.headers["Content-Length"])

    def seekable(self):
        return True

    def readable(self):
        return True

    def tell(self):
        return self.position

    def seek(self, offset, whence=io.SEEK_SET):
        self.position = offset + {io.SEEK_SET: 0, io.SEEK_CUR: self.position, io.SEEK_END: self.size}[whence]
        return self.position

    def readinto(self, buffer):
        end = min(self.position + len(buffer), self.size)
        if end <= self.position:
            return 0
        request = urllib.request.Request(self.url, headers={"Range": f"bytes={self.position}-{end - 1}"})
        with urllib.request.urlopen(request, timeout=60) as answer:
            if answer.status != 206:
                raise OSError("the server ignores ranges")
            data = answer.read()
        buffer[: len(data)] = data
        self.position += len(data)
        return len(data)


def problem(version, build, url):
    for attempt in range(3):
        try:
            with zipfile.ZipFile(io.BufferedReader(Remote(url), 1 << 16)) as image:
                manifest = plistlib.loads(image.read("BuildManifest.plist"))
            break
        except (OSError, zipfile.BadZipFile, KeyError) as error:
            if attempt == 2 or isinstance(error, urllib.error.HTTPError):
                return str(error)
    found = manifest["ProductVersion"], manifest["ProductBuildVersion"]
    if found != (version, build):
        return "holds {} ({})".format(*found)
    if not any(name.startswith("VirtualMac") for name in manifest["SupportedProductTypes"]):
        return "has no virtual Mac"
    return None


def main():
    text = SOURCE.read_text(encoding="utf-8")
    catalog = text[text.index("catalog: [MacOSRelease] = [") : text.index("private static func apple")]
    entries = [(".".join(re.findall(r"\d+", v)), build, folder) for v, build, folder in ENTRY.findall(catalog)]
    if not entries or len(entries) != catalog.count("apple("):
        sys.exit(f"{SOURCE.name}: {len(entries)} of {catalog.count('apple(')} releases read")
    failed = False
    for version, build, folder in entries:
        wrong = problem(version, build, f"{HOST}{folder}/UniversalMac_{version}_{build}_Restore.ipsw")
        failed |= wrong is not None
        print(f"macOS {version} ({build}): {wrong or 'ok'}", flush=True)
    with urllib.request.urlopen(FEED, timeout=60) as answer:
        newest = set(
            re.findall(re.escape(HOST) + r"([^<]+)/UniversalMac_([\d.]+)_(\w+)_Restore\.ipsw", answer.read().decode())
        )
    if not newest:
        sys.exit("Apple's feed names no release")
    for folder, version, build in sorted(newest):
        if build not in {entry[1] for entry in entries}:
            failed = True
            print(f'missing: apple(MacOSVersion({version.replace(".", ", ")}), "{build}", "{folder}"),')
    sys.exit(failed)


main()
