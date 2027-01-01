#!/usr/bin/env bash
# Repeatable iPhone Simulator Mobile Safari QA helper for Ontic.
#
# Boots an iPhone 16 Pro simulator, launches an isolated local Ontic dev lane
# via bin/ontic-lane (never touching the production service or databases),
# opens Mobile Safari at the local URL, and captures screenshots or recordings.
#
# Usage:
#   scripts/ios_simulator.sh doctor [--device NAME]
#   scripts/ios_simulator.sh boot [--device NAME] [--appearance light|dark]
#   scripts/ios_simulator.sh appearance <light|dark> [--device NAME]
#   scripts/ios_simulator.sh open <url> [--device NAME]
#   scripts/ios_simulator.sh screenshot <out.png> [--device NAME]
#   scripts/ios_simulator.sh record <out.mp4> [--duration SEC] [--device NAME]
#   scripts/ios_simulator.sh server-start [--lane NAME] [--seed]
#   scripts/ios_simulator.sh server-seed [--lane NAME]
#   scripts/ios_simulator.sh server-stop [--lane NAME] [--clean]
#   scripts/ios_simulator.sh launch [url_or_path] [--lane NAME] [--seed] [--device NAME] [--appearance light|dark]
#   scripts/ios_simulator.sh shutdown [--device NAME]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEFAULT_DEVICE="iPhone 16 Pro"
DEFAULT_LANE="safariqa"

die() {
  echo "ios_simulator: $*" >&2
  exit 1
}

require_simctl() {
  local dev_dir
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [ -z "$dev_dir" ] || [[ "$dev_dir" == *CommandLineTools* ]]; then
    die "Xcode is not selected (xcode-select -p: ${dev_dir:-unset}). Install Xcode and run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
  if ! xcrun simctl help >/dev/null 2>&1; then
    die "xcrun simctl is unavailable. Run sudo xcodebuild -license accept && sudo xcodebuild -runFirstLaunch"
  fi
}

find_ios_runtime() {
  xcrun simctl list runtimes iOS -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
runtimes = [r for r in data.get("runtimes", []) if r.get("isAvailable")]
if not runtimes:
    sys.exit(1)
runtimes.sort(key=lambda r: tuple(int(p) for p in r.get("version", "0").split(".") if p.isdigit()))
print(runtimes[-1]["identifier"])
'
}

find_device_udid() {
  local device_name="$1"
  xcrun simctl list devices available -j | python3 -c '
import json, sys
target = sys.argv[1]
data = json.load(sys.stdin)
matches = []
for runtime, devices in data.get("devices", {}).items():
    if "SimRuntime.iOS-" not in runtime:
        continue
    for d in devices:
        if d.get("isAvailable") and d.get("name") == target:
            matches.append((d.get("state") == "Booted", runtime, d["udid"]))
if not matches:
    sys.exit(1)
matches.sort()
print(matches[-1][2])
' "$device_name"
}

find_device_type() {
  local device_name="$1"
  xcrun simctl list devicetypes -j | python3 -c '
import json, sys
target = sys.argv[1]
data = json.load(sys.stdin)
for dt in data.get("devicetypes", []):
    if dt.get("name") == target:
        print(dt["identifier"])
        sys.exit(0)
sys.exit(1)
' "$device_name"
}

ensure_device_udid() {
  local device_name="$1"
  local udid
  if udid="$(find_device_udid "$device_name" 2>/dev/null)"; then
    echo "$udid"
    return 0
  fi

  local runtime dtype
  runtime="$(find_ios_runtime 2>/dev/null)" || die "No available iOS Simulator runtime found. Run: xcodebuild -downloadPlatform iOS"
  dtype="$(find_device_type "$device_name" 2>/dev/null)" || die "Device type '$device_name' not found in xcrun simctl list devicetypes"
  echo "Creating simulator '$device_name' ($dtype on $runtime)..." >&2
  xcrun simctl create "$device_name" "$dtype" "$runtime"
}

device_state() {
  local udid="$1"
  xcrun simctl list devices -j | python3 -c '
import json, sys
target = sys.argv[1]
data = json.load(sys.stdin)
for devices in data.get("devices", {}).values():
    for d in devices:
        if d.get("udid") == target:
            print(d.get("state", "Unknown"))
            sys.exit(0)
sys.exit(1)
' "$udid"
}

