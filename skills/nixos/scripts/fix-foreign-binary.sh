#!/usr/bin/env bash
# fix-foreign-binary.sh — patch a foreign (non-Nix) ELF so it runs on NixOS.
#
# Sets the ELF interpreter to the running system's dynamic loader and bakes the
# required library directories into RPATH, so the binary is self-contained and
# does not depend on LD_LIBRARY_PATH being exported at call time.
#
# Usage:
#   fix-foreign-binary.sh --auto ./tool
#   fix-foreign-binary.sh --system --lib openssl --lib zlib ./tool
#   fix-foreign-binary.sh --auto --copy-to /tmp/bin ./tool
#
# Options:
#   --auto             resolve missing NEEDED sonames from a built-in map
#   --lib <attr>       add nixpkgs#<attr>'s lib/ to the rpath (repeatable)
#   --lib-dir <dir>    add an explicit directory to the rpath (repeatable)
#   --system           also add /run/current-system/sw/lib
#   --copy-to <dir>    copy the binary there first (use for read-only binaries)
#   --dry-run          report what would change; write nothing
#   --print            print the resulting rpath and exit
set -euo pipefail

SYSTEM_LIB="/run/current-system/sw/lib"
SYSTEM_ENV="/run/current-system/sw/bin/env"

log()  { printf '\033[1;34m[fix]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[fix] warn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fix] error:\033[0m %s\n' "$*" >&2; exit 1; }

# --- soname -> nixpkgs attribute -------------------------------------------
# Every entry is validated at runtime: if the resolved dir does not actually
# contain the soname, the script says so instead of writing a broken rpath.
auto_attr() {
  case "$1" in
    libssl.so.*|libcrypto.so.*)      echo openssl ;;
    libz.so.*)                       echo zlib ;;
    libstdc++.so.*|libgcc_s.so.*)    echo gcc.cc.lib ;;
    libgomp.so.*)                    echo gcc.cc.lib ;;
    libgfortran.so.*)                echo gfortran.cc.lib ;;
    libopenblas.so.*|liblapack.so.*) echo openblas ;;
    libcurl.so.*)                    echo curl ;;
    libsqlite3.so.*)                 echo sqlite ;;
    libffi.so.*)                     echo libffi ;;
    libbz2.so.*)                     echo bzip2 ;;
    liblzma.so.*)                    echo xz ;;
    libncursesw.so.*|libncurses.so.*|libtinfo.so.*) echo ncurses ;;
    libreadline.so.*)                echo readline ;;
    libxml2.so.*)                    echo libxml2 ;;
    libarchive.so.*)                 echo libarchive ;;
    libpq.so.*)                      echo postgresql.lib ;;
    libudev.so.*)                    echo systemd ;;
    libdbus-1.so.*)                  echo dbus ;;
    libasound.so.*)                  echo alsa-lib ;;
    libGL.so.*|libEGL.so.*)          echo libglvnd ;;
    libX11.so.*)                     echo xorg.libX11 ;;
    *) return 1 ;;
  esac
}

# --- tool resolution --------------------------------------------------------
PATCHELF=""
if command -v patchelf >/dev/null 2>&1; then
  PATCHELF="$(command -v patchelf)"
else
  command -v nix >/dev/null 2>&1 || die "neither patchelf nor nix available"
  back="$(nix build --no-link --print-out-paths nixpkgs#patchelf 2>/dev/null | tail -1)"
  [ -n "$back" ] && [ -x "$back/bin/patchelf" ] || die "could not obtain patchelf"
  PATCHELF="$back/bin/patchelf"
fi

p_interp()  { "$PATCHELF" --print-interpreter "$1" 2>/dev/null || true; }
p_needed()  { "$PATCHELF" --print-needed "$1" 2>/dev/null || true; }
p_rpath()   { "$PATCHELF" --print-rpath "$1" 2>/dev/null || true; }

# Resolve a nixpkgs attribute to a directory containing `lib/`.
#
# Many packages' DEFAULT output is not the one holding libraries — glibc and
# openssl both default to their `-bin` output. Rather than hardcoding which
# packages are affected, try the default, then `.out`, then `.lib`.
resolve_libdir() {
  local attr="$1" cand dir
  for cand in "$attr" "$attr.out" "$attr.lib"; do
    dir="$(nix eval --raw "nixpkgs#$cand" 2>/dev/null | tail -1)" || continue
    [ -n "$dir" ] && [ -d "$dir/lib" ] && { printf '%s\n' "$dir/lib"; return 0; }
  done
  dir="$(nix eval --raw "nixpkgs#$attr" 2>/dev/null | tail -1)" || return 1
  [ -n "$dir" ] && [ -d "$dir" ] && { printf '%s\n' "$dir"; return 0; }
  return 1
}

