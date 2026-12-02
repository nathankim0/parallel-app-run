#!/usr/bin/env bash
# Link the skill into Claude Code and/or Codex so `git pull` in this repo updates it.
#   ./install.sh            # both
#   ./install.sh claude     # ~/.claude/skills only
#   ./install.sh codex      # ${CODEX_HOME:-~/.codex}/skills only
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)/skills/parallel-app-run"

link() {
  local dst="$1/parallel-app-run"
  mkdir -p "$1"
  if [ -e "$dst" ] && [ ! -L "$dst" ]; then
    echo "$dst exists and is not a symlink; remove it first." >&2
    return 1
  fi
  ln -sfn "$src" "$dst"
  echo "Linked $dst -> $src"
  # Remove the link left by the old name (rn-worktree-run) so the skill is not listed twice.
  if [ -L "$1/rn-worktree-run" ]; then rm "$1/rn-worktree-run" && echo "Removed old link $1/rn-worktree-run"; fi
}

case ${1:-all} in
  claude) link "$HOME/.claude/skills" ;;
  codex) link "${CODEX_HOME:-$HOME/.codex}/skills" ;;
  all)
    link "$HOME/.claude/skills"
    link "${CODEX_HOME:-$HOME/.codex}/skills"
    ;;
  *) echo "usage: $0 [claude|codex|all]" >&2; exit 1 ;;
esac

command -v ccache >/dev/null || echo "Tip: brew install ccache  (shares native compile results across worktrees)"