cmd_doctor() {
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for doctor: $1" ;;
    esac
  done

  echo "xcode-select: $(xcode-select -p 2>/dev/null || echo missing)"
  require_simctl
  xcodebuild -version 2>/dev/null || true
  echo "--- iOS Runtimes ---"
  xcrun simctl list runtimes iOS
  echo "--- Target Device ($device) ---"
  local udid
  if udid="$(find_device_udid "$device" 2>/dev/null)"; then
    echo "found: $device ($udid, state=$(device_state "$udid"))"
  else
    echo "not yet created; available iOS runtime: $(find_ios_runtime 2>/dev/null || echo NONE)"
  fi
}

cmd_boot() {
  local device="$DEFAULT_DEVICE"
  local appearance=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      --appearance) appearance="$2"; shift 2 ;;
      *) die "unknown option for boot: $1" ;;
    esac
  done

  require_simctl
  local udid state
  udid="$(ensure_device_udid "$device")"
  state="$(device_state "$udid")"
  if [ "$state" != "Booted" ]; then
    xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  fi
  xcrun simctl bootstatus "$udid" -b >/dev/null
  local dev_dir sim_app device_hub
  dev_dir="$(xcode-select -p)"
  device_hub="$(dirname "$dev_dir")/Applications/DeviceHub.app"
  sim_app="${dev_dir}/Applications/Simulator.app"
  if [ -d "$device_hub" ]; then
    open -a "$device_hub"
  elif [ -d "$sim_app" ]; then
    open -a "$sim_app" --args -CurrentDeviceUDID "$udid"
  else
    open -a Simulator --args -CurrentDeviceUDID "$udid" 2>/dev/null || true
  fi
  xcrun simctl status_bar "$udid" override \
    --time "9:41" \
    --batteryState charged \
    --batteryLevel 100 \
    --wifiBars 3 \
    --cellularMode active \
    --cellularBars 4 >/dev/null 2>&1 || true
  if [ -n "$appearance" ]; then
    xcrun simctl ui "$udid" appearance "$appearance"
  fi
  echo "$udid"
}

cmd_appearance() {
  [ $# -ge 1 ] || die "usage: appearance <light|dark> [--device NAME]"
  local mode="$1"; shift
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for appearance: $1" ;;
    esac
  done
  case "$mode" in
    light|dark) ;;
    *) die "appearance must be light or dark" ;;
  esac
  require_simctl
  local udid
  udid="$(ensure_device_udid "$device")"
  xcrun simctl ui "$udid" appearance "$mode"
}

cmd_open() {
  [ $# -ge 1 ] || die "usage: open <url> [--device NAME]"
  local url="$1"; shift
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for open: $1" ;;
    esac
  done
  require_simctl
  local udid
  udid="$(ensure_device_udid "$device")"
  xcrun simctl openurl "$udid" "$url"
}

cmd_screenshot() {
  [ $# -ge 1 ] || die "usage: screenshot <out.png> [--device NAME]"
  local out="$1"; shift
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for screenshot: $1" ;;
    esac
  done
  require_simctl
  mkdir -p "$(dirname "$out")"
  local udid
  udid="$(ensure_device_udid "$device")"
  xcrun simctl io "$udid" screenshot --type=png "$out"
}

cmd_record() {
  [ $# -ge 1 ] || die "usage: record <out.mp4> [--duration SEC] [--device NAME]"
  local out="$1"; shift
  local duration=""
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --duration) duration="$2"; shift 2 ;;
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for record: $1" ;;
    esac
  done
  require_simctl
  mkdir -p "$(dirname "$out")"
  local udid
  udid="$(ensure_device_udid "$device")"
  if [ -n "$duration" ]; then
    xcrun simctl io "$udid" recordVideo --codec=h264 --force "$out" >/dev/null 2>&1 &
    local rec_pid=$!
    sleep "$duration"
    kill -INT "$rec_pid" 2>/dev/null || true
    wait "$rec_pid" 2>/dev/null || true
    echo "Recorded ${duration}s to $out"
  else
    exec xcrun simctl io "$udid" recordVideo --codec=h264 --force "$out"
  fi
}

lane_field() {
  local lane="$1" field="$2"
  "$REPO_ROOT/bin/ontic-lane" status "$lane" | python3 -c '
import json, sys
print(json.load(sys.stdin)[sys.argv[1]])
' "$field"
}

cmd_server_seed() {
  local lane="$DEFAULT_LANE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --lane) lane="$2"; shift 2 ;;
      *) die "unknown option for server-seed: $1" ;;
    esac
  done

  local root port agent_port
  root="$(lane_field "$lane" root)"
  port="$(lane_field "$lane" browser_port)"
  agent_port="$(lane_field "$lane" agent_port)"
  mkdir -p "$root/tmp"

  (
    cd "$REPO_ROOT"
    unset PHX_SERVER
    export MIX_ENV=dev
    export ONTIC_LANE="$lane"
    export ONTIC_LANE_ROOT="$root"
    export PORT="$port"
    export AGENT_PORT="$agent_port"
    export TMPDIR="$root/tmp"
    export XDG_STATE_HOME="$root/state"
    export XDG_CONFIG_HOME="$root/config"
    export XDG_CACHE_HOME="$root/cache"
    export XDG_DATA_HOME="$root/data"
    mix run "$REPO_ROOT/scripts/ios_simulator_seed.exs"
  )
}

cmd_server_start() {
  local lane="$DEFAULT_LANE"
  local do_seed=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --lane) lane="$2"; shift 2 ;;
      --seed) do_seed=1; shift ;;
      *) die "unknown option for server-start: $1" ;;
    esac
  done

  local port root
  "$REPO_ROOT/bin/ontic-lane" up "$lane" --serve >&2
  port="$(lane_field "$lane" browser_port)"
  root="$(lane_field "$lane" root)"

  local ready=0
  for _ in $(seq 1 120); do
    if curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/login" 2>/dev/null | grep -q '^200$'; then
      ready=1
      break
    fi
    sleep 0.5
  done
  if [ "$ready" -ne 1 ]; then
    echo "Server log tail ($root/server.log):" >&2
    tail -n 40 "$root/server.log" >&2 || true
    die "Isolated server on port $port did not become ready"
  fi

  if [ "$do_seed" -eq 1 ]; then
    cmd_server_seed --lane "$lane"
  fi

  echo "URL=http://127.0.0.1:${port}"
  echo "LANE=${lane}"
  echo "LOG=${root}/server.log"
}

