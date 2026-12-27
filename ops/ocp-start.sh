#!/bin/zsh
# Start wrapper for the ai.mastra.ocp LaunchAgent: OCP (Open Claude Proxy) on
# 127.0.0.1:3456, public as ocp.kovalchuk.win. Subject: apps/ocp/README.md.
#
# Supervision only — no application logic lives here (AGENTS.md, the ops/*.sh
# carve-out). It loads apps/ocp/ocp.conf (version and settings) and one secret
# from .env, puts ~/ocp on the pinned tag, and execs OCP's server entry.
# A failed check exits non-zero and launchd retries after 30 s; restart with
# ops/ocp-restart.sh, which runs the same checks before it stops anything.

set -eu
source "${0:A:h}/release-lib.sh"   # REPO_ROOT, env_value

# Same pinned Node as NODE_BIN in ops/factory-start.sh; bump them together.
readonly NODE_BIN=/Users/koval/.nvm/versions/node/v24.19.0/bin
export PATH=$NODE_BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

readonly OCP_DIR=$HOME/ocp
readonly OCP_CONF=$REPO_ROOT/apps/ocp/ocp.conf

ocp_say() { print -r -- "[ocp] $*"; }
ocp_fail() { print -u2 -r -- "[ocp] $*"; exit 1; }

[[ -f $OCP_CONF ]] || ocp_fail "missing $OCP_CONF"
set -a
source "$OCP_CONF"
set +a
[[ -n ${OCP_VERSION:-} ]] || ocp_fail "OCP_VERSION is not set in $OCP_CONF"

[[ -d $OCP_DIR/.git ]] || ocp_fail "no git checkout at $OCP_DIR — clone it first (apps/ocp/README.md)"

# Run exactly the pinned tag. A local edit makes checkout fail, and then we
# refuse rather than run code that is not the pinned release.
current=$(git -C $OCP_DIR describe --tags --exact-match 2>/dev/null || print none)
if [[ $current != $OCP_VERSION ]]; then
  if ! git -C $OCP_DIR rev-parse -q --verify "refs/tags/$OCP_VERSION" >/dev/null; then
    ocp_say "fetching $OCP_VERSION"
    # Braces: zsh reads "$OCP_VERSION:r…" as the :r modifier and cuts ".2" off v3.47.2.
    git -C $OCP_DIR fetch --quiet origin "refs/tags/${OCP_VERSION}:refs/tags/${OCP_VERSION}" \
      || ocp_fail "cannot fetch tag $OCP_VERSION"
  fi
  git -C $OCP_DIR -c advice.detachedHead=false checkout --quiet "$OCP_VERSION" \
    || ocp_fail "cannot check out $OCP_VERSION in $OCP_DIR (local changes?)"
  ocp_say "switched $OCP_DIR from $current to $OCP_VERSION"
fi

# Without it, multi mode with loopback trust off has no admin at all: keys
# cannot be created, so refuse instead of starting a proxy nobody can manage.
admin_key=$(env_value OCP_ADMIN_KEY)
[[ -n $admin_key ]] || ocp_fail "OCP_ADMIN_KEY is not set in $REPO_ROOT/.env — not starting"
export OCP_ADMIN_KEY=$admin_key

ocp_say "starting $OCP_VERSION on $CLAUDE_BIND:$CLAUDE_PROXY_PORT (auth $CLAUDE_AUTH_MODE, max $CLAUDE_MAX_CONCURRENT)"
cd $OCP_DIR
exec node --title=ocp server.mjs
