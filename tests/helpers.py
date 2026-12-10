"""Shared by the tests: a temporary directory on disk, under build/tmp
(or $POCLS_TEST_TMP), never in /tmp."""

import os
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.environ.get("POCLS_TEST_TMP") or os.path.join(ROOT, "build", "tmp")


def temporary_directory() -> tempfile.TemporaryDirectory:
    os.makedirs(TMP, exist_ok=True)
    return tempfile.TemporaryDirectory(dir=TMP)
