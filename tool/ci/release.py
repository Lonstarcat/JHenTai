"""Release-only packaging for disposable CI runners; no credentials are logged."""
from __future__ import annotations

import base64
import binascii
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
IDENTITY = "com.lonstarcat.jhentai"
VERSION_LINE = re.compile(r"^version:[ \t]*(\d+)\.(\d+)\.(\d+)\+(\d+)[ \t]*$", re.M | re.ASCII)
ABOUT_VERSION = re.compile(r"(?<=static const String releaseVersion = ')([^']+)(?=';)")
ABOUT_PATH = Path("lib/src/consts/app_identity.dart")
RELEASE_REF = "refs/heads/feature/enhanced"
RELEASE_TAG = re.compile(r"refs/tags/v\d+\.\d+\.\d+\+(\d+)e", re.ASCII)
MAX_BUILD = 999  # Flutter split-ABI versionCode uses ABI * 1000 + BUILD.
MAX_COMPONENT = 65535  # Each Windows VERSIONINFO field is a 16-bit integer.


def parse_version(pubspec: str) -> tuple[int, int, int, int]:
    lines = VERSION_LINE.findall(pubspec)
    if len(lines) != 1 or len(re.findall(r"^version:", pubspec, re.M)) != 1:
        raise ValueError("Invalid pubspec version")
    fields = lines[0]
    major, minor, patch, build = (int(field) for field in fields)
    if tuple(str(number) for number in (major, minor, patch, build)) != fields:
        raise ValueError("Version fields must use canonical decimal notation")
    if not all(0 <= n <= MAX_COMPONENT for n in (major, minor, patch)):
        raise ValueError("Invalid version component for Windows VERSIONINFO")
    if not 1 <= build <= MAX_BUILD:
        raise ValueError("BUILD is outside the Flutter split-ABI range 1..999")
    return major, minor, patch, build


def version_name(parts: tuple[int, int, int, int]) -> str:
    major, minor, patch, build = parts
    return f"{major}.{minor}.{patch}+{build}"


def version(root: Path | None = None) -> str:
    root = ROOT if root is None else root
    pubspec = (root / "pubspec.yaml").read_text(encoding="utf-8")
    return version_name(parse_version(pubspec)) + "e"


def checked_version(root: Path = ROOT) -> str:
    expected = version(root)
    if ABOUT_VERSION.findall((root / ABOUT_PATH).read_text(encoding="utf-8")) != [expected]:
        raise ValueError("About version does not match pubspec.yaml")
    return expected


def next_version(current: str, kind: str, *, published_build: int = 0) -> str:
    major, minor, patch, build = parse_version(f"version: {current}")
    if build < published_build:
        raise ValueError("Current BUILD is behind the latest enhanced tag; reconcile first")
    if kind == "major":
        major, minor, patch = major + 1, 0, 0
    elif kind == "minor":
        minor, patch = minor + 1, 0
    elif kind == "patch":
        patch += 1
    elif kind != "build":
        raise ValueError("Expected one of major, minor, patch, build")
    result = version_name((major, minor, patch, build + 1))
    parse_version(f"version: {result}")
    return result


def release_base(refs: str, head: str) -> int:
    branch_sha = None
    published_build = 0
    for line in refs.splitlines():
        sha, ref = line.split("\t", 1)
        if ref == RELEASE_REF:
            branch_sha = sha
        tag = RELEASE_TAG.fullmatch(ref)
        if tag:
            published_build = max(published_build, int(tag[1]))
    if branch_sha != head:
        raise ValueError("Local HEAD must match origin/feature/enhanced before preparing a release")
    return published_build


def bumped_sources(pubspec: str, about: str, kind: str, published_build: int) -> tuple[str, str, str]:
    current = version_name(parse_version(pubspec))
    if ABOUT_VERSION.findall(about) != [current + "e"]:
        raise ValueError("About version does not match pubspec.yaml")
    updated = next_version(current, kind, published_build=published_build)
    # Match only the version line and its single Dart mirror.
    pubspec = VERSION_LINE.sub(f"version: {updated}", pubspec)
    about = ABOUT_VERSION.sub(updated + "e", about)
    return updated, pubspec, about


