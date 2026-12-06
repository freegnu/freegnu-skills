#!/usr/bin/env bash
# nixos-info.sh — report what the running NixOS system actually is.
#
# Read-only. Safe to run anywhere. Use this before guessing about paths or
# assuming a package is installed.
set -euo pipefail

hr() { printf '\n\033[1m%s\033[0m\n' "$*"; }

hr "system"
printf 'nixos-version:   %s\n' "$(cat /run/current-system/nixos-version 2>/dev/null || echo unknown)"
printf 'current-system:  %s\n' "$(readlink -f /run/current-system 2>/dev/null || echo n/a)"
printf 'booted-system:   %s\n' "$(readlink -f /run/booted-system 2>/dev/null || echo n/a)"

if [ -e /run/current-system ] && [ -e /run/booted-system ]; then
  cur="$(readlink -f /run/current-system)"
  boot="$(readlink -f /run/booted-system)"
  if [ "$cur" != "$boot" ]; then
    printf '\033[1;33m  NOTE\033[0m current != booted: you switched without rebooting.\n'
    printf '       Kernel/module/firmware changes are NOT live until reboot.\n'
  fi
fi

hr "kernel"
printf 'kernel:          %s\n' "$(readlink -f /run/current-system/kernel 2>/dev/null || echo n/a)"
printf 'running:         %s\n' "$(uname -r)"
printf 'modules:         %s\n' "$(readlink -f /run/current-system/kernel-modules 2>/dev/null || echo n/a)"
printf 'params:          %s\n' "$(cat /run/current-system/kernel-params 2>/dev/null | tr '\n' ' ' || echo n/a)"

hr "system profile (/run/current-system/sw)"
printf 'path:            %s\n' "$(readlink -f /run/current-system/sw 2>/dev/null || echo n/a)"
for d in bin sbin lib libexec share etc; do
  if [ -d "/run/current-system/sw/$d" ]; then
    printf '  %-8s %s entries\n' "$d/" "$(ls -A "/run/current-system/sw/$d" 2>/dev/null | wc -l)"
  fi
done
printf 'path entries:    %s\n' "$(printf '%s' "$PATH" | tr ':' '\n' | grep -c . )"
printf 'on PATH from sw: %s\n' "$(printf '%s' "$PATH" | tr ':' '\n' | grep -c '^/run/current-system/sw' || true)"

hr "nix"
printf 'nix:             %s\n' "$(command -v nix 2>/dev/null || echo 'not in PATH')"
printf 'nix version:     %s\n' "$(nix --version 2>/dev/null || echo n/a)"
printf 'store dir:       %s\n' "$(nix eval --raw builtins.storeDir 2>/dev/null || echo /nix/store)"
printf 'config files:    %s\n' "$(nix config show 2>/dev/null | grep -c . ) settings"
for f in /etc/nix/nix.conf /etc/nixos/configuration.nix /etc/nixos/flake.nix "$HOME/.config/nix/nix.conf"; do
  [ -e "$f" ] && printf '  %-36s present\n' "$f"
done
if [ -e /etc/nixos/flake.nix ]; then
  printf 'flake:           /etc/nixos/flake.nix\n'
fi
printf 'generations:     %s\n' "$(ls -d /nix/var/nix/profiles/system-*-link 2>/dev/null | wc -l)"

hr "relevant tools"
for c in nix nix-shell nixos-rebuild patchelf readelf ldd nix-locate nix-index nix-ld; do
  if command -v "$c" >/dev/null 2>&1; then
    printf '  %-16s \033[32m%s\033[0m\n' "$c" "$(command -v "$c")"
  else
    printf '  %-16s \033[33mabsent\033[0m\n' "$c"
  fi
done
if [ -e /run/current-system/sw/share/nix-ld ]; then
  printf '  nix-ld config    %s\n' "$(ls /run/current-system/sw/share/nix-ld 2>/dev/null | head -3 | tr '\n' ' ')"
fi

hr "foreign-binary readiness"
if [ -e /run/current-system/sw/bin/env ]; then
  if command -v patchelf >/dev/null 2>&1; then
    printf 'loader:          %s\n' "$(patchelf --print-interpreter /run/current-system/sw/bin/env 2>/dev/null)"
  elif command -v readelf >/dev/null 2>&1; then
    printf 'loader:          %s\n' "$(readelf -l /run/current-system/sw/bin/env 2>/dev/null | sed -n 's/.*program interpreter: \(.*\)\]/\1/p' | head -1)"
  fi
fi
printf 'nix-ld enabled:  %s\n' "$([ -n "${NIX_LD:-}" ] && echo "yes ($NIX_LD)" || echo 'unknown (check programs.nix-ld.enable)')"
