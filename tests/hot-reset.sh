#!/usr/bin/env bash
set -euo pipefail
hot_reset=${1:?usage: hot-reset.sh HOT_RESET_SCRIPT}
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
export TEST_ROOT="$workdir"
fake_bin="$workdir/bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
cat > "$fake_bin/setpci" <<'EOF'
#!/usr/bin/env bash
set -eu
case "${*: -1}" in
  PRIMARY_BUS) echo c0 ;;
  SECONDARY_BUS) cat "$TEST_ROOT/secondary" ;;
  SUBORDINATE_BUS) echo c2 ;;
  BRIDGE_CONTROL) cat "$TEST_ROOT/control" ;;
  BRIDGE_CONTROL=*)
    echo "${*: -1}" >> "$TEST_ROOT/mutations"
    echo "${*: -1}" | cut -d= -f2 > "$TEST_ROOT/control"
    if [[ "${*: -1}" == BRIDGE_CONTROL=0052 ]]; then
      cat "$TEST_ROOT/topology/0000:c0:01.1/power/control" >> "$TEST_ROOT/power-at-reset"
    fi
    if [[ "$TEST_MODE" == assertion-failure && "${*: -1}" == BRIDGE_CONTROL=0052 ]]; then
      exit 1
    fi
    if [[ "$TEST_MODE" == restore-readback && "${*: -1}" == BRIDGE_CONTROL=0012 ]]; then
      echo ffff > "$TEST_ROOT/control"
    fi
    ;;
  VENDOR_ID)
    echo ready >> "$TEST_ROOT/reads"
    if [[ "$TEST_MODE" == readiness-failure ]]; then echo ffff; else echo 10ee; fi ;;
  BASE_ADDRESS_[0-5])
    bar="$TEST_ROOT/bars/$2/${*: -1}"
    if [[ -f "$bar" ]]; then cat "$bar"; else echo 00000000; fi ;;
  *) exit 1 ;;
esac
EOF
cat > "$fake_bin/tee" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >> "$TEST_ROOT/mutations"
value=$(cat)
printf '%s\n' "$value" | "$TEST_REAL_TEE" "$@"
case "$1" in
  */0000:c0:01.1/remove)
    rm "$FPGA_NIX_PCI_SYSFS_ROOT/devices/0000:c0:01.1"
    for link in "$FPGA_NIX_PCI_SYSFS_ROOT"/devices/0000:c1:*; do
      [[ -L "$link" ]] || continue
      basename "$link" >> "$TEST_ROOT/port-children"
      rm "$link"
    done
    ;;
  */pci_bus/0000:c0/rescan)
    echo $(( $(cat "$TEST_ROOT/parent-scans") + 1 )) > "$TEST_ROOT/parent-scans"
    if [[ "$TEST_MODE" == port-lost ]]; then exit 0; fi
    port="$TEST_ROOT/topology/0000:c0:01.1"
    if [[ ! -e "$FPGA_NIX_PCI_SYSFS_ROOT/devices/0000:c0:01.1" ]]; then
      ln -s "$port" "$FPGA_NIX_PCI_SYSFS_ROOT/devices/0000:c0:01.1"
      # A re-added port starts with the kernel's default policy.
      echo auto > "$port/power/control"
      while read -r name; do
        ln -s "$port/$name" "$FPGA_NIX_PCI_SYSFS_ROOT/devices/$name"
      done < "$TEST_ROOT/port-children"
      : > "$TEST_ROOT/port-children"
    fi
    if [[ "$TEST_MODE" != bar-stuck ]]; then
      echo b0000004 > "$TEST_ROOT/bars/0000:c1:00.0/BASE_ADDRESS_2"
      sed -i '3s/.*/0x00000000b0000000 0x00000000b007ffff 0x0000000000140204/' \
        "$port/0000:c1:00.0/resource"
    fi
    ;;
  */remove)
    name=$(basename "$(dirname "$1")")
    printf '%s\n' "$name" >> "$TEST_ROOT/removed"
    rm "$FPGA_NIX_PCI_SYSFS_ROOT/devices/$name"
    ;;
  */pci_bus/0000:c1/rescan)
    count=$(( $(cat "$TEST_ROOT/scans") + 1 ))
    printf '%s\n' "$count" > "$TEST_ROOT/scans"
    if [[ "$TEST_MODE" == never-discovered ]]; then exit 0; fi
    if [[ "$TEST_MODE" == missed-first-scan && "$count" == 1 ]]; then exit 0; fi
    if [[ "$TEST_MODE" == retry-range ]]; then
      echo c2 > "$TEST_ROOT/secondary"
      exit 0
    fi
    if [[ "$TEST_MODE" == retry-foreign || "$TEST_MODE" == rediscovery-foreign ]]; then
      parent="$TEST_ROOT/topology/0000:c0:01.1"
      mkdir -p "$parent/0000:c1:01.0"
      ln -s "$parent/0000:c1:01.0" "$FPGA_NIX_PCI_SYSFS_ROOT/devices/0000:c1:01.0"
      if [[ "$TEST_MODE" == retry-foreign ]]; then exit 0; fi
    fi
    while read -r name; do
      ln -s "$TEST_ROOT/topology/0000:c0:01.1/$name" "$FPGA_NIX_PCI_SYSFS_ROOT/devices/$name"
    done < "$TEST_ROOT/removed"
    ;;
