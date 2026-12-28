-- Tear v1 -> gold: Core, Social, Engagement, Safety & Infra Tables (26 tables)
-- Migration 002

-- 1. public.profiles
CREATE TABLE public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  handle extensions.citext UNIQUE NOT NULL CHECK (handle::text ~ '^[a-z0-9_]{3,24}$'),
  display_name text NOT NULL CHECK (char_length(btrim(display_name)) BETWEEN 1 AND 50),
  bio text NOT NULL DEFAULT '' CHECK (char_length(bio) <= 240),
  avatar_path text NULL CHECK (avatar_path IS NULL OR char_length(avatar_path) <= 512),
  role public.user_role NOT NULL DEFAULT 'user',
  is_private_account boolean NOT NULL DEFAULT false,
  is_suspended boolean NOT NULL DEFAULT false,
  verified_badge boolean NOT NULL DEFAULT false,
  theme_pref public.theme_pref NOT NULL DEFAULT 'system',
  reduced_motion_override boolean NULL,
  haptics_enabled boolean NOT NULL DEFAULT true,
  sound_enabled boolean NOT NULL DEFAULT true,
  locale text NOT NULL DEFAULT 'en' CHECK (char_length(locale) BETWEEN 2 AND 16),
  timezone text NOT NULL DEFAULT 'UTC' CHECK (char_length(timezone) BETWEEN 1 AND 64),
  notification_prefs jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(notification_prefs) = 'object'),
  onboarding_completed_at timestamptz NULL,
  ai_disclosure_accepted_at timestamptz NULL,
  followers_count int NOT NULL DEFAULT 0 CHECK (followers_count >= 0),
  following_count int NOT NULL DEFAULT 0 CHECK (following_count >= 0),
  posts_count int NOT NULL DEFAULT 0 CHECK (posts_count >= 0),
  torn_count int NOT NULL DEFAULT 0 CHECK (torn_count >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX profiles_handle_trgm_idx ON public.profiles USING gin ((handle::text) extensions.gin_trgm_ops);
CREATE INDEX profiles_name_trgm_idx ON public.profiles USING gin (display_name extensions.gin_trgm_ops);

-- 2. public.collections (v2/gold boards & stacks)
CREATE TABLE public.collections (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 60),
  slug text NOT NULL CHECK (slug ~ '^[a-z0-9-]{1,64}$'),
  description text NOT NULL DEFAULT '' CHECK (char_length(description) <= 240),
  visibility public.ticket_visibility NOT NULL DEFAULT 'private',
  cover_ticket_id uuid NULL,
  item_count int NOT NULL DEFAULT 0 CHECK (item_count >= 0),
  sort_order int NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (owner_id, slug)
);

CREATE INDEX collections_owner_sort_idx ON public.collections (owner_id, sort_order ASC, created_at DESC);

-- 3. public.tickets
CREATE TABLE public.tickets (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  type public.ticket_type NOT NULL DEFAULT 'custom',
  status public.ticket_status NOT NULL DEFAULT 'saved',
  visibility public.ticket_visibility NOT NULL DEFAULT 'private',
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 140),
  subtitle text NULL CHECK (subtitle IS NULL OR char_length(subtitle) <= 140),
  summary text NULL CHECK (summary IS NULL OR char_length(summary) <= 500),
  place_name text NULL CHECK (place_name IS NULL OR char_length(place_name) <= 120),
  address text NULL CHECK (address IS NULL OR char_length(address) <= 240),
  city text NULL CHECK (city IS NULL OR char_length(city) <= 80),
  lat double precision NULL CHECK (lat IS NULL OR (lat >= -90 AND lat <= 90)),
  lng double precision NULL CHECK (lng IS NULL OR (lng >= -180 AND lng <= 180)),
  event_date timestamptz NULL,
  event_end_date timestamptz NULL,
  timezone text NULL CHECK (timezone IS NULL OR char_length(timezone) BETWEEN 1 AND 64),
  source_kind public.capture_source NOT NULL DEFAULT 'manual',
  source_url text NULL CHECK (source_url IS NULL OR (source_url ~* '^https?://[^\s]+$' AND char_length(source_url) <= 2048)),
  image_path text NULL CHECK (image_path IS NULL OR char_length(image_path) <= 512),
  thumb_path text NULL CHECK (thumb_path IS NULL OR char_length(thumb_path) <= 512),
  image_aspect real NULL CHECK (image_aspect IS NULL OR image_aspect > 0),
  image_blurhash text NULL CHECK (image_blurhash IS NULL OR char_length(image_blurhash) <= 128),
  barcode_code text NOT NULL DEFAULT ('TR-' || upper(substr(replace(pg_catalog.gen_random_uuid()::text, '-', ''), 1, 8))),
  color_accent text NULL CHECK (color_accent IS NULL OR color_accent ~ '^#[0-9A-Fa-f]{6}$'),
  tags text[] NOT NULL DEFAULT '{}' CHECK (cardinality(tags) <= 12),
  meta jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(meta) = 'object' AND octet_length(meta::text) <= 8192),
  private_notes text NULL CHECK (private_notes IS NULL OR char_length(private_notes) <= 2000),
  ai_confidence real NULL CHECK (ai_confidence IS NULL OR (ai_confidence >= 0 AND ai_confidence <= 1)),
  ai_model text NULL CHECK (ai_model IS NULL OR char_length(ai_model) <= 128),
  ai_mode text NULL CHECK (ai_mode IS NULL OR ai_mode IN ('live', 'mock')),
  ai_extracted_at timestamptz NULL,
  torn_at timestamptz NULL,
  torn_rating smallint NULL CHECK (torn_rating IS NULL OR (torn_rating BETWEEN 1 AND 5)),
  torn_note text NULL CHECK (torn_note IS NULL OR char_length(torn_note) <= 500),
  torn_stamp_style text NULL CHECK (torn_stamp_style IS NULL OR char_length(torn_stamp_style) <= 48),
  saved_from_post_id uuid NULL,
  saved_from_owner_id uuid NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  collection_id uuid NULL REFERENCES public.collections(id) ON DELETE SET NULL,
  price_cents int NULL CHECK (price_cents IS NULL OR price_cents >= 0),
  currency text NULL CHECK (currency IS NULL OR currency ~ '^[A-Z]{3}$'),
  sort_order int NOT NULL DEFAULT 0,
  repeat_rule text NULL CHECK (repeat_rule IS NULL OR char_length(repeat_rule) <= 256),
  is_hidden_by_mod boolean NOT NULL DEFAULT false,
  search_tsv tsvector GENERATED ALWAYS AS (
    setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
    setweight(to_tsvector('english', coalesce(place_name, '') || ' ' || coalesce(city, '')), 'B') ||
    setweight(to_tsvector('english', coalesce(summary, '') || ' ' || coalesce(subtitle, '')), 'C') ||
    setweight(to_tsvector('english', public.immutable_tags_to_text(tags)), 'D')
  ) STORED,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.collections
  ADD CONSTRAINT collections_cover_ticket_id_fkey
  FOREIGN KEY (cover_ticket_id) REFERENCES public.tickets(id) ON DELETE SET NULL;

CREATE INDEX tickets_owner_created_idx ON public.tickets (owner_id, created_at DESC, id DESC);
CREATE INDEX tickets_owner_type_status_idx ON public.tickets (owner_id, type, status, created_at DESC);
CREATE INDEX tickets_owner_event_date_idx ON public.tickets (owner_id, event_date);
CREATE INDEX tickets_tags_gin_idx ON public.tickets USING gin (tags);
CREATE INDEX tickets_search_tsv_gin_idx ON public.tickets USING gin (search_tsv);
CREATE INDEX tickets_city_idx ON public.tickets (city) WHERE city IS NOT NULL;

-- 4. public.collection_items (v2/gold)
CREATE TABLE public.collection_items (
  collection_id uuid NOT NULL REFERENCES public.collections(id) ON DELETE CASCADE,
  ticket_id uuid NOT NULL REFERENCES public.tickets(id) ON DELETE CASCADE,
  position int NOT NULL DEFAULT 0,
  added_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (collection_id, ticket_id)
);

