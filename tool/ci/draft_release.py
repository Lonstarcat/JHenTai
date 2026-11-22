"""Assemble an enhanced release draft from successful jobs in the same run."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import Mapping
from urllib.parse import quote
from zipfile import ZIP_DEFLATED, ZipFile

from release import RELEASE_REF, ROOT, checked_version

REPOSITORY = "Lonstarcat/JHenTai"
RELEASE_SUBJECT = "release: draft v"


def is_draft_push(env: Mapping[str, str], subject: str, version: str) -> bool:
    if (env.get("GITHUB_EVENT_NAME") != "push" or env.get("GITHUB_REF") != RELEASE_REF
            or env.get("GITHUB_REPOSITORY", "").casefold() != REPOSITORY.casefold()
            or not subject.startswith(RELEASE_SUBJECT)):
        return False
    if subject != RELEASE_SUBJECT + version:
        raise ValueError("Draft commit subject does not match the checked version")
    return True


def check_request(root: Path, version: str) -> tuple[Path, str] | None:
    def git(*args: str) -> str:
        return subprocess.check_output(["git", *args], cwd=root, text=True).strip()

    if not is_draft_push(os.environ, git("log", "-1", "--format=%s"), version):
        return None
    sha = os.environ.get("GITHUB_SHA", "")
    if not re.fullmatch(r"[0-9a-f]{40}", sha) or sha != git("rev-parse", "HEAD"):
        raise ValueError("Draft must target the exact checked-out push commit")
    notes = root / "changelog" / f"v{version}.md"
    if notes.is_symlink() or not notes.is_file() or not notes.read_text(encoding="utf-8").strip():
        raise ValueError(f"Missing release announcement for v{version}")
    return notes, sha


def nonempty_file(path: Path) -> bool:
    return not path.is_symlink() and path.is_file() and path.stat().st_size > 0


def collect_assets(artifacts: Path, dest: Path, version: str) -> list[Path]:
    prefix = f"JHenTai-{version}"
    expected = {
        f"{prefix}-Android": [f"{prefix}-{abi}.apk" for abi in ("armeabi-v7a", "arm64-v8a", "x64")],
        f"{prefix}-macOS": [f"{prefix}.dmg"],
        f"{prefix}-iOS": [f"{prefix}-unsigned.ipa"],
        **{f"{prefix}-Linux-{arch}": [f"{prefix}-Linux-{arch}.deb"] for arch in ("x64", "arm64")},
    }
    sources = [artifacts / folder / name for folder, names in expected.items() for name in names]
    for source in sources:
        if source.parent.is_symlink() or not nonempty_file(source):
            raise ValueError(f"Missing package: {source.name}")

    windows_name = f"JHenTai_{version}_Windows"
    windows = artifacts / windows_name
    if windows.is_symlink() or not all(nonempty_file(windows / entry) for entry in (
        "jhentai.exe", "flutter_windows.dll", "data/app.so",
    )):
        raise ValueError("Missing files in the Windows x64 artifact")
    entries = sorted(windows.rglob("*"))
    if any(entry.is_symlink() or not (entry.is_file() or entry.is_dir()) for entry in entries):
        raise ValueError("Unexpected special file in the Windows artifact")

    packages = []
    for source in sources:
        target = dest / source.name
        shutil.copy2(source, target)
        packages.append(target)
    archive = dest / f"{windows_name}.zip"
    # Actions stores the Windows artifact as a directory. Place its files at
    # the ZIP root, rather than attaching another archive inside the ZIP.
    with ZipFile(archive, "x", ZIP_DEFLATED, compresslevel=1) as zipped:
        for entry in entries:
            if entry.is_file():
                zipped.write(entry, entry.relative_to(windows).as_posix())
    return sorted([*packages, archive])


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def draft_metadata(tag: str) -> dict | None:
    pages = json.loads(subprocess.check_output(
        ["gh", "api", "--paginate", "--slurp", f"repos/{REPOSITORY}/releases?per_page=100"],
        text=True,
    ))
    matches = [release for page in pages for release in page if release["tag_name"] == tag]
    if len(matches) > 1:
        raise ValueError("Multiple Releases already use the same version")
    return matches[0] if matches else None


def verify_draft(
    metadata: dict, sha: str, body: str, files: Mapping[str, tuple[int, str]], *, verify_bytes: bool
) -> None:
    if (metadata.get("draft") is not True or metadata.get("published_at") is not None
            or metadata.get("target_commitish") != sha or (metadata.get("body") or "").strip() != body.strip()):
        raise ValueError("Existing Release is public, belongs to a different commit, or has a different announcement")
    assets = metadata.get("assets", [])
    if len(assets) != len(files) or {asset["name"] for asset in assets} != files.keys():
        raise ValueError("Release draft is incomplete or has unexpected assets; refusing to overwrite it")
    for asset in assets:
        if asset.get("state") != "uploaded" or asset.get("size", 0) < 1:
            raise ValueError("Release draft contains an unfinished upload")
        if verify_bytes:
            size, sha256_digest = files[asset["name"]]
            if asset["size"] != size or asset.get("digest") not in (None, f"sha256:{sha256_digest}"):
                raise ValueError(f"Release draft asset differs from the build: {asset['name']}")


def create(version: str, notes: Path, sha: str) -> None:
    tag = f"v{version}"
    body = notes.read_text(encoding="utf-8")
    with TemporaryDirectory(prefix="ci-draft-", dir=ROOT / "build") as temp:
        staging = Path(temp)
        packages = collect_assets(ROOT / "build/ci-draft-input", staging, version)
        sums = staging / "SHA256SUMS"
        files = {path.name: (path.stat().st_size, sha256(path)) for path in packages}
        sums.write_text("".join(f"{digest}  {name}\n" for name, (_, digest) in files.items()), encoding="utf-8")
        files[sums.name] = (sums.stat().st_size, sha256(sums))

        existing = draft_metadata(tag)
        if existing is not None:
            # Build output need not be byte-for-byte reproducible across reruns.
            verify_draft(existing, sha, body, files, verify_bytes=False)

        refs = json.loads(subprocess.check_output(
            ["gh", "api", f"repos/{REPOSITORY}/git/matching-refs/tags/{quote(tag, safe='')}"],
            text=True,
        ))
        matching_refs = [ref for ref in refs if ref["ref"] == f"refs/tags/{tag}"]
        if matching_refs and existing is None:
            raise ValueError("Version tag already exists; refusing to reuse it")
        if existing is not None:
            # Some drafts have a lightweight tag. Accept it only if it proves
            # the same build commit; never resolve or overwrite a foreign tag.
            if any(ref.get("object", {}).get("type") != "commit"
                   or ref.get("object", {}).get("sha") != sha for ref in matching_refs):
                raise ValueError("Existing draft's Git tag does not verify the target commit")
            print(f"Complete draft already exists for {tag}; no changes made.")
            return

        subprocess.run(
            ["gh", "release", "create", tag, "--repo", REPOSITORY, "--target", sha, "--draft",
             "--title", tag, "--notes-file", str(notes), *map(str, [*packages, sums])],
            check=True,
        )
        metadata = draft_metadata(tag)
        if metadata is None:
            raise ValueError("Unable to verify the newly created Release draft")
        verify_draft(metadata, sha, body, files, verify_bytes=True)
        print(f"Verified draft {tag} with {len(packages)} packages and SHA256SUMS.")


def main() -> None:
    version = checked_version()
    request = check_request(ROOT, version)
    if sys.argv[1:] == ["plan"]:
        with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
            output.write(f"draft={str(request is not None).lower()}\nversion={version}\n")
    elif sys.argv[1:] == ["create"] and request is not None:
        create(version, *request)
    else:
        raise ValueError("Draft creation requires the matching enhanced-branch release push")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
