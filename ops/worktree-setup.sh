#!/bin/zsh
# Copy the local files git does not carry from the main checkout into a new
# git worktree. Paseo runs it after it creates a worktree (`paseo.json`,
# worktree.setup); you can also run it by hand:
#
#   ops/worktree-setup.sh [<source checkout> <worktree>]
#
# Defaults: $PASEO_SOURCE_CHECKOUT_PATH and $PASEO_WORKTREE_PATH.
#
# What it copies, never overwriting a file that already exists:
#   - every gitignored `.env` and `.env.*` file (not `.env.example`, which git carries)
#   - `.claude/settings.local.json` (local Claude Code permissions)
#   - skills that are not committed: untracked or ignored files under
#     `.claude/skills/` and `.agents/skills/`
# What it never copies: node_modules/, releases/, actions-runner/runner/,
# .mastra/ and other build output.
#
# File placement only (AGENTS.md, the ops/*.sh carve-out). The copies keep
# their mode (`.env` stays 600).

set -eu

readonly SRC=${1:-${PASEO_SOURCE_CHECKOUT_PATH:-}}
readonly DST=${2:-${PASEO_WORKTREE_PATH:-}}

if [[ -z $SRC || -z $DST || ! -d $SRC || ! -d $DST ]]; then
  print -u2 "usage: ops/worktree-setup.sh <source checkout> <worktree>"
  exit 2
fi
if [[ ${SRC:A} == ${DST:A} ]]; then
  print "[worktree-setup] source and worktree are the same directory; nothing to do"
  exit 0
fi

# Untracked and ignored files of the source, one per line, relative to it.
# --directory is not used, so each file is listed on its own.
candidates=$(
  {
    git -C "$SRC" ls-files --others --ignored --exclude-standard
    git -C "$SRC" ls-files --others --exclude-standard
  } | sort -u
)

typeset -i copied=0
while IFS= read -r f; do
  [[ -n $f ]] || continue
  case $f in
    node_modules/*|*/node_modules/*|releases/*|actions-runner/runner/*|.mastra/*) continue ;;
    .env|.env.*|*/.env|*/.env.*) [[ ${f:t} == .env.example ]] && continue ;;
    .claude/settings.local.json) ;;
    .claude/skills/*|.agents/skills/*) ;;
    *) continue ;;
  esac
  [[ -e $DST/$f ]] && continue
  mkdir -p "$DST/${f:h}"
  cp -p "$SRC/$f" "$DST/$f"
  print "[worktree-setup] copied $f"
  copied+=1
done <<< "$candidates"

print "[worktree-setup] done: $copied file(s) copied from $SRC"
