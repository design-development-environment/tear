-- Tear v1 -> gold: Triggers, Column Immutability Guards, and Counter/Notification Hooks
-- Migration 003

-- Generic updated_at trigger
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_profiles_updated_at BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_collections_updated_at BEFORE UPDATE ON public.collections
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_tickets_updated_at BEFORE UPDATE ON public.tickets
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_ticket_reminders_updated_at BEFORE UPDATE ON public.ticket_reminders
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_posts_updated_at BEFORE UPDATE ON public.posts
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_post_comments_updated_at BEFORE UPDATE ON public.post_comments
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_plans_updated_at BEFORE UPDATE ON public.plans
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
CREATE TRIGGER trg_streaks_updated_at BEFORE UPDATE ON public.streaks
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Helper: true only when running under privileged role or trusted SECURITY DEFINER RPC
CREATE OR REPLACE FUNCTION public.is_trusted_write_context()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT (
    pg_catalog.current_user IN ('postgres', 'supabase_admin', 'service_role')
    OR pg_catalog.current_setting('role', true) = 'service_role'
    OR pg_catalog.current_setting('app.bypass_column_guards', true) = 'on'
  );
$$;

-- New Auth user -> create profile + streak row automatically
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_raw_handle text;
  v_base_handle text;
  v_final_handle text;
  v_display_name text;
  v_suffix text;
BEGIN
  v_raw_handle := pg_catalog.coalesce(
    NEW.raw_user_meta_data ->> 'handle',
    NEW.raw_user_meta_data ->> 'preferred_username',
    pg_catalog.split_part(pg_catalog.coalesce(NEW.email, ''), '@', 1),
    'tearuser'
  );
  v_base_handle := pg_catalog.regexp_replace(pg_catalog.lower(v_raw_handle), '[^a-z0-9_]', '', 'g');
  IF pg_catalog.char_length(v_base_handle) < 3 THEN
    v_base_handle := 'tear_' || pg_catalog.substr(pg_catalog.replace(NEW.id::text, '-', ''), 1, 6);
  END IF;
  v_base_handle := pg_catalog.substr(v_base_handle, 1, 18);

  v_final_handle := v_base_handle;
  IF EXISTS (SELECT 1 FROM public.profiles p WHERE p.handle = v_final_handle::extensions.citext) THEN
    v_suffix := pg_catalog.substr(pg_catalog.replace(NEW.id::text, '-', ''), 1, 5);
    v_final_handle := pg_catalog.substr(v_base_handle, 1, 18) || '_' || v_suffix;
  END IF;

  v_display_name := pg_catalog.btrim(pg_catalog.coalesce(
    NEW.raw_user_meta_data ->> 'full_name',
    NEW.raw_user_meta_data ->> 'name',
    v_final_handle
  ));
  IF pg_catalog.char_length(v_display_name) < 1 THEN
    v_display_name := v_final_handle;
  END IF;
  v_display_name := pg_catalog.substr(v_display_name, 1, 50);

  INSERT INTO public.profiles (id, handle, display_name)
  VALUES (NEW.id, v_final_handle::extensions.citext, v_display_name);

  INSERT INTO public.streaks (user_id)
  VALUES (NEW.id)
  ON CONFLICT (user_id) DO NOTHING;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Normalize handle to lowercase on insert/update + enforce immutable profile columns
CREATE OR REPLACE FUNCTION public.guard_profile_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.handle := pg_catalog.lower(NEW.handle::text)::extensions.citext;

  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.role IS DISTINCT FROM OLD.role
       OR NEW.is_suspended IS DISTINCT FROM OLD.is_suspended
       OR NEW.verified_badge IS DISTINCT FROM OLD.verified_badge
       OR NEW.followers_count IS DISTINCT FROM OLD.followers_count
       OR NEW.following_count IS DISTINCT FROM OLD.following_count
       OR NEW.posts_count IS DISTINCT FROM OLD.posts_count
       OR NEW.torn_count IS DISTINCT FROM OLD.torn_count
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'Cannot modify protected profile columns' USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_profiles_guard_columns
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_immutable_columns();

