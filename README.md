# Preserve Unity Catalog Grants & Tags across a dbt Full-Refresh

When a dbt model uses **`use_safer_relation_operations`** (the staging‑swap rebuild), each
run produces a **new** Unity Catalog object that has **no grants or tags by default** — so any
grants and tags applied out‑of‑band are lost. This project preserves them **entirely inside dbt**:
a **pre‑hook captures** the grants + tags and a **post‑hook reapplies** them to the rebuilt object.
It ships as a Databricks **Asset Bundle (DAB)** that deploys a Job with a **dbt task**.

![Architecture](docs/architecture.png)

> **When you need this:** only if you use `use_safer_relation_operations` (staging‑swap). A plain
> atomic `CREATE OR REPLACE TABLE` already **preserves** grants, tags, row filters and column masks
> natively — if you don't need the swap's near‑zero‑downtime, prefer that and you won't need this at all.

## How it works

1. **pre‑hook `uc_capture_metadata()`** — before the rebuild, reads the table's **direct** grants
   (`information_schema.table_privileges` where `inherited_from = 'NONE'`) and table/column tags
   (`information_schema.table_tags` / `column_tags`) into a **session temporary table**.
2. **rebuild** (`use_safer_relation_operations`) — create staging → drop original → rename in → a
   new UC object with an empty ACL and no tags.
3. **post‑hook `uc_restore_metadata()`** — reads the temp table and reapplies grants (`GRANT …`) and
   tags (`ALTER TABLE … SET TAGS`) to the rebuilt object.

dbt runs the pre‑hook, the rebuild, and the post‑hook in **one session**, so the temp table created
in the pre‑hook is visible in the post‑hook and **auto‑drops** when the session ends — no persistent
state, no cleanup.

## Repo layout

| Path | What |
|---|---|
| `models/orders.sql` | Example model wiring the two hooks + `use_safer_relation_operations` |
| `macros/uc_preserve_metadata.sql` | `uc_capture_metadata` (pre‑hook) + `uc_restore_metadata` (post‑hook) |
| `databricks.yml` | Databricks Asset Bundle defining the dbt‑task Job |
| `profiles.yml.example` | For local dbt runs only — **not** needed for the bundle |
| `docs/architecture.png` | Diagram of the pattern |

## Prerequisites

- A Unity Catalog workspace and a SQL warehouse.
- **Databricks SQL / DBR 18.1+** (session temporary tables) and **dbt‑databricks ≥ 1.10**.
- Databricks CLI with Asset Bundle support, authenticated to your workspace (a config profile).
- The deploying identity needs `MANAGE`/ownership on the target tables (and `APPLY_TAG` for governed tags).

## Deploy with a Databricks Asset Bundle

```bash
# 1) Deploy the Job (uses your CLI profile for host + auth)
databricks bundle deploy -t dev -p <your-profile> \
  --var warehouse_id=<sql_warehouse_id> \
  --var catalog=<catalog> \
  --var schema=<schema>

# 2) Run it
databricks bundle run preserve_grants_tags -t dev -p <your-profile> \
  --var warehouse_id=<sql_warehouse_id> \
  --var catalog=<catalog> \
  --var schema=<schema>
```

The bundle uploads the dbt project to your workspace and creates a Job named
**`preserve-uc-grants-tags`** whose dbt task runs `dbt run --full-refresh` on serverless compute.

## Verify grants & tags survived

```sql
SHOW GRANTS ON TABLE <catalog>.<schema>.orders;

SELECT tag_name, tag_value FROM system.information_schema.table_tags
  WHERE catalog_name = '<catalog>' AND schema_name = '<schema>' AND table_name = 'orders';

SELECT column_name, tag_name, tag_value FROM system.information_schema.column_tags
  WHERE catalog_name = '<catalog>' AND schema_name = '<schema>' AND table_name = 'orders';
```

## Apply to your own models

Add the two hooks to any `table` model that uses `use_safer_relation_operations`:

```sql
{{ config(
    materialized='table',
    use_safer_relation_operations=true,
    pre_hook="{{ uc_capture_metadata() }}",
    post_hook="{{ uc_restore_metadata() }}"
) }}
```

## Caveats

- Preserves **direct** table grants and table/column tags (governed & non‑governed). Does **not**
  preserve ownership, grant‑option, row filters, or column masks.
- Reapplies tags with `ALTER TABLE … SET TAGS` — **not** `SET TAG ON …` (rejected on Databricks SQL).
- Captures direct grants with `inherited_from = 'NONE'` (a **string**, not `NULL`).
- If a rebuild drops a column carrying a **governed** tag, Unity Catalog blocks that column drop —
  unset the governed tag first.

## Local development (optional)

For running dbt from your laptop (not needed for the bundle): copy `profiles.yml.example` to
`~/.dbt/profiles.yml`, set `DBT_HOST` / `DBT_HTTP_PATH` / `DBT_TOKEN` / `DBT_CATALOG` / `DBT_SCHEMA`,
then `dbt run --full-refresh`.

## Status

Validated end‑to‑end on Databricks (dbt‑databricks 1.12.4, serverless SQL): a `dbt run --full-refresh`
through the safer‑ops staging‑swap rebuilds the table (new object) while the hooks preserve the grant,
the table tag, and both column tags — including a governed tag. The DAB deployment (`bundle deploy` +
`bundle run`) was verified reproducibly.