def bump_version(kind: str, *, dry_run: bool = False) -> None:
    def git(*args: str) -> str:
        return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()

    if git("symbolic-ref", "-q", "HEAD") != RELEASE_REF:
        raise ValueError("Prepare releases on feature/enhanced")
    if git("status", "--porcelain=v1", "--", "pubspec.yaml", str(ABOUT_PATH)):
        raise ValueError("The version files already contain changes; commit or review them first")
    head = git("rev-parse", "HEAD")
    remote = git("ls-remote", "--refs", "origin", RELEASE_REF, "refs/tags/v*e")
    published_build = release_base(remote, head)
    pubspec, about = ROOT / "pubspec.yaml", ROOT / ABOUT_PATH
    old_pubspec, old_about = pubspec.read_bytes(), about.read_bytes()
    # Change no paths outside these source files; preserve newline style.
    def preserve_newlines(value: str, original: bytes) -> bytes:
        return (value.replace("\n", "\r\n") if b"\r\n" in original else value).encode("utf-8")

    result, new_pubspec, new_about = bumped_sources(
        old_pubspec.decode().replace("\r\n", "\n"),
        old_about.decode().replace("\r\n", "\n"), kind, published_build)
    if not dry_run:
        if pubspec.read_bytes() != old_pubspec or about.read_bytes() != old_about:
            raise ValueError("Version files changed during preparation; retry")
        # Prepare both replacements before touching either source file; each
        # rename is atomic on the source file's own volume.
        with TemporaryDirectory(prefix=".release-version-", dir=pubspec.parent) as pub_temp, \
             TemporaryDirectory(prefix=".release-version-", dir=about.parent) as about_temp:
            pub_tmp = Path(pub_temp) / pubspec.name
            about_tmp = Path(about_temp) / about.name
            rollback = Path(pub_temp) / "previous-pubspec"
            for path, content, original in (
                (pub_tmp, preserve_newlines(new_pubspec, old_pubspec), pubspec),
                (about_tmp, preserve_newlines(new_about, old_about), about),
                (rollback, old_pubspec, pubspec),
            ):
                path.write_bytes(content)
                shutil.copymode(original, path)
            if pubspec.read_bytes() != old_pubspec or about.read_bytes() != old_about:
                raise ValueError("Version files changed during preparation; retry")
            pub_tmp.replace(pubspec)
            try:
                about_tmp.replace(about)
            except OSError:
                rollback.replace(pubspec)
                raise
    print(result + "e")


def run(*args: str, cwd: Path = ROOT) -> None:
    subprocess.run(args, cwd=cwd, check=True)


def output_dir() -> Path:
    result = ROOT / "build/ci-release"
    result.mkdir(parents=True, exist_ok=True)
    return result


def signing_payload(encoded: str, properties: str, key_path: Path) -> tuple[bytes, str]:
    if not encoded.strip() or not properties.strip():
        raise ValueError("Both Android signing Secrets are required")
    try:
        key = base64.b64decode("".join(encoded.split()), validate=True)
    except (ValueError, binascii.Error) as from_error:
        raise ValueError("ANDROID_KEYSTORE_BASE64 is not valid Base64") from from_error
    if len(key) < 64:
        raise ValueError("Decoded Android keystore is empty or too small")
    # Preserve Java-properties password escaping; only replace the filesystem path.
    lines = properties.lstrip("\ufeff").splitlines()
    for field in ("storePassword", "keyPassword", "keyAlias"):
        if not any(re.match(rf"^\s*{field}\s*[:=]\s*\S", line) for line in lines):
            raise ValueError(f"ANDROID_KEY_PROPERTIES is missing {field}")
    lines = [line for line in lines if not re.match(r"^\s*storeFile\s*[:=]", line)]
    lines.append(f"storeFile={key_path.as_posix()}")
    return key, "\n".join(lines) + "\n"


