#!/usr/bin/env bash
# Shared stack config loader and renderer. Source from other scripts:
#   source "$(dirname "$0")/lib/stack.sh"

stack_root() {
    local lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cd "${lib_dir}/../.." && pwd
}

STACK_ROOT="${STACK_ROOT:-$(stack_root)}"
STACK_ENV_FILE="${STACK_ENV_FILE:-${STACK_ROOT}/stack.env}"
STACK_ENV_EXAMPLE="${STACK_ROOT}/stack.env.example"

resolve_host_ip() {
    local configured="${HOST_IP:-auto}"
    if [[ "$configured" == "auto" ]]; then
        ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}'
    else
        echo "$configured"
    fi
}

load_stack_env() {
    if [[ ! -f "$STACK_ENV_FILE" ]]; then
        echo "Missing ${STACK_ENV_FILE}. Run: ./scripts/stack.sh init" >&2
        return 1
    fi

    # shellcheck disable=SC1090
    set -a
    source "$STACK_ENV_FILE"
    set +a

    HOST_IP="$(resolve_host_ip)"
    if [[ -z "$HOST_IP" ]]; then
        echo "Could not resolve HOST_IP. Set HOST_IP explicitly in stack.env." >&2
        return 1
    fi

    if [[ -z "${MQTT_TOPIC_PREFIX:-}" ]]; then
        MQTT_TOPIC_PREFIX="solar/${SITE_ID}/${INVERTER_ID}"
    fi

    export HOST_IP MQTT_TOPIC_PREFIX
}

require_mqtt_env() {
    load_stack_env || return 1
    if [[ -z "${MQTT_PASSWORD:-}" ]]; then
        echo "Set MQTT_PASSWORD in ${STACK_ENV_FILE}" >&2
        return 1
    fi
}