esac
EOF
cat > "$fake_bin/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == 0.125 ]]; then
  case "$TEST_MODE" in
    hold-failure) exit 1 ;;
    term) kill -TERM "$PPID" ;;
    concurrent) echo 0053 > "$TEST_ROOT/control" ;;
  esac
fi
EOF
bash_path="$(command -v bash)"
for helper in "$fake_bin"/*; do
  sed -i "1s|.*|#!$bash_path|" "$helper"
done
chmod +x "$fake_bin"/*
TEST_REAL_TEE="$(command -v tee)"
export TEST_REAL_TEE
export PATH="$fake_bin:$PATH"
export FPGA_NIX_PCI_SYSFS_ROOT="$workdir/pci"
export FPGA_NIX_HOT_RESET_HOLD_S=0.125
export FPGA_NIX_HOT_RESET_SETTLE_S=0
export FPGA_NIX_HOT_RESET_RESCAN_SETTLE_S=0
export FPGA_NIX_HOT_RESET_READY_POLL_S=0
export FPGA_NIX_HOT_RESET_READY_TIMEOUT_S=1
export FPGA_BDF=0000:c1:00.0
pci_root="$FPGA_NIX_PCI_SYSFS_ROOT"
bridge="$workdir/topology/0000:c0:01.1"
add_function() {
  local name="$1" parent="${2:-$bridge}"
  mkdir -p "$parent/$name"
  ln -s "$parent/$name" "$pci_root/devices/$name"
  echo 0x10ee > "$parent/$name/vendor"
  echo 0x120000 > "$parent/$name/class"
  touch "$parent/$name/remove"
  mkdir -p "$workdir/bars/$name"
  printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n%.0s' 1 2 3 4 5 6 \
    > "$parent/$name/resource"
}
# BAR 0 assigned, BAR 2 implemented (64-bit) but without an address.
unassigned_bar2() {
  local function_dir="$bridge/0000:c1:00.0" bars="$workdir/bars/0000:c1:00.0"
  echo 6000000c > "$bars/BASE_ADDRESS_0"
  echo 00000601 > "$bars/BASE_ADDRESS_1"
  echo 00000004 > "$bars/BASE_ADDRESS_2"
  sed -i '1s/.*/0x0000060160000000 0x00000601600fffff 0x000000000014220c/' \
    "$function_dir/resource"
}
setup() {
  rm -rf "$pci_root" "$workdir/topology" "$workdir/bars"
  mkdir -p "$pci_root/devices" "$bridge/pci_bus/0000:c1" "$bridge/power" \
    "$workdir/topology/pci_bus/0000:c0"
  ln -s "$bridge" "$pci_root/devices/0000:c0:01.1"
  echo 0x060400 > "$bridge/class"
  echo on > "$bridge/power/control"
  touch "$bridge/pci_bus/0000:c1/rescan" "$pci_root/rescan" "$bridge/remove" \
    "$workdir/topology/pci_bus/0000:c0/rescan"
  add_function 0000:c1:00.0
  add_function 0000:c1:00.1
  echo 0012 > "$workdir/control"
  echo c1 > "$workdir/secondary"
  : > "$workdir/mutations"
  : > "$workdir/reads"
  : > "$workdir/removed"
  : > "$workdir/port-children"
  : > "$workdir/power-at-reset"
  echo 0 > "$workdir/scans"
  echo 0 > "$workdir/parent-scans"
  export TEST_MODE=normal
}
run() { timeout 8 bash "$hot_reset" "$@" > "$workdir/output" 2>&1; }
reject() {
  if run "$@"; then echo "unexpected success: $case_name"; exit 1; fi
  test ! -s "$workdir/mutations"
  echo "PASS zero mutation: $case_name"
}
for case_name in foreign nested bound-selected bound-sibling foreign-vendor ffff asserted \
  invalid missing-scan range-outsider; do
  setup
  case "$case_name" in
    foreign) add_function 0000:c1:01.0 ;;
    nested) add_function 0000:c2:00.0 "$bridge/0000:c1:00.1" ;;
    bound-selected) ln -s "$workdir/driver" "$bridge/0000:c1:00.0/driver" ;;
    bound-sibling) ln -s "$workdir/driver" "$bridge/0000:c1:00.1/driver" ;;
    foreign-vendor) echo 0x1234 > "$bridge/0000:c1:00.1/vendor" ;;
    ffff) echo ffff > "$workdir/control" ;;
    asserted) echo 0052 > "$workdir/control" ;;
    invalid) echo nope > "$workdir/control" ;;
    missing-scan) rm "$bridge/pci_bus/0000:c1/rescan" ;;
    range-outsider) add_function 0000:c2:00.0 "$workdir/topology" ;;
  esac
  reject
done
for case_name in assertion-failure hold-failure term concurrent restore-readback \
  readiness-failure; do
  setup
  export TEST_MODE="$case_name"
  if run; then echo "unexpected success: $case_name"; exit 1; fi
  mapfile -t writes < "$workdir/mutations"
  test "${writes[0]}" = BRIDGE_CONTROL=0052
  if [[ "$case_name" == concurrent ]]; then
    test "${#writes[@]}" -eq 1
    test "$(< "$workdir/control")" = 0053
  else
    test "${#writes[@]}" -eq 2
    test "${writes[1]}" = BRIDGE_CONTROL=0012
    if [[ "$case_name" == restore-readback ]]; then
      test "$(< "$workdir/control")" = ffff
    else
      test "$(< "$workdir/control")" = 0012
    fi
  fi
  echo "PASS failure/restore: $case_name"
done
for case_name in single multifunction no-rescan; do
  setup
  if [[ "$case_name" == single ]]; then
    rm "$pci_root/devices/0000:c1:00.1"
    rm -rf "$bridge/0000:c1:00.1"
  fi
  if [[ "$case_name" == no-rescan ]]; then
    export FPGA_NIX_HOT_RESET_PCI_RESCAN=0
    rm "$bridge/pci_bus/0000:c1/rescan" "$bridge"/0000:c1:00.*/remove
  fi
  run || { cat "$workdir/output"; exit 1; }
  unset FPGA_NIX_HOT_RESET_PCI_RESCAN
  mapfile -t writes < "$workdir/mutations"
  test "${writes[0]}" = BRIDGE_CONTROL=0052
  test "${writes[1]}" = BRIDGE_CONTROL=0012
  case "$case_name" in
    single) test "${#writes[@]}" -eq 4 ;;
    multifunction)
      test "${#writes[@]}" -eq 5
      test "${writes[2]}" = "$pci_root/devices/0000:c1:00.1/remove" ;;
    no-rescan) test "${#writes[@]}" -eq 2 ;;
  esac
  if [[ "$case_name" != no-rescan ]]; then
    test "${writes[-2]}" = "$pci_root/devices/0000:c1:00.0/remove"
    test "${writes[-1]}" = "$bridge/pci_bus/0000:c1/rescan"
  fi
  test ! -s "$pci_root/rescan"
  test -s "$workdir/reads"
  echo "PASS readiness and scoped rescan: $case_name"
