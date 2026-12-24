# Upgrading Recollect

How to upgrade a host application to a new Recollect version, with the
lessons learned from upgrading `ops_center` and `agent_forge` to v1.0.

## Host procedure

1. **Bump the dependency** in `mix.exs`:

   ```elixir
   {:recollect, "~> 1.0"}
   ```

   then `mix deps.get` (or `mix deps.update recollect`).

2. **Compile and run your tests** before touching the database:

   ```bash
   mix compile && MIX_ENV=test mix test
   ```

3. **Check schema drift** (see "Two drift checks" below):

   ```bash
   mix recollect.migration_status --tables
   ```

4. **Generate the additive mirror migration** for any upstream migrations
   your host does not have yet:

   ```bash
   mix recollect.gen.upgrade --from UPSTREAM_VERSION --to UPSTREAM_VERSION
   ```

   `--from` and `--to` are **upstream Recollect migration versions** (the
   `YYYYMMDDHHMMSS` prefixes in recollect's own `priv/repo/migrations`), not
   your host's mirror versions. Use the newest upstream version your schema
   already includes as `--from`; omit `--to` to default to the latest.

   Review the generated file in `priv/repo/migrations/`, then apply:

   ```bash
   mix ecto.migrate
   ```

5. **Smoke-test the new code path** on a running node:

   ```elixir
   Recollect.search("deploy", scope_id: scope, owner_id: owner, mode: :hybrid)
   ```

   Confirm you get `{:ok, context_pack}` back, and watch for
   `[:recollect, :search, :fallback]` telemetry when embeddings are disabled
   or vector recall is poor.

6. **Roll out canary-first** (one VM, watch logs and probes, then the rest).

## Two drift checks — pick the right one

`mix recollect.migration_status` has two modes, and choosing the wrong one
produces misleading output:

| Check | What it compares | Use it for |
|---|---|---|
| default (version files) | version-stamped migration files in `priv/repo/migrations` + `schema_migrations` vs the manifest | hosts that mirror upstream migrations **verbatim** with the same timestamps |
| `--tables` | tables the manifest creates vs tables that actually exist in the database | hosts that **bundle** upstream migrations under their own timestamps; production drift gates |

**Lesson from ops_center:** its schema was bundled under host-chosen
timestamps (e.g. `20261007150000_add_missing_recollect_schema.exs`), so the
version-file check reported all 22 upstream migrations as `missing` even
though most of the schema was present. That is expected for bundled mirrors —
`--tables` is the correct check there (it reported exactly which of the new
v1.0 tables were actually absent).

## What the generated mirror migration does

`mix recollect.gen.upgrade` emits a migration that:

- `Code.require_file`s each upstream migration from the dependency's
  `priv/repo/migrations` and calls it through an `apply_upstream/1` helper
  that dispatches to **`up/0` if it exists, otherwise `change/0`**. Upstream
  Recollect migrations use both styles — calling `.up()` directly fails on
  the many migrations that only define `change/0`.
- In `down`, **requires the upstream files again** before delegating.
  Rollback runs in a fresh process, so without the requires the upstream
  modules are not loaded, `function_exported?` returns `false`, and the
  rollback would silently no-op.
- Applies in dependency order (oldest first for `up`, newest first for `down`).

Re-running is guarded by Ecto's `schema_migrations` table; upstream DDL keeps
its original semantics (no extra `IF NOT EXISTS` wrapping is added).

## Rollback

- Revert the dependency pin (`mix.exs` + `mix.lock`) and redeploy.
- New Recollect schema is **additive** (new tables/columns), so no
  down-migration is needed to roll back application code. The generated
  mirror migration's `down` is available if you do want to drop the new
  tables.
- Runtime kill-switches for new retrieval behavior:
  `config :recollect, retrieval: [keyword_fallback: false]` and
  `config :recollect, retrieval: [rerank: false]`.

## v1.0.4 — keyword results no longer crash the context formatter

Before v1.0.4, the keyword fallback (`Vector.keyword_search_entries`)
selected `1.0 AS score`. Postgres types that literal `numeric`, so Postgrex
returned a `%Decimal{}`, and `Recollect.Search.ContextFormatter.format/1`
raised `ArithmeticError` (`bad argument in arithmetic expression`) on the
first keyword entry. Every search that returned keyword-fallback entries
crashed when formatted. A host with no embedding provider configured
(`credentials_fn` returning `:disabled`) searches keyword-only, so for it
that was every search. The bug is older than v1.0.3; v1.0.1 has it too.

v1.0.4:

- the Postgres keyword query selects `1.0::float8 AS score`, so keyword
  entries carry a float like vector entries do (SQLite already returned a
  float);
- `ContextFormatter` formats a float, an integer or a `Decimal` score, and
  anything else as `0.0`, so one odd row can no longer crash a whole context
  pack.

No migration and no API change. Hosts that wrapped `format/1` in a rescue can
keep it.

## v1.0.3 — embedding-provider failures degrade instead of raising

Before v1.0.3, `Recollect.Search.search/2` pattern-matched
`Vector.search/2` against `{:ok, results}`. When the embedding provider
failed (HTTP 402 "Insufficient credits", 429 rate limits, timeouts, DNS),
`Vector.search/2` returned `{:error, reason}` and search raised a
`MatchError` into the caller — in AgentForge that crashed the agent run.
v1.0.3 changes search to:

- rescue/catch vector-search errors and degrade to the keyword fallback
  (`resolved_mode: :keyword_fallback`) instead of raising; results may be
  empty, but the call still returns `{:ok, context_pack}`;
- emit `[:recollect, :search, :vector, :error]` with `%{reason: ...}`, plus
  the existing `[:recollect, :search, :fallback]` event with
  `reason: :embedding_error`;
- allow `owner_id: nil` in keyword searches, so entries written without an
  owner (AgentForge memory) are matched by `scope_id` alone.

Hosts that added their own rescue around search can keep it; this makes the
degraded behavior part of the library. The existing kill switch still
applies: `config :recollect, retrieval: [keyword_fallback: false]` disables
the keyword leg, and search then returns no items on provider failure —
still without raising.

Two other bugs fixed in v1.0.3:

- **Git learner dropped multi-line commits:** `Recollect.Learner.Git`
  previously split `git log` output on `\n` and `|`, so any commit with a
  multi-line body (or a `|` in its message) failed to parse and was silently
  skipped by `Learning.Pipeline.run/1`. It now uses ASCII unit/record
  separators, so multi-line commit messages are learned normally.
- **Migration manifest versions:** `add_document_summary_embedding`
  (`20260903000002`) and `add_relation_triplet_embedding` (`20260903000003`)
  carried `20260903000001` in `priv/recollect_migrations.manifest.json`,
  which broke `mix recollect.gen.upgrade` ranges spanning them. Hosts that
  already mirror those migrations can leave their schemas as-is; hosts
  generating a new upgrade mirror should use `1.0.3`.

## Gotchas hit during the v1.0 upgrade

- **Partially-applied mirrors:** a host's generator output or earlier hand
  mirror may already include SOME of a migration's columns/tables. Upstream
  migrations are all-or-nothing, so before applying the generated mirror,
  check which objects already exist and remove the migrations you do not
  need — otherwise you hit `duplicate_column`/`already exists` errors. Two
  real examples from the home upgrade:
    * `20250407000000_add_memory_enhancements` adds `half_life_days`,
      `pinned`, `emotional_valence`, `schema_fit`, `outcome_score`,
      `confidence_state` — all of which the generator already created.
    * `20261108010000_add_entry_lifecycle_fields` adds `memory_level`,
      `stability`, `epistemic`, `valid_from/to`, `verified_at`,
      `verification`, `version`, `deleted_at` — a different column set.
      Do not confuse the two: checking for `half_life_days` tells you
      nothing about `memory_level`/`deleted_at`.
  Check tables with `mix recollect.migration_status --tables` and columns
  with `information_schema.columns` before trimming the generated file.
- **Postgrex parameter types:** new search SQL uses binary UUIDs
  (`uuid_to_bin/1`) for `uuid` columns and interpolates
  `LIMIT` as a literal integer — parameterized `LIMIT $n` fails with
  "could not determine data type of parameter".
- **String-keyed rows:** results from the internal `row_to_map/2` helper use
  string keys. Anything that consumes them with atom keys (e.g. `item.id`,
  `Map.get(item, :id)`) silently fails — use `item["id"] || item[:id]`.
- **`mix recollect.migration_status` starts the app** (`Mix.Task.run("app.start")`)
  so the host Repo is running; expect your app's normal startup logs before
  the report.
- **Smoke expectation with an empty scope:** `Recollect.search(...,
  mode: :hybrid)` returns `items: []` and `resolved_mode: :both` when
  embeddings are enabled but the scope has no entries — the keyword fallback
  ran alongside vector search and found nothing, which is correct behavior,
  not an error.