-- 5. public.ticket_media (v2/gold multi-photo gallery)
CREATE TABLE public.ticket_media (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  ticket_id uuid NOT NULL REFERENCES public.tickets(id) ON DELETE CASCADE,
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  storage_path text NOT NULL CHECK (char_length(storage_path) <= 512),
  thumb_path text NULL CHECK (thumb_path IS NULL OR char_length(thumb_path) <= 512),
  width int NULL CHECK (width IS NULL OR width > 0),
  height int NULL CHECK (height IS NULL OR height > 0),
  blurhash text NULL CHECK (blurhash IS NULL OR char_length(blurhash) <= 128),
  position int NOT NULL DEFAULT 0,
  is_cover boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ticket_media_ticket_pos_idx ON public.ticket_media (ticket_id, position ASC);

-- 6. public.ticket_reminders
CREATE TABLE public.ticket_reminders (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  ticket_id uuid NOT NULL REFERENCES public.tickets(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  remind_at timestamptz NOT NULL,
  channel public.reminder_channel NOT NULL DEFAULT 'local',
  recurrence text NULL CHECK (recurrence IS NULL OR char_length(recurrence) <= 128),
  local_notification_id text NULL CHECK (local_notification_id IS NULL OR char_length(local_notification_id) <= 256),
  fired_at timestamptz NULL,
  cancelled_at timestamptz NULL,
  snooze_count smallint NOT NULL DEFAULT 0 CHECK (snooze_count >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ticket_reminders_active_idx
  ON public.ticket_reminders (user_id, remind_at)
  WHERE cancelled_at IS NULL AND fired_at IS NULL;

-- 7. public.follows
CREATE TABLE public.follows (
  follower_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  following_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status public.follow_status NOT NULL DEFAULT 'accepted',
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (follower_id, following_id),
  CHECK (follower_id <> following_id)
);

CREATE INDEX follows_following_idx ON public.follows (following_id, status, created_at DESC);
CREATE INDEX follows_follower_idx ON public.follows (follower_id, status, created_at DESC);

-- 8. public.blocks
CREATE TABLE public.blocks (
  blocker_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  blocked_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (blocker_id, blocked_id),
  CHECK (blocker_id <> blocked_id)
);

CREATE INDEX blocks_blocked_blocker_idx ON public.blocks (blocked_id, blocker_id);

-- 9. public.mutes (v2/gold)
CREATE TABLE public.mutes (
  muter_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  muted_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (muter_id, muted_id),
  CHECK (muter_id <> muted_id)
);

-- 10. public.posts
CREATE TABLE public.posts (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  author_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  repost_of_post_id uuid NULL REFERENCES public.posts(id) ON DELETE SET NULL,
  caption text NOT NULL DEFAULT '' CHECK (char_length(caption) <= 500),
  visibility public.ticket_visibility NOT NULL DEFAULT 'public' CHECK (visibility IN ('public', 'followers')),
  snapshot_json jsonb NOT NULL CHECK (jsonb_typeof(snapshot_json) = 'object' AND octet_length(snapshot_json::text) <= 16384),
  image_path text NULL CHECK (image_path IS NULL OR char_length(image_path) <= 512),
  thumb_path text NULL CHECK (thumb_path IS NULL OR char_length(thumb_path) <= 512),
  like_count int NOT NULL DEFAULT 0 CHECK (like_count >= 0),
  comment_count int NOT NULL DEFAULT 0 CHECK (comment_count >= 0),
  save_count int NOT NULL DEFAULT 0 CHECK (save_count >= 0),
  repost_count int NOT NULL DEFAULT 0 CHECK (repost_count >= 0),
  is_torn_moment boolean NOT NULL DEFAULT false,
  is_hidden_by_mod boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.tickets
  ADD CONSTRAINT tickets_saved_from_post_id_fkey
  FOREIGN KEY (saved_from_post_id) REFERENCES public.posts(id) ON DELETE SET NULL;

CREATE INDEX posts_feed_idx ON public.posts (created_at DESC, id DESC) WHERE is_hidden_by_mod = false;
CREATE INDEX posts_author_created_idx ON public.posts (author_id, created_at DESC, id DESC);
CREATE INDEX posts_ticket_idx ON public.posts (ticket_id) WHERE ticket_id IS NOT NULL;

-- 11. public.post_likes
CREATE TABLE public.post_likes (
  post_id uuid NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (post_id, user_id)
);

CREATE INDEX post_likes_user_idx ON public.post_likes (user_id, created_at DESC);

-- 12. public.post_comments
CREATE TABLE public.post_comments (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  post_id uuid NOT NULL REFERENCES public.posts(id) ON DELETE CASCADE,
  author_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  parent_comment_id uuid NULL REFERENCES public.post_comments(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(btrim(body)) BETWEEN 1 AND 500),
  is_hidden_by_mod boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX post_comments_post_idx
  ON public.post_comments (post_id, created_at ASC, id ASC)
  WHERE is_hidden_by_mod = false;

-- 13. public.saved_tickets
CREATE TABLE public.saved_tickets (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  post_id uuid NULL REFERENCES public.posts(id) ON DELETE SET NULL,
  source_ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  cloned_ticket_id uuid NOT NULL REFERENCES public.tickets(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX saved_tickets_user_post_uniq
  ON public.saved_tickets (user_id, post_id)
  WHERE post_id IS NOT NULL;

-- 14. public.plans
CREATE TABLE public.plans (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 120),
  note text NOT NULL DEFAULT '' CHECK (char_length(note) <= 500),
  place_name text NULL CHECK (place_name IS NULL OR char_length(place_name) <= 120),
  starts_at timestamptz NULL,
  ends_at timestamptz NULL,
  timezone text NOT NULL DEFAULT 'UTC' CHECK (char_length(timezone) BETWEEN 1 AND 64),
  status public.plan_status NOT NULL DEFAULT 'proposed',
  visibility text NOT NULL DEFAULT 'invite_only' CHECK (visibility IN ('invite_only', 'followers')),
  invite_code text UNIQUE NOT NULL DEFAULT upper(substr(replace(pg_catalog.gen_random_uuid()::text, '-', ''), 1, 8)),
  max_attendees int NULL CHECK (max_attendees IS NULL OR max_attendees > 0),
  is_hidden_by_mod boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX plans_creator_starts_idx ON public.plans (creator_id, starts_at ASC);

-- 15. public.plan_invites
CREATE TABLE public.plan_invites (
  plan_id uuid NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  invited_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  rsvp public.rsvp_status NOT NULL DEFAULT 'pending',
  rsvp_note text NULL CHECK (rsvp_note IS NULL OR char_length(rsvp_note) <= 200),
  responded_at timestamptz NULL,
  checked_in_at timestamptz NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (plan_id, user_id)
);

CREATE INDEX plan_invites_user_idx ON public.plan_invites (user_id, rsvp, created_at DESC);

-- 16. public.plan_messages (v2/gold)
CREATE TABLE public.plan_messages (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  plan_id uuid NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
  author_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(btrim(body)) BETWEEN 1 AND 500),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX plan_messages_plan_idx ON public.plan_messages (plan_id, created_at ASC);

-- 17. public.streaks
CREATE TABLE public.streaks (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  current_streak_days int NOT NULL DEFAULT 0 CHECK (current_streak_days >= 0),
  longest_streak_days int NOT NULL DEFAULT 0 CHECK (longest_streak_days >= 0),
  last_torn_local_date date NULL,
  total_torn_count int NOT NULL DEFAULT 0 CHECK (total_torn_count >= 0),
  weekly_target smallint NOT NULL DEFAULT 2 CHECK (weekly_target BETWEEN 1 AND 14),
  freeze_tokens smallint NOT NULL DEFAULT 0 CHECK (freeze_tokens >= 0),
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- 18. public.stamps
CREATE TABLE public.stamps (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  code text NOT NULL CHECK (code ~ '^[a-z0-9_]{2,48}$'),
  ticket_type public.ticket_type NULL,
  ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  label text NOT NULL CHECK (char_length(btrim(label)) BETWEEN 1 AND 80),
  icon_key text NOT NULL CHECK (char_length(btrim(icon_key)) BETWEEN 1 AND 64),
  rarity text NOT NULL DEFAULT 'common' CHECK (rarity IN ('common', 'rare', 'epic')),
  earned_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, code)
);

CREATE INDEX stamps_user_earned_idx ON public.stamps (user_id, earned_at DESC);

-- 19. public.spinner_spins
CREATE TABLE public.spinner_spins (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  filter_json jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(filter_json) = 'object'),
  candidate_ids uuid[] NOT NULL DEFAULT '{}',
  picked_ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  accepted boolean NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX spinner_spins_user_idx ON public.spinner_spins (user_id, created_at DESC);

-- 20. public.notifications
CREATE TABLE public.notifications (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  recipient_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  actor_id uuid NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  kind public.notification_kind NOT NULL,
  entity_type text NULL CHECK (entity_type IS NULL OR char_length(entity_type) <= 48),
  entity_id uuid NULL,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  read_at timestamptz NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX notifications_recipient_idx ON public.notifications (recipient_id, created_at DESC, id DESC);
CREATE INDEX notifications_unread_idx ON public.notifications (recipient_id) WHERE read_at IS NULL;

-- 21. public.reports
CREATE TABLE public.reports (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  reporter_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_type public.report_target_type NOT NULL,
  target_id uuid NOT NULL,
  reason public.report_reason NOT NULL,
  details text NOT NULL DEFAULT '' CHECK (char_length(details) <= 500),
  status public.report_status NOT NULL DEFAULT 'open',
  auto_hidden boolean NOT NULL DEFAULT false,
  assigned_to uuid NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  resolution_note text NULL CHECK (resolution_note IS NULL OR char_length(resolution_note) <= 500),
  resolved_at timestamptz NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (reporter_id, target_type, target_id)
);

CREATE INDEX reports_queue_idx ON public.reports (status, created_at ASC);
CREATE INDEX reports_target_idx ON public.reports (target_type, target_id, status);

-- 22. public.user_hidden_items
CREATE TABLE public.user_hidden_items (
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_type public.report_target_type NOT NULL,
  target_id uuid NOT NULL,
  reason text NOT NULL DEFAULT 'reported' CHECK (char_length(reason) <= 64),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, target_type, target_id)
);

-- 23. public.moderation_actions (immutable append-only audit log)
CREATE TABLE public.moderation_actions (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  actor_id uuid NULL REFERENCES public.profiles(id) ON DELETE SET NULL,
  actor_role_snapshot text NOT NULL CHECK (char_length(actor_role_snapshot) BETWEEN 1 AND 32),
  report_id uuid NULL REFERENCES public.reports(id) ON DELETE SET NULL,
  target_type public.report_target_type NOT NULL,
  target_id uuid NOT NULL,
  action public.mod_action_type NOT NULL,
  note text NULL CHECK (note IS NULL OR char_length(note) <= 500),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX moderation_actions_target_idx ON public.moderation_actions (target_type, target_id, created_at DESC);

-- 24. public.rate_limits (service_role only)
CREATE TABLE public.rate_limits (
  key text NOT NULL,
  window_start timestamptz NOT NULL,
  count int NOT NULL DEFAULT 1 CHECK (count >= 0),
  PRIMARY KEY (key, window_start)
);

CREATE INDEX rate_limits_window_idx ON public.rate_limits (window_start);

-- 25. public.share_cards (v2/gold public share slugs + dynamic OG)
CREATE TABLE public.share_cards (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ticket_id uuid NULL REFERENCES public.tickets(id) ON DELETE SET NULL,
  post_id uuid NULL REFERENCES public.posts(id) ON DELETE SET NULL,
  public_slug text UNIQUE NOT NULL CHECK (public_slug ~ '^[a-zA-Z0-9_-]{6,32}$'),
  template_key text NOT NULL DEFAULT 'lime_stub' CHECK (char_length(template_key) <= 48),
  snapshot_json jsonb NOT NULL CHECK (jsonb_typeof(snapshot_json) = 'object' AND octet_length(snapshot_json::text) <= 16384),
  render_path text NULL CHECK (render_path IS NULL OR char_length(render_path) <= 512),
  expires_at timestamptz NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX share_cards_owner_idx ON public.share_cards (owner_id, created_at DESC);

-- 26. public.device_push_tokens (v2/gold)
CREATE TABLE public.device_push_tokens (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  platform text NOT NULL CHECK (platform IN ('ios', 'android', 'web')),
  token text NOT NULL CHECK (char_length(token) BETWEEN 8 AND 512),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, token)
);
