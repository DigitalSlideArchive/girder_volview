"""script/compose-files: the layers script/deploy hands docker compose.

The e2e suites require script/hardened.override.yml, so deploy layers it even
when an older .env's DSA_COMPOSE_FILES omits it.
"""

import os
import subprocess
from pathlib import Path

import pytest

SCRIPT_DIR = Path(__file__).resolve().parent.parent / "script"
HARDENED = str(SCRIPT_DIR / "hardened.override.yml")
MOUNT = "/repo/script/girder-volview.override.yml"
_CONFIG_VARS = {"DSA_COMPOSE_FILES", "DSA_DEVOPS", "DSA_DISABLE_ANONYMOUS_ACCESS"}


def _layers(**env):
    full_env = {
        key: value
        for key, value in os.environ.items()
        if key not in _CONFIG_VARS
    }
    full_env.update(env)
    result = subprocess.run(
        [str(SCRIPT_DIR / "compose-files")],
        env=full_env,
        capture_output=True,
        text=True,
    )
    return result


def _ok(**env):
    result = _layers(**env)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip().split(":")


def test_inserted_immediately_before_the_mount_override():
    assert _ok(DSA_COMPOSE_FILES=f"/a.yml:/b.yml:{MOUNT}") == [
        "/a.yml",
        "/b.yml",
        HARDENED,
        MOUNT,
    ]


def test_not_added_twice_when_already_listed():
    listed = f"/a.yml:/elsewhere/script/hardened.override.yml:{MOUNT}"
    assert _ok(DSA_COMPOSE_FILES=listed) == listed.split(":")


def test_appended_to_the_default_upstream_pair():
    assert _ok(DSA_DEVOPS="/devops") == [
        "/devops/dsa/docker-compose.yml",
        "/devops/with-dive-volview/docker-compose.override.yml",
        HARDENED,
    ]


def test_left_out_when_anonymous_access_is_enabled():
    assert _ok(
        DSA_COMPOSE_FILES=f"/a.yml:{MOUNT}", DSA_DISABLE_ANONYMOUS_ACCESS="false"
    ) == ["/a.yml", MOUNT]


@pytest.mark.parametrize("value", ["no", "True", "0"])
def test_rejects_values_compose_would_pass_through(value):
    result = _layers(DSA_COMPOSE_FILES="/a.yml", DSA_DISABLE_ANONYMOUS_ACCESS=value)
    assert result.returncode != 0
    assert "true or false" in result.stderr
