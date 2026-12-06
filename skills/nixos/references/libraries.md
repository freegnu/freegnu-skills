# Shared libraries on NixOS

## How a binary finds its interpreter

An ELF executable names its dynamic loader in the `PT_INTERP` program header.
The kernel executes *that* file and passes it the real program. If `PT_INTERP`
is absent the binary is static; if it names a path that does not exist you get
`No such file or directory` even though the binary is right there.

Read it:

```bash
readelf -l ./binary | sed -n 's/.*program interpreter: \(.*\)\]/\1/p'
patchelf --print-interpreter ./binary
```

A generic Linux binary names `/lib64/ld-linux-x86-64.so.2`. On NixOS that path
exists but points at **`stub-ld`**, which exists solely to refuse. This is why
existence checks are not enough:

```bash
$ readlink -f /lib64/ld-linux-x86-64.so.2
/nix/store/xphm1v1snir05ajsk4v1zslzxmmsfy6g-stub-ld-x86_64-unknown-linux-musl
```

Do not assume the loader path. Read it off a binary that definitely works on
this system:

```bash
patchelf --print-interpreter /run/current-system/sw/bin/env
```

That gives the loader matching the *running* system rather than whatever
`nixpkgs` currently resolves to. On a matched channel they are the same store
path, but they are not guaranteed to be.

## Search order for `DT_NEEDED` entries

When resolving `libssl.so.3`, glibc's loader consults, in order:

1. `DT_RPATH` — **only if `DT_RUNPATH` is absent**
2. `LD_LIBRARY_PATH`
3. `DT_RUNPATH`
4. `/etc/ld.so.cache` — **usually absent on NixOS** (there is no
   `/etc/ld.so.conf`, and the cache is not generated)
5. default directories (`/lib`, `/usr/lib`) — largely empty on NixOS

The practical consequence: apart from the loader's own glibc directory, **rpath
and `LD_LIBRARY_PATH` are the only mechanisms that reliably work**. Putting a
library in `/run/current-system/sw/lib` does not place it on anyone's search
path — see "Making libraries resolvable system-wide" below.

The subtlety that bites people: **`RPATH` is searched before `LD_LIBRARY_PATH`,
`RUNPATH` after.** `patchelf --set-rpath` writes `RUNPATH` by default, so a
stale `LD_LIBRARY_PATH` can silently override your carefully baked rpath. Pass
`--force-rpath` if you need the other behaviour.

Verify which one you actually got:

```bash
readelf -d ./binary | grep -E 'RPATH|RUNPATH'
```

Separately, glibc's **own** libraries (`libc.so.6`, `libm.so.6`,
`libpthread.so.0`, `ld-linux-x86-64.so.2`, …) resolve relative to the loader
itself. Point `PT_INTERP` at a glibc and those come along for free — they do
not need to appear in the rpath.

## `rpath` vs `LD_LIBRARY_PATH`

| | `rpath` (baked in) | `LD_LIBRARY_PATH` (environment) |
| --- | --- | --- |
| Scope | that binary | the process **and every child** |
| Persistence | travels with the file | only while exported |
| Visible in `ps`/logs | no | yes |
| Survives a copied file | yes | no |
| Works for downloaded wheels | no (read-only in store) | yes |

Prefer rpath. Reach for `LD_LIBRARY_PATH` when you cannot modify the binary —
notably pip wheels that bundle `.so` files.

`LD_LIBRARY_PATH` leaking into children is a real hazard: exporting it
globally to fix one tool can change which `libstdc++` an unrelated compiler
picks up, producing confusing crashes much later.

## patchelf recipes

```bash
# what does it currently need / point at?
patchelf --print-interpreter ./tool
patchelf --print-needed     ./tool
patchelf --print-rpath      ./tool

# fix it
patchelf --set-interpreter /nix/store/...-glibc/lib/ld-linux-x86-64.so.2 ./tool
patchelf --set-rpath /nix/store/...-openssl/lib:/nix/store/...-zlib/lib ./tool

# relocate a bundle; $ORIGIN is the directory of the binary itself
patchelf --set-rpath '$ORIGIN/lib:$ORIGIN/../lib' ./tool

# remove / trim
patchelf --remove-rpath ./tool
patchelf --shrink-rpath ./tool      # drop entries no NEEDED entry uses
```

Nix store paths are read-only. `--set-interpreter` on a binary inside
`/nix/store` fails; copy it somewhere writable first.
`fix-foreign-binary.sh --copy-to <dir>` does this.

## `nix-ld`: the general solution

`patchelf` patches one binary at a time. If you repeatedly run foreign binaries
— npm packages with native modules, downloaded releases, vendor SDKs — enable
`nix-ld` once instead:

```nix
{
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    stdenv.cc.cc   # libstdc++, libgcc_s
    zlib
    openssl
    curl
  ];
}
```

It installs a real loader over the stub at `/lib64/ld-linux-x86-64.so.2`, which
consults `NIX_LD_LIBRARY_PATH` (and `NIX_LD` for the interpreter to use). Those
libraries then resolve for *every* foreign binary, with no per-binary patching.

