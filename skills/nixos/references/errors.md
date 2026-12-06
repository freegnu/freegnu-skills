# Errors → cause → fix

Literal error text you are likely to see, and what actually causes it.

---

## `Could not start dynamically linked executable`

```
Could not start dynamically linked executable: ./tool
NixOS cannot run dynamically linked executables intended for generic
linux environments out of the box. For more information, see:
https://nix.dev/permalink/stub-ld
```

**Cause.** NixOS does not ship an FHS loader. `/lib64/ld-linux-x86-64.so.2`
*does exist* but is a symlink to `stub-ld`, a ~35 KB musl binary whose only job
is to print this message. The kernel happily executes the stub, and the stub
refuses.

This is important when writing scripts: `[ -e /lib64/ld-linux-x86-64.so.2 ]`
is **true** on NixOS, so an existence check cannot distinguish a working loader
from the stub. Check `readlink -f` for `stub-ld`, or look for the message
string.

**Fix.** `fix-foreign-binary.sh --auto ./tool`, or enable `nix-ld` (see
[libraries.md](libraries.md)).

---

## `error while loading shared libraries`

```
./tool: error while loading shared libraries: libssl.so.3: cannot open shared object file: No such file or directory
```

**Cause.** The loader ran, but a `DT_NEEDED` entry could not be resolved. The
library may exist on the machine and still be unreachable — being in the store
is not the same as being on the search path.

**Diagnose.** `binary-deps.sh ./tool` lists every `NEEDED` entry and where (or
whether) it resolves.

**Fix.** Add the provider to the rpath:

```bash
fix-foreign-binary.sh --auto ./tool
# or explicitly:
fix-foreign-binary.sh --lib openssl --lib zlib ./tool
```

Beware: `libc.so.6`, `libm.so.6` and `ld-linux-x86-64.so.2` are supplied by the
loader's own glibc directory and are **not** missing. A tool that reports them
as unresolved is wrong — it is ignoring the interpreter's directory.

---

## `ImportError: libstdc++.so.6: cannot open shared object file`

```
ImportError: libstdc++.so.6: cannot open shared object file: No such file or directory
```

**Cause.** A binary Python wheel (`torch`, `scipy`, `numpy`, `tokenizers`, …)
bundles C++ code that needs the compiler runtime, which is not on the default
search path.

**Fix.** You cannot re-rpath a wheel you just downloaded, so this is one of the
legitimate uses of `LD_LIBRARY_PATH`:

```bash
export LD_LIBRARY_PATH="$(nix eval --raw nixpkgs#gcc.cc.lib)/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

On older nixpkgs use `nixpkgs#stdenv.cc.cc.lib`. Put it in the project's
`env.sh`, and cache the resolved path so you don't pay a `nix eval` per shell.

---

## `bad interpreter` / `No such file or directory` for a script that exists

```
bash: ./script.sh: /usr/bin/env: bad interpreter: No such file or directory
./script: cannot execute: required file not found
```

**Cause.** No `/usr/bin/env`, no `/bin/bash` on NixOS. The file exists; the
interpreter it names does not.

**Fix.** Use `#!/usr/bin/env bash` in your own scripts (NixOS provides
`/usr/bin/env` via `environment.binsh`/`programs` — but do not assume it in a
context where it may be missing; `#!/run/current-system/sw/bin/bash` always
works). For third-party scripts, either patch the shebang or run them through
the right interpreter explicitly:

```bash
nix shell nixpkgs#bash -c 'bash ./script.sh'
```

Note that `./binary: No such file or directory` when the file plainly exists is
almost always a **missing ELF interpreter**, not a missing file.

---

## `command not found` for a package you thought was installed

**Cause.** It is either not in the system profile, or it is there but not on
`PATH`.

**Diagnose.**

```bash
scripts/nixos-info.sh            # what is actually in /run/current-system/sw
ls /run/current-system/sw/bin | grep name
```

**Fix.** Use it without installing:

```bash
nix shell nixpkgs#name -c name --version
nix run nixpkgs#name -- --help
```

To install it permanently, add it to `environment.systemPackages` and rebuild —
do not use `nix-env -i`, which drifts from your declarative config.

---

## `path '/nix/store/...' does not exist and cannot be created`

**Cause.** The path was garbage collected. Hardcoded `/nix/store` paths in
scripts, systemd units, or config are not protected from GC just by being
referenced in a file.

**Fix.** Resolve paths at runtime (`nix eval --raw nixpkgs#pkg`) instead of
baking them in. If you genuinely must pin a store path, root it:
`nix-store --add-root ./result --indirect -r /nix/store/...`, or reference it
from a profile.

---

## `error: externally-managed-environment`

```
error: externally-managed-environment
× This environment is externally managed
```

**Cause.** PEP 668: the Python you are using is a Nix-provided interpreter, and
`pip` refuses to install into it.

**Fix.** Use a venv created from that interpreter, which is not marked
externally managed:

```bash
python -m venv .venv && . .venv/bin/activate
```

Do **not** work around it with `--break-system-packages`; it will write into
the read-only store and either fail or corrupt the environment.

---

## `GLIBC_2.xx not found`

