usage() {
  cat >&2 <<'EOF'
Usage: hot-reset [--rescan endpoint|root-port] [--no-root-port-retry] [bdf]
Run a PCIe secondary-bus hot reset for the FPGA endpoint, then rediscover it.
If bdf is omitted, FPGA_BDF is used.

  --rescan endpoint   remove the endpoint and rescan the bridge's bus (default)
  --rescan root-port  remove the upstream port and rescan its parent bus, so
                      Linux also resizes the port's windows for new BARs
  --no-root-port-retry
                      fail instead of retrying with root-port when an
                      endpoint rescan leaves a BAR unassigned
EOF
}

rescan_method="$(fpga_nix_env_or HOT_RESET_RESCAN_METHOD endpoint)"
root_port_retry="$(fpga_nix_env_or HOT_RESET_ROOT_PORT_RETRY 1)"
bdf=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --rescan)
      [ $# -ge 2 ] || {
        usage
        exit 1
      }
      rescan_method="$2"
      shift 2
      ;;
    --rescan=*)
      rescan_method="${1#--rescan=}"
      shift
      ;;
    --no-root-port-retry)
      root_port_retry=0
      shift
      ;;
    -*)
      usage
      exit 1
      ;;
    *)
      [ -z "$bdf" ] || {
        usage
        exit 1
      }
      bdf="$1"
      shift
      ;;
  esac
done

case "$rescan_method" in
  endpoint | root-port) ;;
  *)
    echo "ERROR: unknown rescan method '$rescan_method' (endpoint or root-port)" >&2
    exit 1
    ;;
esac

bdf="${bdf:-${FPGA_BDF:-}}"
reset_hold_s="$(fpga_nix_env_or HOT_RESET_HOLD_S 0.5)"
post_reset_settle_s="$(fpga_nix_env_or HOT_RESET_SETTLE_S 2)"
ready_timeout_s="$(fpga_nix_env_or HOT_RESET_READY_TIMEOUT_S 30)"
ready_poll_s="$(fpga_nix_env_or HOT_RESET_READY_POLL_S 0.2)"
# A secondary-bus hot reset is not always enough after reprogramming: Linux
# can keep stale endpoint/BAR state. By default the endpoint is removed and
# rediscovered after the reset. Set FPGA_NIX_HOT_RESET_PCI_RESCAN=0 to skip it.
pci_rescan="$(fpga_nix_env_or HOT_RESET_PCI_RESCAN 1)"
rescan_settle_s="$(fpga_nix_env_or HOT_RESET_RESCAN_SETTLE_S 2)"
pci_sysfs_root="$(fpga_nix_env_or PCI_SYSFS_ROOT /sys/bus/pci)"
# PCI vendor IDs that may appear in the reset domain. Nix sets the default.
read -r -a fpga_vendors <<<"$(fpga_nix_env_or PCI_VENDORS "@FPGA_PCI_VENDORS@")"

dev="$bdf"
if [ -z "$dev" ]; then
  echo "ERROR: missing BDF. Pass it as argument or set FPGA_BDF." >&2
  exit 1
fi

if [ ! -e "$pci_sysfs_root/devices/$dev" ]; then
  dev="0000:$dev"
fi

if [ ! -e "$pci_sysfs_root/devices/$dev" ]; then
  echo "ERROR: device $dev not found" >&2
  exit 1
fi

if ! command -v setpci >/dev/null 2>&1; then
  echo "ERROR: setpci is required for bridge-level hot reset." >&2
  exit 1
fi

endpoint_path="$(readlink -f "$pci_sysfs_root/devices/$dev")"
bridge_path="$(dirname "$endpoint_path")"
port="$(basename "$bridge_path")"
if [ ! -e "$pci_sysfs_root/devices/$port" ]; then
  echo "ERROR: upstream port $port not found" >&2
  exit 1
fi
# The port's parent bus, rescanned after the port is removed.
parent_path="$(dirname "$bridge_path")"
parent_rescan="$parent_path/pci_bus/${port:0:7}/rescan"
port_power="$pci_sysfs_root/devices/$port/power/control"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

