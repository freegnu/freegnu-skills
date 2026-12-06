#!/usr/bin/env bash
# binary-deps.sh — diagnose why a foreign (non-Nix) binary will not run on NixOS.
#
# Reports the ELF interpreter, the NEEDED shared libraries, which search paths
# are baked in (RPATH/RUNPATH), and which libraries cannot be resolved.
#
# Usage: binary-deps.sh <binary> [binary...]
set -euo pipefail

SYSTEM_LIB="/run/current-system/sw/lib"

die() { printf '\033[1;31m[deps] error:\033[0m %s\n' "$*" >&2; exit 1; }

# Prefer readelf (binutils); fall back to patchelf via nix.
HAVE_READELF=0
command -v readelf >/dev/null 2>&1 && HAVE_READELF=1

with_toolchain() {
  if [ "$HAVE_READELF" = 1 ]; then "$@"; return; fi
  nix shell nixpkgs#patchelf nixpkgs#binutils -c "$@"
}

elf_interp() {
  if [ "$HAVE_READELF" = 1 ]; then
    readelf -l "$1" 2>/dev/null | sed -n 's/.*program interpreter: \(.*\)\]/\1/p' | head -1
  else
    with_toolchain patchelf --print-interpreter "$1" 2>/dev/null
  fi
}
elf_needed() {
  if [ "$HAVE_READELF" = 1 ]; then
    readelf -d "$1" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'
  else
    with_toolchain patchelf --print-needed "$1" 2>/dev/null
  fi
}
elf_rpath() {
  if [ "$HAVE_READELF" = 1 ]; then
    readelf -d "$1" 2>/dev/null | sed -n 's/.*(\(RPATH\|RUNPATH\)).*\[\(.*\)\]/\2/p' | tr ':' '\n'
  else
    with_toolchain patchelf --print-rpath "$1" 2>/dev/null | tr ':' '\n'
  fi
}
is_elf() {
  [ -f "$1" ] && [ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]
}

# `file` is not always installed on NixOS; fall back to readelf.
elf_arch() {
  if command -v file >/dev/null 2>&1; then
    file -b "$1" 2>/dev/null | cut -c1-80
    return
  fi
  if [ "$HAVE_READELF" = 1 ]; then
    local mach cls
    mach="$(readelf -h "$1" 2>/dev/null | sed -n 's/.*Machine: *//p')"
    cls="$(readelf -h "$1" 2>/dev/null | sed -n 's/.*Class: *//p')"
    if [ -n "$mach" ]; then printf '%s%s\n' "$mach" "${cls:+, $cls}"; else echo unknown; fi
  else
    echo unknown
  fi
}

# glibc's own libraries are found relative to the loader, so they are
# satisfied by whatever directory the interpreter lives in. Without this,
# every foreign binary looks like it is missing libc/libm/ld-linux.
GLIBC_SONAMES='^(libc|libm|libdl|libpthread|librt|libresolv|libutil|libanl|libnsl|libcrypt|libBrokenLocale|libthread_db|ld-linux[^/]*)\.so'
is_glibc_soname() { printf '%s' "$1" | grep -qE "$GLIBC_SONAMES"; }

# On NixOS /lib64/ld-linux-x86-64.so.2 EXISTS but is a symlink to `stub-ld`, a
# tiny musl binary whose only job is to print "NixOS cannot run dynamically
# linked executables...". A plain `[ -e ]` test therefore reports a foreign
# binary as fine when it is guaranteed to fail.
is_stub_loader() {
  local real
  real="$(readlink -f "$1" 2>/dev/null || echo "$1")"
  case "$real" in *stub-ld*) return 0 ;; esac
  if command -v strings >/dev/null 2>&1; then
    strings "$real" 2>/dev/null | grep -q 'NixOS cannot run dynamically linked executables' && return 0
  fi
  return 1
}

[ "$#" -ge 1 ] || die "usage: binary-deps.sh <binary> [binary...]"

status=0
for bin in "$@"; do
  printf '\n\033[1m== %s ==\033[0m\n' "$bin"
  if [ ! -e "$bin" ]; then
    printf '  \033[31mdoes not exist\033[0m\n'; status=1; continue
  fi
  if ! is_elf "$bin"; then
    printf '  not an ELF binary (script? directory?) — interpreter lookup skipped\n'
    head -1 "$bin" 2>/dev/null | sed 's/^/  shebang: /' || true
    continue
  fi
  printf '  resolved:    %s\n' "$(readlink -f "$bin")"
  printf '  arch:        %s\n' "$(elf_arch "$bin")"

  writable="yes"; [ -w "$bin" ] || writable="no (read-only; patch a copy)"
  printf '  writable:    %s\n' "$writable"

  interp="$(elf_interp "$bin")"
  interp_dir=""
  if [ -z "$interp" ]; then
    printf '  interpreter: (none — this is a static or shared object)\n'
  elif is_stub_loader "$interp"; then
    printf '  interpreter: \033[31m%s\033[0m\n' "$interp"
    printf '               \033[31m<-- NixOS STUB LOADER: exists, but always refuses.\033[0m\n'
    printf '               This binary cannot run as-is. Fix with fix-foreign-binary.sh\n'
    status=1
  elif [ -e "$interp" ]; then
    printf '  interpreter: \033[32m%s\033[0m\n' "$interp"
    interp_dir="$(dirname "$interp")"
  else
    printf '  interpreter: \033[31m%s  <-- MISSING\033[0m\n' "$interp"
    printf '               Fix with fix-foreign-binary.sh\n'
    status=1
  fi

  mapfile -t rpaths < <(elf_rpath "$bin")
  if [ "${#rpaths[@]}" -gt 0 ] && [ -n "${rpaths[0]}" ]; then
    printf '  rpath:       %s\n' "$(printf '%s ' "${rpaths[@]}")"
  else
    printf '  rpath:       (none)\n'
  fi

  mapfile -t needed < <(elf_needed "$bin")
  if [ "${#needed[@]}" -eq 0 ]; then
    printf '  needed:      (none)\n'; continue
  fi

  printf '  needed (%d):\n' "${#needed[@]}"
  missing=()
  for so in "${needed[@]}"; do
    found=""
    # 0. glibc's own libs come from the loader's directory
    if [ -n "$interp_dir" ] && is_glibc_soname "$so"; then
      [ -e "$interp_dir/$so" ] && found="$interp_dir (glibc)"
    fi
    # 1. baked-in rpath
    if [ -z "$found" ]; then
      for d in "${rpaths[@]:-}"; do
        [ -n "$d" ] && [ "$d" != "\$ORIGIN" ] && [ -e "$d/$so" ] && { found="$d"; break; }
      done
    fi
    # 2. system profile
    [ -z "$found" ] && [ -e "$SYSTEM_LIB/$so" ] && found="$SYSTEM_LIB"
    # 3. LD_LIBRARY_PATH
    if [ -z "$found" ]; then
      IFS=':' read -ra _ldp <<< "${LD_LIBRARY_PATH:-}"
      for d in "${_ldp[@]:-}"; do
        [ -n "$d" ] && [ -e "$d/$so" ] && { found="$d"; break; }
      done
    fi
    if [ -n "$found" ]; then
      printf '    \033[32m✓\033[0m %-26s %s\n' "$so" "$found"
    else
      printf '    \033[31m✗\033[0m %-26s \033[31mnot found\033[0m\n' "$so"
      missing+=("$so")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    status=1
    printf '\n  To find providers:\n'
    printf '    nix-locate --whole-name %s\n' "${missing[@]}"
    printf '  Or patch with generated rpath:\n'
    printf '    fix-foreign-binary.sh --auto %s\n' "$bin"
  fi
done

exit "$status"