```
./tool: /nix/store/.../libc.so.6: version `GLIBC_2.38' not found
```

**Cause.** The loader is older than what the binary needs — usually a binary
built for a newer distribution than the glibc you pointed it at.

**Fix.** Point at a newer glibc (a `nixpkgs` glibc rather than the system one),
or accept that the prebuilt binary is too new and build from source.

---

## `error: collision between ...`

```
error: collision between `/nix/store/...-a/lib/libfoo.so' and `/nix/store/...-b/lib/libfoo.so'
```

**Cause.** Two packages in a `buildEnv` provide the same file.

**Fix.** Usually expected for `systemPackages` (NixOS sets
`ignoreCollisions` for the system profile). For your own `buildEnv`, drop one
of the packages, or add `pathsToLink` / `ignoreCollisions = true` deliberately.

---

## Library absent from `/run/current-system/sw/lib` though the package is installed

**Cause.** `environment.systemPackages` links only `meta.outputsToInstall`, and
for several packages that is not the output holding `lib/`:

| Added | `outputsToInstall` | Result |
| --- | --- | --- |
| `openssl` | `["bin" "man"]` | `bin/openssl` only, **no** `libssl.so.3` |
| `gcc` | `["out" "man"]` | the wrapper carries no libraries |
| `gcc.cc` | `["out" "man"]` | the compiler, no `libstdc++` |
| `glibc` | `["bin"]` | **no** `libc.so.6` |

**Diagnose.** Compare what you asked for with what landed:

```bash
ls /run/current-system/sw/lib | grep libssl
nix eval --json nixpkgs#openssl.outputs
nix eval --json nixpkgs#openssl.meta.outputsToInstall
```

**Fix.** Name the output that contains `lib/`:

```nix
environment.systemPackages = with pkgs; [
  openssl.out     # libssl.so.3, libcrypto.so.3
  gcc.cc.lib      # libstdc++.so.6, libgcc_s.so.1
  zlib            # libz.so.1
];
```

Verify without root, by building the profile:

```bash
P=$(nix build --no-link --print-out-paths \
      /etc/nixos#nixosConfigurations.HOST.config.system.path)
ls "$P/lib" | grep libssl
```

Do **not** reach for `glibc` to fix a missing `libc.so.6` — it resolves from the
loader's own directory and needs no entry, and adding it puts a second libc and
a second loader into a shared search path.

---

## `sudo: a terminal is required to read the password`

```
sudo: a terminal is required to read the password; either use the -S option to
read from standard input or configure an askpass helper
sudo: a password is required
```

**Cause.** There is no TTY (agent, CI, tool harness), so `sudo` has nowhere to
prompt. Nothing to do with NixOS.

**Diagnose.** `tty` prints `not a tty`.

**Fix.** Do not pipe a password in — it is readable in `ps` and ends up in logs.
If a polkit agent is running, `pkexec` prompts graphically instead:

```bash
pgrep -f 'polkit.*authentication-agent'    # non-empty => pkexec can prompt
pkexec /run/current-system/sw/bin/bash /path/to/script.sh
```

Note `sudo`'s default `timestamp_type=tty`: a credential cached in another
terminal cannot be reused from here, so "run `sudo -v` first" will not help.

---

## A file that exists is "not found" under `pkexec`

```
error: patch not found: /root/nixos.patch
```

**Cause.** `pkexec` sanitises the environment. `$HOME` is `/root`, not yours, so
`"$HOME/nixos.patch"` resolves to the wrong place. `PATH` is also reset to
`/usr/sbin:/usr/bin:/sbin:/bin`, which on NixOS is nearly empty — so even
`dirname` can fail with `command not found`.

**Fix.** Repair `PATH` first, and resolve files relative to the script using a
shell builtin rather than an external command:

```bash
export PATH=/run/current-system/sw/bin:/run/wrappers/bin:$PATH
SELF_DIR=${0%/*}; [ "$SELF_DIR" = "$0" ] && SELF_DIR=.
SELF_DIR=$(cd -- "$SELF_DIR" && pwd)
```

Pass an absolute script path to `pkexec` so that `$0` is absolute.

---

## systemd unit: `status=203/EXEC`

**Cause.** systemd could not execute the `ExecStart` program — the file is
missing, not executable, or its ELF interpreter does not exist.

**Diagnose.**

```bash
systemctl --user status my.service
journalctl --user -u my.service -n 50 --no-pager
```

`203/EXEC` with a script usually means a bad shebang; with a binary it usually
means the stub-ld problem. Note that a systemd unit inherits **no**
`LD_LIBRARY_PATH` you set in your shell — use rpath, or set `Environment=` in
the unit.

---

## `warning: Git tree is dirty`

**Cause.** You are building a flake from a directory with uncommitted changes.

**Fix.** Expected during development. To build only tracked files:
`nix build git+file:///path` or commit/stash. `--no-write-lock-file` and
`--impure` are unrelated to this.

---

## `error: file 'nixpkgs' was not found in the Nix search path`

**Cause.** Legacy `nix-shell -p` with no channel configured (common on
flakes-only systems).

**Fix.** Use the flake form, which does not need channels:

```bash
nix shell nixpkgs#jq
nix-shell -p nixpkgs#jq      # also accepted
```

Or add a registry entry / pin explicitly:
`nix shell github:NixOS/nixpkgs/nixos-26.05#jq`.