-- Normalize tags & enforce immutable ticket columns + collection ownership
CREATE OR REPLACE FUNCTION public.guard_ticket_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_norm_tags text[];
BEGIN
  -- Normalize tags to lowercase trimmed unique values (max 12, each <= 32 chars)
  IF NEW.tags IS NOT NULL AND pg_catalog.cardinality(NEW.tags) > 0 THEN
    SELECT pg_catalog.coalesce(pg_catalog.array_agg(t_clean), '{}')
    INTO v_norm_tags
    FROM (
      SELECT DISTINCT pg_catalog.substr(pg_catalog.lower(pg_catalog.btrim(t)), 1, 32) AS t_clean
      FROM pg_catalog.unnest(NEW.tags) AS t
      WHERE pg_catalog.btrim(t) <> ''
      LIMIT 12
    ) s;
    NEW.tags := v_norm_tags;
  ELSE
    NEW.tags := '{}';
  END IF;

  IF NEW.collection_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = NEW.collection_id AND c.owner_id = NEW.owner_id
    ) THEN
      RAISE EXCEPTION 'collection_id must belong to ticket owner' USING ERRCODE = '42501';
    END IF;
  END IF;

  IF TG_OP = 'INSERT' AND NOT public.is_trusted_write_context() THEN
    -- Tickets are strictly private on direct client creation
    NEW.visibility := 'private';
    NEW.is_hidden_by_mod := false;
    NEW.saved_from_post_id := NULL;
    NEW.saved_from_owner_id := NULL;
  END IF;

  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.owner_id IS DISTINCT FROM OLD.owner_id
       OR NEW.is_hidden_by_mod IS DISTINCT FROM OLD.is_hidden_by_mod
       OR NEW.saved_from_post_id IS DISTINCT FROM OLD.saved_from_post_id
       OR NEW.saved_from_owner_id IS DISTINCT FROM OLD.saved_from_owner_id
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'Cannot modify protected ticket columns' USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_tickets_guard_columns
  BEFORE INSERT OR UPDATE ON public.tickets
  FOR EACH ROW EXECUTE FUNCTION public.guard_ticket_immutable_columns();

-- Post immutable columns guard
CREATE OR REPLACE FUNCTION public.guard_post_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.author_id IS DISTINCT FROM OLD.author_id
       OR NEW.ticket_id IS DISTINCT FROM OLD.ticket_id
       OR NEW.repost_of_post_id IS DISTINCT FROM OLD.repost_of_post_id
       OR NEW.like_count IS DISTINCT FROM OLD.like_count
       OR NEW.comment_count IS DISTINCT FROM OLD.comment_count
       OR NEW.save_count IS DISTINCT FROM OLD.save_count
       OR NEW.repost_count IS DISTINCT FROM OLD.repost_count
       OR NEW.is_hidden_by_mod IS DISTINCT FROM OLD.is_hidden_by_mod
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'Cannot modify protected post columns' USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_posts_guard_columns
  BEFORE UPDATE ON public.posts
  FOR EACH ROW EXECUTE FUNCTION public.guard_post_immutable_columns();

-- Post comment immutable columns guard
CREATE OR REPLACE FUNCTION public.guard_post_comment_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.post_id IS DISTINCT FROM OLD.post_id
       OR NEW.author_id IS DISTINCT FROM OLD.author_id
       OR NEW.parent_comment_id IS DISTINCT FROM OLD.parent_comment_id
       OR NEW.is_hidden_by_mod IS DISTINCT FROM OLD.is_hidden_by_mod
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'Cannot modify protected comment columns' USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_post_comments_guard_columns
  BEFORE UPDATE ON public.post_comments
  FOR EACH ROW EXECUTE FUNCTION public.guard_post_comment_immutable_columns();

-- Plan invite immutable columns guard (invitee may only edit rsvp, rsvp_note, responded_at)
CREATE OR REPLACE FUNCTION public.guard_plan_invite_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_is_creator boolean;
BEGIN
  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    SELECT EXISTS (
      SELECT 1 FROM public.plans p
      WHERE p.id = OLD.plan_id AND p.creator_id = (SELECT auth.uid())
    ) INTO v_is_creator;

    IF NOT v_is_creator THEN
      IF NEW.plan_id IS DISTINCT FROM OLD.plan_id
         OR NEW.user_id IS DISTINCT FROM OLD.user_id
         OR NEW.invited_by IS DISTINCT FROM OLD.invited_by
         OR NEW.checked_in_at IS DISTINCT FROM OLD.checked_in_at
         OR NEW.created_at IS DISTINCT FROM OLD.created_at
      THEN
        RAISE EXCEPTION 'Invitees can only update their RSVP status and note' USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_plan_invites_guard_columns
  BEFORE UPDATE ON public.plan_invites
  FOR EACH ROW EXECUTE FUNCTION public.guard_plan_invite_immutable_columns();

