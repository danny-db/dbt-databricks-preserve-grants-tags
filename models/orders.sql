-- Example model demonstrating the pattern.
--
-- `use_safer_relation_operations` rebuilds the table via a staging-swap
-- (create staging -> drop original -> rename in). The result is a NEW Unity
-- Catalog object with no grants or tags by default, so any grants/tags applied
-- out-of-band would be lost. The two hooks below preserve them:
--   pre_hook  -> capture direct grants + table/column tags into a session temp table
--   post_hook -> reapply them to the rebuilt object
--
-- Add these two hooks to any table model where you use safer relation operations.

{{ config(
    materialized='table',
    file_format='delta',
    use_safer_relation_operations=true,
    pre_hook="{{ uc_capture_metadata() }}",
    post_hook="{{ uc_restore_metadata() }}"
) }}

select * from (values
  (1, 'a@example.com'),
  (2, 'b@example.com')
) as t(id, email)
