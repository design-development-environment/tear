-- Tear v1 -> gold: Private & Avatar Storage Buckets + Storage RLS Policies
-- Migration 005

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  (
    'raw-captures',
    'raw-captures',
    false,
    10485760,
    ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/heic']
  ),
  (
    'ticket-images',
    'ticket-images',
    false,
    2097152,
    ARRAY['image/jpeg', 'image/webp']
  ),
  (
    'post-media',
    'post-media',
    false,
    2097152,
    ARRAY['image/jpeg', 'image/webp']
  ),
  (
    'avatars',
    'avatars',
    true,
    1048576,
    ARRAY['image/jpeg', 'image/webp']
  ),
  (
    'share-cards',
    'share-cards',
    false,
    3145728,
    ARRAY['image/png', 'image/webp']
  )
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- raw-captures: private, owner read/insert/delete under <uid>/
CREATE POLICY raw_captures_owner_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'raw-captures'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY raw_captures_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'raw-captures'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY raw_captures_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'raw-captures'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- ticket-images: private, owner read/insert/update/delete only
CREATE POLICY ticket_images_owner_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'ticket-images'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY ticket_images_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'ticket-images'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY ticket_images_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'ticket-images'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  )
  WITH CHECK (
    bucket_id = 'ticket-images'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY ticket_images_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'ticket-images'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- post-media: owner write/delete; authorized viewers read via signed URL or RLS matching post visibility
CREATE POLICY post_media_authorized_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'post-media'
    AND (
      (storage.foldername(name))[1] = (SELECT auth.uid())::text
      OR EXISTS (
        SELECT 1 FROM public.posts p
        WHERE (p.image_path = name OR p.thumb_path = name)
          AND public.can_view_post((SELECT auth.uid()), p.id)
      )
    )
  );

CREATE POLICY post_media_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'post-media'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY post_media_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'post-media'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  )
  WITH CHECK (
    bucket_id = 'post-media'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY post_media_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'post-media'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- avatars: public read; owner insert/update/delete
CREATE POLICY avatars_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'avatars');

CREATE POLICY avatars_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY avatars_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  )
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY avatars_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

-- share-cards: private, owner read/insert/update/delete
CREATE POLICY share_cards_owner_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'share-cards'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY share_cards_owner_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'share-cards'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY share_cards_owner_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (
    bucket_id = 'share-cards'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  )
  WITH CHECK (
    bucket_id = 'share-cards'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE POLICY share_cards_owner_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'share-cards'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );
