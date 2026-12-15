#!/usr/bin/env python3
"""Exercise GC only against disposable roots, never the user's worktrees or caches."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

repository = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="otto-gc-safety-") as temporary:
    root = Path(temporary)
    state = root / "isolated-state"
    state.mkdir()
    old = time.time() - 3 * 86400

    def task(name):
        directory = state / name
        (directory / "build").mkdir(parents=True)
        (directory / "build/artifact").write_text("cache")
        return directory

    stale = task("idle-task")
    live = task("live-task")
    (live / "active.lock").mkdir()
    (live / "active.lock/pid").write_text(str(os.getpid()))
    unknown = task("unknown-task")
    (unknown / "active.lock").write_text("")
    malformed = task("malformed-pid-task")
    (malformed / "active.lock").write_text("999999999999999999999999999999")
    linked = task("symlink-lock-task")
    (linked / "active.lock").symlink_to(root / "missing-lock")
    unrelated = state / "unrelated"
    unrelated.mkdir()
    (unrelated / "source.swift").write_text("keep")
    outside = root / "outside"
    (outside / "build").mkdir(parents=True)
    (outside / "build/artifact").write_text("keep")
    (state / "linked-task").symlink_to(outside, target_is_directory=True)

    worktrees = []
    for name in ("plain checkout", "snapshot-checkout", "locked-checkout", "linked-build-checkout"):
        checkout = root / name
        checkout.mkdir()
        worktrees.append(checkout)
    plain, snapshot_checkout, locked_checkout, linked_checkout = worktrees
    (plain / ".build").mkdir()
    (plain / ".build/artifact").write_text("cache")
    snapshot = snapshot_checkout / ".build/swift-source.nosync"
    snapshot.mkdir(parents=True)
    (snapshot / "Package.swift").write_text("// input to a live compiler")
    custom_lock = root / "custom-state/custom-task/active.lock"
    custom_lock.mkdir(parents=True)
    (custom_lock / "pid").write_text(str(os.getpid()))
    (locked_checkout / ".build").mkdir()
    (locked_checkout / ".build/.lock").write_text("")
    (linked_checkout / ".build").symlink_to(outside, target_is_directory=True)
    paths = root / "scan-paths.txt"
    paths.write_text("\n".join(map(str, worktrees)) + "\n")
    for directory in (stale, live, unknown, malformed, linked, unrelated, plain / ".build",
                      snapshot_checkout / ".build", snapshot, locked_checkout / ".build"):
        os.utime(directory, (old, old))

    environment = dict(os.environ, OTTO_SWIFT_STATE_ROOT=str(state), OTTO_GC_SCAN_PATHS_FILE=str(paths))

    def run(*arguments):
        result = subprocess.run([str(repository / "scripts/otto-gc"), "--days", "0", *arguments],
                                cwd=root, env=environment, capture_output=True, text=True, timeout=10)
        assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
        return result.stdout

    maintenance = state / ".prune.lock"
    for owner in (str(os.getpid()), "unknown"):
        maintenance.mkdir()
        (maintenance / "pid").write_text(owner)
        output = run("--dry-run")
        assert "skipping" in output and "would remove" not in output, output
        assert (maintenance / "pid").read_text() == owner
        shutil.rmtree(maintenance)
    output = run("--dry-run")
    assert "Dry run: 2 directories" in output, output
    assert stale.exists() and (plain / ".build").exists()
    assert not maintenance.exists()
    output = run()
    assert "Reclaimed" in output, output
    assert not stale.exists() and not (plain / ".build").exists()
    for retained in (live, unknown, malformed, linked, unrelated, outside, snapshot,
                     locked_checkout / ".build", linked_checkout / ".build", custom_lock):
        assert retained.exists(), f"Protected entry removed: {retained}"
    assert (state / "linked-task").is_symlink()
    assert not maintenance.exists()
print("GC safety: isolated dry-run/deletion, shared locks, snapshots, unknown owners and symlinks passed")
