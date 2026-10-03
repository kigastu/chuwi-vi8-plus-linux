#!/usr/bin/env bash
#
# Stop charging the battery to full on a tablet that never leaves the cable.
#
#   charge-limit.sh apply 4100000     set the target now
#   charge-limit.sh install 4100000   ... and reapply it at every boot
#   charge-limit.sh status
#   charge-limit.sh guard             watchdog that reverts if the cell drops too far
#   charge-limit.sh remove            back to the driver's default
#
# A wall-mounted kiosk runs from the cable -- the charger reports zero current
# and the battery is not being cycled. What ages the cell is sitting at 100% at
# 40-odd degrees for months, and the fix is to park it lower.
#
# The AXP288 has no charge thresholds: there is no charge_control_end_threshold
# anywhere on this machine and the driver takes no module parameters. What it
# does have is a writable constant_charge_voltage, so the target voltage itself
# is the knob. The cell is a 4.35 V design, and 4.10 V rests it near 70-75%.
#
# Lowering this costs no performance -- measured, 1.6 GHz and identical sha256
# throughput at both settings -- and costs runtime in a power cut, which on this
# machine is the battery's only remaining job.
#
# It does not take effect by magic: the charger stops and the load moves onto the
# cell until it reaches the new target. Measured here, that was -128 mA, so the
# descent is hours rather than days -- and it is also the window in which this
# can go wrong. If the charger fails to resume at the new target the cell keeps
# draining, and a tablet that runs flat on a wall in another city is not
# recoverable over ssh. `guard` is therefore not optional; `install` sets it up.

set -o errexit
set -o nounset
set -o pipefail

supply=/sys/class/power_supply/axp288_charger/constant_charge_voltage
unit=/etc/systemd/system/charge-limit.service
helper=/usr/local/sbin/charge-limit

sudo=(sudo)
[[ -z ${SUDO_ASKPASS:-} ]] || sudo=(sudo -A)

usage() { sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# A target above the cell's own design voltage would be the one genuinely unsafe
# thing this script could do, so it is refused rather than clamped.
check_target() {
  local target=$1 design
  [[ $target =~ ^[0-9]+$ ]] || usage
  design=$(cat /sys/class/power_supply/axp288_fuel_gauge/voltage_max_design)
  if (( target > design )); then
    echo "refusing $target uV: the cell's design maximum is $design uV" >&2
    exit 1
  fi
  if (( target < 3700000 )); then
    echo "refusing $target uV: below 3.7 V the tablet would have no reserve left" >&2
    exit 1
  fi
}

case "${1:-}" in
  apply)
    check_target "${2:-}"
    "${sudo[@]}" sh -c "echo $2 > $supply"
    printf -- '--- charge target now %s uV\n' "$(cat "$supply")"
    ;;
  install)
    check_target "${2:-}"
    "${sudo[@]}" tee "$helper" > /dev/null <<HELPER
#!/bin/sh
# Reapply the charge target the driver forgets across a reboot.
echo $2 > $supply
HELPER
    "${sudo[@]}" chmod 755 "$helper"
    "${sudo[@]}" tee "$unit" > /dev/null <<UNIT
[Unit]
Description=Hold the battery below full on a permanently powered tablet
ConditionPathExists=$supply

[Service]
Type=oneshot
ExecStart=$helper
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    "${sudo[@]}" systemctl daemon-reload
    "${sudo[@]}" systemctl enable --now charge-limit.service
    printf -- '--- installed; charge target now %s uV\n' "$(cat "$supply")"
    "$0" guard
    ;;
  guard)
    "${sudo[@]}" tee /usr/local/sbin/charge-limit-guard > /dev/null <<'GUARD'
#!/bin/sh
# Revert to charging normally if the cell falls further than the limit intends.
# systemd logs this; read it with journalctl -u charge-limit-guard.service
gauge=/sys/class/power_supply/axp288_fuel_gauge
charger=/sys/class/power_supply/axp288_charger/constant_charge_voltage
voltage=$(cat $gauge/voltage_now)
floor=3950000
if [ "$voltage" -lt "$floor" ]; then
    echo "battery at ${voltage} uV, below ${floor}; restoring full charging"
    echo 4350000 > "$charger"
    systemctl disable --now charge-limit.service
else
    echo "battery at ${voltage} uV, above ${floor}; nothing to do"
fi
GUARD
    "${sudo[@]}" chmod 755 /usr/local/sbin/charge-limit-guard
    "${sudo[@]}" tee /etc/systemd/system/charge-limit-guard.service > /dev/null <<'GUARDUNIT'
[Unit]
Description=Revert the charge limit if the battery falls too far

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/charge-limit-guard
GUARDUNIT
    "${sudo[@]}" tee /etc/systemd/system/charge-limit-guard.timer > /dev/null <<'GUARDTIMER'
[Unit]
Description=Check every 10 minutes that the charge limit has not gone too far

[Timer]
OnBootSec=5min
OnUnitActiveSec=10min
AccuracySec=1min

[Install]
WantedBy=timers.target
GUARDTIMER
    "${sudo[@]}" systemctl daemon-reload
    "${sudo[@]}" systemctl enable --now charge-limit-guard.timer
    printf -- '--- guard armed: checks every 10 min, reverts below 3.95 V\n'
    ;;
  status)
    printf -- '--- target   %s uV\n' "$(cat "$supply")"
    printf -- '--- battery  %s uV, %s%%, %s uA, %s\n' \
      "$(cat /sys/class/power_supply/axp288_fuel_gauge/voltage_now)" \
      "$(cat /sys/class/power_supply/axp288_fuel_gauge/capacity)" \
      "$(cat /sys/class/power_supply/axp288_fuel_gauge/current_now)" \
      "$(cat /sys/class/power_supply/axp288_fuel_gauge/status)"
    systemctl is-enabled charge-limit.service 2>/dev/null || printf -- '--- not installed at boot\n'
    ;;
  remove)
    "${sudo[@]}" systemctl disable --now charge-limit.service 2>/dev/null || true
    "${sudo[@]}" systemctl disable --now charge-limit-guard.timer 2>/dev/null || true
    "${sudo[@]}" rm -f "$unit" "$helper" /usr/local/sbin/charge-limit-guard \
        /etc/systemd/system/charge-limit-guard.{service,timer}
    "${sudo[@]}" systemctl daemon-reload
    "${sudo[@]}" sh -c "echo 4350000 > $supply"
    printf -- '--- removed; charge target back to %s uV\n' "$(cat "$supply")"
    ;;
  *) usage ;;
esac