Trade-off: it is a system-wide change, so it is right for a workstation and
wrong for a locked-down host. `patchelf` leaves no trace on the system, which
is why the skill's scripts default to it.

## Debugging resolution

`LD_DEBUG` makes the loader narrate its decisions — the fastest way to see
*why* a library resolved the way it did:

```bash
LD_DEBUG=libs ./tool 2>&1 | grep -A2 'libssl'
LD_DEBUG=searchpath ./tool 2>&1 | head -40
```

`ldd` also works, but note it runs the loader and can execute code from the
binary; prefer `readelf -d` + `patchelf --print-needed` for untrusted files.

## Verification checklist after patching

```bash
readelf -l ./tool | grep interpreter      # points at a real glibc
readelf -d ./tool | grep -E 'RPATH|RUNPATH'
binary-deps.sh ./tool                     # exits 0, every NEEDED resolved
env -u LD_LIBRARY_PATH ./tool --version   # runs with a clean environment
```

That last one is the one that matters. If the binary only works with your
`LD_LIBRARY_PATH` exported, the patch is incomplete — and it will break under
systemd, cron, or any other process that does not inherit your shell.

## Making libraries resolvable system-wide

Three ways to fix "library not found", in increasing blast radius:

| Approach | Scope | Rebuild | Replaces the loader |
| --- | --- | --- | --- |
| `patchelf --set-rpath` | one binary | no | no |
| `environment.systemPackages` | `/run/current-system/sw/lib` | yes | no |
| `nix-ld` | every foreign binary | yes | yes |

The middle option is the mildest system-wide fix — it adds files to the system
profile without touching `/lib64/ld-linux-x86-64.so.2`. Its real value is that
`/run/current-system/sw/lib` is a **stable directory to point an rpath at**:
unlike a `/nix/store/...` path it survives rebuilds and is never collected, so a
patched binary keeps working after the next `nixos-rebuild`.

It is *not* a global search path. NixOS generates no `/etc/ld.so.cache`, so a
library in `sw/lib` is found only by binaries whose rpath — or `LD_LIBRARY_PATH`
— actually lists that directory.

The sharp edge is output selection. The system profile is a `buildEnv`, which
links only the outputs in `meta.outputsToInstall`, and that is `["bin" "man"]`
for `openssl`. Adding `openssl` therefore gives you `bin/openssl` and **no**
`libssl.so.3`:

```nix
environment.systemPackages = with pkgs; [
  openssl.out     # libssl.so.3, libcrypto.so.3  (plain `openssl` = bin only)
  gcc.cc.lib      # libstdc++.so.6, libgcc_s.so.1 (`gcc` has no libs at all)
  zlib            # libz.so.1
  openblas        # libopenblas.so.0
];
```

Check which output holds what before rebuilding:

```bash
nix eval --json nixpkgs#openssl.outputs
nix eval --json nixpkgs#openssl.meta.outputsToInstall
nix eval --raw  nixpkgs#openssl.out
nix eval --raw  nixpkgs#openssl.bin
```

And verify unprivileged, by building the profile rather than activating it:

```bash
P=$(nix build --no-link --print-out-paths \
      /etc/nixos#nixosConfigurations.HOST.config.system.path)
ls "$P/lib" | grep -E 'libssl|libcrypto|libstdc\+\+|libz'
```

`buildEnv` fails loudly on collisions, so a clean build is also evidence that the
addition conflicts with nothing already present.

### Do not install glibc

`libc.so.6` and `libm.so.6` resolve from the loader's own directory — that is why
a stock NixOS runs every binary with no `libc.so.6` in `sw/lib` at all. Adding
`glibc.out` is unnecessary, and it is the single most damaging library to get
wrong: it places a second `libc.so.6` **and** a second `ld-linux-x86-64.so.2` into
a shared search target, where a loader/libc mismatch yields silent corruption or
a segfault rather than a clean "not found".

## Pitfalls

- **Mixing glibc versions.** Pairing a loader from one glibc with `libc.so.6`
  from another produces confusing crashes or `version 'GLIBC_2.x' not found`.
  Keep the interpreter and the glibc libs from the same store path.
- **Output selection.** `nix eval --raw nixpkgs#pkg` returns the derivation's
  `outputs[0]`, which for `openssl`, `curl`, `jq`, and `ffmpeg` is `bin` — **not**
  `out`. `nix build --print-out-paths` instead returns everything in
  `meta.outputsToInstall`, which for `glibc` is the `-bin` output that has no
  `lib/ld-linux-x86-64.so.2`. Always name the output explicitly
  (`nixpkgs#glibc.out`).
- **`$ORIGIN` in a store path** resolves to the store directory, which is
  read-only and contains no `lib/` — it only makes sense for relocated bundles.
- **GC.** Both the interpreter and the rpath entries are `/nix/store` paths.
  They are safe while the system or a profile references them, but a path you
  obtained ad hoc via `nix build` can be collected. Root it or rebuild it.
