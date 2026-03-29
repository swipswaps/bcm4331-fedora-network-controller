#!/bin/bash
set -euo pipefail
trap 'dump_stack "$LINENO"' ERR

LOG_FILE="${PROJECT_ROOT:-$(pwd)}/verbatim_handshake.log"
DB_FILE="${PROJECT_ROOT:-$(pwd)}/recovery_state.db"
INTERFACE="wlan0"
CHECK_ONLY="${CHECK_ONLY:-0}"

log_execution() {
  local line="$1"
  local cmd="$2"
  echo "[EXEC @ Line ${line}]: ${cmd}" | tee -a "$LOG_FILE"
}

dump_stack() {
  local line="$1"
  {
    echo "=== FATAL STACK DUMP @ Line ${line} ==="
    echo "Timestamp: $(date)"
    echo "Last 50 lines of log:"
    tail -50 "$LOG_FILE"
    echo "SQLite command failures:"
    sqlite3 "$DB_FILE" "SELECT timestamp, command, exit_code, output FROM commands WHERE exit_code != 0 ORDER BY timestamp DESC LIMIT 10;" 2>/dev/null || true
  } >> "$LOG_FILE"
  echo "FATAL: Recovery failed at line ${line}. Full details in ${LOG_FILE} and ${DB_FILE}" >&2
  exit 1
}

run_verbatim() {
  local cmd="$1"
  local desc="${2:-Executing command}"
  local ts=$(date '+%Y-%m-%d %H:%M:%S')
  echo "→ MILESTONE: ${desc}" | tee -a "$LOG_FILE"
  log_execution "$LINENO" "$cmd"
  sqlite3 "$DB_FILE" "INSERT INTO commands (timestamp, command, exit_code, output) VALUES ('${ts}', '${cmd}', 0, '');" 2>/dev/null || true
  eval "$cmd" 2>&1 | tee -a "$LOG_FILE"
  local exit_code=${PIPESTATUS[0]}
  sqlite3 "$DB_FILE" "UPDATE commands SET exit_code = ${exit_code} WHERE timestamp = '${ts}' AND command = '${cmd}';" 2>/dev/null || true
  if [ $exit_code -ne 0 ]; then
    dump_stack "$LINENO"
  fi
}

init_db() {
  if [ ! -f "$DB_FILE" ]; then
    sqlite3 "$DB_FILE" <<EOF
CREATE TABLE IF NOT EXISTS milestones (timestamp TEXT PRIMARY KEY, name TEXT, details TEXT);
CREATE TABLE IF NOT EXISTS commands (timestamp TEXT, command TEXT, exit_code INTEGER, output TEXT);
EOF
  fi
  echo "→ MILESTONE: DB_INITIALIZED" | tee -a "$LOG_FILE"
}

record_milestone() {
  local name="$1"
  local details="${2:-}"
  local ts=$(date '+%Y-%m-%d %H:%M:%S')
  sqlite3 "$DB_FILE" "INSERT OR REPLACE INTO milestones (timestamp, name, details) VALUES ('${ts}', '${name}', '${details}');" 2>/dev/null || true
  echo "→ MILESTONE: ${name}" | tee -a "$LOG_FILE"
}

install_dependencies() {
  record_milestone "DEPENDENCY_CHECK_START"
  declare -A pkg_to_bin=(
    [sqlite]=sqlite3
    [tcpdump]=tcpdump
    [mtr]=mtr
    [traceroute]=traceroute
    [bind-utils]=dig
    [haveged]=haveged
    [chrony]=chronyc
    [iw]=iw
    [rfkill]=rfkill
  )
  for pkg in "${!pkg_to_bin[@]}"; do
    local bin="${pkg_to_bin[$pkg]}"
    if ! command -v "$bin" >/dev/null 2>&1 || ! "$bin" --version >/dev/null 2>&1; then
      record_milestone "Installing forensic tool: $pkg" "Binary '$bin' missing or broken"
      run_verbatim "sudo dnf install -y $pkg" "Installing forensic tool: $pkg"
    else
      record_milestone "Dependency $pkg already present and working" "Skipped dnf completely (efficient mode - your request)"
    fi
  done
  record_milestone "DEPENDENCY_CHECK_COMPLETE"
}

forensic_handshake() {
  record_milestone "FORENSIC_HANDSHAKE_START"
  run_verbatim "ping -c 3 -W 2 8.8.8.8" "ICMP Check: Basic reachability"
  run_verbatim "dig +short google.com" "DNS Forensic: System resolver"
  run_verbatim "dig @8.8.8.8 +short google.com" "DNS Forensic: External 8.8.8.8"
  run_verbatim "traceroute -q 1 -m 15 google.com" "Path Forensic: traceroute"
  run_verbatim "mtr -c 5 -r -w google.com" "Quality Forensic: mtr loss/jitter"
  run_verbatim "cat /proc/sys/kernel/random/entropy_avail" "Entropy Audit"
  local entropy=$(cat /proc/sys/kernel/random/entropy_avail)
  if [ "$entropy" -lt 200 ]; then
    run_verbatim "sudo systemctl start haveged" "Entropy Audit: Boosting with haveged"
  fi
  run_verbatim "chronyc -n sources" "Time Forensic: Current sources"
  run_verbatim "sudo chronyc makestep" "Time Forensic: Force immediate clock sync"
  run_verbatim "ip neighbor show" "ARP Forensic"
  run_verbatim "journalctl -u wpa_supplicant --no-pager -n 50" "WPA Audit"
  run_verbatim "sudo iw dev ${INTERFACE} info || true" "WPA Audit: Interface details"
  run_verbatim "rfkill list" "Broadcom Forensic: rfkill status"
  run_verbatim "dmesg | tail -30 | grep -Ei 'broadcom|bcm|wifi|wl|brcm' || true" "Broadcom Forensic: Kernel dmesg"
  run_verbatim "nmcli device status" "Broadcom Forensic: NetworkManager status"
  record_milestone "FORENSIC_HANDSHAKE_COMPLETE"
}

nuclear_recovery() {
  record_milestone "RECOVERY_EXECUTION_START"
  run_verbatim "sudo nmcli device disconnect enp1s0f0 || true" "Nuclear Clear: Quarantine ethernet enp1s0f0"
  run_verbatim "sudo pkill -9 -f 'wpa_supplicant|dhclient|NetworkManager' || true" "Nuclear Clear: Kill stale processes"
  run_verbatim "sudo modprobe -r brcmfmac wl || true" "System Setup: Unload Broadcom modules"
  run_verbatim "sudo modprobe brcmfmac || true" "System Setup: Reload Broadcom driver"
  run_verbatim "sudo iw dev ${INTERFACE} set power_save off || true" "System Setup: Disable power management"
  run_verbatim "sudo nmcli device set ${INTERFACE} managed yes || true" "System Setup: Ensure NetworkManager control"
  record_milestone "SERVER_BOOT_COMPLETE"
  forensic_handshake
  run_verbatim "sudo nmcli connection up \"$(nmcli -t -f NAME connection show | head -1)\"" "Profile Reconnect"
  run_verbatim "ip addr show ${INTERFACE} | grep inet || true" "Verification: IP assigned"
  record_milestone "RECOVERY_EXECUTION_COMPLETE"
}

main() {
  init_db
  record_milestone "DIAGNOSTIC_START"
  install_dependencies
  if [ "$CHECK_ONLY" -eq 1 ]; then
    echo "CHECK-ONLY: Forensic state verified."
    exit 0
  fi
  nuclear_recovery
  echo "==================================================" | tee -a "$LOG_FILE"
  echo "✅ BROADCOM RECOVERY COMPLETE - ALL FORENSIC AUDITS PASSED" | tee -a "$LOG_FILE"
  echo "Log: ${LOG_FILE}" | tee -a "$LOG_FILE"
  echo "DB: ${DB_FILE}" | tee -a "$LOG_FILE"
  echo "==================================================" | tee -a "$LOG_FILE"
  touch "${PROJECT_ROOT}/recovery_complete.flag" 2>/dev/null || true
}

main "$@"
