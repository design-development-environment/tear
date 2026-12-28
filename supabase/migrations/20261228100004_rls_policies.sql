-- Tear v1 -> gold: Row Level Security (all 26 tables) & Safe Public Profiles View
-- Migration 004

-- Helper functions (SECURITY DEFINER, search_path = '')
CREATE OR REPLACE FUNCTION public.is_blocked(a uuid, b uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN a IS NULL OR b IS NULL THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.blocks bl
      WHERE (bl.blocker_id = a AND bl.blocked_id = b)
         OR (bl.blocker_id = b AND bl.blocked_id = a)
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.is_follower(viewer uuid, target uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN viewer IS NULL OR target IS NULL THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.follows f
      WHERE f.follower_id = viewer
        AND f.following_id = target
        AND f.status = 'accepted'
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.is_moderator()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN (SELECT auth.uid()) IS NULL THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = (SELECT auth.uid())
        AND p.role IN ('moderator', 'admin')
        AND NOT p.is_suspended
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.can_view_post(p_viewer uuid, p_post_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.posts po
    JOIN public.profiles au ON au.id = po.author_id
    WHERE po.id = p_post_id
      AND (
        po.author_id = p_viewer
        OR (
          NOT po.is_hidden_by_mod
          AND NOT au.is_suspended
          AND NOT public.is_blocked(p_viewer, po.author_id)
          AND (
            p_viewer IS NULL
            OR NOT EXISTS (
              SELECT 1
              FROM public.user_hidden_items uhi
              WHERE uhi.user_id = p_viewer
                AND uhi.target_type = 'post'
                AND uhi.target_id = po.id
            )
          )
          AND (
            po.visibility = 'public'
            OR (po.visibility = 'followers' AND public.is_follower(p_viewer, po.author_id))
          )
        )
        OR public.is_moderator()
      )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_plan_creator(p_plan_id uuid, p_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_user_id IS NULL THEN false
    ELSE EXISTS (
      SELECT 1 FROM public.plans pl
      WHERE pl.id = p_plan_id AND pl.creator_id = p_user_id
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.is_plan_invitee(p_plan_id uuid, p_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_user_id IS NULL THEN false
    ELSE EXISTS (
      SELECT 1 FROM public.plan_invites pi
      WHERE pi.plan_id = p_plan_id AND pi.user_id = p_user_id
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public.is_ticket_linked_to_reported_public_item(p_ticket_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (
    EXISTS (
      SELECT 1
      FROM public.posts p
      JOIN public.reports r ON r.target_type = 'post' AND r.target_id = p.id
      WHERE p.ticket_id = p_ticket_id AND r.status IN ('open', 'reviewing')
    )
    OR (
      EXISTS (
        SELECT 1
        FROM public.share_cards sc
        WHERE sc.ticket_id = p_ticket_id
          AND (sc.expires_at IS NULL OR sc.expires_at > pg_catalog.now())
      )
      AND EXISTS (
        SELECT 1
        FROM public.reports r
        WHERE r.target_type = 'ticket'
          AND r.target_id = p_ticket_id
          AND r.status IN ('open', 'reviewing')
      )
    )
    OR EXISTS (
      SELECT 1
      FROM public.posts p
      JOIN public.reports r ON r.target_type = 'ticket' AND r.target_id = p.ticket_id
      WHERE p.ticket_id = p_ticket_id AND r.status IN ('open', 'reviewing')
    )
  );
$$;

-- Safe public profile view for authenticated callers (hides timezone, prefs, role, ai_disclosure)
CREATE OR REPLACE VIEW public.public_profiles AS
SELECT
  p.id,
  p.handle,
  p.display_name,
  p.bio,
  p.avatar_path,
  p.verified_badge,
  p.is_private_account,
  p.followers_count,
  p.following_count,
  p.posts_count,
  p.torn_count,
  p.created_at
FROM public.profiles p
WHERE (SELECT auth.uid()) IS NOT NULL
  AND NOT p.is_suspended
  AND NOT public.is_blocked((SELECT auth.uid()), p.id);

REVOKE ALL ON public.public_profiles FROM PUBLIC, anon;
GRANT SELECT ON public.public_profiles TO authenticated, service_role;

-- Enable RLS on ALL 26 tables
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.collections ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.collection_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_media ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_reminders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.follows ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mutes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.posts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.post_likes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.post_comments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.saved_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plan_invites ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plan_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.streaks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stamps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spinner_spins ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_hidden_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.moderation_actions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rate_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.share_cards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.device_push_tokens ENABLE ROW LEVEL SECURITY;

-- 1. profiles
CREATE POLICY profiles_select_owner_or_mod ON public.profiles
  FOR SELECT TO authenticated
  USING (id = (SELECT auth.uid()) OR public.is_moderator());

CREATE POLICY profiles_update_owner ON public.profiles
  FOR UPDATE TO authenticated
  USING (id = (SELECT auth.uid()))
  WITH CHECK (id = (SELECT auth.uid()));

-- 2. collections
CREATE POLICY collections_select ON public.collections
  FOR SELECT TO authenticated
  USING (
    owner_id = (SELECT auth.uid())
    OR (
      NOT public.is_blocked((SELECT auth.uid()), owner_id)
      AND (
        visibility = 'public'
        OR (visibility = 'followers' AND public.is_follower((SELECT auth.uid()), owner_id))
      )
    )
  );

CREATE POLICY collections_insert_owner ON public.collections
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

CREATE POLICY collections_update_owner ON public.collections
  FOR UPDATE TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

CREATE POLICY collections_delete_owner ON public.collections
  FOR DELETE TO authenticated
  USING (owner_id = (SELECT auth.uid()));

-- 3. tickets (unposted private tickets are strictly owner-only)
CREATE POLICY tickets_select_owner_or_reported_mod ON public.tickets
  FOR SELECT TO authenticated
  USING (
    owner_id = (SELECT auth.uid())
    OR (
      public.is_moderator()
      AND public.is_ticket_linked_to_reported_public_item(id)
    )
  );

CREATE POLICY tickets_insert_owner ON public.tickets
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = (SELECT auth.uid())
    AND (
      collection_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.collections c
        WHERE c.id = collection_id AND c.owner_id = (SELECT auth.uid())
      )
    )
  );

CREATE POLICY tickets_update_owner ON public.tickets
  FOR UPDATE TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

CREATE POLICY tickets_delete_owner ON public.tickets
  FOR DELETE TO authenticated
  USING (owner_id = (SELECT auth.uid()));

-- 4. collection_items
CREATE POLICY collection_items_select ON public.collection_items
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = collection_id
        AND (
          c.owner_id = (SELECT auth.uid())
          OR (
            NOT public.is_blocked((SELECT auth.uid()), c.owner_id)
            AND (
              c.visibility = 'public'
              OR (c.visibility = 'followers' AND public.is_follower((SELECT auth.uid()), c.owner_id))
            )
          )
        )
    )
  );

CREATE POLICY collection_items_insert_owner ON public.collection_items
  FOR INSERT TO authenticated
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = collection_id AND c.owner_id = (SELECT auth.uid())
    )
    AND EXISTS (
      SELECT 1 FROM public.tickets t
      WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY collection_items_update_owner ON public.collection_items
  FOR UPDATE TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = collection_id AND c.owner_id = (SELECT auth.uid())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = collection_id AND c.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY collection_items_delete_owner ON public.collection_items
  FOR DELETE TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.collections c
      WHERE c.id = collection_id AND c.owner_id = (SELECT auth.uid())
    )
  );

-- 5. ticket_media (owner only)
CREATE POLICY ticket_media_all_owner ON public.ticket_media
  FOR ALL TO authenticated
  USING (
    owner_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.tickets t
      WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
    )
  )
  WITH CHECK (
    owner_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.tickets t
      WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
    )
  );