def signing_paths() -> tuple[Path, Path]:
    # Only named CI files are touched; never inspect a developer's local keystore.
    temp = Path(os.environ["RUNNER_TEMP"])
    return temp / "jhentai-upload-keystore.p12", ROOT / "android/key.properties"


def restore_signing() -> None:
    key_path, props_path = signing_paths()
    if key_path.exists() or props_path.exists():
        raise ValueError("Refusing to overwrite existing signing files")
    key, properties = signing_payload(os.environ.get("KEYSTORE_BASE64", ""),
                                     os.environ.get("KEY_PROPERTIES", ""), key_path)
    for target, data in ((key_path, key), (props_path, properties.encode("utf-8"))):
        with target.open("xb") as handle:
            target.chmod(0o600)
            handle.write(data)


def verify_plist(app: Path, minimum: str) -> dict:
    plist_path = app / ("Contents/Info.plist" if minimum == "LSMinimumSystemVersion" else "Info.plist")
    with plist_path.open("rb") as handle:
        info = plistlib.load(handle)
    if info.get("CFBundleIdentifier") != IDENTITY:
        raise ValueError("Unexpected Apple package identity")
    marketing_version, build_number = version().removesuffix("e").split("+")
    if info.get("CFBundleShortVersionString") != marketing_version:
        raise ValueError("Unexpected Apple package version")
    if info.get("CFBundleVersion") != build_number:
        raise ValueError("Unexpected Apple package build number")
    if minimum not in info:
        raise ValueError("Apple minimum deployment version is missing")
    return info


def apple_config() -> None:
    macos = os.environ["APPLE_TARGET"] == "macOS"
    target = "MACOSX_DEPLOYMENT_TARGET = 12.0\nONLY_ACTIVE_ARCH = NO\n" if macos else "IPHONEOS_DEPLOYMENT_TARGET = 15.0\n"
    config = Path(os.environ["RUNNER_TEMP"]) / "jhentai-deployment.xcconfig"
    config.write_text(target, encoding="utf-8")
    with Path(os.environ["GITHUB_ENV"]).open("a", encoding="utf-8") as handle:
        handle.write(f"XCODE_XCCONFIG_FILE={config}\n")


def package_android() -> None:
    for abi, label in (("armeabi-v7a", "armeabi-v7a"), ("arm64-v8a", "arm64-v8a"), ("x86_64", "x64")):
        source = ROOT / f"build/app/outputs/flutter-apk/app-{abi}-release.apk"
        if not source.is_file() or source.stat().st_size == 0:
            raise ValueError(f"Missing release APK: {abi}")
        shutil.copy2(source, output_dir() / f"JHenTai-{version()}-{label}.apk")


def package_macos() -> None:
    app = ROOT / "build/macos/Build/Products/Release/jhentai.app"
    info = verify_plist(app, "LSMinimumSystemVersion")
    if info["LSMinimumSystemVersion"] != "12.0":
        raise ValueError("Expected macOS 12.0 minimum")
    for executable in (app / "Contents/MacOS" / info["CFBundleExecutable"],
                       app / "Contents/Frameworks/App.framework/Versions/A/App"):
        arches = subprocess.check_output(["lipo", "-archs", str(executable)], text=True).split()
        if not {"x86_64", "arm64"}.issubset(arches):
            raise ValueError("Expected universal macOS binary")
    # Refresh nested signatures before signing the bundle; no Apple key is used.
    frameworks = app / "Contents/Frameworks"
    for framework in sorted(frameworks.glob("*.framework")):
        run("codesign", "--force", "--sign", "-", str(framework))
    run("codesign", "--force", "--sign", "-", "--entitlements",
        str(ROOT / "macos/Runner/Release.entitlements"), str(app))
    run("codesign", "--verify", "--deep", "--strict", str(app))
    stage = ROOT / "build/ci-dmg"
    stage.mkdir()
    run("ditto", str(app), str(stage / app.name))
    (stage / "Applications").symlink_to("/Applications")
    run("hdiutil", "create", "-volname", f"JHenTai-{version()}", "-srcfolder", str(stage),
        "-format", "UDZO", str(output_dir() / f"JHenTai-{version()}.dmg"))


