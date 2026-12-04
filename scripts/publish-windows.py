"""Publish one GitHub release after both architectures have finished packaging."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def main():
    os.chdir(sys.argv[1])
    repo = os.environ["GITHUB_REPOSITORY"]
    commit = os.environ["GITHUB_SHA"]
    tag = os.environ["RELEASE_TAG"]
    api = f"repos/{repo}"
    files = []
    for arch in ("x64", "arm64"):
        installer = Path(f"Osmium-SelfHosted-Installer-win-{arch}.exe")
        with installer.open("rb") as stream:
            if stream.read(2) != b"MZ":
                sys.exit(f"Invalid Windows installer: {installer}")
        portable = Path(f"Osmium-SelfHosted-Portable-win-{arch}.zip")
        with zipfile.ZipFile(portable) as package:
            for member in ("portable.dat", "Osmium.exe", "OsmiumEngine.dll"):
                package.getinfo(member)
        files.extend((installer, portable))

    def digest(path):
        checksum = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                checksum.update(block)
        return checksum.hexdigest()

    hashes = {file.name: digest(file) for file in files}
    manifest = Path("SHA256SUMS.txt")
    manifest.write_text("".join(f"{h}  {name}\n" for name, h in sorted(hashes.items())), encoding="ascii")
    hashes[manifest.name] = digest(manifest)

    refs = json.loads(gh("api", f"{api}/git/matching-refs/tags/{tag}"))
    tag_object = next((r["object"] for r in refs if r["ref"] == f"refs/tags/{tag}"), None)
    if tag_object:
        while tag_object["type"] == "tag":
            tag_object = json.loads(gh("api", f"{api}/git/tags/{tag_object['sha']}"))["object"]
        if tag_object["type"] != "commit" or tag_object["sha"] != commit:
            sys.exit(f"{tag} already belongs to another commit. Increase VERSION.")

    pages = json.loads(gh("api", "--paginate", "--slurp", f"{api}/releases?per_page=100"))
    matches = [r for page in pages for r in page if r["tag_name"] == tag]
    if len(matches) > 1:
        sys.exit(f"Found multiple releases for {tag}")
    if matches:
        release = matches[0]
        if not release["draft"]:
            published = {a["name"] for a in release["assets"] if a["state"] == "uploaded"}
            if tag_object and published == hashes.keys():
                print(f"{tag} is already published for {commit}")
                return
            sys.exit(f"Published release {tag} has an incomplete asset set or is missing its tag")
        if release["target_commitish"] != commit:
            sys.exit(f"Existing release draft {tag} belongs to a different commit")
    else:
        release = json.loads(gh("api", f"{api}/releases", "-f", f"tag_name={tag}", "-f",
                                f"target_commitish={commit}", "-f", f"name=Osmium Self-Hosted {tag}",
                                "-F", "draft=true", "-F", "generate_release_notes=true"))

    # Retry interrupted uploads in the draft. Published assets are never overwritten.
    gh("release", "upload", tag, *hashes.keys(), "--clobber", "--repo", repo)
    release_url = f"{api}/releases/{release['id']}"
    draft = json.loads(gh("api", release_url))
    uploaded = {a["name"]: a["digest"] for a in draft["assets"] if a["state"] == "uploaded"}
    if uploaded != {name: f"sha256:{h}" for name, h in hashes.items()}:
        sys.exit(f"Uploaded assets of {tag} do not match local files")
    published = json.loads(gh("api", "--method", "PATCH", release_url, "-F", "draft=false"))
    print(published["html_url"])


if __name__ == "__main__":
    main()