-- 6. ticket_reminders (owner only)
CREATE POLICY ticket_reminders_all_owner ON public.ticket_reminders
  FOR ALL TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.tickets t
      WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
    )
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.tickets t
      WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
    )
  );

-- 7. follows
CREATE POLICY follows_select ON public.follows
  FOR SELECT TO authenticated
  USING (
    follower_id = (SELECT auth.uid())
    OR following_id = (SELECT auth.uid())
    OR (
      status = 'accepted'
      AND NOT public.is_blocked((SELECT auth.uid()), follower_id)
      AND NOT public.is_blocked((SELECT auth.uid()), following_id)
    )
  );

CREATE POLICY follows_insert ON public.follows
  FOR INSERT TO authenticated
  WITH CHECK (
    follower_id = (SELECT auth.uid())
    AND NOT public.is_blocked((SELECT auth.uid()), following_id)
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = following_id
        AND NOT p.is_suspended
        AND (status = 'pending' OR NOT p.is_private_account)
    )
  );

CREATE POLICY follows_update_target ON public.follows
  FOR UPDATE TO authenticated
  USING (following_id = (SELECT auth.uid()))
  WITH CHECK (following_id = (SELECT auth.uid()));

CREATE POLICY follows_delete ON public.follows
  FOR DELETE TO authenticated
  USING (follower_id = (SELECT auth.uid()) OR following_id = (SELECT auth.uid()));