def package_ios() -> None:
    apps = list((ROOT / "build/ios/iphoneos").glob("*.app"))
    if len(apps) != 1:
        raise ValueError("Expected exactly one iOS app")
    info = verify_plist(apps[0], "MinimumOSVersion")
    if tuple(map(int, info["MinimumOSVersion"].split("."))) < (15, 0):
        raise ValueError("Expected iOS 15.0 or newer minimum")
    # Package only the app, not the build tree, signing config or logs.
    stage = ROOT / "build/ci-ipa/Payload"
    stage.mkdir(parents=True)
    run("ditto", str(apps[0]), str(stage / apps[0].name))
    run("zip", "-qry", str(output_dir() / f"JHenTai-{version()}-unsigned.ipa"),
        "Payload", cwd=stage.parent)


def package_linux() -> None:
    arch = os.environ["LINUX_ARCH"]
    deb_arch = {"x64": "amd64", "arm64": "arm64"}[arch]
    native = subprocess.check_output(["dpkg", "--print-architecture"], text=True).strip()
    if native != deb_arch:
        raise ValueError("Linux runner architecture does not match package")
    stage = ROOT / f"build/ci-deb-{arch}"
    stage.mkdir()
    shutil.copytree(ROOT / f"build/linux/{arch}/release/bundle", stage / "opt/jhentai")
    shutil.copytree(ROOT / "linux/assets/DEBIAN", stage / "DEBIAN")
    for script in ("postinst", "postrm"):
        (stage / "DEBIAN" / script).chmod(0o755)
    control = stage / "DEBIAN/control"
    text = control.read_text(encoding="utf-8")
    text = re.sub(r"^Version:.*$", f"Version: {version()}", text, flags=re.M)
    text = re.sub(r"^Architecture:.*$", f"Architecture: {deb_arch}", text, flags=re.M)
    control.write_text(text, encoding="utf-8")
    for source, dest in ((ROOT / f"linux/assets/{IDENTITY}.desktop", stage / f"usr/share/applications/{IDENTITY}.desktop"),
                         (ROOT / "assets/icon/JHenTai_512.png", stage / f"usr/share/icons/hicolor/512x512/apps/{IDENTITY}.png")):
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, dest)
    package = output_dir() / f"JHenTai-{version()}-Linux-{arch}.deb"
    run("dpkg-deb", "--build", "--root-owner-group", str(stage), str(package))
    run("dpkg-deb", "--info", str(package))


def main() -> None:
    command = sys.argv[1]
    if command == "version":
        release_version = checked_version()
        if "GITHUB_OUTPUT" not in os.environ:
            print(release_version)
            return
        name, build = release_version.removesuffix("e").split("+")
        with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as handle:
            handle.write(f"value={release_version}\nname={name}\nbuild={build}\n")
    elif command == "bump-version":
        if len(sys.argv) not in (3, 4) or (len(sys.argv) == 4 and sys.argv[3] != "--dry-run"):
            raise ValueError("Usage: release.py bump-version <major|minor|patch|build> [--dry-run]")
        bump_version(sys.argv[2], dry_run=len(sys.argv) == 4)
    elif command == "signing":
        restore_signing()
    elif command == "clean-signing":
        for target in signing_paths():
            target.unlink(missing_ok=True)
    else:
        {"apple-config": apple_config, "android": package_android,
         "macos": package_macos, "ios": package_ios, "linux": package_linux}[command]()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        # Never print exception details that could include signing Secret data.
        if len(sys.argv) > 1 and sys.argv[1] in {"version", "bump-version"} and isinstance(exc, ValueError):
            print(str(exc), file=sys.stderr)
        else:
            print("Release configuration invalid; check target and required settings.", file=sys.stderr)
        sys.exit(1)