-- Block side effects: delete mutual follows and cancel pending plan invites between blocker & blocked
CREATE OR REPLACE FUNCTION public.handle_new_block()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  DELETE FROM public.follows
  WHERE (follower_id = NEW.blocker_id AND following_id = NEW.blocked_id)
     OR (follower_id = NEW.blocked_id AND following_id = NEW.blocker_id);

  DELETE FROM public.plan_invites pi
  USING public.plans p
  WHERE pi.plan_id = p.id
    AND pi.rsvp = 'pending'
    AND (
      (p.creator_id = NEW.blocker_id AND pi.user_id = NEW.blocked_id)
      OR (p.creator_id = NEW.blocked_id AND pi.user_id = NEW.blocker_id)
    );

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_blocks_after_insert
  AFTER INSERT ON public.blocks
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_block();

-- Follow counters & notifications
CREATE OR REPLACE FUNCTION public.handle_follow_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  IF TG_OP = 'INSERT' THEN
    IF NEW.status = 'accepted' THEN
      UPDATE public.profiles SET following_count = following_count + 1 WHERE id = NEW.follower_id;
      UPDATE public.profiles SET followers_count = followers_count + 1 WHERE id = NEW.following_id;
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id)
      VALUES (NEW.following_id, NEW.follower_id, 'follow', 'profile', NEW.follower_id);
    ELSE
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id)
      VALUES (NEW.following_id, NEW.follower_id, 'follow_request', 'profile', NEW.follower_id);
    END IF;
    RETURN NEW;

  ELSIF TG_OP = 'UPDATE' THEN
    IF OLD.status = 'pending' AND NEW.status = 'accepted' THEN
      UPDATE public.profiles SET following_count = following_count + 1 WHERE id = NEW.follower_id;
      UPDATE public.profiles SET followers_count = followers_count + 1 WHERE id = NEW.following_id;
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id)
      VALUES (NEW.follower_id, NEW.following_id, 'follow_accepted', 'profile', NEW.following_id);
    ELSIF OLD.status = 'accepted' AND NEW.status = 'pending' THEN
      UPDATE public.profiles SET following_count = pg_catalog.greatest(0, following_count - 1) WHERE id = NEW.follower_id;
      UPDATE public.profiles SET followers_count = pg_catalog.greatest(0, followers_count - 1) WHERE id = NEW.following_id;
    END IF;
    RETURN NEW;

  ELSIF TG_OP = 'DELETE' THEN
    IF OLD.status = 'accepted' THEN
      UPDATE public.profiles SET following_count = pg_catalog.greatest(0, following_count - 1) WHERE id = OLD.follower_id;
      UPDATE public.profiles SET followers_count = pg_catalog.greatest(0, followers_count - 1) WHERE id = OLD.following_id;
    END IF;
    RETURN OLD;
  END IF;

  RETURN NULL;
END;
$$;

CREATE TRIGGER trg_follows_change
  AFTER INSERT OR UPDATE OR DELETE ON public.follows
  FOR EACH ROW EXECUTE FUNCTION public.handle_follow_change();

-- Post count & repost count maintenance
CREATE OR REPLACE FUNCTION public.handle_post_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  IF TG_OP = 'INSERT' THEN
    UPDATE public.profiles SET posts_count = posts_count + 1 WHERE id = NEW.author_id;
    IF NEW.repost_of_post_id IS NOT NULL THEN
      UPDATE public.posts SET repost_count = repost_count + 1 WHERE id = NEW.repost_of_post_id;
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    UPDATE public.profiles SET posts_count = pg_catalog.greatest(0, posts_count - 1) WHERE id = OLD.author_id;
    IF OLD.repost_of_post_id IS NOT NULL THEN
      UPDATE public.posts SET repost_count = pg_catalog.greatest(0, repost_count - 1) WHERE id = OLD.repost_of_post_id;
    END IF;
    RETURN OLD;
  END IF;

  RETURN NULL;
END;
$$;

CREATE TRIGGER trg_posts_change
  AFTER INSERT OR DELETE ON public.posts
  FOR EACH ROW EXECUTE FUNCTION public.handle_post_change();

-- Comment count & notification maintenance
CREATE OR REPLACE FUNCTION public.handle_comment_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_post_author uuid;
  v_parent_author uuid;