done

export FPGA_NIX_HOT_RESET_READY_TIMEOUT_S=3
for case_name in missed-first-scan never-discovered retry-foreign rediscovery-foreign \
  retry-range; do
  setup
  export TEST_MODE="$case_name"
  if [[ "$case_name" == missed-first-scan ]]; then
    run || { cat "$workdir/output"; exit 1; }
    test "$(< "$workdir/scans")" -eq 2
    test -e "$pci_root/devices/$FPGA_BDF"
  else
    if run; then echo "unexpected success: $case_name"; exit 1; fi
    if [[ "$case_name" == rediscovery-foreign ]]; then
      test -e "$pci_root/devices/$FPGA_BDF"
    else
      test ! -e "$pci_root/devices/$FPGA_BDF"
    fi
    if [[ "$case_name" == retry-foreign || "$case_name" == rediscovery-foreign ]]; then
      test "$(< "$workdir/scans")" -eq 1
      grep -F 'foreign descendant' "$workdir/output" >/dev/null
    elif [[ "$case_name" == retry-range ]]; then
      test "$(< "$workdir/scans")" -eq 1
      grep -F 'bus range changed' "$workdir/output" >/dev/null
    else
      grep -F 'did not reappear within' "$workdir/output" >/dev/null
      test "$(< "$workdir/scans")" -ge 1
    fi
  fi
  test "$(grep -c '^BRIDGE_CONTROL=' "$workdir/mutations")" -eq 2
  test "$(< "$workdir/control")" = 0012
  test ! -s "$pci_root/rescan"
  echo "PASS bounded rediscovery: $case_name"
done

# The accepted PCI vendors are configurable, for example for Intel FPGAs.
setup
case_name=vendor-not-configured
echo 0x1172 > "$bridge/0000:c1:00.1/vendor"
reject
setup
echo 0x1172 > "$bridge/0000:c1:00.1/vendor"
FPGA_NIX_PCI_VENDORS="0x10ee 0x1172" run || { cat "$workdir/output"; exit 1; }
test "$(grep -c '^BRIDGE_CONTROL=' "$workdir/mutations")" -eq 2
echo "PASS configured vendor list"

# The upstream port is held runtime-active during the reset and rescan, and its
# power/control is restored afterwards, also on failure.
for case_name in pm-hold pm-restore-on-failure; do
  setup
  echo auto > "$bridge/power/control"
  if [[ "$case_name" == pm-hold ]]; then
    run || { cat "$workdir/output"; exit 1; }
  else
    export TEST_MODE=readiness-failure
    if run; then echo "unexpected success: $case_name"; exit 1; fi
    test "$(< "$workdir/control")" = 0012
  fi
  mapfile -t writes < "$workdir/mutations"
  test "${writes[0]}" = "$pci_root/devices/0000:c0:01.1/power/control"
  test "${writes[1]}" = BRIDGE_CONTROL=0052
  test "${writes[-1]}" = "$pci_root/devices/0000:c0:01.1/power/control"
  test "$(< "$workdir/power-at-reset")" = on
  test "$(< "$bridge/power/control")" = auto
  echo "PASS runtime PM hold: $case_name"
done

