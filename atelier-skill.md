# Moved

This quickstart moved to
[`.opencode/skills/atelier/SKILL.md`](.opencode/skills/atelier/SKILL.md),
where it is registered as an OpenCode skill (ID `atelier`, alongside
`maintenance-run`): the sync script (`sync-opencode-client-weekly.sh`)
injects `${INFRA_REPO}/.opencode/skills` as a global `skills[]` source in
`~/.config/opencode/opencode.json` on every apply (override with
`OPENCODE_SKILLS_DIR`), so agents load it automatically with `@atelier` or
the `skill` tool from any working directory on this host.

This stub remains only so old references (`../infra/atelier-skill.md`) resolve.
Safe to delete once nothing references it.