cmd_server_stop() {
  local lane="$DEFAULT_LANE"
  local clean=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --lane) lane="$2"; shift 2 ;;
      --clean) clean=1; shift ;;
      *) die "unknown option for server-stop: $1" ;;
    esac
  done

  if [ "$clean" -eq 1 ]; then
    "$REPO_ROOT/bin/ontic-lane" down "$lane" --force
    return 0
  fi

  local pid
  pid="$(lane_field "$lane" pid 2>/dev/null || true)"
  if [ -n "$pid" ] && [ "$pid" != "None" ]; then
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.25
    done
  fi
}

cmd_launch() {
  local target="/"
  local lane="$DEFAULT_LANE"
  local device="$DEFAULT_DEVICE"
  local appearance=""
  local do_seed=0

  if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
    target="$1"; shift
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --lane) lane="$2"; shift 2 ;;
      --device) device="$2"; shift 2 ;;
      --appearance) appearance="$2"; shift 2 ;;
      --seed) do_seed=1; shift ;;
      *) die "unknown option for launch: $1" ;;
    esac
  done

  local url="$target"
  if [[ "$target" != http://* && "$target" != https://* ]]; then
    local start_args=(--lane "$lane")
    [ "$do_seed" -eq 1 ] && start_args+=(--seed)
    local out base
    out="$(cmd_server_start "${start_args[@]}")"
    echo "$out"
    base="$(echo "$out" | sed -n 's/^URL=//p')"
    url="${base}/${target#/}"
  fi

  local boot_args=(--device "$device")
  [ -n "$appearance" ] && boot_args+=(--appearance "$appearance")
  local udid
  udid="$(cmd_boot "${boot_args[@]}")"
  xcrun simctl openurl "$udid" "$url"
  echo "OPENED=${url}"
  echo "UDID=${udid}"
}

cmd_shutdown() {
  local device="$DEFAULT_DEVICE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --device) device="$2"; shift 2 ;;
      *) die "unknown option for shutdown: $1" ;;
    esac
  done
  require_simctl
  local udid
  udid="$(find_device_udid "$device" 2>/dev/null)" || return 0
  xcrun simctl shutdown "$udid" 2>/dev/null || true
}

[ $# -ge 1 ] || die "missing subcommand (doctor|boot|appearance|open|screenshot|record|server-start|server-seed|server-stop|launch|shutdown)"
sub="$1"; shift
case "$sub" in
  doctor) cmd_doctor "$@" ;;
  boot) cmd_boot "$@" ;;
  appearance) cmd_appearance "$@" ;;
  open) cmd_open "$@" ;;
  screenshot) cmd_screenshot "$@" ;;
  record) cmd_record "$@" ;;
  server-start) cmd_server_start "$@" ;;
  server-seed) cmd_server_seed "$@" ;;
  server-stop) cmd_server_stop "$@" ;;
  launch) cmd_launch "$@" ;;
  shutdown) cmd_shutdown "$@" ;;
  *) die "unknown subcommand: $sub" ;;
esac
