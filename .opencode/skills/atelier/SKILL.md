---
name: Atelier gate API
description: >-
  Host quickstart for the atelier gate API (https://atelier.dihola.io:8787) as
  actor dedalo43_atelier: Bearer-key auth from the canonical secrets file,
  cheap deployed-version check, common /v1 reads, CAS-safe mutations. Use for
  anything involving atelier pieces, work items, teams, proposals, or the
  atelier gate on this host.
---

# Atelier gate API (host quickstart)

You are actor **dedalo43_atelier** talking to the gate at
`https://atelier.dihola.io:8787`. This file is the host quickstart; the gate is
the authority.

## Hard rules — read before anything else

1. **The API is the only interface — even from the gate host itself.** Never
   answer atelier questions by reading git repos or data directories:
   - `~/atelier/data/` is a **dev fixture tree** (a test canonical), and
     `~/atelier-app/data/` is the **live server volume** (container-owned).
     Never inspect, `git log`, or `cat` either, including `canonical.git`.
     "Which canonical is live?" is never your question — the API serves the
     same data authoritatively.
   - Do not probe for alternate key files or data copies. If auth setup below
     fails, **stop and report**; the user fixes secrets, agents don't search.
2. **Never inline, print, or commit the key.** Load it from the secrets file
   (below) only.
3. **Every mutation sends `base_sha`** (re-tip on conflict). No exceptions.
4. **Never guess routes or body fields.** Unknown fields on mutations are
   rejected (`400 INVALID_FIELD`). Routes/bodies not shown here require
   reading the gate's own contract first (step 2).

## 1. Auth — do this first, fail fast

The key lives in **exactly one file**: `~/infra-app/secrets.env`.

```bash
set -a; . ~/infra-app/secrets.env; set +a   # exports ATELIER_API_KEY
BASE=https://atelier.dihola.io:8787
curl -sS -H "Authorization: Bearer $ATELIER_API_KEY" "$BASE/v1/tip"
```

- `{"sha":"…"}` (HTTP 200) → authenticated as `dedalo43_atelier`. Proceed.
- File missing/unreadable, or a 401/network error → **stop and report the
  exact failure** ("secrets file missing", "401 from /v1/tip", …). Do **not**
  search the filesystem for other key files, do **not** fall back to reading
  local git data, do **not** guess.

There is no session: send `Authorization: Bearer $ATELIER_API_KEY` on every
request.

## 2. Version check — cheap, once per session

```bash
curl -sS "$BASE/v1/skill/changelog"
# → {"version":"2.3.0","deltas":[…]}
```

- `2.7.0` or above → this quickstart is current; proceed with step 3.
- **Higher** than what you last saw, or a delta touching what you're about to
  do → read the live playbook fully before acting:
  `curl -sS "$BASE/skill.md"` (canonical playbook, public) and, for exact
  schemas, `$BASE/api-docs/swagger.json`.

This replaces "read the whole playbook every session": the version check is
the required step; the full read is conditional.

## 3. Common reads

```bash
AUTH="Authorization: Bearer $ATELIER_API_KEY"

# list work (filter-first; do not dump the catalog)
curl -sS -H "$AUTH" "$BASE/v1/pieces?kind=work&status=Open&owner_set=true"
# useful filters: q=<summary substring> (case-insensitive), owner, team,
# due_before, limit/offset. Rows are slim by default — add
# &include=notes,events for full bodies, or read one piece:
curl -sS -H "$AUTH" "$BASE/v1/pieces/<id>"
```

Finding whether a repo/file/TODO is already tracked by a piece: list pieces
(`q=` filter or page through) and grep summaries and `links` fields for the
repo or path name — never derive the answer from local git.

## 4. Mutations — re-tip, then CAS

```bash
TIP=$(curl -sS -H "$AUTH" "$BASE/v1/tip" | python3 -c 'import json,sys;print(json.load(sys.stdin)["sha"])')
curl -sS -X POST -H "$AUTH" -H "content-type: application/json" \
  -d "{\"due_date\":\"2027-01-31\",\"base_sha\":\"$TIP\"}" \
  "$BASE/v1/work/flame-dowry-math/claim"
```

Several changes at once → `POST /v1/batch` (one commit, whole-bundle version
check; ops apply sequentially).

**Work remote-first**: network + the Bearer key are the only prerequisites.
The live playbook (`curl -sS $BASE/skill.md`) carries a **Cookbook** of
copy-pasteable raw-HTTP recipes for the common mutations (append-to-Notes
read-modify-write with `if_match`, CAS conflict recovery, create+claim
bundle, reopen, scope set/clear) — prefer those; they are the contract.
A task that is impossible without a host-local tool is a skill bug: report
it so the recipe lands in the served skill. Host conveniences (the local
wrapper `~/infra-app/bin/atelier`, MCP) are optional accelerators for the
common one-piece cases — never prerequisites.

Rules that get 400s if ignored: `base_sha` on every mutation (re-tip on
conflict); `notes_append` no longer exists (edit bodies via claim → PATCH
`notes`); no pushes to `main` (proposal refs via `POST /v1/proposals/promote`);
`duplicate` events append a `duplicated_by` link on the *target* piece and so
require edit rights there; "backlog" means `Open` + empty `owner`.

More 400-class traps, live-verified 2026-12-17: claiming a piece whose
`beneficiary` is empty fails `INVALID_PIECE` ("beneficiary is required when
owner is set") — claim ops/routes do not carry `beneficiary`, so bundle
`patch {beneficiary: "Nickname (actorId)"}` → `claim {due_date}` in one
`/v1/batch` (freeform nicknames should be resolvable: `"Name (actorId)"`);
`beneficiary`-only PATCH is allowed on unowned Open. PATCH `notes` REPLACES
the whole body (read first, append, send back — `confirm_empty` guards a
wipe); `beneficiary`/`success_criteria`/`summary` are whole-field replaces
too. From 2.4.0 every mutation/read response carries the fresh tip — echo it
as the next `base_sha` instead of re-tipping via GET.

Contract notes from recent releases: **2.6.0** added the optional piece field
`scope` (freeform string ≤200 chars, caller-defined meaning — lane/area/
project; create/PATCH/batch accept it, whole-field replace, `""` clears;
list filter `scope_set`). **2.5.0** made filesign intent strict: a signed
mutation must carry `envelope.claim` `{ type, statement }` and its
`claim.type` must fit the mutation (create/claim/patch → authorship|witness;
complete/communicate → declaration|approval|witness; abandon/duplicate/
unsatisfactory → declaration|witness; bundles → any but receipt; missing or
out-of-set → `400 INVALID_SIGNATURE`).

## 5. Rotation (operator-only)

Re-issue server-side (as dedalo47, on this host), then update the client
value in `~/infra-app/secrets.env` — never paste keys into this skill:

```bash
cd ~/atelier
./scripts/add-api-key.sh dedalo43_atelier --secrets-file ~/atelier-app/secrets/secrets.env
TARGET=main ./scripts/deploy-local-podman.sh --skip-ci --skip-enforce
```

`~/atelier-app/secrets/` is **server-side**: agents never read or write it.
