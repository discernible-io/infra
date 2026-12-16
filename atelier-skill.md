# Atelier — dedalo43 (agent skill)

How to talk to the atelier gate API from this host. This file is committable:
it contains **no secrets**. The bearer key lives in `~/infra-app/secrets.env`
(host-local, mode `600`, gitignored — also blocked by this repo's `.gitignore`
`secrets.env` rule).

Actor: **`dedalo43_atelier`** (sole key issued for this host; issued 2026-12-16).
Authority: atelier piece `flame-dowry-math` · gate: `https://atelier.dihola.io:8787`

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

# read the gate's agent playbook (public)
curl -sS "$BASE/skill.md" | head -40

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