BEGIN
  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  IF TG_OP = 'INSERT' THEN
    IF NOT NEW.is_hidden_by_mod THEN
      UPDATE public.posts SET comment_count = comment_count + 1 WHERE id = NEW.post_id;
    END IF;

    SELECT author_id INTO v_post_author FROM public.posts WHERE id = NEW.post_id;
    IF v_post_author IS NOT NULL AND v_post_author <> NEW.author_id THEN
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
      VALUES (
        v_post_author,
        NEW.author_id,
        'comment',
        'post',
        NEW.post_id,
        pg_catalog.jsonb_build_object('comment_id', NEW.id)
      );
    END IF;

    IF NEW.parent_comment_id IS NOT NULL THEN
      SELECT author_id INTO v_parent_author FROM public.post_comments WHERE id = NEW.parent_comment_id;
      IF v_parent_author IS NOT NULL AND v_parent_author <> NEW.author_id AND v_parent_author IS DISTINCT FROM v_post_author THEN
        INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
        VALUES (
          v_parent_author,
          NEW.author_id,
          'reply',
          'post',
          NEW.post_id,
          pg_catalog.jsonb_build_object('comment_id', NEW.id, 'parent_comment_id', NEW.parent_comment_id)
        );
      END IF;
    END IF;

    RETURN NEW;

  ELSIF TG_OP = 'UPDATE' THEN
    IF OLD.is_hidden_by_mod = false AND NEW.is_hidden_by_mod = true THEN
      UPDATE public.posts SET comment_count = pg_catalog.greatest(0, comment_count - 1) WHERE id = NEW.post_id;
    ELSIF OLD.is_hidden_by_mod = true AND NEW.is_hidden_by_mod = false THEN
      UPDATE public.posts SET comment_count = comment_count + 1 WHERE id = NEW.post_id;
    END IF;
    RETURN NEW;

  ELSIF TG_OP = 'DELETE' THEN
    IF NOT OLD.is_hidden_by_mod THEN
      UPDATE public.posts SET comment_count = pg_catalog.greatest(0, comment_count - 1) WHERE id = OLD.post_id;
    END IF;
    RETURN OLD;
  END IF;

  RETURN NULL;
END;
$$;

CREATE TRIGGER trg_post_comments_change
  AFTER INSERT OR UPDATE OR DELETE ON public.post_comments
  FOR EACH ROW EXECUTE FUNCTION public.handle_comment_change();

-- Collection item_count maintenance
CREATE OR REPLACE FUNCTION public.handle_collection_item_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    UPDATE public.collections SET item_count = item_count + 1 WHERE id = NEW.collection_id;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    UPDATE public.collections SET item_count = pg_catalog.greatest(0, item_count - 1) WHERE id = OLD.collection_id;
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE TRIGGER trg_collection_items_change
  AFTER INSERT OR DELETE ON public.collection_items
  FOR EACH ROW EXECUTE FUNCTION public.handle_collection_item_change();

-- Plan invite notifications
CREATE OR REPLACE FUNCTION public.handle_plan_invite_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_creator_id uuid;
  v_plan_title text;
BEGIN
  SELECT creator_id, title INTO v_creator_id, v_plan_title
  FROM public.plans WHERE id = NEW.plan_id;

  IF TG_OP = 'INSERT' THEN
    IF NEW.user_id <> NEW.invited_by THEN
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
      VALUES (
        NEW.user_id,
        NEW.invited_by,
        'plan_invite',
        'plan',
        NEW.plan_id,
        pg_catalog.jsonb_build_object('title', pg_catalog.coalesce(v_plan_title, ''))
      );
    END IF;
    RETURN NEW;

  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.rsvp IS DISTINCT FROM OLD.rsvp AND v_creator_id IS NOT NULL AND NEW.user_id <> v_creator_id THEN
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
      VALUES (
        v_creator_id,
        NEW.user_id,
        'plan_rsvp',
        'plan',
        NEW.plan_id,
        pg_catalog.jsonb_build_object('rsvp', NEW.rsvp, 'title', pg_catalog.coalesce(v_plan_title, ''))
      );
    END IF;
    RETURN NEW;
  END IF;

  RETURN NULL;
END;
$$;

CREATE TRIGGER trg_plan_invites_notify
  AFTER INSERT OR UPDATE ON public.plan_invites
  FOR EACH ROW EXECUTE FUNCTION public.handle_plan_invite_change();
