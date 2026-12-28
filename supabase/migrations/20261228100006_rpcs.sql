-- Tear v1 -> gold: Postgres RPCs (14 contract RPCs)
-- Migration 006

-- 1. tear_ticket: atomic ticket tear, streak update, stamp award, milestone notifications
CREATE OR REPLACE FUNCTION public.tear_ticket(
  p_ticket_id uuid,
  p_rating smallint DEFAULT NULL,
  p_note text DEFAULT NULL,
  p_stamp_style text DEFAULT 'done_lime',
  p_local_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_ticket public.tickets%ROWTYPE;
  v_streak public.streaks%ROWTYPE;
  v_tear_date date;
  v_utc_today date := (pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_stamp_style text;
  v_new_stamps jsonb := '[]'::jsonb;
  v_stamp public.stamps%ROWTYPE;
  v_type_torn_count int;
  v_milestone int;
  v_award_code text;
  v_award_label text;
  v_award_icon text;
  v_award_rarity text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF p_rating IS NOT NULL AND (p_rating < 1 OR p_rating > 5) THEN
    RAISE EXCEPTION 'Rating must be between 1 and 5' USING ERRCODE = '22023';
  END IF;

  IF p_note IS NOT NULL AND pg_catalog.char_length(p_note) > 500 THEN
    RAISE EXCEPTION 'Note must be <= 500 characters' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_ticket
  FROM public.tickets
  WHERE id = p_ticket_id AND owner_id = v_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Ticket not found' USING ERRCODE = 'P0002';
  END IF;

  -- Idempotent if already torn
  IF v_ticket.status = 'torn' THEN
    SELECT * INTO v_streak FROM public.streaks WHERE user_id = v_uid;
    RETURN pg_catalog.jsonb_build_object(
      'ticket', pg_catalog.to_jsonb(v_ticket),
      'streak', pg_catalog.to_jsonb(v_streak),
      'new_stamps', '[]'::jsonb
    );
  END IF;

  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  -- Clamp caller local date to +/- 1 day from UTC
  v_tear_date := pg_catalog.greatest(
    v_utc_today - 1,
    pg_catalog.least(v_utc_today + 1, pg_catalog.coalesce(p_local_date, v_utc_today))
  );

  v_stamp_style := pg_catalog.coalesce(pg_catalog.nullif(pg_catalog.btrim(p_stamp_style), ''), 'done_lime');
  v_stamp_style := pg_catalog.substr(v_stamp_style, 1, 48);

  UPDATE public.tickets
  SET status = 'torn',
      torn_at = pg_catalog.now(),
      torn_rating = p_rating,
      torn_note = p_note,
      torn_stamp_style = v_stamp_style
  WHERE id = p_ticket_id
  RETURNING * INTO v_ticket;

  UPDATE public.profiles
  SET torn_count = torn_count + 1
  WHERE id = v_uid;

  INSERT INTO public.streaks (user_id)
  VALUES (v_uid)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT * INTO v_streak
  FROM public.streaks
  WHERE user_id = v_uid
  FOR UPDATE;

  IF v_streak.last_torn_local_date IS NULL THEN
    v_streak.current_streak_days := 1;
    v_streak.last_torn_local_date := v_tear_date;
  ELSIF v_tear_date = v_streak.last_torn_local_date THEN
    NULL; -- already counted today
  ELSIF v_tear_date = v_streak.last_torn_local_date + 1 THEN
    v_streak.current_streak_days := v_streak.current_streak_days + 1;
    v_streak.last_torn_local_date := v_tear_date;
  ELSIF v_tear_date > v_streak.last_torn_local_date + 1 THEN
    v_streak.current_streak_days := 1;
    v_streak.last_torn_local_date := v_tear_date;
  END IF;

  v_streak.longest_streak_days := pg_catalog.greatest(v_streak.longest_streak_days, v_streak.current_streak_days);
  v_streak.total_torn_count := v_streak.total_torn_count + 1;

  UPDATE public.streaks
  SET current_streak_days = v_streak.current_streak_days,
      longest_streak_days = v_streak.longest_streak_days,
      last_torn_local_date = v_streak.last_torn_local_date,
      total_torn_count = v_streak.total_torn_count
  WHERE user_id = v_uid
  RETURNING * INTO v_streak;

  -- Streak milestone notification
  FOREACH v_milestone IN ARRAY ARRAY[7, 14, 30, 50, 100] LOOP
    IF v_streak.current_streak_days = v_milestone THEN
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
      VALUES (
        v_uid,
        v_uid,
        'streak_milestone',
        'streak',
        v_uid,
        pg_catalog.jsonb_build_object('days', v_milestone)
      );
    END IF;
  END LOOP;

  -- Evaluate stamp awards
  SELECT pg_catalog.count(*)::int INTO v_type_torn_count
  FROM public.tickets
  WHERE owner_id = v_uid AND status = 'torn' AND type = v_ticket.type;

  FOR v_award_code, v_award_label, v_award_icon, v_award_rarity IN
    SELECT * FROM (
      VALUES
        ('first_tear', 'First Tear', 'ticket-tear', 'common'),
        (
          CASE v_ticket.type
            WHEN 'film_show' THEN 'film_5'
            WHEN 'food_place' THEN 'cafe_5'
            WHEN 'event_gig' THEN 'event_5'
            WHEN 'product_book_link' THEN 'buy_5'
            ELSE NULL
          END,
          CASE v_ticket.type
            WHEN 'film_show' THEN 'Cinema Regular'
            WHEN 'food_place' THEN 'Table Hopper'
            WHEN 'event_gig' THEN 'Front Row'
            WHEN 'product_book_link' THEN 'Shelf Clearer'
            ELSE NULL
          END,
          CASE v_ticket.type
            WHEN 'film_show' THEN 'film'
            WHEN 'food_place' THEN 'coffee'
            WHEN 'event_gig' THEN 'music'
            WHEN 'product_book_link' THEN 'shopping-bag'
            ELSE NULL
          END,
          'rare'
        ),
        ('streak_7', '7-Day Tear Streak', 'flame', 'rare'),
        ('streak_30', '30-Day Tear Legend', 'crown', 'epic')
    ) AS candidates(code, label, icon_key, rarity)
    WHERE candidates.code IS NOT NULL
      AND (
        (candidates.code = 'first_tear' AND v_streak.total_torn_count >= 1)
        OR (candidates.code IN ('film_5', 'cafe_5', 'event_5', 'buy_5') AND v_type_torn_count >= 5)
        OR (candidates.code = 'streak_7' AND v_streak.current_streak_days >= 7)
        OR (candidates.code = 'streak_30' AND v_streak.current_streak_days >= 30)
      )
  LOOP
    INSERT INTO public.stamps (user_id, code, ticket_type, ticket_id, label, icon_key, rarity)
    VALUES (
      v_uid,
      v_award_code,
      CASE WHEN v_award_code IN ('film_5', 'cafe_5', 'event_5', 'buy_5') THEN v_ticket.type ELSE NULL END,
      p_ticket_id,
      v_award_label,
      v_award_icon,
      v_award_rarity
    )
    ON CONFLICT (user_id, code) DO NOTHING
    RETURNING * INTO v_stamp;

    IF FOUND THEN
      v_new_stamps := v_new_stamps || pg_catalog.jsonb_build_array(pg_catalog.to_jsonb(v_stamp));
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
      VALUES (
        v_uid,
        v_uid,
        'stamp_earned',
        'stamp',
        v_stamp.id,
        pg_catalog.jsonb_build_object('code', v_stamp.code, 'label', v_stamp.label, 'rarity', v_stamp.rarity)
      );
    END IF;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'ticket', pg_catalog.to_jsonb(v_ticket),
    'streak', pg_catalog.to_jsonb(v_streak),
    'new_stamps', v_new_stamps
  );
END;
$$;

-- 2. save_ticket_from_post: clone public post snapshot into viewer's private tickets
CREATE OR REPLACE FUNCTION public.save_ticket_from_post(p_post_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_post public.posts%ROWTYPE;
  v_existing_saved public.saved_tickets%ROWTYPE;
  v_cloned public.tickets%ROWTYPE;
  v_saved_id uuid;
  v_snap jsonb;
  v_type public.ticket_type;
  v_tags text[];
  v_meta jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF NOT public.can_view_post(v_uid, p_post_id) THEN
    RAISE EXCEPTION 'Post not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO v_post FROM public.posts WHERE id = p_post_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post not found' USING ERRCODE = 'P0002';
  END IF;

  -- Idempotent if already saved by this user
  SELECT * INTO v_existing_saved
  FROM public.saved_tickets
  WHERE user_id = v_uid AND post_id = p_post_id;

  IF FOUND THEN
    SELECT * INTO v_cloned FROM public.tickets WHERE id = v_existing_saved.cloned_ticket_id;
    RETURN pg_catalog.jsonb_build_object(
      'saved_id', v_existing_saved.id,
      'cloned_ticket', pg_catalog.to_jsonb(v_cloned)
    );
  END IF;

  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  v_snap := pg_catalog.coalesce(v_post.snapshot_json, '{}'::jsonb);

  BEGIN
    v_type := pg_catalog.coalesce((v_snap ->> 'type')::public.ticket_type, 'custom'::public.ticket_type);
  EXCEPTION WHEN OTHERS THEN
    v_type := 'custom'::public.ticket_type;
  END;

  IF pg_catalog.jsonb_typeof(v_snap -> 'tags') = 'array' THEN
    SELECT pg_catalog.coalesce(pg_catalog.array_agg(val), '{}')
    INTO v_tags
    FROM pg_catalog.jsonb_array_elements_text(v_snap -> 'tags') AS val;
  ELSE
    v_tags := '{}';
  END IF;

  v_meta := CASE
    WHEN pg_catalog.jsonb_typeof(v_snap -> 'meta') = 'object' THEN v_snap -> 'meta'
    ELSE '{}'::jsonb
  END;

  INSERT INTO public.tickets (
    owner_id,
    type,
    status,
    visibility,
    title,
    subtitle,
    summary,
    place_name,
    city,
    event_date,
    source_kind,
    image_aspect,
    image_blurhash,
    tags,
    meta,
    saved_from_post_id,
    saved_from_owner_id
  )
  VALUES (
    v_uid,
    v_type,
    'saved',
    'private',
    pg_catalog.substr(pg_catalog.coalesce(pg_catalog.nullif(pg_catalog.btrim(v_snap ->> 'title'), ''), 'Saved Ticket'), 1, 140),
    pg_catalog.substr(v_snap ->> 'subtitle', 1, 140),
    pg_catalog.substr(v_snap ->> 'summary', 1, 500),
    pg_catalog.substr(v_snap ->> 'place_name', 1, 120),
    pg_catalog.substr(v_snap ->> 'city', 1, 80),
    NULLIF(v_snap ->> 'event_date', '')::timestamptz,
    'saved_from_post',
    NULLIF(v_snap ->> 'image_aspect', '')::real,
    pg_catalog.substr(v_snap ->> 'image_blurhash', 1, 128),
    pg_catalog.coalesce(v_tags, '{}'),
    v_meta,
    p_post_id,
    v_post.author_id
  )
  RETURNING * INTO v_cloned;

  INSERT INTO public.saved_tickets (user_id, post_id, source_ticket_id, cloned_ticket_id)
  VALUES (v_uid, p_post_id, v_post.ticket_id, v_cloned.id)
  RETURNING id INTO v_saved_id;

  UPDATE public.posts
  SET save_count = save_count + 1
  WHERE id = p_post_id;

  IF v_post.author_id <> v_uid THEN
    INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id, payload)
    VALUES (
      v_post.author_id,
      v_uid,
      'save_ticket',
      'post',
      p_post_id,
      pg_catalog.jsonb_build_object('cloned_ticket_id', v_cloned.id)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'saved_id', v_saved_id,
    'cloned_ticket', pg_catalog.to_jsonb(v_cloned)
  );
END;
$$;

-- 3. toggle_like
CREATE OR REPLACE FUNCTION public.toggle_like(p_post_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_author_id uuid;
  v_liked boolean;
  v_like_count int;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF NOT public.can_view_post(v_uid, p_post_id) THEN
    RAISE EXCEPTION 'Post not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT author_id INTO v_author_id FROM public.posts WHERE id = p_post_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  IF EXISTS (SELECT 1 FROM public.post_likes WHERE post_id = p_post_id AND user_id = v_uid) THEN
    DELETE FROM public.post_likes WHERE post_id = p_post_id AND user_id = v_uid;
    UPDATE public.posts
    SET like_count = pg_catalog.greatest(0, like_count - 1)
    WHERE id = p_post_id
    RETURNING like_count INTO v_like_count;
    v_liked := false;
  ELSE
    INSERT INTO public.post_likes (post_id, user_id) VALUES (p_post_id, v_uid);
    UPDATE public.posts
    SET like_count = like_count + 1
    WHERE id = p_post_id
    RETURNING like_count INTO v_like_count;
    v_liked := true;

    IF v_author_id <> v_uid AND NOT EXISTS (
      SELECT 1 FROM public.notifications n
      WHERE n.recipient_id = v_author_id
        AND n.actor_id = v_uid
        AND n.kind = 'like'
        AND n.entity_id = p_post_id
        AND n.created_at > pg_catalog.now() - interval '24 hours'
    ) THEN
      INSERT INTO public.notifications (recipient_id, actor_id, kind, entity_type, entity_id)
      VALUES (v_author_id, v_uid, 'like', 'post', p_post_id);
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'liked', v_liked,
    'like_count', v_like_count
  );
END;
$$;

-- 4. create_report (rejects unposted private ticket UUIDs with NOT_FOUND)
CREATE OR REPLACE FUNCTION public.create_report(
  p_target_type public.report_target_type,
  p_target_id uuid,
  p_reason public.report_reason,
  p_details text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_valid boolean := false;
  v_report_id uuid;
  v_open_count int;
  v_auto_hidden boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF p_target_type = 'post' THEN
    v_valid := public.can_view_post(v_uid, p_target_id);
  ELSIF p_target_type = 'comment' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.post_comments c
      WHERE c.id = p_target_id
        AND NOT c.is_hidden_by_mod
        AND public.can_view_post(v_uid, c.post_id)
    ) INTO v_valid;
  ELSIF p_target_type = 'ticket' THEN
    -- Only reportable if linked to a visible post or active share_card (never leak private tickets)
    SELECT (
      EXISTS (
        SELECT 1 FROM public.posts p
        WHERE p.ticket_id = p_target_id AND public.can_view_post(v_uid, p.id)
      )
      OR EXISTS (
        SELECT 1 FROM public.share_cards sc
        WHERE sc.ticket_id = p_target_id
          AND (sc.expires_at IS NULL OR sc.expires_at > pg_catalog.now())
          AND NOT public.is_blocked(v_uid, sc.owner_id)
      )
    ) INTO v_valid;
  ELSIF p_target_type = 'profile' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = p_target_id
        AND NOT p.is_suspended
        AND NOT public.is_blocked(v_uid, p.id)
    ) INTO v_valid;
  ELSIF p_target_type = 'plan' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.plans pl
      WHERE pl.id = p_target_id
        AND NOT pl.is_hidden_by_mod
        AND NOT public.is_blocked(v_uid, pl.creator_id)
        AND (
          pl.creator_id = v_uid
          OR public.is_plan_invitee(pl.id, v_uid)
          OR (pl.visibility = 'followers' AND public.is_follower(v_uid, pl.creator_id))
        )
    ) INTO v_valid;
  END IF;

  IF NOT v_valid THEN
    RAISE EXCEPTION 'Target not found' USING ERRCODE = 'P0002';
  END IF;

  INSERT INTO public.reports (reporter_id, target_type, target_id, reason, details)
  VALUES (v_uid, p_target_type, p_target_id, p_reason, pg_catalog.substr(pg_catalog.coalesce(p_details, ''), 1, 500))
  ON CONFLICT (reporter_id, target_type, target_id)
  DO UPDATE SET reason = EXCLUDED.reason, details = EXCLUDED.details
  RETURNING id INTO v_report_id;

  INSERT INTO public.user_hidden_items (user_id, target_type, target_id, reason)
  VALUES (v_uid, p_target_type, p_target_id, 'reported')
  ON CONFLICT (user_id, target_type, target_id) DO NOTHING;

  SELECT pg_catalog.count(DISTINCT reporter_id)::int INTO v_open_count
  FROM public.reports
  WHERE target_type = p_target_type
    AND target_id = p_target_id
    AND status IN ('open', 'reviewing');

  IF v_open_count >= 3 THEN
    v_auto_hidden := true;
    PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

    UPDATE public.reports
    SET auto_hidden = true
    WHERE target_type = p_target_type AND target_id = p_target_id AND status IN ('open', 'reviewing');

    IF p_target_type = 'post' THEN
      UPDATE public.posts SET is_hidden_by_mod = true WHERE id = p_target_id;
    ELSIF p_target_type = 'comment' THEN
      UPDATE public.post_comments SET is_hidden_by_mod = true WHERE id = p_target_id;
    ELSIF p_target_type = 'plan' THEN
      UPDATE public.plans SET is_hidden_by_mod = true WHERE id = p_target_id;
    ELSIF p_target_type = 'ticket' THEN
      UPDATE public.tickets SET is_hidden_by_mod = true WHERE id = p_target_id;
      UPDATE public.posts SET is_hidden_by_mod = true WHERE ticket_id = p_target_id;
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'report_id', v_report_id,
    'auto_hidden', v_auto_hidden
  );