read_cfg_word() {
  sudo setpci -s "$1" "$2" 2>/dev/null | tr -d '[:space:]'
}

is_fpga_vendor() {
  local vendor
  for vendor in "${fpga_vendors[@]}"; do
    [ "$1" != "$vendor" ] || return 0
  done
  return 1
}

is_enabled() {
  case "${1,,}" in
    0 | false | no | off) return 1 ;;
    *) return 0 ;;
  esac
}

wait_for_endpoint_ready() {
  local deadline vendor_id context="${1:-hot reset}"
  deadline=$(($(date +%s) + ready_timeout_s))

  while :; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "ERROR: endpoint $dev did not become config-space-ready within" \
        "${ready_timeout_s}s after $context" >&2
      return 1
    fi

    vendor_id="$(read_cfg_word "$dev" VENDOR_ID || true)"
    vendor_id="${vendor_id,,}"
    if [[ "$vendor_id" =~ ^[0-9a-f]{4}$ ]] &&
      [ "$vendor_id" != ffff ] && [ "$vendor_id" != 0000 ]; then
      sleep "$post_reset_settle_s"
      return 0
    fi

    sleep "$ready_poll_s"
  done
}

pci_rescan_enabled() {
  is_enabled "$pci_rescan"
}

# Only a directly attached, exclusive FPGA slot is allowed. A switch or another
# endpoint below this bridge would widen the reset domain.
validate_reset_domain() {
  local path resolved name vendor class bus_number require_endpoint="${1:-1}"
  functions=()
  for path in "$pci_sysfs_root"/devices/*; do
    [[ -e "$path" || -L "$path" ]] || continue
    resolved="$(readlink -f "$path")" || fail "cannot resolve PCI device $path"
    name="$(basename "$path")"
    # Check both ancestry and the hardware forwarding bus range.
    if [[ "$resolved" != "$bridge_path/"* ]]; then
      if [[ "${name:0:4}" == "${dev:0:4}" && "${name:5:2}" =~ ^[[:xdigit:]]{2}$ ]]; then
        bus_number=$((16#${name:5:2}))
        if ((bus_number >= 16#$secondary && bus_number <= 16#$subordinate)); then
          fail "device $name in reset bus range outside verified ancestry"
        fi
      fi
      continue
    fi
    [[ "$(dirname "$resolved")" == "$bridge_path" && "${name%.*}" == "${dev%.*}" ]] ||
      fail "foreign descendant $name in reset domain"
    [[ ! -e "$path/driver" && ! -L "$path/driver" ]] ||
      fail "reset domain function $name is driver-bound"
    vendor="$(<"$path/vendor")"
    class="$(<"$path/class")"
    if ! is_fpga_vendor "$vendor" ||
      [[ ! "$class" =~ ^0x[[:xdigit:]]{6}$ || "$class" == 0x06* ]]; then
      fail "non-FPGA endpoint $name in reset domain"
    fi
    if pci_rescan_enabled && [[ "$rescan_method" == endpoint ]]; then
      [[ -e "$path/remove" ]] || fail "function $name cannot be removed"
    fi
    functions+=("$name")
  done
  if ((require_endpoint)); then
    [[ " ${functions[*]} " == *" $dev "* ]] || fail "selected endpoint disappeared"
  fi
}

# The upstream port must still be the same bridge with the same bus range.
validate_port() {
  [[ "$(readlink -f "$pci_sysfs_root/devices/$port")" == "$bridge_path" ]] ||
    fail "bridge ancestry changed during rediscovery"
  [[ "$(read_cfg_word "$port" SECONDARY_BUS)" == "$secondary" &&
    "$(read_cfg_word "$port" SUBORDINATE_BUS)" == "$subordinate" ]] ||
    fail "bridge bus range changed during rediscovery"
}

# Keep the upstream port runtime-active (power/control=on). A suspended port
# returns ffff for the endpoint's config space and can save BRIDGE_CONTROL
# with the reset bit set. Called again after the port is re-added, because
# the new device starts with the kernel's default policy.
orig_port_power=""
port_power_pending=0
hold_port_power() {
  local current
  [[ -e "$port_power" ]] || return 0
  current="$(<"$port_power")"
  if [[ -z "$orig_port_power" ]]; then
    orig_port_power="$current"
  fi
  if [[ "$current" != on ]]; then
    echo "Holding $port runtime-active (power/control $current -> on)"
    port_power_pending=1
    echo on | sudo tee "$port_power" >/dev/null
    [[ "$(<"$port_power")" == on ]] || fail "cannot set power/control=on for $port"
  fi
}

restore_port_power() {
  local current
  ((port_power_pending)) || return 0
  if [[ ! -e "$port_power" ]]; then
    echo "ERROR: $port is gone; cannot restore power/control=$orig_port_power" >&2
    return 1
  fi
  current="$(<"$port_power")"
  if [[ "$current" == on && "$orig_port_power" != on ]]; then
    echo "$orig_port_power" | sudo tee "$port_power" >/dev/null || return 1
    current="$(<"$port_power")"
  fi
  if [[ "$current" != "$orig_port_power" ]]; then
    echo "ERROR: unexpected power/control=$current on $port; refusing to overwrite" \
      "concurrent changes" >&2
    return 1
  fi
  port_power_pending=0
  echo "Restored power/control=$orig_port_power on $port"
}

rescan_until_endpoint_found() {
  local deadline attempt=0
  deadline=$(($(date +%s) + ready_timeout_s))

  while :; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "ERROR: endpoint $dev did not reappear within ${ready_timeout_s}s" \
        "of scoped PCI rescans" >&2
      return 1
    fi
    # A missed scan does not schedule rediscovery on a non-hotplug bus.
    # Revalidate the same reset domain before each bounded attempt.
    validate_port
    [[ "$(readlink -f "$bus_rescan")" == "$bridge_path/pci_bus/${dev:0:7}/rescan" ]] ||
      fail "subordinate bus ancestry changed during rediscovery"
    validate_reset_domain 0
    attempt=$((attempt + 1))
    echo "Scoped PCI discovery attempt $attempt for $dev"
    echo 1 | sudo tee "$bus_rescan" >/dev/null
    if [ -e "$pci_sysfs_root/devices/$dev" ]; then
      validate_reset_domain
      return 0
    fi

    sleep "$ready_poll_s"
  done
}

remove_and_rescan_endpoint() {
  local function_dev

  validate_reset_domain

  echo "Removing endpoint functions for $dev from the Linux PCI tree and rescanning..."

  if [ ! -e "$pci_sysfs_root/devices/$dev/remove" ]; then
    echo "ERROR: $pci_sysfs_root/devices/$dev/remove is not available" >&2
    return 1
  fi

  for function_dev in "${functions[@]}"; do
    if [ "$function_dev" != "$dev" ]; then
      echo "Removing sibling function $function_dev"
      echo 1 | sudo tee "$pci_sysfs_root/devices/$function_dev/remove" >/dev/null
    fi
  done

  echo 1 | sudo tee "$pci_sysfs_root/devices/$dev/remove" >/dev/null
  sleep 1
  rescan_until_endpoint_found
  wait_for_endpoint_ready "PCI rescan"
  sleep "$rescan_settle_s"
}

# The port can be removed only when nothing but the FPGA's unbound functions
# sits behind it, which validate_reset_domain checks.
root_port_rescan_available() {
  [[ -e "$pci_sysfs_root/devices/$port/remove" && -e "$parent_rescan" ]] &&
    [[ "$(readlink -f "$parent_rescan")" == "$parent_path/pci_bus/${port:0:7}/rescan" ]]
}

# Remove the upstream port with everything behind it and rescan its parent
# bus. Linux then sizes the port's windows for the endpoint's current BARs.
remove_and_rescan_root_port() {
  local deadline attempt=0

  validate_reset_domain
  root_port_rescan_available || fail "port $port cannot be removed and rescanned"

  echo "Removing upstream port $port and rescanning its parent bus ${port:0:7}..."
  echo 1 | sudo tee "$pci_sysfs_root/devices/$port/remove" >/dev/null
  sleep 1

  deadline=$(($(date +%s) + ready_timeout_s))
  while :; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "ERROR: port $port and endpoint $dev did not reappear within" \
        "${ready_timeout_s}s of parent bus rescans" >&2
      return 1
    fi
    [[ "$(readlink -f "$parent_rescan")" == "$parent_path/pci_bus/${port:0:7}/rescan" ]] ||
      fail "parent bus ancestry changed during rediscovery"
    validate_reset_domain 0
    attempt=$((attempt + 1))
    echo "Parent bus discovery attempt $attempt for $port"
    echo 1 | sudo tee "$parent_rescan" >/dev/null
    if [ -e "$pci_sysfs_root/devices/$port" ]; then
      validate_port
      hold_port_power
      if [ -e "$pci_sysfs_root/devices/$dev" ]; then
        validate_reset_domain
        break
      fi
    fi
    sleep "$ready_poll_s"
  done
  wait_for_endpoint_ready "root-port rescan"
  sleep "$rescan_settle_s"
}

# Memory BARs that the endpoint implements but Linux left without an address,
# for example "can't assign; no space" when the port's window is too small.
# A BAR register that reads only its type bits has not been assigned.
unassigned_bars() {
  local function_dev index value upper start end
  local -a resources
  for function_dev in "${functions[@]}"; do
    resources=()
    if [[ -r "$pci_sysfs_root/devices/$function_dev/resource" ]]; then
      mapfile -t resources <"$pci_sysfs_root/devices/$function_dev/resource"
    fi
    index=0
    while ((index < 6)); do
      value="$(read_cfg_word "$function_dev" "BASE_ADDRESS_$index")"
      [[ "$value" =~ ^[[:xdigit:]]{8}$ ]] || fail "cannot read BAR $index of $function_dev"
      value=$((16#$value))
      upper=0
      if ((value & 1)); then
        index=$((index + 1))
        continue
      fi
      if (((value & 6) == 4 && index < 5)); then
        upper="$(read_cfg_word "$function_dev" "BASE_ADDRESS_$((index + 1))")"
        [[ "$upper" =~ ^[[:xdigit:]]{8}$ ]] ||
          fail "cannot read BAR $((index + 1)) of $function_dev"
        upper=$((16#$upper))
      fi
      read -r start end _ <<<"${resources[$index]:-0x0 0x0 0x0}"
      if ((value != 0 && (value & ~15) == 0 && upper == 0 &&
        start == 0 && end == 0)); then
        echo "$function_dev BAR $index"
      fi
      if (((value & 6) == 4)); then
        index=$((index + 2))
      else
        index=$((index + 1))
      fi
    done
  done
}

bdf_re='^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$'
[[ "$dev" =~ $bdf_re ]] || fail "invalid endpoint BDF"
[[ "$port" =~ $bdf_re ]] || fail "invalid bridge BDF"
[[ "$(readlink -f "$pci_sysfs_root/devices/$port")" == "$bridge_path" ]] ||
  fail "ambiguous bridge ancestry"
[[ "$(<"$bridge_path/class")" == 0x0604* ]] || fail "parent is not a PCI bridge"
primary="$(read_cfg_word "$port" PRIMARY_BUS)"
secondary="$(read_cfg_word "$port" SECONDARY_BUS)"
subordinate="$(read_cfg_word "$port" SUBORDINATE_BUS)"
for bus in "$primary" "$secondary" "$subordinate"; do
  [[ "$bus" =~ ^[[:xdigit:]]{2}$ ]] || fail "invalid bridge bus register"
done
[[ "${primary,,}" == "${port:5:2}" && "${secondary,,}" == "${dev:5:2}" &&
  "${dev:0:4}" == "${port:0:4}" ]] ||
  fail "bridge bus registers disagree with endpoint topology"
((16#$secondary > 16#$primary && 16#$subordinate >= 16#$secondary)) ||
  fail "invalid bridge bus range"
bus_rescan="$bridge_path/pci_bus/${dev:0:7}/rescan"
if pci_rescan_enabled; then
  if [[ "$rescan_method" == endpoint ]]; then
    [[ -e "$bus_rescan" ]] || fail "subordinate bus rescan is unavailable"
    [[ "$(readlink -f "$bus_rescan")" == "$bridge_path/pci_bus/${dev:0:7}/rescan" ]] ||
      fail "ambiguous subordinate bus ancestry"
  else
    root_port_rescan_available || fail "port $port cannot be removed and rescanned"
  fi
fi

validate_reset_domain

orig_bridge_control="$(read_cfg_word "$port" BRIDGE_CONTROL)"
[[ "$orig_bridge_control" =~ ^[[:xdigit:]]{4}$ ]] ||
  fail "unexpected BRIDGE_CONTROL value for $port: ${orig_bridge_control:-<empty>}"

orig_bridge_control="${orig_bridge_control,,}"
((16#$orig_bridge_control != 65535 && (16#$orig_bridge_control & 64) == 0)) ||
  fail "invalid or already asserted BRIDGE_CONTROL"
asserted_bridge_control="$(printf '%04x' "$((0x$orig_bridge_control | 0x0040))")"
restore_pending=0

restore_bridge() {
  local current
  current="$(read_cfg_word "$port" BRIDGE_CONTROL)" || return 1
  current="${current,,}"
  if [[ "$current" == "$asserted_bridge_control" ]]; then
    sudo setpci -s "$port" BRIDGE_CONTROL="$orig_bridge_control" || return 1
    current="$(read_cfg_word "$port" BRIDGE_CONTROL)" || return 1
    current="${current,,}"
  fi
  if [[ "$current" != "$orig_bridge_control" ]]; then
    echo "ERROR: unexpected BRIDGE_CONTROL=$current; refusing to overwrite" \
      "concurrent changes" >&2
    return 1
  fi
  restore_pending=0
}

cleanup() {
  local rc=$?
  trap - EXIT
  trap '' HUP INT TERM
  if ((restore_pending)); then
    if ! restore_bridge; then
      echo "ERROR: BRIDGE_CONTROL restoration not verified for $port" >&2
      rc=1
    fi
  fi
  if ! restore_port_power; then
    echo "ERROR: power/control restoration not verified for $port" >&2
    rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Secondary-bus hot reset via upstream bridge $port for endpoint $dev..."
echo "Hold=${reset_hold_s}s settle=${post_reset_settle_s}s" \
  "ready-timeout=${ready_timeout_s}s pci-rescan=${pci_rescan} rescan=${rescan_method}"
hold_port_power
[[ "$(read_cfg_word "$port" BRIDGE_CONTROL)" == "$orig_bridge_control" ]] ||
  fail "BRIDGE_CONTROL changed before assertion"
restore_pending=1
sudo setpci -s "$port" BRIDGE_CONTROL="$asserted_bridge_control"
[[ "$(read_cfg_word "$port" BRIDGE_CONTROL)" == "$asserted_bridge_control" ]] ||
  fail "reset assertion readback failed"
sleep "$reset_hold_s"
restore_bridge || fail "BRIDGE_CONTROL restoration failed"

echo "Restored BRIDGE_CONTROL=$orig_bridge_control on $port"
wait_for_endpoint_ready "hot reset"

if pci_rescan_enabled; then
  if [[ "$rescan_method" == root-port ]]; then
    remove_and_rescan_root_port
  else
    remove_and_rescan_endpoint
  fi
  unassigned="$(unassigned_bars)"
  if [[ -n "$unassigned" && "$rescan_method" == endpoint ]]; then
    echo "Unassigned after endpoint rescan: ${unassigned//$'\n'/, }"
    is_enabled "$root_port_retry" ||
      fail "BARs left unassigned and root-port retry is disabled"
    root_port_rescan_available ||
      fail "BARs left unassigned and port $port cannot be removed and rescanned"
    echo "Retrying with root-port rescan"
    remove_and_rescan_root_port
    unassigned="$(unassigned_bars)"
  fi
  [[ -z "$unassigned" ]] || fail "BARs left unassigned: ${unassigned//$'\n'/, }"
fi

restore_port_power || fail "power/control restoration failed"
echo "Endpoint $dev is config-space-ready again"
