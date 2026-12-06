---
name: nixos
description: Working on NixOS — running foreign (non-Nix) binaries that fail with stub-ld or missing-library errors, locating which package provides a file or command, selecting derivation outputs (out vs bin vs lib, outputsToInstall), making libraries reachable through /run/current-system/sw/lib, ephemeral nix shell / devshell use, pip wheels and Python on NixOS, reading the running system from /run/current-system, and running privileged commands when there is no TTY. Covers patchelf, nix-ld, LD_LIBRARY_PATH vs rpath, pkexec, and safe scripting that survives garbage collection.
compatibility: Requires Nix. Most guidance is NixOS-specific; the nix CLI sections also apply to any Nix installation.
metadata:
  version: "1.1.0"
---

# NixOS

NixOS has no FHS. There is no `/usr/lib`, no `/bin/bash`, no
`/lib64/ld-linux-x86-64.so.2`. Almost every surprise on NixOS comes from
something assuming those paths exist.

## Ground rules

1. **Introspect, never guess.** Ask the running system what it has instead of
   assuming a `/nix/store` path or that a package is installed. Run
   `scripts/nixos-info.sh` first.
2. **Never hardcode `/nix/store/...` paths in scripts or config.** They are
   content-addressed and specific to one build. They break on upgrade and
   disappear on `nix-collect-garbage`. Resolve them at runtime.
3. **Prefer `rpath` over `LD_LIBRARY_PATH`.** rpath is baked into the binary and
   travels with it; `LD_LIBRARY_PATH` is per-invocation, leaks to child
   processes, and silently changes behaviour. Use rpath for a permanent fix.
4. **Use `nix build --print-out-paths`/`nix eval` for paths, `nix run`/`nix shell`
   for using a tool right now.** Don't install things imperatively with
   `nix-env -i`.
5. **Never ask for, accept, or embed a password.** If a privileged command is
   genuinely required, hand the user one command to run themselves; `pkexec`
   (below) keeps the secret out of the transcript and out of `ps`.
6. **Most verification needs no root.** Building a config, evaluating a package,
   and inspecting a store path are all unprivileged. Only *activating* a
   configuration is not.

## The running system: what lives where

| Path | What it is |
| --- | --- |
| `/run/current-system` | The **active** system closure (symlink into `/nix/store`). |
| `/run/booted-system` | The system that was **actually booted**. |
| `/run/current-system/sw` | The **system profile** — a `buildEnv` merge of `environment.systemPackages`. This is "what is installed". |
| `/run/current-system/sw/bin` | Commands installed system-wide. |
| `/run/current-system/sw/lib` | Merged libraries. |
| `/run/current-system/nixos-version` | e.g. `26.05.20261004.0d9e9b8` (no trailing newline). |
| `/run/current-system/kernel` → `bzImage` | Kernel image. |
| `/run/current-system/kernel-modules` | Live kernel modules. |
| `/run/current-system/specialisation/*` | Specialisations (e.g. different kernel). |
| `/run/current-system/activate` | The activation script. |
| `/etc/static` | Generated `/etc` content; `/etc` entries symlink here. |
| `/nix/var/nix/profiles/system` | System profile; `system-NN-link` are generations. |
| `/etc/nixos/` | Traditional (non-flake) configuration. |
| `/etc/nix/nix.conf` | System nix config (usually a symlink into the store). |

`/run/current-system` and `/run/booted-system` **can differ** — after
`nixos-rebuild switch` without a reboot, `current` is ahead. Check both before
blaming the hardware: a kernel or module change is not live until reboot.

`/run/current-system/sw/lib` is a merged directory containing **both** flat
`.so` symlinks **and** per-package subdirectories. Conversely, a package being
"installed" does not mean its libraries are reachable by name — the merge puts
files at the top level, but a package only contributes what `systemPackages`
included.

## Running a foreign binary

Symptom #1 — the loader is missing:

```
Could not start dynamically linked executable: ./tool
NixOS cannot run dynamically linked executables intended for generic
linux environments out of the box.
```

