#!/bin/zsh
# Bring the deployment checkout to a pushed commit, then restart OCP if its
# configuration changed. The `ocp` job of .github/workflows/deploy.yml runs it
# after every build of main:
#
#   ops/ocp-sync.sh <commit sha> <directory of a clone that has the commit>
#
# 1. Fast-forward $REPO_ROOT to <sha>, fetched from the job's own checkout (no
#    network, no credentials). Skips while releases/HOLD is set (local mode).
#    Refuses, and changes nothing, when the checkout is not on main, has
#    changes to tracked files, or has commits <sha> lacks.
#    This updates every tracked file there, not only OCP's.
# 2. If apps/ocp/ocp.conf, ops/ocp-start.sh, ops/ocp-restart.sh,
#    ops/release-lib.sh or the OCP plist changed, run the NEW
#    ops/ocp-restart.sh (checks, waits for idle, restarts, verifies); with
#    --reload-plist when the plist changed. Nothing to restart when OCP is not
#    installed yet (agent not loaded).
#
# Not covered: a changed .env (OCP_ADMIN_KEY) or newsyslog conf; run
# ops/ocp-restart.sh or ops/install.sh by hand (apps/ocp/README.md).
#
# Supervision and file placement only (AGENTS.md, the ops/*.sh carve-out).

set -eu
source "${0:A:h}/release-lib.sh"   # REPO_ROOT, HOLD_FILE

readonly LABEL=ai.mastra.ocp
readonly OCP_FILES=(apps/ocp/ocp.conf ops/ocp-start.sh ops/ocp-restart.sh ops/release-lib.sh
  ops/launchagents/ai.mastra.ocp.plist)

sync_say() { print -r -- "[ocp-sync] $*"; }
sync_fail() { print -u2 -r -- "[ocp-sync] $*"; exit 1; }

if (( $# != 2 )) || [[ ! $1 =~ '^[0-9a-f]{40}$' ]] || [[ ! -d $2 ]]; then
  print -u2 "usage: ops/ocp-sync.sh <40-hex commit sha> <clone that has the commit>"
  exit 2
fi
readonly SHA=$1 SOURCE=$2

g() { git -C "$REPO_ROOT" "$@"; }

# Local mode (ops/local-mode.sh) means someone works in this checkout: leave it alone.
if [[ -e $HOLD_FILE ]]; then
  sync_say "$HOLD_FILE is set (local mode); $REPO_ROOT not changed, OCP not restarted"
  exit 0
fi

[[ $(g branch --show-current) == main ]] || sync_fail "$REPO_ROOT is not on main; nothing changed"
[[ -z $(g status --porcelain --untracked-files=no) ]] \
  || sync_fail "$REPO_ROOT has changes to tracked files; nothing changed. Commit or drop them, then re-run the job"

old=$(g rev-parse HEAD)
if [[ $old == $SHA ]]; then
  sync_say "$REPO_ROOT is already at ${SHA[1,7]}"
else
  g fetch --quiet --no-tags "$SOURCE" "$SHA" || sync_fail "cannot fetch $SHA from $SOURCE"
  g merge-base --is-ancestor "$old" "$SHA" \
    || sync_fail "$REPO_ROOT (${old[1,7]}) is not an ancestor of ${SHA[1,7]}; nothing changed"
  g merge --ff-only --quiet "$SHA" || sync_fail "fast-forward to ${SHA[1,7]} failed; nothing changed"
  sync_say "fast-forwarded $REPO_ROOT ${old[1,7]} -> ${SHA[1,7]}"
fi

changed=$(g diff --name-only "$old" "$SHA" -- $OCP_FILES)
if [[ -z $changed ]]; then
  sync_say "OCP configuration unchanged; no restart"
  exit 0
fi
sync_say "OCP files changed: ${(f)changed}"

if ! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  sync_say "$LABEL is not loaded (OCP not installed yet); no restart"
  exit 0
fi

if [[ $'\n'$changed$'\n' == *$'\nops/launchagents/ai.mastra.ocp.plist\n'* ]]; then
  exec "$REPO_ROOT/ops/ocp-restart.sh" --reload-plist
fi
exec "$REPO_ROOT/ops/ocp-restart.sh"