# Same, but only accept a directory that actually contains the soname.
resolve_soname() {
  local attr="$1" so="$2" cand dir
  for cand in "$attr" "$attr.out" "$attr.lib"; do
    dir="$(nix eval --raw "nixpkgs#$cand" 2>/dev/null | tail -1)" || continue
    [ -n "$dir" ] || continue
    [ -e "$dir/lib/$so" ] && { printf '%s\n' "$dir/lib"; return 0; }
    [ -e "$dir/$so" ]     && { printf '%s\n' "$dir";     return 0; }
  done
  return 1
}

is_elf() { [ -f "$1" ] && [ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }

# --- args -------------------------------------------------------------------
declare -a LIB_ATTRS=() LIB_DIRS=() TARGETS=()
AUTO=0 USE_SYSTEM=0 DRY=0 PRINT_ONLY=0 COPY_TO=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --auto)     AUTO=1 ;;
    --system)   USE_SYSTEM=1 ;;
    --dry-run)  DRY=1 ;;
    --print)    PRINT_ONLY=1 ;;
    --lib)      [ "$#" -ge 2 ] || die "--lib needs an argument"; LIB_ATTRS+=("$2"); shift ;;
    --lib-dir)  [ "$#" -ge 2 ] || die "--lib-dir needs an argument"; LIB_DIRS+=("$2"); shift ;;
    --copy-to)  [ "$#" -ge 2 ] || die "--copy-to needs an argument"; COPY_TO="$2"; shift ;;
    -h|--help)  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)         die "unknown option: $1" ;;
    *)          TARGETS+=("$1") ;;
  esac
  shift
done
[ "${#TARGETS[@]}" -gt 0 ] || die "usage: fix-foreign-binary.sh [options] <binary> [binary...]"

# --- loader -----------------------------------------------------------------
INTERP=""
if [ -e "$SYSTEM_ENV" ]; then
  INTERP="$(p_interp "$SYSTEM_ENV")"
fi
if [ -z "$INTERP" ] || [ ! -e "$INTERP" ]; then
  warn "could not read the running system's loader; falling back to nixpkgs glibc"
  g="$(nix eval --raw nixpkgs#glibc.out 2>/dev/null | tail -1)"
  INTERP="$g/lib/ld-linux-x86-64.so.2"
fi
[ -e "$INTERP" ] || die "no usable dynamic loader found at '$INTERP'"
INTERP_DIR="$(dirname "$INTERP")"
log "loader: $INTERP"

# glibc's own libraries resolve relative to the loader, so they are satisfied
# by the interpreter's directory. Without this, every patch would report
# libc/libm/ld-linux as unresolved.
GLIBC_SONAMES='^(libc|libm|libdl|libpthread|librt|libresolv|libutil|libanl|libnsl|libcrypt|libBrokenLocale|libthread_db|ld-linux[^/]*)\.so'
is_glibc_soname() { printf '%s' "$1" | grep -qE "$GLIBC_SONAMES"; }

# --- resolve explicit libs --------------------------------------------------
declare -a RPATH_DIRS=()
for d in "${LIB_DIRS[@]:-}"; do [ -n "$d" ] && RPATH_DIRS+=("$d"); done
[ "$USE_SYSTEM" = 1 ] && [ -d "$SYSTEM_LIB" ] && RPATH_DIRS+=("$SYSTEM_LIB")

for attr in "${LIB_ATTRS[@]:-}"; do
  [ -z "$attr" ] && continue
  if ! libdir="$(resolve_libdir "$attr")"; then
    die "nixpkgs#$attr did not resolve to a directory with lib/ (tried $attr, $attr.out, $attr.lib)"
  fi
  RPATH_DIRS+=("$libdir")
  log "--lib $attr -> $libdir"
done