require_logger_env() {
    require_mqtt_env || return 1
    local missing=()
    [[ -n "${LOGGER_IP:-}" ]] || missing+=("LOGGER_IP")
    [[ -n "${LOGGER_SERIAL:-}" ]] || missing+=("LOGGER_SERIAL")
    if ((${#missing[@]} > 0)); then
        echo "Set required values in ${STACK_ENV_FILE}: ${missing[*]}" >&2
        return 1
    fi
}

load_mqtt_topic_profile() {
    local profile="${MQTT_TOPIC_PROFILE:-deye}"
    local profile_file="${STACK_ROOT}/config/topic_profiles/${profile}.env"
    if [[ ! -f "$profile_file" ]]; then
        echo "Unknown MQTT_TOPIC_PROFILE=${profile} (missing ${profile_file})" >&2
        return 1
    fi
    # shellcheck disable=SC1090
    set -a
    source "$profile_file"
    set +a
    export MQTT_TOPIC_AC_POWER MQTT_TOPIC_PV_POWER MQTT_TOPIC_ENERGY_TODAY MQTT_TOPIC_ENERGY_TOTAL
    export MQTT_TOPIC_GRID_VOLTAGE MQTT_TOPIC_GRID_FREQUENCY MQTT_TOPIC_TEMPERATURE
    export MQTT_TOPIC_BRIDGE_STATUS MQTT_TOPIC_DEVICE_STATUS
}

export_ha_render_env() {
    export MQTT_PORT MQTT_USER MQTT_PASSWORD MQTT_TOPIC_PREFIX
    export MQTT_BROKER_HOST="${MQTT_BROKER_HOST:-127.0.0.1}"
    export HA_INVERTER_MANUFACTURER="${HA_INVERTER_MANUFACTURER:-Solar}"
    export HA_INVERTER_MODEL="${HA_INVERTER_MODEL:-Inverter}"
    export INVERTER_ID HA_EXPIRE_AFTER="${HA_EXPIRE_AFTER:-120}"
    export HA_ENTITY_SLUG
    HA_ENTITY_SLUG="${HA_ENTITY_SLUG:-$(slugify_ha_entity_slug "${HA_INVERTER_MANUFACTURER}" "${HA_INVERTER_MODEL}")}"
}

render_template() {
    local template="$1"
    local output="$2"
    mkdir -p "$(dirname "$output")"
    envsubst <"$template" >"$output"
    echo "rendered ${output}"
}

render_ha_configs() {
    require_mqtt_env || return 1
    load_mqtt_topic_profile || return 1
    export_ha_render_env

    render_template \
        "${STACK_ROOT}/config/templates/solar.yaml.tpl" \
        "${STACK_ROOT}/homeassistant/packages/solar.yaml"
    render_template \
        "${STACK_ROOT}/config/templates/solar_computed.yaml.tpl" \
        "${STACK_ROOT}/homeassistant/packages/solar_computed.yaml"
    render_template \
        "${STACK_ROOT}/config/templates/solar_baseline_value.py.tpl" \
        "${STACK_ROOT}/homeassistant/scripts/solar_baseline_value.py"
    render_template \
        "${STACK_ROOT}/config/templates/solar.lovelace.yaml.tpl" \
        "${STACK_ROOT}/homeassistant/lovelace/solar.yaml"
    render_template \
        "${STACK_ROOT}/config/templates/export_solar_csv.py.tpl" \
        "${STACK_ROOT}/homeassistant/scripts/export_solar_csv.py"
}

render_deye_bridge_config() {
    require_logger_env || return 1
    export LOG_LEVEL LOGGER_IP LOGGER_PORT LOGGER_SERIAL LOGGER_PROTOCOL
    export DEYE_METRIC_GROUPS DEYE_DATA_READ_INTERVAL DEYE_PUBLISH_ON_CHANGE_MAX_INTERVAL
    export MQTT_PORT MQTT_USER MQTT_PASSWORD MQTT_TOPIC_PREFIX
    export MQTT_BROKER_HOST="${MQTT_BROKER_HOST:-127.0.0.1}"
    # The adapter shares a compose network with the broker — address it by service
    # name, not HOST_IP. Container→host-IP hairpin routing is not guaranteed and
    # broke outright in Docker 29.7.1.
    export BRIDGE_MQTT_HOST="${BRIDGE_MQTT_HOST:-mosquitto}"
    export BRIDGE_MQTT_PORT="${BRIDGE_MQTT_PORT:-1883}"

    render_template \
        "${STACK_ROOT}/config/templates/deye-bridge.env.tpl" \
        "${STACK_ROOT}/deye-bridge/config.env"
}

render_stack_configs() {
    local adapter="${ACQUISITION_ADAPTER:-deye}"
    render_ha_configs || return 1
    if [[ "$adapter" == "deye" ]]; then
        render_deye_bridge_config || return 1
    else
        echo "Skipped deye-bridge render (ACQUISITION_ADAPTER=${adapter})"
    fi
}

acquisition_adapter_enabled() {
    [[ "${ACQUISITION_ADAPTER:-deye}" == "deye" ]]
}

slugify_ha_entity_slug() {
    local manufacturer="$1" model="$2"
    local mfg model_slug
    mfg="$(echo "$manufacturer" | tr '[:upper:]' '[:lower:]' | tr ' ' '_' | tr -cd '[:alnum:]_')"
    model_slug="$(echo "$model" | tr '[:upper:]' '[:lower:]' | tr ' -' '_' | tr -cd '[:alnum:]_')"
    echo "${mfg}_${model_slug}"
}

_mqtt_passwd_sudo() {
    if command -v sudo &>/dev/null; then
        sudo "$@"
    else
        "$@"
    fi
}

ensure_mqtt_passwd_file() {
    local passwd_file="$1"
    # Docker bind-mounts missing paths as directories — create the file first.
    if [[ ! -f "$passwd_file" ]]; then
        _mqtt_passwd_sudo touch "$passwd_file"
    fi
    # Broker runs as uid 1883; root-owned 0700 breaks bind mounts (see eclipse-mosquitto#3263).
    _mqtt_passwd_sudo chown 1883:1883 "$passwd_file"
    _mqtt_passwd_sudo chmod 600 "$passwd_file"
}

render_mqtt_passwd() {
    require_mqtt_env || return 1
    local passwd_file="${STACK_ROOT}/mosquitto/config/passwd"
    mkdir -p "$(dirname "$passwd_file")"

    if [[ -d "$passwd_file" ]]; then
        echo "ERROR: ${passwd_file} is a directory (Docker created it on a previous failed run)." >&2
        echo "Remove it, then re-run: sudo rm -rf ${passwd_file}" >&2
        return 1
    fi

    ensure_mqtt_passwd_file "$passwd_file"

    # Run as 1883:1883 so mosquitto_passwd does not warn about root ownership / world-readable perms.
    docker run --rm --user 1883:1883 \
        -v "${passwd_file}:/mosquitto/config/passwd" \
        eclipse-mosquitto:2 \
        mosquitto_passwd -b /mosquitto/config/passwd "$MQTT_USER" "$MQTT_PASSWORD"

    echo "rendered ${passwd_file} for user ${MQTT_USER}"
}

compose_cmd() {
    docker compose --env-file "$STACK_ENV_FILE" -f "${STACK_ROOT}/compose.yml" "$@"
}

mosquitto_is_running() {
    docker ps --format '{{.Names}}' | grep -qx mosquitto
}

# Prefer the running broker container; fall back to host or one-off Docker.
resolve_ha_config() {
    if [[ -n "${HA_CONFIG:-}" && -d "$HA_CONFIG" ]]; then
        echo "$HA_CONFIG"
        return 0
    fi

    local container="${HA_CONTAINER:-homeassistant}"
    if ! docker ps --format '{{.Names}}' | grep -qx "$container" 2>/dev/null; then
        return 1
    fi

    local mount
    mount="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}' "$container" 2>/dev/null || true)"
    if [[ -n "$mount" && -d "$mount" ]]; then
        echo "$mount"
        return 0
    fi
    return 1
}

# Callers must not wrap this in `timeout` — that runs a binary, not a shell
# function, and fails with 127. Set MQTT_SUB_HARD_TIMEOUT instead; the guard is
# applied here, around the client invocation itself.
mosquitto_sub_cmd() {
    local -a sub_args=("$@")
    local -a guard=()
    if [[ -n "${MQTT_SUB_HARD_TIMEOUT:-}" ]]; then
        guard=(timeout "$MQTT_SUB_HARD_TIMEOUT")
    fi
    if mosquitto_is_running; then
        "${guard[@]}" docker exec mosquitto mosquitto_sub -h localhost "${sub_args[@]}"
    elif command -v mosquitto_sub &>/dev/null; then
        "${guard[@]}" mosquitto_sub -h "$HOST_IP" "${sub_args[@]}"
    else
        "${guard[@]}" docker run --rm --network host eclipse-mosquitto:2 \
            mosquitto_sub -h 127.0.0.1 "${sub_args[@]}"
    fi
}
