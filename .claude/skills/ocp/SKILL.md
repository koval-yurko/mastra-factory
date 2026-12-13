---
name: ocp
description: "Operate OCP (Open Claude Proxy), the OpenAI-compatible proxy for the operator's Claude subscription that runs on the factory Mac (LaunchAgent ai.mastra.ocp, 127.0.0.1:3456, public as https://ocp.kovalchuk.win/v1). Create, list and revoke client API keys, set per-key daily/weekly/monthly quotas, read usage, read and change /settings, read /logs, read and clear /cache, and check /health and /dashboard. Use for any request about OCP keys, limits, usage, health or the proxy itself."
---

# Operate OCP

OCP runs on the factory Mac as the LaunchAgent `ai.mastra.ocp` (`ops/ocp-start.sh`) on
`127.0.0.1:3456`, in `multi` auth mode with `OCP_TRUST_LOOPBACK=0`. Its version and settings are
code in `apps/ocp/ocp.conf`. Install, settings, Cloudflare
rule and terms of use: `apps/ocp/README.md`. Read its "Billing and terms" section before you make a
key for anything other than the operator's own device or tool.

## Rules

- Run every admin call on the factory Mac against `http://127.0.0.1:3456`. The Cloudflare rule
  blocks every path except `/v1/*` on `https://ocp.kovalchuk.win`, so admin calls there get `403`.
- Every admin call needs `Authorization: Bearer $OCP_ADMIN_KEY`. Loopback is not trusted.
- Load the admin key from `.env` into a shell variable. Never print it, never write it to a file,
  a log, a commit or a reply.
- A new client key is shown **once**, in the `POST /api/keys` response. Give it to the user in the
  reply, and never store it anywhere in the repo.
- Never run `node setup.mjs` in `~/ocp`. It installs a second launchd job (`apps/ocp/README.md`).
- Never stop OCP with `pkill -f node` or a pattern: the Factory server is also `node`. Restart it only
  with `ops/ocp-restart.sh`: it checks the config, waits until no request runs, restarts and verifies.
  A bare `launchctl kickstart -k` cuts off running requests.
- To change a setting or the version for good, edit `apps/ocp/ocp.conf`, commit and merge to
  `main`. The `ocp` job of the deploy workflow updates the deployment checkout and restarts OCP
  (`apps/ocp/README.md`, "Change the configuration"). Do not also restart by hand.

## Setup for every call

Run from the repo root of the deployment checkout (`/Users/koval/dev/test/mastra-factory`):

```bash
OCP=http://127.0.0.1:3456
ADMIN=$(zsh -c 'source ops/release-lib.sh; env_value OCP_ADMIN_KEY')
[[ -n $ADMIN ]] || echo "OCP_ADMIN_KEY is not set in .env"
H=(-H "Authorization: Bearer $ADMIN" -H "Content-Type: application/json")
```

`jq` is installed; pipe responses through it.

## Keys — `/api/keys`

Key names: 1–64 characters of letters, digits, space, `.`, `_` or `-`. Reserved: `admin`,
`anonymous`, `local`, `remote`, `shared`. OCP accepts the same name twice, and then a revoke by that
name fails with `409`. So list the keys first, and use one name per client (`open-webui`,
`laptop-cursor`, `phone`).

```bash
# List → {"keys":[{id, keyPreview, name, created_at, revoked (0/1), quota_daily/weekly/monthly (null = none)}]}
curl -s "${H[@]}" $OCP/api/keys | jq -c '.keys[] | {id, name, revoked, quota_daily}'

# Create → 201 {"id": 7, "key": "ocp_…", "name": "open-webui"}. The key is shown only now.
curl -s "${H[@]}" -X POST $OCP/api/keys -d '{"name":"open-webui"}' | jq

# Revoke by name or id → {"revoked": true, "idOrName": "open-webui"}
curl -s "${H[@]}" -X DELETE $OCP/api/keys/open-webui | jq
```

There is no "rotate" call: make a new key, switch the client to it, then revoke the old key.

## Quotas — `/api/keys/<name or id>/quota`

Limits count **successful requests** (not tokens) per day, week and month. `null` means no limit,
and every new key starts with no limit. PATCH changes only the fields you send.

```bash
# Set limits
curl -s "${H[@]}" -X PATCH $OCP/api/keys/open-webui/quota -d '{"daily":100,"weekly":500,"monthly":1500}' | jq

# Read limits and use → {"daily":{"limit":100,"used":12},"weekly":{…},"monthly":{…}}
curl -s "${H[@]}" $OCP/api/keys/open-webui/quota | jq

# Remove one limit
curl -s "${H[@]}" -X PATCH $OCP/api/keys/open-webui/quota -d '{"daily":null}' | jq
```

