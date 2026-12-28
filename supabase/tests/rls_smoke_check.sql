-- Tear v1 -> gold: Schema, RLS & RPC Verification Smoke Checks
-- Run after applying all migrations (e.g., via psql or Supabase SQL Editor)

-- 1. Verify all 15 enums exist
SELECT count(*) AS enum_count
FROM pg_type t
JOIN pg_namespace n ON n.oid = t.typnamespace
WHERE n.nspname = 'public'
  AND t.typtype = 'e'
  AND t.typname IN (
    'ticket_type', 'ticket_status', 'ticket_visibility', 'capture_source',
    'user_role', 'theme_pref', 'follow_status', 'plan_status',
    'rsvp_status', 'report_target_type', 'report_reason', 'report_status',
    'mod_action_type', 'notification_kind', 'reminder_channel'
  );

-- 2. Verify all 26 tables exist AND have RLS enabled
SELECT count(*) AS rls_enabled_table_count
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'r'
  AND c.relrowsecurity = true
  AND c.relname IN (
    'profiles', 'collections', 'tickets', 'collection_items', 'ticket_media', 'ticket_reminders',
    'follows', 'blocks', 'mutes', 'posts', 'post_likes', 'post_comments', 'saved_tickets',
    'plans', 'plan_invites', 'plan_messages', 'streaks', 'stamps', 'spinner_spins',
    'notifications', 'reports', 'user_hidden_items', 'moderation_actions', 'rate_limits',
    'share_cards', 'device_push_tokens'
  );

-- 3. Verify all 5 storage buckets exist with expected public flags
SELECT id, public, file_size_limit, allowed_mime_types
FROM storage.buckets
WHERE id IN ('raw-captures', 'ticket-images', 'post-media', 'avatars', 'share-cards')
ORDER BY id;

-- 4. Verify all 14 contract RPCs + helpers exist
SELECT p.proname
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
    'tear_ticket', 'save_ticket_from_post', 'toggle_like', 'create_report',
    'resolve_share_card', 'mod_resolve_report', 'search_tickets', 'search_people',
    'get_profile_by_handle', 'get_feed', 'pick_random_ticket', 'join_plan_by_code',
    'mark_notifications_read', 'consume_rate_limit',
    'is_blocked', 'is_follower', 'is_moderator', 'can_view_post'
  )
ORDER BY p.proname;

-- 5. Verify consume_rate_limit is NOT executable by anon or authenticated
SELECT
  has_function_privilege('anon', 'public.consume_rate_limit(text, int, int)', 'EXECUTE') AS anon_can_rate_limit,
  has_function_privilege('authenticated', 'public.consume_rate_limit(text, int, int)', 'EXECUTE') AS auth_can_rate_limit,
  has_function_privilege('service_role', 'public.consume_rate_limit(text, int, int)', 'EXECUTE') AS service_can_rate_limit;