-- 8. blocks (blocker only — blocked user cannot enumerate)
CREATE POLICY blocks_select_blocker ON public.blocks
  FOR SELECT TO authenticated
  USING (blocker_id = (SELECT auth.uid()));

CREATE POLICY blocks_insert_blocker ON public.blocks
  FOR INSERT TO authenticated
  WITH CHECK (blocker_id = (SELECT auth.uid()));

CREATE POLICY blocks_delete_blocker ON public.blocks
  FOR DELETE TO authenticated
  USING (blocker_id = (SELECT auth.uid()));

-- 9. mutes
CREATE POLICY mutes_select_muter ON public.mutes
  FOR SELECT TO authenticated
  USING (muter_id = (SELECT auth.uid()));

CREATE POLICY mutes_insert_muter ON public.mutes
  FOR INSERT TO authenticated
  WITH CHECK (muter_id = (SELECT auth.uid()));

CREATE POLICY mutes_delete_muter ON public.mutes
  FOR DELETE TO authenticated
  USING (muter_id = (SELECT auth.uid()));

-- 10. posts
CREATE POLICY posts_select_public_anon ON public.posts
  FOR SELECT TO anon
  USING (
    NOT is_hidden_by_mod
    AND visibility = 'public'
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = author_id AND NOT p.is_suspended
    )
  );

CREATE POLICY posts_select_authenticated ON public.posts
  FOR SELECT TO authenticated
  USING (
    author_id = (SELECT auth.uid())
    OR public.is_moderator()
    OR (
      NOT is_hidden_by_mod
      AND NOT public.is_blocked((SELECT auth.uid()), author_id)
      AND NOT EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = author_id AND p.is_suspended
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.user_hidden_items uhi
        WHERE uhi.user_id = (SELECT auth.uid())
          AND uhi.target_type = 'post'
          AND uhi.target_id = posts.id
      )
      AND (
        visibility = 'public'
        OR (visibility = 'followers' AND public.is_follower((SELECT auth.uid()), author_id))
      )
    )
  );

CREATE POLICY posts_insert_author ON public.posts
  FOR INSERT TO authenticated
  WITH CHECK (
    author_id = (SELECT auth.uid())
    AND (
      ticket_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.tickets t
        WHERE t.id = ticket_id
          AND t.owner_id = (SELECT auth.uid())
          AND NOT t.is_hidden_by_mod
      )
    )
  );

CREATE POLICY posts_update_author ON public.posts
  FOR UPDATE TO authenticated
  USING (author_id = (SELECT auth.uid()))
  WITH CHECK (author_id = (SELECT auth.uid()));

CREATE POLICY posts_delete_author_or_mod ON public.posts
  FOR DELETE TO authenticated
  USING (author_id = (SELECT auth.uid()) OR public.is_moderator());

-- 11. post_likes
CREATE POLICY post_likes_select ON public.post_likes
  FOR SELECT TO authenticated
  USING (
    public.can_view_post((SELECT auth.uid()), post_id)
    AND NOT public.is_blocked((SELECT auth.uid()), user_id)
  );

CREATE POLICY post_likes_insert ON public.post_likes
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_view_post((SELECT auth.uid()), post_id)
  );

CREATE POLICY post_likes_delete ON public.post_likes
  FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- 12. post_comments
CREATE POLICY post_comments_select ON public.post_comments
  FOR SELECT TO authenticated
  USING (
    public.can_view_post((SELECT auth.uid()), post_id)
    AND (
      author_id = (SELECT auth.uid())
      OR public.is_moderator()
      OR (
        NOT is_hidden_by_mod
        AND NOT public.is_blocked((SELECT auth.uid()), author_id)
        AND NOT EXISTS (
          SELECT 1 FROM public.user_hidden_items uhi
          WHERE uhi.user_id = (SELECT auth.uid())
            AND uhi.target_type = 'comment'
            AND uhi.target_id = post_comments.id
        )
      )
    )
  );

CREATE POLICY post_comments_insert ON public.post_comments
  FOR INSERT TO authenticated
  WITH CHECK (
    author_id = (SELECT auth.uid())
    AND public.can_view_post((SELECT auth.uid()), post_id)
  );

