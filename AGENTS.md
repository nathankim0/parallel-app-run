# AGENTS.md

Instructions for any coding agent (Claude Code, Codex, others) working in this repository. `CLAUDE.md` is a symlink to this file; edit `AGENTS.md` only.

## What this repo is

`parallel-app-run` is an agent skill (Claude Code plugin and Codex skill) plus one Bash script. It builds and runs a mobile app from many git worktrees at once on macOS: React Native and Expo, Flutter, native Android (Gradle), native iOS (Xcode). It is distributed as a Claude Code plugin marketplace, through `install.sh` symlinks, and through Codex's skill installer.

```text
skills/parallel-app-run/SKILL.md                    # what the agent reads: when to use, steps, settings
skills/parallel-app-run/scripts/parallel-app-run.sh # all behavior: setup, run, build, warm, plan, stats, doctor, devices
skills/parallel-app-run/agents/openai.yaml          # Codex display metadata
tests/smoke.sh                                       # device-free tests with throwaway git repos
.claude-plugin/plugin.json, marketplace.json         # plugin metadata and version
install.sh                                           # symlink installer for Claude Code and Codex
.github/workflows/ci.yml                             # shellcheck + smoke tests on macOS
```

## Rules for every change

1. **Commit and push after every change.** One logical change per commit. Push to `main` right after committing. Do not leave work uncommitted at the end of a task.
2. **Release only for distribution changes.** A change is a distribution change when it alters what users install or how the skill behaves: `skills/`, `.claude-plugin/`, `install.sh`. For these:
   - bump the version one step in `.claude-plugin/plugin.json` (`version`) and `.claude-plugin/marketplace.json` (`metadata.version`): patch for fixes and small tweaks, minor for new features, major for breaking changes
   - move the `Unreleased` notes in `CHANGELOG.md` under the new version
   - commit `Release vX.Y.Z`, push, then tag and release:
     ```bash
     git tag -a vX.Y.Z -m "vX.Y.Z"
     git push origin vX.Y.Z
     gh release create vX.Y.Z --title "vX.Y.Z" --notes-file <notes>
     ```
3. **Docs-only changes do not release.** README, AGENTS.md, images, comments, and typo fixes are committed and pushed with no version bump, tag, or release.
4. **Keep READMEs in sync.** Any change to `README.md` gets the same change in `README.ko.md`, and the reverse.
5. **Validate before committing** a distribution change: `shellcheck -S warning skills/parallel-app-run/scripts/parallel-app-run.sh tests/smoke.sh install.sh && tests/smoke.sh && claude plugin validate .` must pass.
6. **Never commit secrets or private information**: no tokens, employer or internal names, personal emails, or home paths.

## Project rules

- Keep the skill generic. Project-specific values (codegen commands, extra native paths) belong in the user's own agent instructions, never in this repo.
- Settings are `PAR_*` environment variables. The old `RNWT_*` names must keep working as aliases.
- Every new behavior that can run without a device gets a case in `tests/smoke.sh`. Behavior that needs a simulator or emulator is checked on a real project and the result is written in the commit or PR.
- Device access goes through simlock when it is installed. Never add code that drives devices another worktree leased.
- The script targets macOS Bash 3.2 and BSD tools (`stat -f`, `cp -c`, `sed -i ''`).

## Commit messages

Imperative, short subject. Example: `Key cached APKs by the ABIs they contain`.