At the limit the client gets `429` with `"type":"quota_exceeded"` and the time to reset. Quotas are
best-effort: parallel requests can pass the limit by up to `CLAUDE_MAX_CONCURRENT` (4), and cache
hits are not counted. The admin key has no quota.

## Usage — `/api/usage`, `/usage`, `/status`

```bash
# Per-key totals, a timeline and recent calls for all keys (admin + all=true)
curl -s "${H[@]}" "$OCP/api/usage?all=true&hours=24&limit=50" | jq '.byKey'
#   since / until filter byKey; hours (1–720) sets the timeline; limit (≤500) sets recent rows
curl -s "${H[@]}" $OCP/usage | jq       # usage summary, admin only
curl -s "${H[@]}" $OCP/status | jq      # runtime status, admin only
```

A client can read its own usage with its own key at `/api/usage` (without `all=true`), but only on
the Mac: the Cloudflare rule blocks that path from the internet.

## Settings — `/settings`

Four runtime settings: `timeout` (ms), `maxConcurrent`, `maxPromptChars` and `cacheTTL` (milliseconds,
`0` = response cache off). Each one returns its value, type and allowed range.

```bash
curl -s "${H[@]}" $OCP/settings | jq
curl -s "${H[@]}" -X PATCH $OCP/settings -d '{"maxConcurrent":3}' | jq   # 200, 207 partial, 400 none applied
```

**A PATCH lasts only until OCP restarts.** To keep a value, set the matching variable in
`apps/ocp/ocp.conf` (`CLAUDE_MAX_CONCURRENT`, `CLAUDE_TIMEOUT`, `CLAUDE_MAX_PROMPT_CHARS`,
`CLAUDE_CACHE_TTL`), commit it, and run `ops/ocp-restart.sh`. Bind, port, auth mode and loopback trust are
not runtime settings.

## Logs — `/logs`

```bash
curl -s "${H[@]}" "$OCP/logs?n=50&level=error" | jq    # n ≤ 200; level = all | error | warn | info
```

`/logs` reads `~/.ocp/logs/proxy.log`, which `ops/install.sh` links to
`~/Library/Logs/mastra-factory/ocp.log`. A `500 Cannot read log` means the link is missing: re-run
`ops/install.sh`. The raw files are also readable directly:

```bash
tail -n 50 ~/Library/Logs/mastra-factory/ocp.log ~/Library/Logs/mastra-factory/ocp.err.log
```

## Cache — `/cache`

The response cache is off unless `cacheTTL` > 0.

```bash
curl -s "${H[@]}" $OCP/cache/stats | jq                # entries, hits, in-flight requests
curl -s "${H[@]}" -X DELETE $OCP/cache | jq            # → {"cleared": <n>}
```

## Health and dashboard — `/health`, `/dashboard`

Both are public in OCP (no key) on the Mac, and blocked from the internet by the Cloudflare rule.

```bash
curl -s $OCP/health | jq '{status, version, authMode, claudeBinaryOk, uptimeHuman, auth, config}'
open http://127.0.0.1:3456/dashboard                   # HTML usage dashboard, in a browser on the Mac
```

Expect `authMode: "multi"` and `claudeBinaryOk: true`. A failing `auth` verdict means the `claude`
CLI login expired: run `claude auth login` as the operator, then retry.

## Check a client key end to end

```bash
KEY=ocp_…   # the client key, never the admin key
curl -s -o /dev/null -w '%{http_code}\n' https://ocp.kovalchuk.win/v1/models -H "Authorization: Bearer $KEY"   # 200
curl -sN https://ocp.kovalchuk.win/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-haiku-5-5","stream":true,"messages":[{"role":"user","content":"Say ok"}]}'
```

Each test call uses one request of the key's quota and of the subscription.

## Client settings

Tell the user to configure an OpenAI-compatible client like this:

- Base URL: `https://ocp.kovalchuk.win/v1`
- API key: the `ocp_…` key made for that client
- Models: `GET /v1/models` lists them (for example `claude-opus-5-5`, `claude-sonnet-5-5`,
  `claude-haiku-5-5`)

The model has no server-side tools in `multi` mode. Web search and other tools must run in the
client (`tools` in the request, or the client's own search feature).

## Agent state

```bash
launchctl list | grep ai.mastra.ocp                    # pid and 0
lsof -nP -iTCP:3456 -sTCP:LISTEN                       # 127.0.0.1:3456 only
ops/ocp-restart.sh                                     # safe restart / reload (after a config or .env change)
ops/ocp-restart.sh --now                               # the same, without waiting for running requests
```