CREATE POLICY post_comments_update ON public.post_comments
  FOR UPDATE TO authenticated
  USING (author_id = (SELECT auth.uid()))
  WITH CHECK (author_id = (SELECT auth.uid()));

CREATE POLICY post_comments_delete ON public.post_comments
  FOR DELETE TO authenticated
  USING (
    author_id = (SELECT auth.uid())
    OR public.is_moderator()
    OR EXISTS (
      SELECT 1 FROM public.posts p
      WHERE p.id = post_id AND p.author_id = (SELECT auth.uid())
    )
  );

-- 13. saved_tickets (insert via save_ticket_from_post RPC only)
CREATE POLICY saved_tickets_select_owner ON public.saved_tickets
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

CREATE POLICY saved_tickets_delete_owner ON public.saved_tickets
  FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- 14. plans
CREATE POLICY plans_select ON public.plans
  FOR SELECT TO authenticated
  USING (
    creator_id = (SELECT auth.uid())
    OR public.is_moderator()
    OR (
      NOT is_hidden_by_mod
      AND NOT public.is_blocked((SELECT auth.uid()), creator_id)
      AND (
        public.is_plan_invitee(id, (SELECT auth.uid()))
        OR (visibility = 'followers' AND public.is_follower((SELECT auth.uid()), creator_id))
      )
    )
  );

CREATE POLICY plans_insert_creator ON public.plans
  FOR INSERT TO authenticated
  WITH CHECK (
    creator_id = (SELECT auth.uid())
    AND (
      ticket_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.tickets t
        WHERE t.id = ticket_id AND t.owner_id = (SELECT auth.uid())
      )
    )
  );

CREATE POLICY plans_update_creator ON public.plans
  FOR UPDATE TO authenticated
  USING (creator_id = (SELECT auth.uid()))
  WITH CHECK (creator_id = (SELECT auth.uid()));

CREATE POLICY plans_delete_creator ON public.plans
  FOR DELETE TO authenticated
  USING (creator_id = (SELECT auth.uid()));

-- 15. plan_invites
CREATE POLICY plan_invites_select ON public.plan_invites
  FOR SELECT TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    OR public.is_plan_creator(plan_id, (SELECT auth.uid()))
    OR (
      public.is_plan_invitee(plan_id, (SELECT auth.uid()))
      AND NOT public.is_blocked((SELECT auth.uid()), user_id)
    )
  );

CREATE POLICY plan_invites_insert_creator ON public.plan_invites
  FOR INSERT TO authenticated
  WITH CHECK (
    invited_by = (SELECT auth.uid())
    AND public.is_plan_creator(plan_id, (SELECT auth.uid()))
    AND NOT public.is_blocked((SELECT auth.uid()), user_id)
  );

CREATE POLICY plan_invites_update ON public.plan_invites
  FOR UPDATE TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    OR public.is_plan_creator(plan_id, (SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    OR public.is_plan_creator(plan_id, (SELECT auth.uid()))
  );

CREATE POLICY plan_invites_delete ON public.plan_invites
  FOR DELETE TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    OR public.is_plan_creator(plan_id, (SELECT auth.uid()))
  );

-- 16. plan_messages
CREATE POLICY plan_messages_select ON public.plan_messages
  FOR SELECT TO authenticated
  USING (
    NOT public.is_blocked((SELECT auth.uid()), author_id)
    AND (
      public.is_plan_creator(plan_id, (SELECT auth.uid()))
      OR EXISTS (
        SELECT 1 FROM public.plan_invites pi
        WHERE pi.plan_id = plan_messages.plan_id
          AND pi.user_id = (SELECT auth.uid())
          AND pi.rsvp IN ('going', 'maybe', 'pending')
      )
    )
  );

CREATE POLICY plan_messages_insert ON public.plan_messages
  FOR INSERT TO authenticated
  WITH CHECK (
    author_id = (SELECT auth.uid())
    AND (
      public.is_plan_creator(plan_id, (SELECT auth.uid()))
      OR EXISTS (
        SELECT 1 FROM public.plan_invites pi
        WHERE pi.plan_id = plan_messages.plan_id
          AND pi.user_id = (SELECT auth.uid())
          AND pi.rsvp IN ('going', 'maybe', 'pending')
      )
    )
  );

CREATE POLICY plan_messages_update_author ON public.plan_messages
  FOR UPDATE TO authenticated
  USING (author_id = (SELECT auth.uid()))
  WITH CHECK (author_id = (SELECT auth.uid()));

