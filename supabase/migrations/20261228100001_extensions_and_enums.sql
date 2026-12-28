-- Tear v1 -> gold: Extensions, Enums, and Immutable Helpers
-- Migration 001

CREATE SCHEMA IF NOT EXISTS extensions;
GRANT USAGE ON SCHEMA extensions TO anon, authenticated, service_role;

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;

-- 15 Enums per docs/contract.md section 5.1
CREATE TYPE public.ticket_type AS ENUM (
  'film_show',
  'food_place',
  'event_gig',
  'product_book_link',
  'travel_stay',
  'activity_exp',
  'custom'
);

CREATE TYPE public.ticket_status AS ENUM (
  'saved',
  'planned',
  'torn',
  'archived'
);

CREATE TYPE public.ticket_visibility AS ENUM (
  'private',
  'followers',
  'public'
);

CREATE TYPE public.capture_source AS ENUM (
  'screenshot',
  'paste_image',
  'url',
  'manual',
  'saved_from_post'
);

CREATE TYPE public.user_role AS ENUM (
  'user',
  'moderator',
  'admin'
);

CREATE TYPE public.theme_pref AS ENUM (
  'system',
  'light',
  'dark'
);

CREATE TYPE public.follow_status AS ENUM (
  'accepted',
  'pending'
);

CREATE TYPE public.plan_status AS ENUM (
  'proposed',
  'confirmed',
  'completed',
  'cancelled'
);

CREATE TYPE public.rsvp_status AS ENUM (
  'pending',
  'going',
  'maybe',
  'declined'
);

CREATE TYPE public.report_target_type AS ENUM (
  'post',
  'comment',
  'ticket',
  'profile',
  'plan'
);

CREATE TYPE public.report_reason AS ENUM (
  'spam',
  'harassment',
  'nsfw',
  'scam',
  'copyright',
  'self_harm',
  'other'
);

CREATE TYPE public.report_status AS ENUM (
  'open',
  'reviewing',
  'actioned',
  'dismissed'
);

CREATE TYPE public.mod_action_type AS ENUM (
  'hide',
  'unhide',
  'warn',
  'suspend',
  'ban',
  'dismiss',
  'delete_content'
);

CREATE TYPE public.notification_kind AS ENUM (
  'follow',
  'follow_request',
  'follow_accepted',
  'like',
  'comment',
  'reply',
  'save_ticket',
  'plan_invite',
  'plan_rsvp',
  'plan_update',
  'streak_milestone',
  'stamp_earned',
  'mod_action',
  'system'
);

CREATE TYPE public.reminder_channel AS ENUM (
  'local',
  'push'
);

-- Immutable helper for generated tsvector column on tickets.tags
CREATE OR REPLACE FUNCTION public.immutable_tags_to_text(p_tags text[])
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT pg_catalog.coalesce(pg_catalog.array_to_string(p_tags, ' '), '');
$$;

-- Opaque base64url cursor helpers for deterministic keyset pagination
CREATE OR REPLACE FUNCTION public.encode_cursor(p_ts timestamptz, p_id uuid)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT pg_catalog.rtrim(
    pg_catalog.replace(
      pg_catalog.replace(
        pg_catalog.encode(
          pg_catalog.convert_to(
            pg_catalog.jsonb_build_object('t', p_ts, 'id', p_id)::text,
            'UTF8'
          ),
          'base64'
        ),
        '+', '-'
      ),
      '/', '_'
    ),
    '='
  );
$$;

CREATE OR REPLACE FUNCTION public.encode_score_cursor(p_score double precision, p_id uuid)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT pg_catalog.rtrim(
    pg_catalog.replace(
      pg_catalog.replace(
        pg_catalog.encode(
          pg_catalog.convert_to(
            pg_catalog.jsonb_build_object('s', p_score, 'id', p_id)::text,
            'UTF8'
          ),
          'base64'
        ),
        '+', '-'
      ),
      '/', '_'
    ),
    '='
  );
$$;

CREATE OR REPLACE FUNCTION public.decode_cursor(p_cursor text)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = ''
AS $$
DECLARE
  v_b64 text;
  v_pad int;
BEGIN
  IF p_cursor IS NULL OR pg_catalog.btrim(p_cursor) = '' THEN
    RETURN NULL;
  END IF;
  v_b64 := pg_catalog.replace(pg_catalog.replace(p_cursor, '-', '+'), '_', '/');
  v_pad := (4 - (pg_catalog.length(v_b64) % 4)) % 4;
  IF v_pad > 0 THEN
    v_b64 := v_b64 || pg_catalog.repeat('=', v_pad);
  END IF;
  RETURN pg_catalog.convert_from(pg_catalog.decode(v_b64, 'base64'), 'UTF8')::jsonb;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'Invalid pagination cursor' USING ERRCODE = '22023';
END;
$$;