# Root-port rescan: remove the port and rescan its parent bus, never the
# endpoint's bus or the global rescan.
for case_name in root-port-flag root-port-env; do
  setup
  echo auto > "$bridge/power/control"
  if [[ "$case_name" == root-port-flag ]]; then
    run --rescan root-port || { cat "$workdir/output"; exit 1; }
  else
    FPGA_NIX_HOT_RESET_RESCAN_METHOD=root-port run || { cat "$workdir/output"; exit 1; }
  fi
  mapfile -t writes < "$workdir/mutations"
  test "${#writes[@]}" -eq 7
  test "${writes[1]}" = BRIDGE_CONTROL=0052
  test "${writes[2]}" = BRIDGE_CONTROL=0012
  test "${writes[3]}" = "$pci_root/devices/0000:c0:01.1/remove"
  test "${writes[4]}" = "$workdir/topology/pci_bus/0000:c0/rescan"
  # The re-added port is held again, then restored to the original policy.
  test "${writes[5]}" = "$pci_root/devices/0000:c0:01.1/power/control"
  test "${writes[6]}" = "$pci_root/devices/0000:c0:01.1/power/control"
  test "$(< "$bridge/power/control")" = auto
  test -e "$pci_root/devices/0000:c0:01.1" && test -e "$pci_root/devices/$FPGA_BDF"
  test "$(< "$workdir/scans")" -eq 0
  test ! -s "$pci_root/rescan"
  echo "PASS root-port rescan: $case_name"
done

# Root-port rescan only when nothing else sits behind the port.
for case_name in root-port-foreign root-port-bound root-port-not-removable; do
  setup
  case "$case_name" in
    root-port-foreign) add_function 0000:c1:01.0 ;;
    root-port-bound) ln -s "$workdir/driver" "$bridge/0000:c1:00.1/driver" ;;
    root-port-not-removable) rm "$bridge/remove" ;;
  esac
  reject --rescan root-port
done
setup
case_name=unknown-method
reject --rescan bus

# A BAR left unassigned by the endpoint rescan is retried with a root-port
# rescan, unless disabled. It fails if the BAR stays unassigned.
for case_name in bar-retry bar-no-retry bar-no-retry-env bar-stuck; do
  setup
  unassigned_bar2
  export TEST_MODE="$case_name"
  case "$case_name" in
    bar-retry) run || { cat "$workdir/output"; exit 1; } ;;
    bar-no-retry) if run --no-root-port-retry; then exit 1; fi ;;
    bar-no-retry-env) if FPGA_NIX_HOT_RESET_ROOT_PORT_RETRY=0 run; then exit 1; fi ;;
    bar-stuck) if run; then exit 1; fi ;;
  esac
  test "$(< "$workdir/scans")" -eq 1
  grep -F 'Unassigned after endpoint rescan: 0000:c1:00.0 BAR 2' "$workdir/output" >/dev/null
  if grep -F 'BAR 0' "$workdir/output"; then exit 1; fi
  case "$case_name" in
    bar-retry)
      test "$(< "$workdir/parent-scans")" -eq 1
      grep -Fx "$pci_root/devices/0000:c0:01.1/remove" "$workdir/mutations" >/dev/null
      # The re-added port came back as auto; the original policy was on.
      test "$(< "$bridge/power/control")" = on ;;
    bar-no-retry*)
      test "$(< "$workdir/parent-scans")" -eq 0
      grep -F 'root-port retry is disabled' "$workdir/output" >/dev/null ;;
    bar-stuck)
      test "$(< "$workdir/parent-scans")" -eq 1
      grep -F 'BARs left unassigned: 0000:c1:00.0 BAR 2' "$workdir/output" >/dev/null ;;
  esac
  test "$(< "$workdir/control")" = 0012
  echo "PASS unassigned BAR: $case_name"
done

# The port does not come back: fail and report that power/control could not
# be restored.
setup
echo auto > "$bridge/power/control"
export TEST_MODE=port-lost
if run --rescan root-port; then echo "unexpected success: port-lost"; exit 1; fi
grep -F 'did not reappear' "$workdir/output" >/dev/null
grep -F 'power/control restoration not verified' "$workdir/output" >/dev/null
test "$(< "$workdir/control")" = 0012
test ! -s "$pci_root/rescan"
echo "PASS root-port lost"