CREATE POLICY plan_messages_delete ON public.plan_messages
  FOR DELETE TO authenticated
  USING (
    author_id = (SELECT auth.uid())
    OR public.is_plan_creator(plan_id, (SELECT auth.uid()))
  );

-- 17. streaks (owner select; owner may update weekly_target only via guard trigger)
CREATE OR REPLACE FUNCTION public.guard_streak_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.user_id IS DISTINCT FROM OLD.user_id
       OR NEW.current_streak_days IS DISTINCT FROM OLD.current_streak_days
       OR NEW.longest_streak_days IS DISTINCT FROM OLD.longest_streak_days
       OR NEW.last_torn_local_date IS DISTINCT FROM OLD.last_torn_local_date
       OR NEW.total_torn_count IS DISTINCT FROM OLD.total_torn_count
       OR NEW.freeze_tokens IS DISTINCT FROM OLD.freeze_tokens
    THEN
      RAISE EXCEPTION 'Only weekly_target can be updated directly' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_streaks_guard_columns
  BEFORE UPDATE ON public.streaks
  FOR EACH ROW EXECUTE FUNCTION public.guard_streak_immutable_columns();

CREATE POLICY streaks_select_owner ON public.streaks
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

CREATE POLICY streaks_update_owner_target ON public.streaks
  FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));

-- 18. stamps
CREATE POLICY stamps_select ON public.stamps
  FOR SELECT TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    OR (
      NOT public.is_blocked((SELECT auth.uid()), user_id)
      AND EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = stamps.user_id
          AND NOT p.is_suspended
          AND (
            NOT p.is_private_account
            OR public.is_follower((SELECT auth.uid()), stamps.user_id)
          )
      )
    )
  );

-- 19. spinner_spins
CREATE POLICY spinner_spins_all_owner ON public.spinner_spins
  FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));

-- 20. notifications (recipient read/mark-read/delete; inserts via triggers/RPCs only)
CREATE OR REPLACE FUNCTION public.guard_notification_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NOT public.is_trusted_write_context() THEN
    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.recipient_id IS DISTINCT FROM OLD.recipient_id
       OR NEW.actor_id IS DISTINCT FROM OLD.actor_id
       OR NEW.kind IS DISTINCT FROM OLD.kind
       OR NEW.entity_type IS DISTINCT FROM OLD.entity_type
       OR NEW.entity_id IS DISTINCT FROM OLD.entity_id
       OR NEW.payload IS DISTINCT FROM OLD.payload
       OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'Only read_at can be updated on notifications' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_notifications_guard_columns
  BEFORE UPDATE ON public.notifications
  FOR EACH ROW EXECUTE FUNCTION public.guard_notification_immutable_columns();

CREATE POLICY notifications_select_recipient ON public.notifications
  FOR SELECT TO authenticated
  USING (recipient_id = (SELECT auth.uid()));

CREATE POLICY notifications_update_recipient ON public.notifications
  FOR UPDATE TO authenticated
  USING (recipient_id = (SELECT auth.uid()))
  WITH CHECK (recipient_id = (SELECT auth.uid()));

CREATE POLICY notifications_delete_recipient ON public.notifications
  FOR DELETE TO authenticated
  USING (recipient_id = (SELECT auth.uid()));

-- 21. reports (insert/resolve via create_report and mod_resolve_report RPCs)
CREATE POLICY reports_select_reporter_or_mod ON public.reports
  FOR SELECT TO authenticated
  USING (reporter_id = (SELECT auth.uid()) OR public.is_moderator());

-- 22. user_hidden_items
CREATE POLICY user_hidden_items_select_owner ON public.user_hidden_items
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

CREATE POLICY user_hidden_items_insert_owner ON public.user_hidden_items
  FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

CREATE POLICY user_hidden_items_delete_owner ON public.user_hidden_items
  FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- 23. moderation_actions (immutable audit log; mod read only)
CREATE POLICY moderation_actions_select_mod ON public.moderation_actions
  FOR SELECT TO authenticated
  USING (public.is_moderator());

-- 24. rate_limits (service_role only — zero policies for anon/authenticated)

-- 25. share_cards (owner only; public /t/[slug] uses resolve_share_card RPC)
CREATE POLICY share_cards_all_owner ON public.share_cards
  FOR ALL TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

-- 26. device_push_tokens
CREATE POLICY device_push_tokens_all_owner ON public.device_push_tokens
  FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));
