-- 1. Align RLS policies on user_profiles, diagnostic_reports, and knowledge_base_conditions
-- Drop initial policies to avoid duplicate/overlapping rules
DROP POLICY IF EXISTS "Users can view own profile" ON public.user_profiles;
DROP POLICY IF EXISTS "Users can insert own profile" ON public.user_profiles;
DROP POLICY IF EXISTS "Users can update own profile" ON public.user_profiles;
DROP POLICY IF EXISTS "user_profiles_select_policy" ON public.user_profiles;
DROP POLICY IF EXISTS "user_profiles_insert_policy" ON public.user_profiles;
DROP POLICY IF EXISTS "user_profiles_update_policy" ON public.user_profiles;

CREATE POLICY user_profiles_select_policy
  ON public.user_profiles FOR SELECT
  TO authenticated
  USING (((auth.uid() IS NOT NULL AND id = auth.uid()::text) OR public.is_admin()));

CREATE POLICY user_profiles_insert_policy
  ON public.user_profiles FOR INSERT
  TO authenticated
  WITH CHECK (((auth.uid() IS NOT NULL AND id = auth.uid()::text) OR public.is_admin()));

CREATE POLICY user_profiles_update_policy
  ON public.user_profiles FOR UPDATE
  TO authenticated
  USING (((auth.uid() IS NOT NULL AND id = auth.uid()::text) OR public.is_admin()))
  WITH CHECK (((auth.uid() IS NOT NULL AND id = auth.uid()::text) OR public.is_admin()));

DROP POLICY IF EXISTS "Users can view own reports" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "Authenticated users can insert own reports" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "Anonymous users can insert guest reports" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "Users can delete own reports" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "diagnostic_reports_select_policy" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "diagnostic_reports_insert_policy" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "diagnostic_reports_update_policy" ON public.diagnostic_reports;
DROP POLICY IF EXISTS "diagnostic_reports_delete_policy" ON public.diagnostic_reports;

CREATE POLICY diagnostic_reports_select_policy
  ON public.diagnostic_reports FOR SELECT
  TO authenticated
  USING (((auth.uid() IS NOT NULL AND user_id = auth.uid()::text) OR public.is_admin()));

CREATE POLICY diagnostic_reports_insert_policy
  ON public.diagnostic_reports FOR INSERT
  TO anon, authenticated
  WITH CHECK ((user_id IS NULL OR (auth.uid() IS NOT NULL AND user_id = auth.uid()::text) OR public.is_admin()));

CREATE POLICY diagnostic_reports_update_policy
  ON public.diagnostic_reports FOR UPDATE
  TO authenticated
  USING (((auth.uid() IS NOT NULL AND user_id = auth.uid()::text) OR public.is_admin()))
  WITH CHECK (((auth.uid() IS NOT NULL AND user_id = auth.uid()::text) OR public.is_admin()));

CREATE POLICY diagnostic_reports_delete_policy
  ON public.diagnostic_reports FOR DELETE
  TO authenticated
  USING (((auth.uid() IS NOT NULL AND user_id = auth.uid()::text) OR public.is_admin()));

DROP POLICY IF EXISTS "Anyone can read knowledge base conditions" ON public.knowledge_base_conditions;
DROP POLICY IF EXISTS "Admins can manage knowledge base conditions" ON public.knowledge_base_conditions;
DROP POLICY IF EXISTS "knowledge_base_select_policy" ON public.knowledge_base_conditions;
DROP POLICY IF EXISTS "knowledge_base_modify_policy" ON public.knowledge_base_conditions;

CREATE POLICY knowledge_base_select_policy
  ON public.knowledge_base_conditions FOR SELECT
  TO anon, authenticated
  USING (true);

CREATE POLICY knowledge_base_modify_policy
  ON public.knowledge_base_conditions FOR ALL
  TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- 2. Legacy User Mapping Table (keeps legacy UUIDs isolated until verified ownership claim)
CREATE TABLE IF NOT EXISTS public.legacy_user_migrations (
  legacy_user_id TEXT PRIMARY KEY,
  email TEXT NOT NULL,
  legacy_role TEXT NOT NULL DEFAULT 'user' CHECK (legacy_role IN ('user', 'admin')),
  legacy_email_verified BOOLEAN NOT NULL DEFAULT false,
  new_user_id TEXT UNIQUE,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'claimed')),
  claimed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_legacy_user_migrations_lower_email
  ON public.legacy_user_migrations (lower(email));

ALTER TABLE public.legacy_user_migrations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS legacy_user_migrations_admin_select ON public.legacy_user_migrations;
CREATE POLICY legacy_user_migrations_admin_select
  ON public.legacy_user_migrations FOR SELECT
  TO authenticated
  USING (public.is_admin());

-- 3. Ownership-Verified Legacy Account Claim RPC
-- Requires authenticated user with email_verified = true in auth.users.
-- Never transfers 'admin' role automatically.
CREATE OR REPLACE FUNCTION public.claim_legacy_account()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_new_uid UUID;
  v_new_id TEXT;
  v_email TEXT;
  v_verified BOOLEAN;
  v_legacy RECORD;
  v_old_profile RECORD;
  v_reports_count INT := 0;
