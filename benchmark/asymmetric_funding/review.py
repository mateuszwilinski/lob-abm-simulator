"""Portable IIc handoff entry point. Copy next to source.zip and compact.tar.xz."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile


def check(review, out):
    inventory = {}
    for line in (review/"sha256.txt").read_text().splitlines():
        digest, name = line.split("  ", 1)
        if name in inventory:
            raise ValueError(name)
        inventory[name] = digest
    actual = {str(p.relative_to(review)): hashlib.file_digest(p.open("rb"), "sha256").hexdigest()
              for p in review.rglob("*") if p.is_file() and p.name not in ("sha256.txt", ".DS_Store")}
    if actual != inventory:
        raise ValueError("Review inventory mismatch")
    with zipfile.ZipFile(review/"source.zip") as archive:
        archive.extractall(out/"source")
        for item in archive.infolist():
            if item.external_attr >> 16 & 0o111 and not item.is_dir():
                (out/"source"/item.filename).chmod(0o755)
    with tarfile.open(review/"compact.tar.xz") as archive:
        for member in archive:
            path = out/member.name
            if not member.isfile() or not path.resolve().is_relative_to(out/"compact"):
                raise ValueError(member.name)
            path.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(member) as f, path.open("xb") as target:
                shutil.copyfileobj(f, target)
    subprocess.run([sys.executable, "-B", "benchmark/asymmetric_funding/verify.py",
                    "compact", str(out/"compact")], cwd=out/"source", check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extract", type=Path, help="keep files in this new directory")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp).resolve()
        if args.extract:
            dest = args.extract.resolve()
            dest.mkdir()
        check(Path(__file__).resolve().parent, dest)