END;
$$;

-- 5. resolve_share_card: safe public slug lookup for /t/[slug]
CREATE OR REPLACE FUNCTION public.resolve_share_card(p_slug text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_card public.share_cards%ROWTYPE;
  v_author jsonb;
  v_hidden boolean := false;
BEGIN
  SELECT * INTO v_card
  FROM public.share_cards
  WHERE public_slug = pg_catalog.btrim(p_slug)
    AND (expires_at IS NULL OR expires_at > pg_catalog.now());

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Share card not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_uid IS NOT NULL AND public.is_blocked(v_uid, v_card.owner_id) THEN
    RAISE EXCEPTION 'Share card not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_card.post_id IS NOT NULL THEN
    SELECT COALESCE(p.is_hidden_by_mod, false) INTO v_hidden
    FROM public.posts p WHERE p.id = v_card.post_id;
    IF v_hidden THEN
      RAISE EXCEPTION 'Share card not found' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  IF v_card.ticket_id IS NOT NULL THEN
    SELECT COALESCE(t.is_hidden_by_mod, false) INTO v_hidden
    FROM public.tickets t WHERE t.id = v_card.ticket_id;
    IF v_hidden THEN
      RAISE EXCEPTION 'Share card not found' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', p.id,
    'handle', p.handle::text,
    'display_name', p.display_name,
    'avatar_path', p.avatar_path,
    'verified_badge', p.verified_badge
  ) INTO v_author
  FROM public.profiles p
  WHERE p.id = v_card.owner_id AND NOT p.is_suspended;

  IF v_author IS NULL THEN
    RAISE EXCEPTION 'Share card not found' USING ERRCODE = 'P0002';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'share_card', pg_catalog.to_jsonb(v_card),
    'author_public', v_author
  );
