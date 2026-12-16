# Atelier — dedalo43 (agent skill)

How to talk to the atelier gate API from this host. This file is committable:
it contains **no secrets**. The bearer key lives in `~/infra-app/secrets.env`
(host-local, mode `600`, gitignored — also blocked by this repo's `.gitignore`
`secrets.env` rule).

Actor: **`dedalo43_atelier`** (sole key issued for this host; issued 2026-12-16).
Authority: atelier piece `flame-dowry-math` · gate: `https://atelier.dihola.io:8787`

## Read the gate's own playbook before using the API

This file is only a host quickstart — the gate is the authority. Before your
first call of a session (and before any mutation you have not made recently),
read the live playbook and contract:

```bash
curl -sS https://atelier.dihola.io:8787/skill.md                # canonical agent playbook (public)
curl -sS https://atelier.dihola.io:8787/api-docs/swagger.json   # exact request/response schemas (public)
curl -sS https://atelier.dihola.io:8787/v1/skill/changelog      # deployed deltas for this binary
```

- Refuse a cached `skill.md` below **2.3.0**.
- Do not guess routes or body fields: unknown fields on mutations are
  rejected (`400 INVALID_FIELD`), and some semantics are easy to miss from a
  quickstart alone (e.g. `duplicate` events append a `duplicated_by` link on
  the *target* piece, so they require edit rights on the target too —
  CC-0005; "backlog" means `Open` + empty `owner`; priority = earlier
  `due_date`).
- If this file and `skill.md` disagree, `skill.md` wins — then fix this file.

## API key

Never inline it. Load it from the secrets file:

```bash
set -a; . ~/infra-app/secrets.env; set +a   # exports ATELIER_API_KEY
```

There is no session: authentication = `Authorization: Bearer $ATELIER_API_KEY`
on every request.

## Common calls

```bash
BASE=https://atelier.dihola.io:8787
AUTH="Authorization: Bearer $ATELIER_API_KEY"

# identity check (200 = logged in as dedalo43_atelier)
curl -sS -H "$AUTH" "$BASE/v1/tip"
# → {"sha":"<tip>"}

# read the gate's agent playbook (public) — fully, before any mutation
curl -sS "$BASE/skill.md"

# list open work
curl -sS -H "$AUTH" "$BASE/v1/pieces?kind=work&status=Open&owner_set=true"

# read one piece
curl -sS -H "$AUTH" "$BASE/v1/pieces/flame-dowry-math"

# mutate: ALWAYS re-tip first, send base_sha (CAS)
TIP=$(curl -sS -H "$AUTH" "$BASE/v1/tip" | python3 -c 'import json,sys;print(json.load(sys.stdin)["sha"])')
curl -sS -X POST -H "$AUTH" -H "content-type: application/json" \
  -d "{\"due_date\":\"2027-01-31\",\"base_sha\":\"$TIP\"}" \
  "$BASE/v1/work/flame-dowry-math/claim"
```

Rules that get you 400s if ignored: `base_sha` on every mutation (re-tip on
conflict), `notes_append` no longer exists (edit bodies via claim → PATCH
`notes`), no pushes to `main` (proposal refs via `POST /v1/proposals/promote`).

## Rotation

Re-issue server-side (on the atelier host, as dedalo47), then update the value
in `~/infra-app/secrets.env` — do not paste keys into this file:

```bash
cd ~/atelier
./scripts/add-api-key.sh dedalo43_atelier --secrets-file ~/atelier-app/secrets/secrets.env
TARGET=main ./scripts/deploy-local-podman.sh --skip-ci --skip-enforce
```
