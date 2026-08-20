{#
  Preserve Unity Catalog grants + tags across a dbt rebuild that uses
  use_safer_relation_operations (the staging-swap → a NEW UC object with no grants/tags
  by default). pre_hook captures the current metadata; post_hook reapplies it.

  HANDOFF = a session-scoped TEMPORARY TABLE. dbt runs the pre-hook, the rebuild, and the
  post-hook in ONE session, so a temp table created in the pre-hook is visible in the
  post-hook and auto-drops when the session ends (no persistent object, no cleanup).
  Requires Databricks SQL / DBR 18.1+ (temporary tables) and dbt-databricks >= 1.10.

  Notes:
    * Tags are reapplied with ALTER TABLE ... SET TAGS (idempotent). Do NOT use
      `SET TAG ON TABLE/COLUMN` — it is not accepted on Databricks SQL.
    * Direct grants are captured from information_schema.table_privileges WHERE
      inherited_from = 'NONE' (a STRING, not NULL) — `IS NULL` would capture zero grants.
    * Preserves DIRECT table grants + table/column tags (governed & non-governed) only.
      Does NOT preserve ownership, grant-option, row filters, or column masks.
    * The running identity needs MANAGE/owner on the table, and APPLY_TAG for governed tags.
#}

{% macro uc_capture_metadata() %}
  {% if not execute %}{{ return('') }}{% endif %}
  {% set cat = this.database %}{% set sch = this.schema %}{% set tbl = this.identifier %}

  {# session-scoped handoff table (pre-hook -> post-hook, same session) #}
  {% do run_query("CREATE OR REPLACE TEMP TABLE uc_meta_handoff (kind STRING, k1 STRING, k2 STRING, k3 STRING)") %}

  {# first-ever build: table doesn't exist yet, nothing to capture (handoff stays empty) #}
  {% if load_relation(this) is none %}
    {% do log('uc_capture_metadata: ' ~ this ~ ' does not exist yet, nothing to capture', info=true) %}
    {{ return('') }}
  {% endif %}

  {% set g = run_query(
      "SELECT grantee, privilege_type FROM system.information_schema.table_privileges "
      ~ "WHERE table_catalog='" ~ cat ~ "' AND table_schema='" ~ sch ~ "' AND table_name='" ~ tbl
      ~ "' AND inherited_from='NONE'") %}
  {% if g %}{% for r in g.rows %}
    {% do run_query("INSERT INTO uc_meta_handoff VALUES ('grant','" ~ r[0] ~ "','" ~ (r[1]|string) ~ "',NULL)") %}
  {% endfor %}{% endif %}

  {% set tt = run_query("SELECT tag_name, tag_value FROM system.information_schema.table_tags "
      ~ "WHERE catalog_name='" ~ cat ~ "' AND schema_name='" ~ sch ~ "' AND table_name='" ~ tbl ~ "'") %}
  {% if tt %}{% for r in tt.rows %}
    {% do run_query("INSERT INTO uc_meta_handoff VALUES ('ttag','" ~ r[0] ~ "','"
        ~ (r[1] if r[1] is not none else '') ~ "',NULL)") %}
  {% endfor %}{% endif %}

  {% set ct = run_query("SELECT column_name, tag_name, tag_value FROM system.information_schema.column_tags "
      ~ "WHERE catalog_name='" ~ cat ~ "' AND schema_name='" ~ sch ~ "' AND table_name='" ~ tbl ~ "'") %}
  {% if ct %}{% for r in ct.rows %}
    {% do run_query("INSERT INTO uc_meta_handoff VALUES ('ctag','" ~ r[0] ~ "','" ~ r[1] ~ "','"
        ~ (r[2] if r[2] is not none else '') ~ "')") %}
  {% endfor %}{% endif %}

  {% do log('uc_capture_metadata: captured grants+tags into temp table for ' ~ this, info=true) %}
  {{ return('') }}
{% endmacro %}

{% macro uc_restore_metadata() %}
  {% if not execute %}{{ return('') }}{% endif %}
  {% set rows = run_query("SELECT kind, k1, k2, k3 FROM uc_meta_handoff") %}
  {% if rows %}{% for r in rows.rows %}
    {% if r[0] == 'grant' %}
      {% do run_query("GRANT " ~ r[2] ~ " ON TABLE " ~ this ~ " TO `" ~ r[1] ~ "`") %}
    {% elif r[0] == 'ttag' %}
      {% do run_query("ALTER TABLE " ~ this ~ " SET TAGS ('" ~ r[1] ~ "' = '" ~ r[2] ~ "')") %}
    {% elif r[0] == 'ctag' %}
      {% do run_query("ALTER TABLE " ~ this ~ " ALTER COLUMN " ~ r[1]
          ~ " SET TAGS ('" ~ r[2] ~ "' = '" ~ r[3] ~ "')") %}
    {% endif %}
  {% endfor %}{% endif %}
  {% do log('uc_restore_metadata: restored grants+tags for ' ~ this, info=true) %}
  {{ return('') }}
{% endmacro %}
