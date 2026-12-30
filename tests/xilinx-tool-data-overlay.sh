#!/usr/bin/env bash
# Declared tool-data overlay behaviour of the Xilinx wrappers.
# Usage: xilinx-tool-data-overlay.sh <fake-xilinx-shell> <with-overlay-lib> \
#          <without-overlay-lib> <missing-data-lib> <overlay-root>
set -euo pipefail

fake_shell=$1
with_overlay=$2
without_overlay=$3
missing_data=$4
root=$5

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Source a wrapper library and run one command for a release, with ambient
# overlay variables set that the version prelude must clear or replace.
probe() (
  # shellcheck disable=SC1090 # The wrapper library path is passed by the check.
  source "$1"
  export FPGA_NIX_XILINX_SHELL="$fake_shell"
  export XILINX_PATH=/ambient/untrusted MYVIVADO=/ambient/legacy RDI_PATCHROOT=/ambient/patch
  # shellcheck disable=SC2016 # Expanded inside the selected shell.
  fpga_nix_xilinx_exec "$2" \
    'printf "%s|%s|%s" "${XILINX_PATH:-}" "${MYVIVADO:-}" "${RDI_PATCHROOT:-}"'
)

# The declared root is exported, and a settings file that sets XILINX_PATH
# cannot supersede it. Ambient values are not inherited.
test "$(probe "$with_overlay" 2025.1)" = "$root||"
echo "PASS declared overlay reapplied after settings"

# Without a declaration, ambient overlay variables stay cleared.
test "$(probe "$without_overlay" 2025.1)" = '||'
echo "PASS no declaration clears ambient overlay variables"

# A release other than the declared one is refused before the shell runs.
if probe "$with_overlay" 2023.2 >"$work/wrong.out" 2>"$work/wrong.err"; then
  echo 'wrong release accepted' >&2
  exit 1
fi
test ! -s "$work/wrong.out"
grep -qF 'requires Xilinx 2025.1; selected 2023.2' "$work/wrong.err"
echo "PASS wrong release rejected"

# A root without a data directory is refused before the shell runs.
if probe "$missing_data" 2025.1 >"$work/missing.out" 2>"$work/missing.err"; then
  echo 'missing data directory accepted' >&2
  exit 1
fi
test ! -s "$work/missing.out"
grep -qF 'must contain a data directory' "$work/missing.err"
echo "PASS missing data directory rejected"

echo 'tool data overlay behavior passed'
