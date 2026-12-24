#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# abi-ffi-gate.sh — fail (exit 1) if the Zig FFI does not conform to the Idris2
# ABI. The Idris2 ABI is the source of truth. Checks, with no toolchain needed:
#
#   1. the Zig FFI carries no unrendered `{{...}}` template tokens;
#   2. every `%foreign "C:<name>"` symbol declared anywhere in the ABI .idr
#      sources is exported by the Zig FFI (`export fn <name>`);
#   3. the Zig `Result = enum(c_int)` and the Idris `resultToInt` agree on BOTH
#      names and integer values (the `Error`/`err` spelling is treated as one).
#
# Usage: bash scripts/abi-ffi-gate.sh [repo_root]   (defaults to cwd)
# Exit: 0 ok or skipped (no ABI sources), 1 gate failure.

set -euo pipefail

root="${1:-.}"
name="$(basename "$(cd "$root" && pwd)")"
abi_dir="$root/src/interface/abi"
zig_path="$root/src/interface/ffi/src/main.zig"
errs=()

# Idris sources, skipping any `build` directory.
idr_files=()
if [[ -d "$abi_dir" ]]; then
  while IFS= read -r -d '' f; do
    idr_files+=("$f")
  done < <(find "$abi_dir" -name '*.idr' -not -path '*/build/*' -print0 | sort -z)
fi
if [[ "${#idr_files[@]}" -eq 0 ]]; then
  echo "ABI-FFI GATE: SKIP ($name) — no Idris2 ABI .idr files under $abi_dir"
  exit 0
fi
if [[ ! -f "$zig_path" ]]; then
  echo "ABI-FFI GATE: FAIL ($name) — no Zig FFI at $zig_path"
  exit 1
fi

idr="$(cat "${idr_files[@]}")"
zig="$(cat "$zig_path")"

# Canonical result-code name: lowercase, `err` and `error` are one spelling.
canon_rc() {
  local n
  n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  if [[ "$n" = "err" ]] || [[ "$n" = "error" ]]; then n="error"; fi
  printf '%s' "$n"
}

# CamelCase -> snake_case.
camel_to_snake() {
  local s="$1"
  printf '%s' "$s" | sed -E -e 's/([A-Za-z0-9])([A-Z])/\1_\2/g' -e 's/([A-Za-z0-9])([A-Z])/\1_\2/g' | tr '[:upper:]' '[:lower:]'
}

# 1. unrendered template tokens
toks="$(printf '%s\n' "$zig" | grep -oE '\{\{[A-Za-z0-9_]+\}\}' | sort -u | paste -sd, - || true)"
if [[ -n "$toks" ]]; then
  errs+=("Zig FFI has unrendered template tokens: $toks")
fi

# 2. foreign C symbols must be exported
mapfile -t csyms < <(printf '%s\n' "$idr" | grep -oE 'C:[A-Za-z0-9_]+' | sed 's/^C://' | sort -u || true)
mapfile -t exports < <(printf '%s\n' "$zig" | grep -oE 'export fn [A-Za-z0-9_]+' | sed 's/^export fn //' | sort -u || true)
missing=()
for s in "${csyms[@]}"; do
  [[ -n "$s" ]] || continue
  found=0
  for e in "${exports[@]}"; do
    if [[ "$e" = "$s" ]]; then found=1; break; fi
  done
  [[ "$found" -eq 1 ]] || missing+=("$s")
done
if [[ "${#missing[@]}" -gt 0 ]]; then
  errs+=("${#missing[@]} ABI function(s) not exported by the Zig FFI: ${missing[*]}")
fi

# 3. result-code map (names + values) must agree.
# Idris side: `resultToInt Name = N` lines, as sorted "name=value" lines.
idr_rc="$(
  printf '%s\n' "$idr" | tr '\n' ' ' \
    | grep -oE 'resultToInt[[:space:]]+[A-Za-z0-9]+[[:space:]]*=[[:space:]]*[0-9]+' \
    | sed -E 's/^resultToInt[[:space:]]+([A-Za-z0-9]+)[[:space:]]*=[[:space:]]*([0-9]+)$/\1 \2/' \
    | while read -r n v; do
        printf '%s=%s\n' "$(canon_rc "$(camel_to_snake "$n")")" "$v"
      done | sort -u || true
)"

# Zig side: the `enum(c_int) { ... }` block that starts at ok = 0 and has the most variants.
zig_rc=""
best=0
while IFS= read -r block; do
  [[ -n "$block" ]] || continue
  body="$(printf '%s' "$block" | sed -E 's/^enum[[:space:]]*\([[:space:]]*c_int[[:space:]]*\)[[:space:]]*\{//; s/\}$//')"
  variants="$(
    printf '%s\n' "$body" \
      | grep -oE '@?"?[A-Za-z_][A-Za-z0-9_]*"?[[:space:]]*=[[:space:]]*[0-9]+' \
      | sed -E 's/^@?"?([A-Za-z_][A-Za-z0-9_]*)"?[[:space:]]*=[[:space:]]*([0-9]+)$/\1 \2/' \
      | while read -r n v; do
          printf '%s=%s\n' "$(canon_rc "$n")" "$v"
        done | sort -u || true
  )"
  [[ -n "$variants" ]] || continue
  if printf '%s\n' "$variants" | grep -qx 'ok=0'; then
    count="$(printf '%s\n' "$variants" | wc -l)"
    if [[ "$count" -gt "$best" ]]; then
      best="$count"
      zig_rc="$variants"
    fi
  fi
done < <(printf '%s' "$zig" | tr '\n' ' ' | grep -oE 'enum[[:space:]]*\([[:space:]]*c_int[[:space:]]*\)[[:space:]]*\{[^}]*\}' || true)

if [[ -n "$idr_rc" ]] && [[ -z "$zig_rc" ]]; then
  errs+=("no Zig \`enum(c_int)\` Result block (with \`ok = 0\`) found to compare result codes")
elif [[ -n "$idr_rc" ]] && [[ -n "$zig_rc" ]] && [[ "$idr_rc" != "$zig_rc" ]]; then
  errs+=("Result-code map differs (name or value):
      Idris resultToInt: $(printf '%s' "$idr_rc" | paste -sd, -)
      Zig   Result enum: $(printf '%s' "$zig_rc" | paste -sd, -)")
fi

if [[ "${#errs[@]}" -gt 0 ]]; then
  echo "ABI-FFI GATE: FAIL ($name)"
  for e in "${errs[@]}"; do
    echo "  - $e"
  done
  exit 1
fi
rc_count=0
if [[ -n "$idr_rc" ]]; then rc_count="$(printf '%s\n' "$idr_rc" | wc -l)"; fi
echo "ABI-FFI GATE: OK ($name) — ${#csyms[@]} ABI functions exported, $rc_count result codes match"