That is `stub-ld` refusing to guess. Symptom #2 — the loader ran but a library
is missing:

```
./tool: error while loading shared libraries: libssl.so.3: cannot open shared object file
```

Diagnose with `scripts/binary-deps.sh <binary>` — it prints the interpreter,
the `NEEDED` libraries, which are resolvable, and the `RPATH`/`RUNPATH`.

Fix, in order of preference:

**(a) Patch the binary** — no system change, self-contained. Use
`scripts/fix-foreign-binary.sh <binary> [more libs...]`. It reads the
interpreter off a *running system binary* rather than assuming one:

```bash
patchelf --print-interpreter /run/current-system/sw/bin/env
```

then sets the interpreter and rpath:

```bash
patchelf --set-interpreter "$(patchelf --print-interpreter /run/current-system/sw/bin/env)" \
         --set-rpath "<dir>:<dir>" ./tool
```

**(b) `nix-ld`** — the right answer when you run many foreign binaries (npm
packages with native modules, downloaded releases, vendor tools). One loader
serves them all:

```nix
programs.nix-ld.enable = true;
programs.nix-ld.libraries = with pkgs; [ stdenv.cc.cc zlib openssl ];
```

Then rebuild. Newer NixOS exposes `NIX_LD` / `NIX_LD_LIBRARY_PATH`.

**(c) `nix-alien` / `steam-run`** — for one-offs:
`nix run nixpkgs#steam-run -- ./tool`, or `nix-alien ./tool` to auto-patch.

**(d) Populate the system library directory** — when you want a **stable rpath
target**. `/run/current-system/sw/lib` survives rebuilds and is never garbage
collected, unlike a hardcoded `/nix/store/...` path, so a patched binary keeps
working after the next `nixos-rebuild`. See "Populating the system library
directory" below — it is easy to get wrong, because naming the package is not
enough.

Never `curl | bash` an installer to work around this. Wrap it instead.

## Populating the system library directory

Being in `environment.systemPackages` does **not** put a package's libraries in
`/run/current-system/sw/lib`. The system profile is a `buildEnv`, and it links
only the outputs named in `meta.outputsToInstall` — which for several important
packages is not the output holding `lib/`:

| Expression | `lib/` in `sw/lib`? |
| --- | --- |
| `openssl` | **no** — `outputsToInstall` is `["bin" "man"]`; you get `bin/openssl` only |
| `openssl.out` | yes — `libssl.so.3`, `libcrypto.so.3` |
| `gcc` | **no** — the wrapper carries no libraries at all |
| `gcc.cc` | **no** — the compiler; its runtime libraries are a separate output |
| `gcc.cc.lib` | yes — `libstdc++.so.6`, `libgcc_s.so.1` |
| `openblas` | yes — `outputsToInstall = ["out"]` |
| `zlib` | yes — `libz.so.1` |
| `glibc` | **no** — `outputsToInstall = ["bin"]` (but don't add it; see below) |

So name the output explicitly:

```nix
environment.systemPackages = with pkgs; [
  openssl.out     # NOT `openssl` — that is bin-only
  gcc.cc.lib      # NOT `gcc` — the wrapper has no libs
  zlib
  openblas
];
```

Verify **before** rebuilding — this needs no root:

```bash
P=$(nix build --no-link --print-out-paths \
      /etc/nixos#nixosConfigurations.HOST.config.system.path)
ls "$P/lib" | grep -E 'libssl|libcrypto|libstdc\+\+|libz'
```

`buildEnv` fails loudly on collisions, so a clean build also proves the addition
conflicts with nothing already installed.

### Do not install glibc

It is unnecessary: `libc.so.6` and `libm.so.6` resolve from the **loader's own
directory**, which is why a stock NixOS runs every binary with no `libc.so.6` in
`sw/lib` at all. It is also the most damaging library to get wrong — it puts a
second `libc.so.6` *and* a second `ld-linux-x86-64.so.2` into a shared search
target, and a loader/libc mismatch produces silent corruption or a segfault
rather than a clean "not found".

## Python and pip on NixOS

A `venv` built from `python -m venv` works, and `pip install` works inside it.
The recurring failure is binary wheels bundling C++ — `torch`, `numpy`,
`scipy`, `tokenizers` — failing with:

```
ImportError: libstdc++.so.6: cannot open shared object file
```

The fix is to put the compiler runtime on `LD_LIBRARY_PATH` (this is one of the
few places `LD_LIBRARY_PATH` is the right tool, because you cannot re-rpath a
wheel you just downloaded):

```bash
LIBSTDCXX="$(nix eval --raw nixpkgs#gcc.cc.lib)/lib"
export LD_LIBRARY_PATH="$LIBSTDCXX${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

Put this in an `env.sh` that the project sources, and cache the resolved path so
you are not paying a `nix eval` per shell. Use `nixpkgs#stdenv.cc.cc.lib` for
older nixpkgs.

Do **not** use `venv --system-site-packages` to borrow Nix-installed packages;
the two package managers will fight. Either use a venv with `pip`, or a
`nix develop` shell, not both for the same dependency.

## Locating files and packages

```bash
command -v foo                       # only finds it if it is on PATH
nix eval --raw nixpkgs#foo.outPath   # store path of a package
nix build nixpkgs#foo && ls result/bin
nix search nixpkgs 'description text'  # search by description
nix eval nixpkgs#foo.meta            # license, description, maintainers
nix why-depends ./result /nix/store/...   # why is this in the closure?
nix-store -q --references /nix/store/...  # direct deps
```

To find which package provides a *file*, install `nix-index` and use
`nix-locate`:

```bash
nix run nixpkgs#nix-index -- --update   # build the index once
nix-locate --top-level bin/openssl
nix-locate --whole-name libssl.so.3
```

`nix-locate` is usually much faster than `find /nix/store -name ...`, which
walks every path on the machine.

## Ephemeral environments

```bash
nix shell nixpkgs#jq -c jq --version     # run with a package on PATH
nix run nixpkgs#ripgrep -- --version     # build and run
nix develop                              # enter flake devshell
nix-shell -p jq                          # legacy, still fine
nix repl nixpkgs                         # interactive; `pkgs.hello.outPath`
```

`nix shell` puts binaries on `PATH` and relies on rpath for their libraries. It
does **not** put a package's `lib/` on `LD_LIBRARY_PATH`. If a foreign binary
needs those libraries, you must add the directory yourself — that is exactly
the case `fix-foreign-binary.sh` handles.

## Package outputs: `out` is not always what you get

A derivation can have several outputs — `out`, `bin`, `dev`, `lib`, `man`,
`doc` — and **the two obvious commands disagree about which one they give you**:

| Command | Returns |
| --- | --- |
| `nix eval --raw nixpkgs#pkg` | the **first** entry of the derivation's `outputs` |
| `nix build --print-out-paths nixpkgs#pkg` | every output in `meta.outputsToInstall` |

`outputsToInstall` is also what `environment.systemPackages` links, so it is the
one that decides whether a library reaches a profile. Neither is necessarily the
output named `out`:

```
$ nix eval --json nixpkgs#openssl.outputs
["bin","dev","out","man","doc","debug"]
$ nix eval --json nixpkgs#openssl.meta.outputsToInstall
["bin","man"]

$ nix eval --raw nixpkgs#openssl         # outputs[0] -> bin, NOT out
/nix/store/...-openssl-3.6.4-bin
$ nix build --print-out-paths nixpkgs#openssl
/nix/store/...-openssl-3.6.4-bin
/nix/store/...-openssl-3.6.4-man
$ nix eval --raw nixpkgs#openssl.out     # ask for out explicitly
/nix/store/...-openssl-3.6.4
```

Contrast `glibc`, whose `outputs` happens to start with `out`:

```
$ nix eval --raw nixpkgs#glibc           # outputs[0] -> out
/nix/store/...-glibc-2.42-84
$ nix build --print-out-paths nixpkgs#glibc    # outputsToInstall -> bin
/nix/store/...-glibc-2.42-84-bin
```

**Always name the output you want.** `nix eval --raw nixpkgs#pkg.out` is not a
stylistic preference — it is the only form that reliably yields the output called
`out`. `openssl`, `curl`, `jq`, and `ffmpeg` all return `bin` without it. When a
resolved path is missing the file you expect, check which output you got before
concluding the package is wrong.

Inspect before guessing:

```bash
nix eval --json nixpkgs#pkg.outputs
nix eval --json nixpkgs#pkg.meta.outputsToInstall
nix eval --raw  nixpkgs#pkg.out
nix eval --raw  nixpkgs#pkg.bin
nix build --no-link --print-out-paths nixpkgs#pkg.out
```

This is the usual reason a library never appears in `/run/current-system/sw/lib`.

## Privileged commands without a terminal

Agents, CI, and tool harnesses usually have no TTY, and `sudo` then cannot prompt
at all:

```
sudo: a terminal is required to read the password; either use the -S option to
read from standard input or configure an askpass helper
```

Do not work around this by piping a password in. A password on a command line is
readable in `ps` by every user on the machine, and one pasted into a chat or a log
is compromised permanently.

If a polkit authentication agent is running — any desktop session has one —
`pkexec` raises a **graphical** password dialog, so the secret never passes
through you:

```bash
pgrep -f 'polkit.*authentication-agent'      # non-empty => a GUI agent exists
pkexec /run/current-system/sw/bin/bash /path/to/script.sh
```

`pkexec` **rewrites the environment**. `$HOME` becomes `/root`, and `PATH` is
reset to an FHS default (`/usr/sbin:/usr/bin:/sbin:/bin`) that on NixOS points at
almost nothing — so a script calling `dirname`, `grep`, or `patch` can die with
`command not found`, and one reading `"$HOME/foo"` silently looks in `/root`.
Set `PATH` first, and resolve files relative to the script:

```bash
export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH
SELF_DIR=${0%/*}; [ "$SELF_DIR" = "$0" ] && SELF_DIR=.
SELF_DIR=$(cd -- "$SELF_DIR" && pwd)
```

`${0%/*}` is used instead of `dirname` deliberately — it is a shell builtin and
works before `PATH` has been repaired.

Finally, `sudo`'s default `timestamp_type=tty` means a credential cached in one
terminal is **not** usable from another, TTY-less session, so "run `sudo -v`
first" does not transfer. Most work needs no root anyway: `nix build`,
`nix eval`, and building `config.system.path` are all unprivileged.

## Anti-patterns

- Hardcoding `/nix/store/...` in a script, service, or config.
- `nix-env -i` / `nix-env -u` — imperative, invisible to your config, drifts
  from the declarative state.
- Assuming `/bin/bash`, `/usr/bin/env`, `/usr/lib`, `/lib64/...` exist.
- `LD_LIBRARY_PATH` when `patchelf --set-rpath` would do.
- Relying on a path surviving GC — if you must, `nix-store --add-root` or
  reference it from a profile. Test with `nix store gc --dry-run`.
- Editing files under `/run/current-system` — read-only, and reset on switch.
- Assuming `nix eval --raw nixpkgs#pkg` gives the `out` output. It gives
  `outputs[0]`, which for `openssl`, `curl`, `jq`, and `ffmpeg` is `bin`.
- Adding `glibc` to `environment.systemPackages` — unnecessary, and a second
  `libc.so.6` in a shared directory is the most damaging library to get wrong.
- Relying on `$HOME` or `PATH` inside a script run via `pkexec` — both are
  rewritten.

## Reference

- [errors.md](references/errors.md) — error text → cause → fix.
- [libraries.md](references/libraries.md) — loader, rpath, `LD_LIBRARY_PATH`,
  `nix-ld`, and how resolution actually works.
- `scripts/nixos-info.sh` — what is the running system.
- `scripts/binary-deps.sh` — why will this binary not run.
- `scripts/fix-foreign-binary.sh` — patch a foreign binary to run.
