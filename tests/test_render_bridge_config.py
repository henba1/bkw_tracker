"""Tests for render_deye_bridge_config in scripts/lib/stack.sh.

Regression cover for the adapter being pointed at HOST_IP: containers on the
compose network have no guaranteed route back to the host's LAN IP, and Docker
29.7.1 stopped allowing it — the adapter then silently stopped publishing.
"""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
LIB_STACK = REPO_ROOT / "scripts" / "lib" / "stack.sh"

STACK_ENV = """\
HOST_IP=10.0.0.5
SITE_ID=home
INVERTER_ID=sun300g3
LOGGER_IP=10.0.0.9
LOGGER_PORT=48899
LOGGER_SERIAL=1234567890
LOGGER_PROTOCOL=at
LOG_LEVEL=INFO
DEYE_METRIC_GROUPS=micro
DEYE_DATA_READ_INTERVAL=30
DEYE_PUBLISH_ON_CHANGE_MAX_INTERVAL=300
MQTT_USER=solar
MQTT_PASSWORD=secret
MQTT_PORT=1883
MQTT_TOPIC_PROFILE=deye
"""


def render(tmp_path: Path, extra_env: str = "") -> dict[str, str]:
    """Render deye-bridge/config.env in an isolated STACK_ROOT; return it parsed."""
    shutil.copytree(REPO_ROOT / "config", tmp_path / "config")
    env_file = tmp_path / "stack.env"
    env_file.write_text(STACK_ENV + extra_env)

    result = subprocess.run(
        ["bash", "-c", f'source "{LIB_STACK}" && render_deye_bridge_config'],
        env={
            "PATH": "/usr/bin:/bin:/usr/local/bin",
            "STACK_ROOT": str(tmp_path),
            "STACK_ENV_FILE": str(env_file),
        },
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr

    rendered = (tmp_path / "deye-bridge" / "config.env").read_text()
    return dict(line.split("=", 1) for line in rendered.splitlines() if line and not line.startswith("#"))


@pytest.fixture(scope="module", autouse=True)
def _requires_envsubst():
    if shutil.which("envsubst") is None:
        pytest.skip("envsubst not installed")


def test_bridge_targets_broker_service_not_host_ip(tmp_path):
    config = render(tmp_path)

    assert config["MQTT_HOST"] == "mosquitto"
    assert config["MQTT_PORT"] == "1883"
    assert "10.0.0.5" not in config.values()


def test_bridge_broker_address_is_overridable(tmp_path):
    config = render(tmp_path, extra_env="BRIDGE_MQTT_HOST=broker.lan\nBRIDGE_MQTT_PORT=8883\n")

    assert config["MQTT_HOST"] == "broker.lan"
    assert config["MQTT_PORT"] == "8883"


def test_bridge_keeps_logger_and_topic_settings(tmp_path):
    config = render(tmp_path)

    assert config["DEYE_LOGGER_IP_ADDRESS"] == "10.0.0.9"
    assert config["DEYE_LOGGER_SERIAL_NUMBER"] == "1234567890"
    assert config["MQTT_USERNAME"] == "solar"
    assert config["MQTT_TOPIC_PREFIX"] == "solar/home/sun300g3"
