#!/usr/bin/env python3
"""Verify maintenance prevents new SwiftPM cache admission without launching SwiftPM."""
import os
from pathlib import Path
import subprocess
import tempfile

repository = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="otto-cache-admission-") as temporary:
    state = Path(temporary)
    lock = state / ".prune.lock"
    lock.mkdir()
    for owner in (str(os.getpid()), "unknown"):
        (lock / "pid").write_text(owner)
        environment = dict(os.environ, OTTO_SWIFT_STATE_ROOT=str(state),
                           OTTO_SWIFT_TASK_ID="admission-test",
                           OTTO_SWIFT_ADMISSION_ATTEMPTS="1")
        result = subprocess.run([str(repository / "scripts/otto-swift"), "test", "--skip-build"],
                                cwd=repository, env=environment, capture_output=True,
                                text=True, timeout=10)
        assert result.returncode == 75, (result.returncode, result.stdout, result.stderr)
        assert not (state / "admission-test").exists(), "Build cache was admitted during maintenance"
        assert (lock / "pid").read_text() == owner, "Another maintenance owner's lock changed"
print("Cache admission: live and unknown maintenance owners protected (2 cases)")
