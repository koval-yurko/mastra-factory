#!/bin/zsh
# Restart OCP safely, e.g. to load a changed apps/ocp/ocp.conf, .env key or
# ops/ocp-start.sh. Subject: apps/ocp/README.md ("Change the configuration").
#
#   ops/ocp-restart.sh          check, wait until no request runs, restart, verify
#   ops/ocp-restart.sh --now    the same, without waiting for running requests
#   ops/ocp-restart.sh --reload-plist [--now]
#                               the same, but bootout + bootstrap the agent, so a
#                               changed ops/launchagents/ai.mastra.ocp.plist loads
#
# Why the wait: on SIGTERM OCP stops accepting connections and kills every
# `claude` request still running after 5 s. Why the checks first: a config the
# wrapper refuses would leave OCP down, retrying every 30 s.
#
# Supervision only (AGENTS.md, the ops/*.sh carve-out).

set -eu
source "${0:A:h}/release-lib.sh"   # REPO_ROOT, env_value, PATH with jq and curl

readonly LABEL=ai.mastra.ocp
readonly OCP_DIR=$HOME/ocp
readonly OCP_CONF=$REPO_ROOT/apps/ocp/ocp.conf
readonly OCP_URL=http://127.0.0.1:3456
readonly OCP_START_WAIT_SECONDS=60

ocp_say() { print -r -- "[ocp-restart] $*"; }
ocp_fail() { print -u2 -r -- "[ocp-restart] $*"; exit 1; }

wait_idle=1
reload_plist=0
for arg in "$@"; do
  case $arg in
    --now) wait_idle=0 ;;
    --reload-plist) reload_plist=1 ;;
    *) print -u2 "usage: ops/ocp-restart.sh [--reload-plist] [--now]"; exit 2 ;;
  esac
done
readonly PLIST=$HOME/Library/LaunchAgents/$LABEL.plist

# --- 1. Check everything the wrapper will need, while the old process still serves.
zsh -n "$REPO_ROOT/ops/ocp-start.sh" || ocp_fail "ops/ocp-start.sh has a syntax error"
[[ -f $OCP_CONF ]] || ocp_fail "missing $OCP_CONF"
zsh -n "$OCP_CONF" || ocp_fail "$OCP_CONF has a syntax error"
# Read the config in a subshell, so nothing in it leaks into this script.
conf=$(zsh -c 'set -a; source "$1"; print -r -- "$OCP_VERSION|$CLAUDE_BIND|$CLAUDE_PROXY_PORT|$CLAUDE_AUTH_MODE|$OCP_TRUST_LOOPBACK|${CLAUDE_TIMEOUT:-600000}"' _ "$OCP_CONF") \
  || ocp_fail "cannot load $OCP_CONF"
IFS='|' read -r version bind port mode trust timeout_ms <<< "$conf"

# The safety settings are not free to change: each one would open OCP up.
[[ -n $version ]] || ocp_fail "OCP_VERSION is empty"
[[ $bind == 127.0.0.1 ]] || ocp_fail "CLAUDE_BIND must be 127.0.0.1, not '$bind'"
[[ $port == ${OCP_URL##*:} ]] || ocp_fail "CLAUDE_PROXY_PORT must be ${OCP_URL##*:} (tunnel target), not '$port'"
[[ $mode == multi ]] || ocp_fail "CLAUDE_AUTH_MODE must be multi, not '$mode'"
[[ $trust == 0 ]] || ocp_fail "OCP_TRUST_LOOPBACK must be 0, not '$trust'"
[[ $timeout_ms == <-> ]] || ocp_fail "CLAUDE_TIMEOUT must be a whole number of ms, not '$timeout_ms'"

[[ -n $(env_value OCP_ADMIN_KEY) ]] || ocp_fail "OCP_ADMIN_KEY is not set in $REPO_ROOT/.env"
[[ -d $OCP_DIR/.git ]] || ocp_fail "no git checkout at $OCP_DIR (apps/ocp/README.md)"
if ! git -C $OCP_DIR rev-parse -q --verify "refs/tags/$version" >/dev/null; then
  ocp_say "fetching $version"
  # Braces: zsh reads "$version:r…" as the :r modifier and cuts ".2" off v3.47.2.
  git -C $OCP_DIR fetch --quiet origin "refs/tags/${version}:refs/tags/${version}" || ocp_fail "cannot fetch tag $version"
fi
[[ -z $(git -C $OCP_DIR status --porcelain --untracked-files=no) ]] \
  || ocp_fail "$OCP_DIR has local changes; the wrapper could not check out $version"
launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 \
  || ocp_fail "$LABEL is not loaded — bootstrap it first (ops/README.md)"
ocp_say "config ok: $version, $bind:$port, auth $mode, loopback trust $trust"

# --- 2. Wait until no request runs (at most one request timeout, plus a margin).
active() { curl -sf --max-time 5 "$OCP_URL/health" | jq -er '.stats.activeRequests' 2>/dev/null; }
if (( wait_idle )); then
  typeset -i deadline=$(( EPOCHSECONDS + timeout_ms / 1000 + 30 ))
  while n=$(active) && (( n > 0 )); do
    (( EPOCHSECONDS < deadline )) || ocp_fail "still $n request(s) running after the wait; nothing restarted. Retry, or use --now"
    ocp_say "waiting: $n request(s) running"
    sleep 5
  done
  # shortcut: a request that arrives between this check and the restart is cut off; fine for one operator.
fi

# --- 3. Restart: launchd sends SIGTERM and starts ops/ocp-start.sh again.
if (( reload_plist )); then
  plutil -lint -s "$PLIST" || ocp_fail "$PLIST is not a valid plist; nothing restarted"
  ocp_say "reloading $LABEL from $PLIST"
  launchctl bootout "gui/$(id -u)/$LABEL" || true
  # bootout returns before the job is gone; bootstrap fails while it still exists.
  for _ in {1..20}; do launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break; sleep 1; done
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  launchctl kickstart "gui/$(id -u)/$LABEL"   # bootstrap does not always start it (ops/README.md)
else
  ocp_say "restarting $LABEL"
  launchctl kickstart -k "gui/$(id -u)/$LABEL"
fi

# --- 4. Verify: the new process answers, runs the pinned version, in multi mode.
typeset -i deadline=$(( EPOCHSECONDS + OCP_START_WAIT_SECONDS ))
want=${version#v}
while (( EPOCHSECONDS < deadline )); do
  if health=$(curl -sf --max-time 5 "$OCP_URL/health"); then
    got=$(jq -r '"\(.version)|\(.authMode)"' <<< "$health")
    if [[ $got == "$want|multi" ]]; then
      ocp_say "up: version $want, auth multi"
      exit 0
    fi
  fi
  sleep 2
done
print -u2 "[ocp-restart] not healthy after ${OCP_START_WAIT_SECONDS}s (last: ${got:-no answer}). Last errors:"
tail -n 20 "$HOME/Library/Logs/mastra-factory/ocp.err.log" >&2 2>/dev/null || true
exit 1