END;
$$;

-- 6. mod_resolve_report (moderator / admin only)
CREATE OR REPLACE FUNCTION public.mod_resolve_report(
  p_report_id uuid,
  p_action public.mod_action_type,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role text;
  v_report public.reports%ROWTYPE;
  v_action_id uuid;
  v_new_status public.report_status;
BEGIN
  IF NOT public.is_moderator() THEN
    RAISE EXCEPTION 'Forbidden' USING ERRCODE = '42501';
  END IF;

  SELECT role::text INTO v_role FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_report FROM public.reports WHERE id = p_report_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Report not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  IF p_action = 'hide' THEN
    IF v_report.target_type = 'post' THEN
      UPDATE public.posts SET is_hidden_by_mod = true WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'comment' THEN
      UPDATE public.post_comments SET is_hidden_by_mod = true WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'plan' THEN
      UPDATE public.plans SET is_hidden_by_mod = true WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'ticket' THEN
      UPDATE public.tickets SET is_hidden_by_mod = true WHERE id = v_report.target_id;
      UPDATE public.posts SET is_hidden_by_mod = true WHERE ticket_id = v_report.target_id;
    END IF;
  ELSIF p_action = 'unhide' THEN
    IF v_report.target_type = 'post' THEN
      UPDATE public.posts SET is_hidden_by_mod = false WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'comment' THEN
      UPDATE public.post_comments SET is_hidden_by_mod = false WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'plan' THEN
      UPDATE public.plans SET is_hidden_by_mod = false WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'ticket' THEN
      UPDATE public.tickets SET is_hidden_by_mod = false WHERE id = v_report.target_id;
    END IF;
  ELSIF p_action = 'delete_content' THEN
    IF v_report.target_type = 'post' THEN
      DELETE FROM public.posts WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'comment' THEN
      DELETE FROM public.post_comments WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'plan' THEN
      DELETE FROM public.plans WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'ticket' THEN
      UPDATE public.posts SET is_hidden_by_mod = true WHERE ticket_id = v_report.target_id;
      UPDATE public.tickets SET is_hidden_by_mod = true WHERE id = v_report.target_id;
    END IF;
  ELSIF p_action IN ('suspend', 'ban') THEN
    IF v_report.target_type = 'profile' THEN
      UPDATE public.profiles SET is_suspended = true WHERE id = v_report.target_id;
    ELSIF v_report.target_type = 'post' THEN
      UPDATE public.profiles p SET is_suspended = true
      FROM public.posts po WHERE po.id = v_report.target_id AND p.id = po.author_id;
    ELSIF v_report.target_type = 'comment' THEN
      UPDATE public.profiles p SET is_suspended = true
      FROM public.post_comments c WHERE c.id = v_report.target_id AND p.id = c.author_id;
    ELSIF v_report.target_type = 'plan' THEN
      UPDATE public.profiles p SET is_suspended = true
      FROM public.plans pl WHERE pl.id = v_report.target_id AND p.id = pl.creator_id;
    END IF;
  END IF;

  v_new_status := CASE WHEN p_action = 'dismiss' THEN 'dismissed'::public.report_status ELSE 'actioned'::public.report_status END;

  UPDATE public.reports
  SET status = v_new_status,
      assigned_to = v_uid,
      resolution_note = pg_catalog.substr(p_note, 1, 500),
      resolved_at = pg_catalog.now()
  WHERE id = p_report_id
  RETURNING * INTO v_report;

  INSERT INTO public.moderation_actions (
    actor_id,
    actor_role_snapshot,
    report_id,
    target_type,
    target_id,
    action,
    note
  )
  VALUES (
    v_uid,
    pg_catalog.coalesce(v_role, 'moderator'),
    p_report_id,
    v_report.target_type,
    v_report.target_id,
    p_action,
    pg_catalog.substr(p_note, 1, 500)
  )
  RETURNING id INTO v_action_id;

  RETURN pg_catalog.jsonb_build_object(
    'report', pg_catalog.to_jsonb(v_report),
    'action_id', v_action_id
  );
END;
$$;

-- 7. search_tickets: owner-only FTS + filters + keyset cursor pagination
CREATE OR REPLACE FUNCTION public.search_tickets(
  p_query text DEFAULT NULL,
  p_type public.ticket_type DEFAULT NULL,
  p_status public.ticket_status DEFAULT NULL,
  p_tags text[] DEFAULT NULL,
  p_cursor text DEFAULT NULL,
  p_limit int DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_limit int := pg_catalog.greatest(1, pg_catalog.least(50, pg_catalog.coalesce(p_limit, 20)));
  v_cursor jsonb := public.decode_cursor(p_cursor);
  v_cur_ts timestamptz;
  v_cur_id uuid;
  v_q text := pg_catalog.nullif(pg_catalog.btrim(p_query), '');
  v_tsq tsquery;
  v_items jsonb := '[]'::jsonb;
  v_next_cursor text := NULL;
  v_has_more boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF v_cursor IS NOT NULL THEN
    v_cur_ts := (v_cursor ->> 't')::timestamptz;
    v_cur_id := (v_cursor ->> 'id')::uuid;
  END IF;

  IF v_q IS NOT NULL THEN
    v_tsq := pg_catalog.websearch_to_tsquery('english', v_q);
  END IF;

  WITH matched AS (
    SELECT t.*
    FROM public.tickets t
    WHERE t.owner_id = v_uid
      AND (p_type IS NULL OR t.type = p_type)
      AND (p_status IS NULL OR t.status = p_status)
      AND (p_tags IS NULL OR pg_catalog.cardinality(p_tags) = 0 OR t.tags @> p_tags)
      AND (
        v_q IS NULL
        OR t.search_tsv @@ v_tsq
        OR t.title ILIKE '%' || v_q || '%'
        OR pg_catalog.coalesce(t.place_name, '') ILIKE '%' || v_q || '%'
        OR pg_catalog.coalesce(t.city, '') ILIKE '%' || v_q || '%'
      )
      AND (
        v_cur_ts IS NULL
        OR (t.created_at, t.id) < (v_cur_ts, v_cur_id)
      )
    ORDER BY t.created_at DESC, t.id DESC
    LIMIT v_limit + 1
  ),
  numbered AS (
    SELECT m.*, pg_catalog.row_number() OVER (ORDER BY m.created_at DESC, m.id DESC) AS rn
    FROM matched m
  )
  SELECT
    pg_catalog.coalesce(
      pg_catalog.jsonb_agg(pg_catalog.to_jsonb(n) - 'rn' ORDER BY n.rn) FILTER (WHERE n.rn <= v_limit),
      '[]'::jsonb
    ),
    pg_catalog.bool_or(n.rn > v_limit),
    (
      SELECT public.encode_cursor(n2.created_at, n2.id)
      FROM numbered n2
      WHERE n2.rn = v_limit
      LIMIT 1
    )
  INTO v_items, v_has_more, v_next_cursor
  FROM numbered n;

  IF NOT pg_catalog.coalesce(v_has_more, false) THEN
    v_next_cursor := NULL;
    v_has_more := false;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'next_cursor', v_next_cursor,
    'has_more', v_has_more
  );
END;
$$;

-- 8. search_people: authenticated trigram search returning public_profiles columns only
CREATE OR REPLACE FUNCTION public.search_people(
  p_query text,
  p_cursor text DEFAULT NULL,
  p_limit int DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_limit int := pg_catalog.greatest(1, pg_catalog.least(50, pg_catalog.coalesce(p_limit, 20)));
  v_cursor jsonb := public.decode_cursor(p_cursor);
  v_cur_score double precision;
  v_cur_id uuid;
  v_q text := pg_catalog.lower(pg_catalog.coalesce(pg_catalog.btrim(p_query), ''));
  v_items jsonb := '[]'::jsonb;
  v_next_cursor text := NULL;
  v_has_more boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF v_cursor IS NOT NULL THEN
    v_cur_score := (v_cursor ->> 's')::double precision;
    v_cur_id := (v_cursor ->> 'id')::uuid;
  END IF;

  WITH ranked AS (
    SELECT
      p.id,
      p.handle::text AS handle,
      p.display_name,
      p.bio,
      p.avatar_path,
      p.verified_badge,
      p.is_private_account,
      p.followers_count,
      p.following_count,
      p.posts_count,
      p.torn_count,
      p.created_at,
      public.is_follower(v_uid, p.id) AS viewer_follows,
      (
        CASE
          WHEN v_q = '' THEN 0.0
          WHEN p.handle::text = v_q THEN 3.0
          WHEN p.handle::text LIKE v_q || '%' THEN 2.0
          ELSE pg_catalog.greatest(
            extensions.similarity(p.handle::text, v_q),
            extensions.similarity(pg_catalog.lower(p.display_name), v_q)
          )
        END
      )::double precision AS score
    FROM public.profiles p
    WHERE NOT p.is_suspended
      AND NOT public.is_blocked(v_uid, p.id)
      AND (
        v_q = ''
        OR p.handle::text ILIKE '%' || v_q || '%'
        OR p.display_name ILIKE '%' || v_q || '%'
        OR p.handle::text OPERATOR(extensions.%) v_q
        OR p.display_name OPERATOR(extensions.%) v_q
      )
  ),
  paged AS (
    SELECT r.*
    FROM ranked r
    WHERE v_cur_score IS NULL
       OR (r.score < v_cur_score)
       OR (r.score = v_cur_score AND r.id > v_cur_id)
    ORDER BY r.score DESC, r.id ASC
    LIMIT v_limit + 1
  ),
  numbered AS (
    SELECT p.*, pg_catalog.row_number() OVER (ORDER BY p.score DESC, p.id ASC) AS rn
    FROM paged p
  )
  SELECT
    pg_catalog.coalesce(
      pg_catalog.jsonb_agg(pg_catalog.to_jsonb(n) - 'rn' - 'score' ORDER BY n.rn) FILTER (WHERE n.rn <= v_limit),
      '[]'::jsonb
    ),
    pg_catalog.bool_or(n.rn > v_limit),
    (
      SELECT public.encode_score_cursor(n2.score, n2.id)
      FROM numbered n2
      WHERE n2.rn = v_limit
      LIMIT 1
    )
  INTO v_items, v_has_more, v_next_cursor
  FROM numbered n;

  IF NOT pg_catalog.coalesce(v_has_more, false) THEN
    v_next_cursor := NULL;
    v_has_more := false;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'next_cursor', v_next_cursor,
    'has_more', v_has_more
  );
END;
$$;

-- 9. get_profile_by_handle: safe public profile lookup
CREATE OR REPLACE FUNCTION public.get_profile_by_handle(p_handle text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_profile jsonb;
  v_target_id uuid;
  v_follows boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT
    p.id,
    pg_catalog.jsonb_build_object(
      'id', p.id,
      'handle', p.handle::text,
      'display_name', p.display_name,
      'bio', p.bio,
      'avatar_path', p.avatar_path,
      'verified_badge', p.verified_badge,
      'is_private_account', p.is_private_account,
      'followers_count', p.followers_count,
      'following_count', p.following_count,
      'posts_count', p.posts_count,
      'torn_count', p.torn_count,
      'created_at', p.created_at
    )
  INTO v_target_id, v_profile
  FROM public.profiles p
  WHERE p.handle = pg_catalog.lower(pg_catalog.btrim(p_handle))::extensions.citext
    AND NOT p.is_suspended
    AND NOT public.is_blocked(v_uid, p.id);

  IF v_target_id IS NULL THEN
    RAISE EXCEPTION 'Profile not found' USING ERRCODE = 'P0002';
  END IF;

  v_follows := public.is_follower(v_uid, v_target_id);

  RETURN pg_catalog.jsonb_build_object(
    'profile_public', v_profile,
    'viewer_follows', v_follows
  );
END;
$$;

-- 10. get_feed: following | discover cursor feed with author summary + viewer_liked + viewer_saved
CREATE OR REPLACE FUNCTION public.get_feed(
  p_scope text DEFAULT 'discover',
  p_cursor text DEFAULT NULL,
  p_limit int DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_scope text := pg_catalog.lower(pg_catalog.coalesce(pg_catalog.btrim(p_scope), 'discover'));
  v_limit int := pg_catalog.greatest(1, pg_catalog.least(50, pg_catalog.coalesce(p_limit, 20)));
  v_cursor jsonb := public.decode_cursor(p_cursor);
  v_cur_ts timestamptz;
  v_cur_id uuid;
  v_items jsonb := '[]'::jsonb;
  v_next_cursor text := NULL;
  v_has_more boolean := false;
BEGIN
  IF v_scope NOT IN ('following', 'discover') THEN
    RAISE EXCEPTION 'Invalid feed scope' USING ERRCODE = '22023';
  END IF;

  IF v_scope = 'following' AND v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  IF v_cursor IS NOT NULL THEN
    v_cur_ts := (v_cursor ->> 't')::timestamptz;
    v_cur_id := (v_cursor ->> 'id')::uuid;
  END IF;

  WITH visible_posts AS (
    SELECT
      po.*,
      pg_catalog.jsonb_build_object(
        'id', au.id,
        'handle', au.handle::text,
        'display_name', au.display_name,
        'avatar_path', au.avatar_path,
        'verified_badge', au.verified_badge
      ) AS author,
      CASE
        WHEN v_uid IS NULL THEN false
        ELSE EXISTS (SELECT 1 FROM public.post_likes pl WHERE pl.post_id = po.id AND pl.user_id = v_uid)
      END AS viewer_liked,
      CASE
        WHEN v_uid IS NULL THEN false
        ELSE EXISTS (SELECT 1 FROM public.saved_tickets st WHERE st.post_id = po.id AND st.user_id = v_uid)
      END AS viewer_saved
    FROM public.posts po
    JOIN public.profiles au ON au.id = po.author_id
    WHERE NOT po.is_hidden_by_mod
      AND NOT au.is_suspended
      AND (v_uid IS NULL OR NOT public.is_blocked(v_uid, po.author_id))
      AND (
        v_uid IS NULL
        OR NOT EXISTS (
          SELECT 1 FROM public.mutes m
          WHERE m.muter_id = v_uid AND m.muted_id = po.author_id
        )
      )
      AND (
        v_uid IS NULL
        OR NOT EXISTS (
          SELECT 1 FROM public.user_hidden_items uhi
          WHERE uhi.user_id = v_uid AND uhi.target_type = 'post' AND uhi.target_id = po.id
        )
      )
      AND (
        (v_scope = 'discover' AND po.visibility = 'public')
        OR (
          v_scope = 'following'
          AND (
            po.author_id = v_uid
            OR (
              public.is_follower(v_uid, po.author_id)
              AND po.visibility IN ('public', 'followers')
            )
          )
        )
      )
      AND (
        v_cur_ts IS NULL
        OR (po.created_at, po.id) < (v_cur_ts, v_cur_id)
      )
    ORDER BY po.created_at DESC, po.id DESC
    LIMIT v_limit + 1
  ),
  numbered AS (
    SELECT vp.*, pg_catalog.row_number() OVER (ORDER BY vp.created_at DESC, vp.id DESC) AS rn
    FROM visible_posts vp
  )
  SELECT
    pg_catalog.coalesce(
      pg_catalog.jsonb_agg(pg_catalog.to_jsonb(n) - 'rn' ORDER BY n.rn) FILTER (WHERE n.rn <= v_limit),
      '[]'::jsonb
    ),
    pg_catalog.bool_or(n.rn > v_limit),
    (
      SELECT public.encode_cursor(n2.created_at, n2.id)
      FROM numbered n2
      WHERE n2.rn = v_limit
      LIMIT 1
    )
  INTO v_items, v_has_more, v_next_cursor
  FROM numbered n;

  IF NOT pg_catalog.coalesce(v_has_more, false) THEN
    v_next_cursor := NULL;
    v_has_more := false;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'next_cursor', v_next_cursor,
    'has_more', v_has_more
  );
END;
$$;

-- 11. pick_random_ticket: spinner reel candidate & pick logger
CREATE OR REPLACE FUNCTION public.pick_random_ticket(
  p_type public.ticket_type DEFAULT NULL,
  p_tags text[] DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_exclude_ids uuid[] DEFAULT '{}'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_candidates jsonb := '[]'::jsonb;
  v_candidate_ids uuid[] := '{}';
  v_picked jsonb := NULL;
  v_picked_id uuid := NULL;
  v_spin_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  WITH pool AS (
    SELECT t.*
    FROM public.tickets t
    WHERE t.owner_id = v_uid
      AND t.status IN ('saved', 'planned')
      AND NOT t.is_hidden_by_mod
      AND (p_type IS NULL OR t.type = p_type)
      AND (p_tags IS NULL OR pg_catalog.cardinality(p_tags) = 0 OR t.tags @> p_tags)
      AND (p_city IS NULL OR pg_catalog.btrim(p_city) = '' OR pg_catalog.lower(pg_catalog.coalesce(t.city, '')) = pg_catalog.lower(pg_catalog.btrim(p_city)))
      AND NOT (t.id = ANY(pg_catalog.coalesce(p_exclude_ids, '{}')))
    ORDER BY pg_catalog.random()
    LIMIT 16
  )
  SELECT
    pg_catalog.coalesce(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p)), '[]'::jsonb),
    pg_catalog.coalesce(pg_catalog.array_agg(p.id), '{}')
  INTO v_candidates, v_candidate_ids
  FROM pool p;

  IF pg_catalog.cardinality(v_candidate_ids) > 0 THEN
    v_picked := v_candidates -> 0;
    v_picked_id := (v_picked ->> 'id')::uuid;
  END IF;

  INSERT INTO public.spinner_spins (user_id, filter_json, candidate_ids, picked_ticket_id)
  VALUES (
    v_uid,
    pg_catalog.jsonb_build_object(
      'type', p_type,
      'tags', pg_catalog.coalesce(p_tags, '{}'),
      'city', p_city
    ),
    v_candidate_ids,
    v_picked_id
  )
  RETURNING id INTO v_spin_id;

  RETURN pg_catalog.jsonb_build_object(
    'candidates', v_candidates,
    'picked_ticket', v_picked,
    'spin_id', v_spin_id
  );
END;
$$;

-- 12. join_plan_by_code: safe invite code join respecting blocks and capacity
CREATE OR REPLACE FUNCTION public.join_plan_by_code(
  p_invite_code text,
  p_rsvp public.rsvp_status DEFAULT 'going'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_plan public.plans%ROWTYPE;
  v_invite public.plan_invites%ROWTYPE;
  v_active_count int;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_plan
  FROM public.plans
  WHERE invite_code = pg_catalog.upper(pg_catalog.btrim(p_invite_code))
    AND NOT is_hidden_by_mod
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Plan not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_plan.status = 'cancelled' THEN
    RAISE EXCEPTION 'Plan has been cancelled' USING ERRCODE = '22023';
  END IF;

  IF public.is_blocked(v_uid, v_plan.creator_id) THEN
    RAISE EXCEPTION 'Plan not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_plan.max_attendees IS NOT NULL AND p_rsvp IN ('going', 'maybe') THEN
    SELECT pg_catalog.count(*)::int INTO v_active_count
    FROM public.plan_invites pi
    WHERE pi.plan_id = v_plan.id
      AND pi.user_id <> v_uid
      AND pi.rsvp IN ('going', 'maybe');

    IF v_active_count >= v_plan.max_attendees THEN
      RAISE EXCEPTION 'Plan is at capacity' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  INSERT INTO public.plan_invites (plan_id, user_id, invited_by, rsvp, responded_at)
  VALUES (v_plan.id, v_uid, v_plan.creator_id, p_rsvp, pg_catalog.now())
  ON CONFLICT (plan_id, user_id)
  DO UPDATE SET rsvp = EXCLUDED.rsvp, responded_at = pg_catalog.now()
  RETURNING * INTO v_invite;

  RETURN pg_catalog.jsonb_build_object(
    'plan', pg_catalog.to_jsonb(v_plan),
    'invite', pg_catalog.to_jsonb(v_invite)
  );
END;
$$;

-- 13. mark_notifications_read
CREATE OR REPLACE FUNCTION public.mark_notifications_read(p_ids uuid[] DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_updated int;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;

  PERFORM pg_catalog.set_config('app.bypass_column_guards', 'on', true);

  UPDATE public.notifications
  SET read_at = pg_catalog.now()
  WHERE recipient_id = v_uid
    AND read_at IS NULL
    AND (p_ids IS NULL OR id = ANY(p_ids));

  GET DIAGNOSTICS v_updated = ROW_COUNT;

  RETURN pg_catalog.jsonb_build_object('updated_count', v_updated);
END;
$$;

-- 14. consume_rate_limit (service_role ONLY)
CREATE OR REPLACE FUNCTION public.consume_rate_limit(
  p_key text,
  p_limit int,
  p_window_seconds int
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now timestamptz := pg_catalog.now();
  v_window_start timestamptz;
  v_reset_at timestamptz;
  v_count int;
  v_allowed boolean;
  v_remaining int;
BEGIN
  IF p_limit <= 0 OR p_window_seconds <= 0 THEN
    RAISE EXCEPTION 'Invalid rate limit parameters' USING ERRCODE = '22023';
  END IF;

  v_window_start := pg_catalog.to_timestamp(
    pg_catalog.floor(pg_catalog.extract(epoch FROM v_now) / p_window_seconds) * p_window_seconds
  );
  v_reset_at := v_window_start + (p_window_seconds || ' seconds')::interval;

  INSERT INTO public.rate_limits (key, window_start, count)
  VALUES (p_key, v_window_start, 1)
  ON CONFLICT (key, window_start)
  DO UPDATE SET count = public.rate_limits.count + 1
  RETURNING count INTO v_count;

  v_allowed := v_count <= p_limit;
  v_remaining := pg_catalog.greatest(0, p_limit - v_count);

  RETURN pg_catalog.jsonb_build_object(
    'allowed', v_allowed,
    'remaining', v_remaining,
    'reset_at', v_reset_at
  );
END;
$$;

-- Explicit RPC permissions
REVOKE ALL ON FUNCTION public.consume_rate_limit(text, int, int) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.consume_rate_limit(text, int, int) TO service_role;

REVOKE ALL ON FUNCTION public.mod_resolve_report(uuid, public.mod_action_type, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mod_resolve_report(uuid, public.mod_action_type, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.resolve_share_card(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.resolve_share_card(text) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_feed(text, text, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_feed(text, text, int) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.tear_ticket(uuid, smallint, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tear_ticket(uuid, smallint, text, text, date) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.save_ticket_from_post(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_ticket_from_post(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.toggle_like(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.toggle_like(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.create_report(public.report_target_type, uuid, public.report_reason, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_report(public.report_target_type, uuid, public.report_reason, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.search_tickets(text, public.ticket_type, public.ticket_status, text[], text, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_tickets(text, public.ticket_type, public.ticket_status, text[], text, int) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.search_people(text, text, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_people(text, text, int) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.get_profile_by_handle(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_profile_by_handle(text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.pick_random_ticket(public.ticket_type, text[], text, uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pick_random_ticket(public.ticket_type, text[], text, uuid[]) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.join_plan_by_code(text, public.rsvp_status) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_plan_by_code(text, public.rsvp_status) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.mark_notifications_read(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_notifications_read(uuid[]) TO authenticated, service_role;
