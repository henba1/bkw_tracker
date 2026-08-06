# Computed daily energy — lifetime total minus baseline captured at 03:00 local
# Replaces unreliable inverter day_energy for dashboards and Energy UI

command_line:
  - sensor:
      name: Solar Baseline Capture
      unique_id: ${INVERTER_ID}_baseline_capture
      command: python3 /config/scripts/solar_baseline_value.py
      scan_interval: 86400
      value_template: "{{ value | float(0) }}"
      unit_of_measurement: kWh

# No `initial:` on these — setting it makes HA overwrite the stored value on every
# start instead of restoring it, which zeroed the baseline and both last-known
# fallbacks on each restart.
input_number:
  solar_baseline_total_kwh:
    name: Solar baseline total kWh (03:00 snapshot)
    min: 0
    max: 999999
    step: 0.001
    mode: box
    unit_of_measurement: kWh

  solar_today_energy_last_known:
    name: Solar today energy (last known)
    min: 0
    max: 99
    step: 0.001
    mode: box
    unit_of_measurement: kWh

  solar_total_energy_last_known:
    name: Solar lifetime energy (last known)
    min: 0
    max: 999999
    step: 0.001
    mode: box
    unit_of_measurement: kWh

template:
  - sensor:
      - name: "Solar AC Power (display)"
        unique_id: ${INVERTER_ID}_ac_power_display
        unit_of_measurement: W
        device_class: power
        state_class: measurement
        icon: mdi:solar-power
        state: >
          {% set raw = states('sensor.${HA_ENTITY_SLUG}_solar_ac_power') %}
          {% if raw not in ['unknown', 'unavailable', 'none', ''] %}
            {{ raw }}
          {% else %}
            {{ this.state }}
          {% endif %}

      - name: "Solar Today Energy (computed)"
        unique_id: ${INVERTER_ID}_day_energy_computed
        unit_of_measurement: kWh
        device_class: energy
        state_class: total
        icon: mdi:solar-power
        state: >
          {% set total = states('sensor.${HA_ENTITY_SLUG}_solar_total_energy') | float(none) %}
          {% set base = states('input_number.solar_baseline_total_kwh') | float(0) %}
          {% if total is none %}
            {{ states('input_number.solar_today_energy_last_known') | float(0) }}
          {% else %}
            {{ [0, total - base] | max | round(3) }}
          {% endif %}

      - name: "Solar Total Energy (display)"
        unique_id: ${INVERTER_ID}_total_energy_display
        unit_of_measurement: kWh
        device_class: energy
        state_class: total_increasing
        icon: mdi:sigma
        state: >
          {% set raw = states('sensor.${HA_ENTITY_SLUG}_solar_total_energy') %}
          {% if raw not in ['unknown', 'unavailable', 'none', ''] %}
            {{ raw | float | round(3) }}
          {% else %}
            {{ states('input_number.solar_total_energy_last_known') | float(0) }}
          {% endif %}

automation:
  - id: solar_baseline_reset_0300
    alias: Solar — reset daily baseline at 03:00
    description: Snapshot lifetime total at 03:00; today = total − baseline (no sun 00:00–03:00 here).
    mode: single
    trigger:
      - platform: time
        at: "03:00:00"
    action:
      - service: homeassistant.update_entity
        target:
          entity_id: sensor.solar_baseline_capture
      - delay:
          seconds: 2
      - service: input_number.set_value
        target:
          entity_id: input_number.solar_baseline_total_kwh
        data:
          value: "{{ states('sensor.solar_baseline_capture') | float(0) }}"

  - id: solar_persist_today_energy
    alias: Solar — persist last known today energy
    description: Keep last computed today value in input_number so it survives HA restarts.
    mode: single
    trigger:
      - platform: state
        entity_id: sensor.solar_today_energy_computed
    condition:
      - condition: template
        value_template: >
          {{ states('sensor.${HA_ENTITY_SLUG}_solar_total_energy') not in
             ['unknown', 'unavailable', 'none', ''] }}
      # Until the baseline is seeded it reads 0, which makes "today" equal the
      # lifetime total — a value that is both wrong and over this helper's max,
      # so the write would fail outright. Skip rather than persist nonsense.
      - condition: numeric_state
        entity_id: input_number.solar_baseline_total_kwh
        above: 0
    action:
      - service: input_number.set_value
        target:
          entity_id: input_number.solar_today_energy_last_known
        data:
          value: "{{ states('sensor.solar_today_energy_computed') | float(0) }}"

  - id: solar_persist_total_energy
    alias: Solar — persist last known lifetime energy
    description: Keep last known lifetime total in input_number so it survives HA restarts.
    mode: single
    trigger:
      - platform: state
        entity_id: sensor.${HA_ENTITY_SLUG}_solar_total_energy
    condition:
      - condition: template
        value_template: >
          {{ trigger.to_state.state not in ['unknown', 'unavailable', 'none', ''] }}
    action:
      - service: input_number.set_value
        target:
          entity_id: input_number.solar_total_energy_last_known
        data:
          value: "{{ trigger.to_state.state | float(0) }}"

  - id: solar_baseline_init_after_start
    alias: Solar — init baseline after restart (mid-day install)
    description: >
      After 03:00, seed baseline from lifetime total at today's 03:00 (recorder history).
      Also recovers if baseline was wrongly set to the current total (today would read 0).
    mode: single
    trigger:
      - platform: homeassistant
        event: start
        id: ha_start
      - platform: state
        entity_id: sensor.${HA_ENTITY_SLUG}_solar_total_energy
        id: total_available
    condition:
      - condition: template
        value_template: "{{ now().hour >= 3 }}"
      - condition: template
        value_template: >
          {% set total_entity = 'sensor.${HA_ENTITY_SLUG}_solar_total_energy' %}
          {% set total = states(total_entity) %}
          {% set base = states('input_number.solar_baseline_total_kwh') | float(0) %}
          {% set total_f = total | float(0) %}
          {{ total not in ['unknown', 'unavailable', 'none', ''] and total_f > 0 and
             (base == 0 or (total_f - base) | abs < 0.001) }}
    action:
      - choose:
          - conditions:
              - condition: trigger
                id: ha_start
            sequence:
              - delay:
                  seconds: 30
      - service: homeassistant.update_entity
        target:
          entity_id: sensor.solar_baseline_capture
      - delay:
          seconds: 2
      - service: input_number.set_value
        target:
          entity_id: input_number.solar_baseline_total_kwh
        data:
          value: "{{ states('sensor.solar_baseline_capture') | float(0) }}"
