# freegnu-skills

Skills, agents, and extensions by Danyel Lawson (freegnu) for AI coding
harnesses — Pi first, but the skills follow the standard `SKILL.md` format
and work in any harness that reads it.

## Layout

```
skills/       One directory per skill: SKILL.md plus any references/ and scripts/
agents/       Agent definitions (markdown) for harnesses that support them
extensions/   Pi extensions (TypeScript/JavaScript)
```

## Install

### Pi

One command — installs every skill, agent, and extension in this repo as a
Pi package:

```
pi install git:github.com/freegnu/freegnu-skills
```

From the GitLab mirror instead:

```
pi install git:git@gitlab.com:freegnu/freegnu-skills
```

Update later with `pi update`, remove with `pi remove
git:github.com/freegnu/freegnu-skills`.

### Just one skill (any harness)

Clone the repo and copy the single skill directory into your harness's
skills directory — for Pi that's `~/.pi/agent/skills/`:

```
git clone https://github.com/freegnu/freegnu-skills
cp -r freegnu-skills/skills/nixos ~/.pi/agent/skills/
```

Agents go in `~/.pi/agent/agents/`:

```
cp freegnu-skills/agents/<name>.md ~/.pi/agent/agents/
```

### Other harnesses

Clone the repo and copy the skill directory you want into your harness's
skills directory (e.g. `~/.claude/skills/`, `~/.agents/skills/`). Each skill
is self-contained: its `SKILL.md` references only files inside its own
directory.

## Contents

| Name | Kind | What it does |
| --- | --- | --- |
| [nixos](skills/nixos/) | skill | Working on NixOS: foreign binaries, loaders and libraries, package outputs, nix-ld/patchelf, privileged commands without a TTY. |

## License

MIT — see [LICENSE](LICENSE).
