"""Build the experimental Chartist source in a fresh external directory.

Tree digests cover sorted UTF-8 paths, Git file modes and raw SHA-256 values.
The copy additionally preserves and verifies the exact local permission bits.
No receipts, patches or generated files are written into either source tree.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[2]
DESIGN = "benchmark/heterogeneous_funding/design.toml"
CHARTIST = "src/agents/chartist.jl"
BEFORE = b"(expected_price > current_mid_price)"
AFTER = b"(expected_price > (isnan(current_mid_price) ? fundamental_price : current_mid_price))"


def source_paths(root):
    if (root/".git").exists():
        git = ["git", "--no-optional-locks", "-C", str(root)]
        if subprocess.check_output([*git, "status", "--porcelain", "--untracked-files=no"]):
            raise ValueError("Use a clean checkout or a fresh tracked-source extraction")
        names = subprocess.check_output([*git, "ls-files", "-z"]).decode().split("\0")
        return [name for name in names if name]
    # In a fresh archive all regular files are source. Ignore Python caches
    # even if the caller imported a benchmark module before creating the copy.
    names = []
    for path in root.rglob("*"):
        relative = path.relative_to(root)
        if "__pycache__" in relative.parts or path.suffix == ".pyc":
            continue
        if path.is_symlink() or not path.is_dir():
            names.append(relative.as_posix())
    return names


def inventory(root):
    result = {}
    for name in source_paths(root):
        path = root/name
        mode = path.lstat().st_mode
        if not stat.S_ISREG(mode) or path.resolve() != path:
            raise ValueError(f"Expected regular source file {name}")
        result[name] = stat.S_IMODE(mode), sha256(path.read_bytes()).hexdigest()
    return result


def tree(files):
    # Archive extraction can change umask-derived write permissions.
    h = sha256()
    for name, (mode, digest) in sorted(files.items()):
        git_mode = "100755" if mode & stat.S_IXUSR else "100644"
        h.update(f"{git_mode} {digest} {name}\0".encode())
    return h.hexdigest()


def copy_variant(dest: Path) -> dict[str, str]:
    if dest.is_symlink():
        raise ValueError("Destination must be new")
    dest = dest.resolve()
    if dest.is_relative_to(ROOT) or dest.exists():
        raise ValueError("Choose a new directory outside the source tree")
    before = inventory(ROOT)
    spec = tomllib.loads((ROOT/DESIGN).read_text(encoding="utf-8"))
    for name, key in [(CHARTIST, "chartist"), (spec["small_template"], "small"),
                      (spec["large_template"], "large")]:
        if before[name][1] != spec[key+"_sha256"]:
            raise ValueError(f"Frozen source mismatch {name}")
    original = (ROOT/CHARTIST).read_bytes()
    if original.count(BEFORE) != 1 or AFTER in original:
        raise ValueError("Expected one Chartist limit direction comparison")
    modified = original.replace(BEFORE, AFTER, 1)
    expected = before.copy()
    expected[CHARTIST] = before[CHARTIST][0], sha256(modified).hexdigest()

    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp)/"source"
        for name, (mode, _) in before.items():
            target = stage/name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(modified if name == CHARTIST else (ROOT/name).read_bytes())
            target.chmod(mode)
        after = inventory(stage)
        if after != expected or before != inventory(ROOT):
            raise ValueError("Unexpected change to source files or modes")
        stage.rename(dest)

    return dict(existing=before[CHARTIST][1], experimental=after[CHARTIST][1],
                existing_tree=tree(before), experimental_tree=tree(after),
                unchanged_tree=tree({k:v for k,v in before.items() if k != CHARTIST}),
                project=before["Project.toml"][1], manifest=before["Manifest.toml"][1])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("newdir", type=Path)
    print(json.dumps(copy_variant(parser.parse_args().newdir), sort_keys=True))
