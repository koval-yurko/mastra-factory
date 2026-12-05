# OCP (Open Claude Proxy)

The operator-plane subject for [OCP](https://github.com/dtzp555-max/ocp), an MIT-licensed Node.js
proxy. OCP drives the official `claude` CLI (one short-lived `claude -p` child per request) and
exposes an OpenAI-compatible API. Clients such as Open WebUI, scripts and local agents then use the
operator's Claude Pro/Max subscription at `https://ocp.kovalchuk.win/v1`.

OCP is not part of the Factory. It has no code in this repo, it does not use the Factory build or
database, and deploy, rollback and `ops/local-mode.sh` do not restart it. This file is normative for
how OCP is installed, configured, exposed and operated here. Day-to-day key and quota work is in the
`ocp` skill (`.claude/skills/ocp/SKILL.md`).

| What | Where |
|---|---|
| Checkout | `~/ocp`, outside the repo (AD-3: the root is closed; AD-13: no tool trees in the planes) |
| Configuration | `apps/ocp/ocp.conf`: the pinned version (`OCP_VERSION`) and every setting, as code |
| Supervision | `ops/launchagents/ai.mastra.ocp.plist` → `ops/ocp-start.sh` → `node server.mjs` |
| Restart / reload | `ops/ocp-restart.sh` (checks, waits for idle, restarts, verifies) |
| Listener | `127.0.0.1:3456` only |
| Public hostname | `ocp.kovalchuk.win` (Cloudflare Tunnel) |
| Logs | `~/Library/Logs/mastra-factory/ocp.log`, `ocp.err.log` (rotated by newsyslog) |
| OCP data | `~/.ocp/ocp.db` (keys, usage, quotas; SQLite, mode 600) |

## Billing and terms — read first

- OCP uses the operator's own subscription through the official CLI. Anthropic's consumer terms
  limit subscription logins to Claude.ai and Claude Code. Use OCP for **your own devices and tools
  only**. Do not give keys to other people: OCP's own docs say that pooling one Pro/Max account
  across people can break the terms and risk the account.
- `claude -p` usage may move to a separate, capped credit pool. OCP's README tracks the status.
- Never point the Factory's own model configuration at OCP. The Factory uses `ANTHROPIC_API_KEY`.
- All keys share the one subscription's rate limits (5-hour and weekly windows).

## Prerequisites

- Node 24 at the same pinned path as `NODE_BIN` in `ops/factory-start.sh`.
- The `claude` CLI at `/opt/homebrew/bin/claude`, logged in as the operator user
  (`claude auth login`). The login lives in the user's keychain session, so OCP is a LaunchAgent,
  not a daemon. If the login expires, every request fails until you run `claude auth login` again.

## Keys this subject owns

`ops/README.md` claims `OCP_ADMIN_KEY` in its key table. This section is its full record.

### `OCP_ADMIN_KEY`

A random string, made with `openssl rand -hex 32`. It is the only admin credential of OCP: it
creates, lists and revokes client keys, sets quotas, and reads `/settings`, `/logs` and `/cache`.
Client requests never use it.

- Keep it in `.env` at the repo root (`chmod 600 .env`). `ops/ocp-start.sh` reads it from there and
  refuses to start without it.
- Keep a copy in AWS Parameter Store as a SecureString named `<FACTORY_SSM_PARAMETER_PATH>/OCP_ADMIN_KEY`.
  The copy is the backup; the `.env` value is the one OCP uses.

Rotate it:

1. Make a new value with `openssl rand -hex 32`.
2. Write it to `.env` and to the Parameter Store copy.
3. Restart OCP: `ops/ocp-restart.sh`.

Client keys stay valid: they are stored in `~/.ocp/ocp.db`, not derived from the admin key.

## Configuration as code

Everything about OCP that is not a secret is in the repo:

| What | File |
|---|---|
| Version and settings, each with its reason | `apps/ocp/ocp.conf` |
| How OCP starts (version check-out, `.env` key, `exec node`) | `ops/ocp-start.sh` |
| Supervision (restart on exit, 30 s throttle, logs) | `ops/launchagents/ai.mastra.ocp.plist` |
| Log rotation | `ops/newsyslog/ai.mastra.factory.conf` |
| Restart and reload | `ops/ocp-restart.sh` |

Not in the repo: `OCP_ADMIN_KEY` (`.env`, a secret), the client keys and their quotas
(`~/.ocp/ocp.db`, managed with the `ocp` skill), and the Cloudflare hostname and WAF rule (below).

`ops/ocp-start.sh` puts `~/ocp` on the tag in `OCP_VERSION` at every start, and fetches the tag
when it is missing. So the version is whatever the committed config says, never what was checked
out by hand.

### Change the configuration

Edit `apps/ocp/ocp.conf` (or `ops/ocp-start.sh`, the plist), commit, and merge to `main`. The rest
is automatic: the `ocp` job of `.github/workflows/deploy.yml` runs after the build and the Factory
deploy, and calls `ops/ocp-sync.sh`:

1. It fast-forwards the deployment checkout (`/Users/koval/dev/test/mastra-factory`) to the merged
   commit. It skips while `releases/HOLD` is set (local mode), and refuses, changing nothing, when
   that checkout is not on `main`, has changes to tracked files, or has local commits. A refusal
   fails the job; fix the checkout and re-run the job.
2. If `apps/ocp/ocp.conf`, `ops/ocp-start.sh`, `ops/ocp-restart.sh`, `ops/release-lib.sh` or the
   OCP plist changed, it runs `ops/ocp-restart.sh` (below); with `--reload-plist` when the plist
   changed. Nothing else restarts OCP. If the agent is not loaded yet, it only updates the checkout.

Not automatic: a changed `OCP_ADMIN_KEY` in `.env` (run `ops/ocp-restart.sh`) and a changed newsyslog
conf (run `ops/install.sh`). By hand, the same flow is `git -C /Users/koval/dev/test/mastra-factory
pull --ff-only`, then `ops/ocp-restart.sh`.

The first merge that adds `ops/ocp-sync.sh` cannot use it yet: the job warns that the deployment
checkout lacks the script. Pull `main` there by hand once.

`ops/ocp-restart.sh` changes nothing until all checks pass, so a bad config never takes OCP down:

1. **Checks:** both files parse; `CLAUDE_BIND` is `127.0.0.1`, `CLAUDE_PROXY_PORT` is `3456`,
   `CLAUDE_AUTH_MODE` is `multi` and `OCP_TRUST_LOOPBACK` is `0` (it refuses to restart into a less
   safe setting); `OCP_ADMIN_KEY` is in `.env`; the `OCP_VERSION` tag exists (it fetches it); `~/ocp`
   has no local changes; the agent is loaded.
2. **Wait for idle:** on `SIGTERM` OCP stops taking connections and kills every request that is still
   running after 5 s. So the script waits until `/health` reports `activeRequests: 0`, for at most
   `CLAUDE_TIMEOUT` plus 30 s. If requests still run then, it stops without a restart.
   `--now` skips the wait.
3. **Restart:** `launchctl kickstart -k gui/$(id -u)/ai.mastra.ocp`.
4. **Verify:** within 60 s `/health` must answer with the pinned version and `authMode: "multi"`.
   If not, it prints the last lines of `ocp.err.log` and exits non-zero.

A change to `.env` (`OCP_ADMIN_KEY`) needs the same `ops/ocp-restart.sh`. A change to the plist needs
`launchctl bootout gui/$(id -u)/ai.mastra.ocp` and `launchctl bootstrap gui/$(id -u)
~/Library/LaunchAgents/ai.mastra.ocp.plist`; it cuts off running requests. Never restart with
`pkill`: the Factory server is also `node`.

Runtime changes through `PATCH /settings` (`ocp` skill) last only until the next restart. To keep
one, put it in `apps/ocp/ocp.conf`.

Web search: in `multi` mode the model has no server-side tools, and no setting adds them. A client
that wants web search must do it itself: declare its own `tools` (OCP passes `tool_calls` back to the
client), or search before the call, as Open WebUI does.

## Access: every request needs a key

**Warning:** in `multi` mode OCP itself accepts a request with **no** `Authorization` header and
serves it as "anonymous", with no quota. OCP v3.44.0 has no setting that turns this off.

- **From the internet**, the Cloudflare rule below blocks every request that has no Bearer key, and
  every path except `/v1/*`. A request with a wrong key reaches OCP and gets `401`.
- **On this Mac**, the rule does not apply. Every local process, and every Docker container
  (through `host.docker.internal` or `host.lima.internal`), can reach `127.0.0.1:3456` and call
  `/v1/*` without a key. Factory sandbox sessions are such containers. This is an accepted gap.
  Closing it needs a change in OCP (reject keyless requests in `multi` mode).

## Ingress — Cloudflare

Both steps are in the Cloudflare dashboard. Nothing in this repo creates them.

### 1 — Public hostname

Zero Trust > Networks > Tunnels > the existing tunnel > Public Hostname > Add:
subdomain `ocp`, domain `kovalchuk.win`, type **HTTP**, URL `127.0.0.1:3456`.

### 2 — WAF custom rule

Status: **created and active** on 2026-12-05 (rule `ocp: key and /v1 only`, order 1 of 5 free custom
rules). Do this step before step 1 goes live, or in the same minute. To create it again:

1. Open the zone: [dash.cloudflare.com](https://dash.cloudflare.com) > Domains > `kovalchuk.win` >
   Security > **Security rules**. Under **Custom rules**, select **Create rule** > **Custom rules**.

   ![Security rules page of kovalchuk.win, no custom rules yet](cloudflare/01-security-rules.png)

2. Fill in the form:
   - Rule name: `ocp: key and /v1 only`
   - Under "When incoming requests match…", select **Edit expression** and paste:

     ```text
     (http.host eq "ocp.kovalchuk.win" and (not starts_with(http.request.uri.path, "/v1/") or not any(http.request.headers["authorization"][*] contains "Bearer ")))
     ```

   - Choose action: **Block**.
   - Status: **Active**.

   ![The filled form: name, expression, action Block, status Active](cloudflare/02-new-custom-rule.png)

3. Select **Deploy**, then **Deploy** again in the "Deploy rule to production?" dialog. The form
   shows "Rule validation passed" before the dialog.
4. Check that the rule is in the list with action **Block** and status **Active**.

   ![The rule in the Custom rules list: Block, Active](cloudflare/03-rule-active.png)

What the rule does: only `/v1/*` requests that carry a Bearer key reach the Mac. `/api/keys`,
`/settings`, `/logs`, `/cache`, `/usage`, `/status`, `/api/usage`, `/health` and `/dashboard` are not
reachable from the internet. Manage OCP on the Mac, on `http://127.0.0.1:3456`.

Verify (the results of 2026-12-05, with OCP not yet started):

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/health                          # 403 (Cloudflare)
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/api/keys -H 'Authorization: Bearer x'  # 403 (Cloudflare)
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models                       # 403 (Cloudflare)
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models -H 'Authorization: Bearer x' # passes the rule: 502 while OCP is down, 401 when it runs
curl -s -o /dev/null -w '%{http_code}\n' https://factory.kovalchuk.win/signin                      # 200 (other hostnames are not affected)
```

To change the rule: Security rules > Custom rules > `ocp: key and /v1 only` > Edit. To remove it, use
the `…` menu of the rule. Keep the expression here and the rule in Cloudflare the same.

Optional: a Cloudflare Access application with a service token in front of the hostname. Then a
client also needs the `CF-Access-Client-Id` and `CF-Access-Client-Secret` headers.

## Install and update

Install, once:

```bash
git clone --branch v3.44.0 https://github.com/dtzp555-max/ocp.git ~/ocp
claude auth login            # if `claude -p "ping"` fails
```

**Do not run `node setup.mjs`.** It installs its own launchd job (`dev.ocp.proxy`), and this repo
owns supervision: there must be exactly one job. If it ran by mistake, run `node ~/ocp/uninstall.mjs`.
OCP has no npm dependencies, so there is no `npm install` step. OCP is not published on npm:
`open-claude-proxy` does not exist there, and the npm package `ocp` is an unrelated project by
someone else, so never run `npm install -g ocp`.

Then set `OCP_ADMIN_KEY` in `.env`, and bring up the agent (`ops/README.md`, "Bringing the agents
up"), the hostname and the WAF rule.

Update: OCP is pre-1.0 with one maintainer, so read the release notes and the changelog first.
Then set the new tag in `OCP_VERSION` in `apps/ocp/ocp.conf`, re-check every other key in that file
against the new README (a renamed variable fails silently), and follow "Change the configuration".
Rollback is the same with the old tag.

## Checkpoints

```bash
# 1 — the agent runs (pid and 0)
launchctl list | grep ai.mastra.ocp
grep '^\[ocp\]' ~/Library/Logs/mastra-factory/ocp.log | tail -n 1          # starting <OCP_VERSION> ...
curl -s http://127.0.0.1:3456/health | jq '{version, authMode, active: .stats.activeRequests}'
# 2 — loopback only
lsof -nP -iTCP:3456 -sTCP:LISTEN                                      # 127.0.0.1:3456 only
# 3 — keys are enforced on the Mac (OCP_TRUST_LOOPBACK=0)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3456/api/keys      # 403
# 4 — the internet needs a key
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models  # 403 (Cloudflare)
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models \
  -H "Authorization: Bearer wrong"                                             # 401 (OCP)
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models \
  -H "Authorization: Bearer $CLIENT_KEY"                                       # 200
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/health     # 403 (Cloudflare)
# 5 — streaming works end to end
curl -sN https://ocp.kovalchuk.win/v1/chat/completions \
  -H "Authorization: Bearer $CLIENT_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"claude-haiku-5-5","stream":true,"messages":[{"role":"user","content":"Say ok"}]}'
```

`$CLIENT_KEY` is a key from the `ocp` skill ("Create a key"). Reading failures: `502` from the
hostname means nothing listens on `127.0.0.1:3456` (checkpoint 1). `[ocp] OCP_ADMIN_KEY is not set`
in `ocp.err.log` means `.env` lacks the key. Requests that fail with an auth error from `claude`
mean the CLI login expired.

## Teardown

```bash
launchctl bootout gui/$(id -u)/ai.mastra.ocp
rm ~/Library/LaunchAgents/ai.mastra.ocp.plist
```

Then delete the `ocp` public hostname, its DNS record and the WAF rule in Cloudflare. `~/ocp` and
`~/.ocp` (keys and usage) stay until you delete them.
