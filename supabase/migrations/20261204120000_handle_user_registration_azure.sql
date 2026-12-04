-- Microsoft (Entra ID) SSO: azure branch next to google, one shared invite/claim path.
CREATE OR REPLACE FUNCTION public.handle_user_registration()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_provider        text;
  v_hd              text;
  v_tid             text;
  v_email_domain    text;
  v_company_id      uuid;
  v_sso_hd_required boolean;
  v_matched_via     text;
  v_first_name      text;
  v_last_name       text;
  v_description     text;
  v_department      text;
  v_hire_date       bigint;
  v_invite_id       uuid;
BEGIN
  IF NEW.email_confirmed_at IS NULL THEN
    RETURN NEW;
  END IF;

  v_provider := COALESCE(NEW.raw_app_meta_data->>'provider', 'email');

  IF v_provider IN ('google', 'azure') THEN
    v_email_domain := lower(split_part(NEW.email, '@', 2));

    IF v_provider = 'google' THEN
      v_hd := NEW.raw_user_meta_data->>'hd';

      SELECT id, sso_hd_required
        INTO v_company_id, v_sso_hd_required
        FROM public.companies
       WHERE lower(email_domain) = COALESCE(lower(v_hd), v_email_domain)
         AND sso_kind = 'google_oidc'
       LIMIT 1;

      IF v_company_id IS NULL THEN
        RAISE EXCEPTION 'SSO_DOMAIN_NOT_AUTHORIZED';
      END IF;

      IF v_sso_hd_required AND v_hd IS NULL THEN
        RAISE EXCEPTION 'SSO_HD_REQUIRED';
      END IF;

      IF v_sso_hd_required AND lower(v_hd) <> v_email_domain THEN
        RAISE EXCEPTION 'SSO_HD_EMAIL_MISMATCH';
      END IF;
    ELSE
      -- Tenant id is the gate: the Supabase azure provider uses /organizations, so any work tenant gets here.
      v_tid := lower(NEW.raw_user_meta_data->'custom_claims'->>'tid');

      SELECT id
        INTO v_company_id
        FROM public.companies
       WHERE sso_kind = 'microsoft_oidc'
         AND lower(sso_config->>'tenant_id') = v_tid
       LIMIT 1;

      IF v_company_id IS NULL THEN
        RAISE EXCEPTION 'SSO_TENANT_NOT_AUTHORIZED';
      END IF;
    END IF;

    SELECT pi.id, pi.first_name, pi.last_name, pi.description, pi.department, pi.hire_date,
           CASE WHEN LOWER(pi.email) = LOWER(NEW.email) THEN 'email' ELSE 'derived_email' END
      INTO v_invite_id, v_first_name, v_last_name, v_description, v_department, v_hire_date,
           v_matched_via
      FROM public.profile_invites pi
     WHERE pi.company_id = v_company_id
       AND (LOWER(pi.email) = LOWER(NEW.email) OR LOWER(pi.derived_email) = LOWER(NEW.email))
     ORDER BY (LOWER(pi.email) = LOWER(NEW.email)) DESC NULLS LAST
     LIMIT 1;

    IF v_invite_id IS NOT NULL THEN
      INSERT INTO public.profiles (
        user_id, email, status, company_id,
        first_name, last_name, description, department, hire_date,
        profile_invite_id
      )
      VALUES (
        NEW.id, NEW.email, 'active'::public.user_profile_status, v_company_id,
        v_first_name, v_last_name, v_description, v_department, v_hire_date,
        v_invite_id
      )
      ON CONFLICT (user_id) DO UPDATE SET
        email             = EXCLUDED.email,
        status            = 'active'::public.user_profile_status,
        company_id        = EXCLUDED.company_id,
        first_name        = EXCLUDED.first_name,
        last_name         = EXCLUDED.last_name,
        description       = EXCLUDED.description,
        department        = EXCLUDED.department,
        hire_date         = EXCLUDED.hire_date,
        profile_invite_id = EXCLUDED.profile_invite_id;

      INSERT INTO public.user_roles (user_id, role)
      VALUES (NEW.id, 'employee'::public.user_role)
      ON CONFLICT (user_id, role) DO NOTHING;

      UPDATE public.profile_invites
         SET status = 'active'::public.user_profile_status,
             email  = CASE WHEN v_matched_via = 'derived_email' THEN NEW.email ELSE email END
       WHERE id = v_invite_id;

      UPDATE public.employee_pii
         SET user_id    = NEW.id,
             updated_at = now()
       WHERE profile_invite_id = v_invite_id
         AND user_id IS NULL;

      INSERT INTO public.bike_benefits (user_id)
      VALUES (NEW.id)
      ON CONFLICT DO NOTHING;

      INSERT INTO public.company_notifications (company_id, event, event_type, payload)
      VALUES (
        v_company_id, 'user_update', 'created',
        jsonb_build_object(
          'user_id',       NEW.id,
          'employee_name', v_first_name || ' ' || v_last_name,
          'auth_provider', v_provider,
          'matched_via',   v_matched_via
        )
      );

      RETURN NEW;
    END IF;

    -- No invite: pending claim, no role/benefit. Names are placeholders until promote_sso_claim.
    INSERT INTO public.profiles (user_id, email, status, company_id, first_name, last_name)
    VALUES (
      NEW.id, NEW.email, 'pending_sso_claim'::public.user_profile_status, v_company_id,
      COALESCE(NULLIF(NEW.raw_user_meta_data->>'given_name', ''),
               NULLIF(NEW.raw_user_meta_data->'custom_claims'->>'given_name', ''),
               NULLIF(NEW.raw_user_meta_data->>'name', ''),
               NULLIF(NEW.raw_user_meta_data->>'full_name', ''),
               split_part(NEW.email, '@', 1)),
      COALESCE(NULLIF(NEW.raw_user_meta_data->>'family_name', ''),
               NULLIF(NEW.raw_user_meta_data->'custom_claims'->>'family_name', ''),
               '')
    )
    ON CONFLICT (user_id) DO UPDATE SET
      email      = EXCLUDED.email,
      status     = 'pending_sso_claim'::public.user_profile_status,
      company_id = EXCLUDED.company_id;

    INSERT INTO public.sso_pending_claims (user_id, company_id, email, hd, status)
    VALUES (NEW.id, v_company_id, NEW.email, v_hd, 'awaiting_user_info')
    ON CONFLICT DO NOTHING;

    INSERT INTO public.company_notifications (company_id, event, event_type, payload)
    VALUES (
      v_company_id, 'user_update', 'sso_claim_pending',
      jsonb_build_object('user_id', NEW.id, 'email', NEW.email, 'hd', v_hd, 'auth_provider', v_provider)
    );

    RETURN NEW;
  END IF;

  -- ============================================================
  -- email / OTP / password user — VERBATIM from the shipped body.
  -- ============================================================

  -- 1. Resolve company_id and employee fields from profile_invites.
  --    Match on email OR derived_email; prefer the exact-email invite.
  SELECT
    pi.id,
    pi.company_id,
    pi.first_name,
    pi.last_name,
    pi.description,
    pi.department,
    pi.hire_date
  INTO
    v_invite_id,
    v_company_id,
    v_first_name,
    v_last_name,
    v_description,
    v_department,
    v_hire_date
  FROM public.profile_invites pi
  WHERE LOWER(pi.email) = LOWER(NEW.email)
     OR LOWER(pi.derived_email) = LOWER(NEW.email)
  ORDER BY (LOWER(pi.email) = LOWER(NEW.email)) DESC NULLS LAST
  LIMIT 1;

  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'No active invite found for email %', NEW.email;
  END IF;

  -- 2. Create or update profile (must exist before user_roles FK insert).
  --    profile_invite_id stamps the canonical person link.
  INSERT INTO public.profiles (
    user_id, email, status, company_id,
    first_name, last_name, description, department, hire_date,
    profile_invite_id
  )
  VALUES (
    NEW.id, NEW.email, 'active'::public.user_profile_status, v_company_id,
    v_first_name, v_last_name, v_description, v_department, v_hire_date,
    v_invite_id
  )
  ON CONFLICT (user_id) DO UPDATE SET
    email             = EXCLUDED.email,
    status            = 'active'::public.user_profile_status,
    company_id        = EXCLUDED.company_id,
    first_name        = EXCLUDED.first_name,
    last_name         = EXCLUDED.last_name,
    description       = EXCLUDED.description,
    department        = EXCLUDED.department,
    hire_date         = EXCLUDED.hire_date,
    profile_invite_id = EXCLUDED.profile_invite_id;

  -- 3. Assign 'employee' role
  INSERT INTO public.user_roles (user_id, role)
  VALUES (NEW.id, 'employee'::public.user_role)
  ON CONFLICT (user_id, role) DO NOTHING;

  -- 4. Update profile_invites status (by id — covers derived-email matches
  --    where email may be NULL on the invite).
  UPDATE public.profile_invites
  SET status = 'active'::public.user_profile_status
  WHERE id = v_invite_id;

  -- 4.5. Link any pending REGES PII to this user
  UPDATE public.employee_pii
     SET user_id    = NEW.id,
         updated_at = now()
   WHERE profile_invite_id = v_invite_id
     AND user_id IS NULL;

  -- 5. Create bike benefit
  INSERT INTO public.bike_benefits (user_id)
  VALUES (NEW.id)
  ON CONFLICT DO NOTHING;

  -- 6. Insert notification — Realtime postgres_changes delivers it to HR dashboard
  INSERT INTO public.company_notifications (company_id, event, event_type, payload)
  VALUES (
    v_company_id,
    'user_update',
    'created',
    jsonb_build_object(
      'user_id',       NEW.id,
      'employee_name', v_first_name || ' ' || v_last_name
    )
  );

  RETURN NEW;
END;
$function$;


ALTER FUNCTION public.handle_user_registration() OWNER TO postgres;

-- OAuth users have no password; azure joins google in the INSERT re-arm (the UPDATE trigger already covers confirm).
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
AFTER INSERT ON auth.users
FOR EACH ROW
WHEN (
  NEW.email_confirmed_at IS NOT NULL
  AND (
    NEW.encrypted_password IS NOT NULL
    OR NEW.raw_app_meta_data->>'provider' IN ('google', 'azure')
  )
)
EXECUTE FUNCTION public.handle_user_registration();