BEGIN
  v_new_uid := auth.uid();
  IF v_new_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required to claim a legacy account.';
  END IF;

  SELECT id::text, email, COALESCE(email_verified, false)
  INTO v_new_id, v_email, v_verified
  FROM auth.users
  WHERE id = v_new_uid;

  IF v_new_id IS NULL THEN
    RAISE EXCEPTION 'Authenticated user record not found.';
  END IF;

  IF NOT v_verified THEN
    RAISE EXCEPTION 'Email verification is required before claiming a legacy account.';
  END IF;

  SELECT *
  INTO v_legacy
  FROM public.legacy_user_migrations
  WHERE lower(email) = lower(v_email)
    AND status = 'pending'
    AND new_user_id IS NULL
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'claimed', false,
      'reason', 'No pending legacy account found for this verified email.'
    );
  END IF;

  -- Transfer diagnostic reports from legacy_user_id to new_user_id
  UPDATE public.diagnostic_reports
  SET user_id = v_new_id
  WHERE user_id = v_legacy.legacy_user_id;
  GET DIAGNOSTICS v_reports_count = ROW_COUNT;

  -- Merge legacy profile fields into new profile while strictly keeping role = 'user'
  SELECT * INTO v_old_profile
  FROM public.user_profiles
  WHERE id = v_legacy.legacy_user_id;

  IF FOUND THEN
    INSERT INTO public.user_profiles (
      id, email, name, age, gender, blood_group, allergies, medical_history, emergency_contact, role, updated_at
    ) VALUES (
      v_new_id,
      v_email,
      v_old_profile.name,
      v_old_profile.age,
      v_old_profile.gender,
      v_old_profile.blood_group,
      v_old_profile.allergies,
      v_old_profile.medical_history,
      v_old_profile.emergency_contact,
      'user',
      NOW()
    )
    ON CONFLICT (id) DO UPDATE SET
      name = COALESCE(NULLIF(public.user_profiles.name, ''), EXCLUDED.name),
      age = COALESCE(public.user_profiles.age, EXCLUDED.age),
      gender = COALESCE(NULLIF(public.user_profiles.gender, ''), EXCLUDED.gender),
      blood_group = COALESCE(NULLIF(public.user_profiles.blood_group, ''), EXCLUDED.blood_group),
      allergies = COALESCE(NULLIF(public.user_profiles.allergies, ''), EXCLUDED.allergies),
      medical_history = COALESCE(NULLIF(public.user_profiles.medical_history, ''), EXCLUDED.medical_history),
      emergency_contact = COALESCE(NULLIF(public.user_profiles.emergency_contact, ''), EXCLUDED.emergency_contact),
      updated_at = NOW();

    -- Remove unlinked legacy profile row to prevent duplicate directory entries
    DELETE FROM public.user_profiles WHERE id = v_legacy.legacy_user_id;
  END IF;

  UPDATE public.legacy_user_migrations
  SET new_user_id = v_new_id,
      status = 'claimed',
      claimed_at = NOW()
  WHERE legacy_user_id = v_legacy.legacy_user_id;

  RETURN jsonb_build_object(
    'claimed', true,
    'legacy_user_id', v_legacy.legacy_user_id,
    'new_user_id', v_new_id,
    'reports_migrated', v_reports_count,
    'admin_recovery_required', (v_legacy.legacy_role = 'admin')
  );
END;
$$;

REVOKE ALL ON FUNCTION public.claim_legacy_account() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_legacy_account() TO authenticated;

-- 4. Secure Server/CLI-Only Admin Recovery Procedure
-- Callable ONLY by postgres / project_admin (never by anon or authenticated clients).
CREATE OR REPLACE FUNCTION public.protect_user_role()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  IF NEW.role IS DISTINCT FROM OLD.role THEN
    IF session_user IN ('postgres', 'project_admin') THEN
      RETURN NEW;
    END IF;
    IF NOT public.is_admin() THEN
      RAISE EXCEPTION 'Unauthorized: only an administrator can change user roles';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.recover_legacy_admin(target_email TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_legacy RECORD;
  v_auth RECORD;
BEGIN
  SELECT *
  INTO v_legacy
  FROM public.legacy_user_migrations
  WHERE lower(email) = lower(target_email)
    AND legacy_role = 'admin'
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No legacy admin record found for email: %', target_email;
  END IF;

  IF v_legacy.status <> 'claimed' OR v_legacy.new_user_id IS NULL THEN
    RAISE EXCEPTION 'Admin account must first be registered, email-verified, and claimed via claim_legacy_account().';
  END IF;

  SELECT id::text AS id, COALESCE(email_verified, false) AS email_verified
  INTO v_auth
  FROM auth.users
  WHERE id = v_legacy.new_user_id::uuid;

  IF NOT FOUND OR NOT v_auth.email_verified THEN
    RAISE EXCEPTION 'New auth user is missing or email is not verified.';
  END IF;

  UPDATE public.user_profiles
  SET role = 'admin',
      updated_at = NOW()
  WHERE id = v_legacy.new_user_id;

  RETURN jsonb_build_object(
    'recovered', true,
    'email', v_legacy.email,
    'user_id', v_legacy.new_user_id,
    'role', 'admin'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.recover_legacy_admin(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recover_legacy_admin(TEXT) TO postgres, project_admin;
