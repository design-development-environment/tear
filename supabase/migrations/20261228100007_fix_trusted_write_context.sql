-- Tear v1 -> gold: Ensure is_trusted_write_context() never returns NULL in 3-valued SQL logic
-- Migration 007

CREATE OR REPLACE FUNCTION public.is_trusted_write_context()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT coalesce(
    (
      current_user IN ('postgres', 'supabase_admin', 'service_role')
      OR coalesce(pg_catalog.current_setting('role', true), '') = 'service_role'
      OR coalesce(pg_catalog.current_setting('app.bypass_column_guards', true), '') = 'on'
    ),
    false
  );
$$;
