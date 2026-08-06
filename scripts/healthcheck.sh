#!/usr/bin/env bash
# Watchdog: restart the acquisition container when it stops publishing to MQTT.
# Checks for a *live* message (retained ones would always be there); when
# LOGGER_RESILIENCE_ENABLED=true it also logs a LAN probe result as a diagnostic.
# Install via cron: */5 * * * * /path/to/bkw_tracker/scripts/healthcheck.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/stack.sh
source "${SCRIPT_DIR}/lib/stack.sh"

require_mqtt_env

TOPIC="${MQTT_TOPIC_PREFIX}/#"
# How long to wait for one live message. Must sit above the adapter's publish
# interval (DEYE_DATA_READ_INTERVAL, default 30 s) and below the cron period.
STALE_SECONDS="${HEALTHCHECK_STALE_SECONDS:-120}"
# Hard stop. Must exceed STALE_SECONDS — otherwise it silently becomes the real
# window and the check fires while the adapter is merely between publishes.
BROKER_TIMEOUT="${BROKER_TIMEOUT:-$((STALE_SECONDS + 15))}"
CONTAINER="${CONTAINER:-deye-bridge}"
LATITUDE="${HEALTHCHECK_LATITUDE:-52.0}"
LONGITUDE="${HEALTHCHECK_LONGITUDE:-13.0}"

if command -v sunwait &>/dev/null; then
    if ! sunwait wait rise "$LATITUDE" "$LONGITUDE"; then
        exit 0
    fi
fi

# -R discards retained messages. The bridge's `status` LWT is retained, so without
# it every subscribe returns that instantly and the check can never fail — it would
# report OK with the adapter dead.
payload="$(MQTT_SUB_HARD_TIMEOUT="$BROKER_TIMEOUT" mosquitto_sub_cmd \
    -u "$MQTT_USER" -P "$MQTT_PASSWORD" \
    -t "$TOPIC" -R -C 1 -W "$STALE_SECONDS" 2>/dev/null || true)"

if [[ -z "$payload" ]]; then
    echo "$(date -Is) healthcheck: no live MQTT on ${TOPIC} for ${STALE_SECONDS}s"
    # A healthy adapter publishes logger_status every read cycle even while the
    # inverter is asleep, so total silence is an adapter fault — not an offline
    # logger. Restart regardless of LAN reachability; recovering an offline logger
    # is logger-resilience's job, and gating on it here means the adapter stays
    # dead all night. The probe is logged as a diagnostic only.
    if [[ "${LOGGER_RESILIENCE_ENABLED:-true}" == "true" ]] \
        && acquisition_adapter_enabled \
        && require_logger_env 2>/dev/null; then
        if "${SCRIPT_DIR}/stack.sh" probe --quiet; then
            echo "$(date -Is) healthcheck: logger reachable on LAN"
        else
            echo "$(date -Is) healthcheck: logger unreachable on LAN"
        fi
    fi
    echo "$(date -Is) healthcheck: restarting ${CONTAINER}"
    docker restart "$CONTAINER"
else
    echo "$(date -Is) healthcheck: OK"
fi
