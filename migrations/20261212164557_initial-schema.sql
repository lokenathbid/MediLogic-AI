-- 1. Patient Diagnostic Reports
CREATE TABLE IF NOT EXISTS public.diagnostic_reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id TEXT,
  patient_name TEXT,
  patient_age INT,
  patient_gender TEXT,
  symptoms JSONB DEFAULT '[]'::jsonb,
  primary_condition JSONB,
  differential_conditions JSONB DEFAULT '[]'::jsonb,
  matched_symptoms JSONB DEFAULT '[]'::jsonb,
  unmatched_symptoms JSONB DEFAULT '[]'::jsonb,
  risk_level TEXT DEFAULT 'low',
  recommendations JSONB DEFAULT '[]'::jsonb,
  triage_level TEXT DEFAULT 'routine',
  created_at TIMESTAMPTZ DEFAULT NOW()
);

-- 2. User Medical Profiles
CREATE TABLE IF NOT EXISTS public.user_profiles (
  id TEXT PRIMARY KEY,
  email TEXT,
  name TEXT,
  age INT,
  gender TEXT,
  blood_group TEXT,
  allergies TEXT,
  medical_history TEXT,
  emergency_contact TEXT,
  role TEXT NOT NULL DEFAULT 'user' CHECK (role IN ('user', 'admin')),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);

-- 3. Medical Knowledge Base Conditions
CREATE TABLE IF NOT EXISTS public.knowledge_base_conditions (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  category TEXT NOT NULL,
  description TEXT NOT NULL,
  severity TEXT NOT NULL,
  required_symptoms JSONB DEFAULT '[]'::jsonb,
  characteristic_symptoms JSONB DEFAULT '[]'::jsonb,
  optional_symptoms JSONB DEFAULT '[]'::jsonb,
  risk_level TEXT DEFAULT 'moderate',
  recommended_specialist TEXT,
  clinical_notes TEXT,
  lifestyle_guidance JSONB DEFAULT '[]'::jsonb,
  warning_signs JSONB DEFAULT '[]'::jsonb,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

-- Admin Security & RLS Helper Functions
CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
AS $$
  SELECT COALESCE(
    (SELECT role = 'admin' FROM public.user_profiles WHERE id = auth.uid()::text),
    false
  );
$$;

-- Trigger to prevent client-side tampering of role in user_profiles
CREATE OR REPLACE FUNCTION public.protect_user_role()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  IF NEW.role IS DISTINCT FROM OLD.role THEN
    IF NOT public.is_admin() THEN
      RAISE EXCEPTION 'Unauthorized: only an administrator can change user roles';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trigger_protect_user_role ON public.user_profiles;
CREATE TRIGGER trigger_protect_user_role
  BEFORE UPDATE ON public.user_profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_user_role();

-- Trigger to ensure default user role on profile insert unless admin
CREATE OR REPLACE FUNCTION public.enforce_user_role_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  IF NEW.role = 'admin' THEN
    IF NOT public.is_admin() THEN
      NEW.role := 'user';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trigger_enforce_user_role_insert ON public.user_profiles;
CREATE TRIGGER trigger_enforce_user_role_insert
  BEFORE INSERT ON public.user_profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_user_role_insert();

-- Automatic sync trigger: whenever a new user signs up in auth.users, create their user_profiles row
CREATE OR REPLACE FUNCTION public.handle_new_auth_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  INSERT INTO public.user_profiles (id, email, name, role)
  VALUES (
    NEW.id::text,
    NEW.email,
    COALESCE(NEW.profile->>'name', split_part(NEW.email, '@', 1)),
    'user'
  )
  ON CONFLICT (id) DO UPDATE
  SET
    email = EXCLUDED.email,
    name = CASE
      WHEN public.user_profiles.name IS NULL OR public.user_profiles.name = ''
      THEN EXCLUDED.name
      ELSE public.user_profiles.name
    END;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT OR UPDATE ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.handle_new_auth_user();

-- Secure Admin Directory View: primary source is auth.users
CREATE OR REPLACE VIEW public.admin_user_directory AS
SELECT
  u.id::text AS id,
  u.email,
  COALESCE(p.name, u.profile->>'name', split_part(u.email, '@', 1)) AS name,
  p.age,
  COALESCE(p.gender, 'Unspecified') AS gender,
  p.blood_group,
  p.allergies,
  p.medical_history,
  p.emergency_contact,
  COALESCE(p.role, 'user') AS role,
  COALESCE(p.updated_at, u.updated_at, u.created_at) AS profile_updated_at,
  COALESCE(u.email_verified, false) AS email_verified,
  u.created_at AS account_created_at
FROM auth.users u
LEFT JOIN public.user_profiles p ON u.id = p.id::uuid;

REVOKE ALL ON public.admin_user_directory FROM anon, authenticated;
GRANT SELECT ON public.admin_user_directory TO postgres, project_admin;

-- Enable Row Level Security
ALTER TABLE public.user_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.diagnostic_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.knowledge_base_conditions ENABLE ROW LEVEL SECURITY;

-- RLS Policies: user_profiles
DROP POLICY IF EXISTS "Users can view own profile" ON public.user_profiles;
CREATE POLICY "Users can view own profile"
  ON public.user_profiles FOR SELECT
  TO authenticated
  USING (id = auth.uid()::text OR public.is_admin());

DROP POLICY IF EXISTS "Users can insert own profile" ON public.user_profiles;
CREATE POLICY "Users can insert own profile"
  ON public.user_profiles FOR INSERT
  TO authenticated
  WITH CHECK (id = auth.uid()::text);

DROP POLICY IF EXISTS "Users can update own profile" ON public.user_profiles;
CREATE POLICY "Users can update own profile"
  ON public.user_profiles FOR UPDATE
  TO authenticated
  USING (id = auth.uid()::text OR public.is_admin())
  WITH CHECK (id = auth.uid()::text OR public.is_admin());

-- RLS Policies: diagnostic_reports
DROP POLICY IF EXISTS "Users can view own reports" ON public.diagnostic_reports;
CREATE POLICY "Users can view own reports"
  ON public.diagnostic_reports FOR SELECT
  TO authenticated
  USING (user_id = auth.uid()::text OR public.is_admin());

DROP POLICY IF EXISTS "Authenticated users can insert own reports" ON public.diagnostic_reports;
CREATE POLICY "Authenticated users can insert own reports"
  ON public.diagnostic_reports FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid()::text OR user_id IS NULL);

DROP POLICY IF EXISTS "Anonymous users can insert guest reports" ON public.diagnostic_reports;
CREATE POLICY "Anonymous users can insert guest reports"
  ON public.diagnostic_reports FOR INSERT
  TO anon
  WITH CHECK (user_id IS NULL);

DROP POLICY IF EXISTS "Users can delete own reports" ON public.diagnostic_reports;
CREATE POLICY "Users can delete own reports"
  ON public.diagnostic_reports FOR DELETE
  TO authenticated
  USING (user_id = auth.uid()::text OR public.is_admin());

-- RLS Policies: knowledge_base_conditions
DROP POLICY IF EXISTS "Anyone can read knowledge base conditions" ON public.knowledge_base_conditions;
CREATE POLICY "Anyone can read knowledge base conditions"
  ON public.knowledge_base_conditions FOR SELECT
  TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS "Admins can manage knowledge base conditions" ON public.knowledge_base_conditions;
CREATE POLICY "Admins can manage knowledge base conditions"
  ON public.knowledge_base_conditions FOR ALL
  TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