status=0
for bin in "${TARGETS[@]}"; do
  printf '\n\033[1m== %s ==\033[0m\n' "$bin" >&2
  [ -e "$bin" ] || { warn "does not exist"; status=1; continue; }
  is_elf "$bin" || { warn "not an ELF binary — skipping"; continue; }

  target="$bin"
  if [ ! -w "$target" ] || [ -n "$COPY_TO" ]; then
    [ -n "$COPY_TO" ] || COPY_TO="$(dirname "$(readlink -f "$bin")")"
    mkdir -p "$COPY_TO"
    target="$COPY_TO/$(basename "$bin")"
    log "copying (source not writable) -> $target"
    [ "$DRY" = 1 ] || { cp -f "$(readlink -f "$bin")" "$target"; chmod u+w "$target"; }
  fi

  # Preserve any existing rpath directories.
  IFS=':' read -ra existing <<< "$(p_rpath "$bin")"
  declare -a dirs=()
  for d in "${existing[@]:-}"; do
    [ -n "$d" ] && [ "$d" != "\$ORIGIN" ] && dirs+=("$d")
  done
  for d in "${RPATH_DIRS[@]:-}"; do [ -n "$d" ] && dirs+=("$d"); done

  in_dirs() {  # $1 = soname
    for d in "${dirs[@]:-}"; do [ -n "$d" ] && [ -e "$d/$1" ] && return 0; done
    return 1
  }

  # --auto: resolve whatever is still unsatisfied.
  mapfile -t needed < <(p_needed "$bin")
  if [ "$AUTO" = 1 ] && [ "${#needed[@]}" -gt 0 ]; then
    declare -a unresolved=()
    for so in "${needed[@]}"; do
      in_dirs "$so" && continue
      [ -e "$SYSTEM_LIB/$so" ] && continue
      is_glibc_soname "$so" && [ -e "$INTERP_DIR/$so" ] && continue
      unresolved+=("$so")
    done
    if [ "${#unresolved[@]}" -gt 0 ]; then
      for so in "${unresolved[@]}"; do
        attr="$(auto_attr "$so")" || { warn "no mapping for $so"; continue; }
        if ! libdir="$(resolve_soname "$attr" "$so")"; then
          warn "--auto: no output of nixpkgs#$attr provides $so (tried $attr, $attr.out, $attr.lib)"
          continue
        fi
        log "--auto $so -> $libdir (nixpkgs#$attr)"
        dirs+=("$libdir")
      done
    fi
  fi

  # Final rpath, deduped, order preserved.
  declare -a final=() seen_dirs=()
  for d in "${dirs[@]:-}"; do
    [ -z "$d" ] && continue
    case " ${seen_dirs[*]-} " in *" $d "*) continue ;; esac
    seen_dirs+=("$d"); final+=("$d")
  done
  rpath="$(IFS=:; echo "${final[*]}")"

  # Verify every NEEDED resolves against the final rpath, the system profile,
  # or the loader's own glibc directory.
  declare -a still=()
  for so in "${needed[@]:-}"; do
    [ -z "$so" ] && continue
    hit=""
    for d in "${final[@]:-}"; do [ -e "$d/$so" ] && { hit="$d"; break; }; done
    [ -z "$hit" ] && [ -e "$SYSTEM_LIB/$so" ] && hit="$SYSTEM_LIB"
    if [ -z "$hit" ] && is_glibc_soname "$so" && [ -e "$INTERP_DIR/$so" ]; then
      hit="$INTERP_DIR (glibc)"
    fi
    if [ -z "$hit" ]; then still+=("$so"); else printf '  \033[32m✓\033[0m %-24s %s\n' "$so" "$hit" >&2; fi
  done
  for so in "${still[@]:-}"; do
    [ -n "$so" ] && printf '  \033[31m✗\033[0m %-24s \033[31mUNRESOLVED\033[0m\n' "$so" >&2
  done
  [ "${#still[@]}" -gt 0 ] && status=1

  printf '  interpreter -> %s\n' "$INTERP" >&2
  printf '  rpath       -> %s\n' "$rpath" >&2

  if [ "$PRINT_ONLY" = 1 ]; then
    printf '%s\n' "$rpath"
    continue
  fi
  if [ "$DRY" = 1 ]; then
    log "dry-run: not writing $target"
    continue
  fi

  "$PATCHELF" --set-interpreter "$INTERP" "$target"
  [ -n "$rpath" ] && "$PATCHELF" --set-rpath "$rpath" "$target"
  log "patched $target"
done

exit "$status"
