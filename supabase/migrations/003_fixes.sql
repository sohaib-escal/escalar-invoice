-- ==============================================================================
-- ESCALAR MEDIA — Migration 003 : Correctifs RPC Super Admin & auth.users
-- ==============================================================================
-- Sécurise search_path (extensions pour pgcrypto/crypt), garantit les champs
-- non-null attendus par GoTrue lors de la création de comptes depuis #/admin,
-- et insère l'entrée auth.identities correspondante.

CREATE OR REPLACE FUNCTION public.admin_create_user(
    p_email TEXT,
    p_password TEXT,
    p_full_name TEXT,
    p_role TEXT
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, auth
AS $$
DECLARE
    v_user_id UUID;
    v_email TEXT;
    v_encrypted_pw TEXT;
BEGIN
    IF NOT public.is_super_admin() THEN
        RAISE EXCEPTION 'Accès refusé : privilège Super Admin requis.';
    END IF;

    IF p_role NOT IN ('super_admin', 'member') THEN
        RAISE EXCEPTION 'Rôle invalide : %', p_role;
    END IF;

    IF length(p_password) < 6 THEN
        RAISE EXCEPTION 'Le mot de passe doit comporter au moins 6 caractères.';
    END IF;

    v_email := lower(trim(p_email));
    IF v_email = '' OR position('@' IN v_email) = 0 THEN
        RAISE EXCEPTION 'Adresse e-mail invalide.';
    END IF;

    IF EXISTS (SELECT 1 FROM auth.users WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'Un compte existe déjà avec l''adresse %.', v_email;
    END IF;

    v_user_id := gen_random_uuid();
    v_encrypted_pw := crypt(p_password, gen_salt('bf'));

    INSERT INTO auth.users (
        id,
        instance_id,
        email,
        encrypted_password,
        email_confirmed_at,
        confirmation_token,
        recovery_token,
        email_change_token_new,
        email_change,
        raw_app_meta_data,
        raw_user_meta_data,
        created_at,
        updated_at,
        role,
        aud,
        is_sso_user
    ) VALUES (
        v_user_id,
        '00000000-0000-0000-0000-000000000000',
        v_email,
        v_encrypted_pw,
        now(),
        '',
        '',
        '',
        '',
        '{"provider":"email","providers":["email"]}'::jsonb,
        jsonb_build_object('full_name', p_full_name, 'email_verified', true),
        now(),
        now(),
        'authenticated',
        'authenticated',
        false
    );

    INSERT INTO auth.identities (
        id,
        user_id,
        provider_id,
        identity_data,
        provider,
        last_sign_in_at,
        created_at,
        updated_at
    ) VALUES (
        gen_random_uuid(),
        v_user_id,
        v_user_id::text,
        jsonb_build_object('sub', v_user_id::text, 'email', v_email, 'email_verified', true, 'phone_verified', false),
        'email',
        now(),
        now(),
        now()
    )
    ON CONFLICT DO NOTHING;

    INSERT INTO public.profiles (id, email, full_name, role, is_active)
    VALUES (v_user_id, v_email, p_full_name, p_role, true)
    ON CONFLICT (id) DO UPDATE
    SET role = p_role, full_name = p_full_name, is_active = true;

    INSERT INTO public.audit_log (user_id, action, entity_type, entity_id, details)
    VALUES (auth.uid(), 'user_created', 'user', v_user_id::text, jsonb_build_object('email', v_email, 'role', p_role));

    RETURN jsonb_build_object('id', v_user_id, 'email', v_email, 'role', p_role);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_reset_user_password(
    p_user_id UUID,
    p_new_password TEXT
) RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, auth
AS $$
BEGIN
    IF NOT public.is_super_admin() THEN
        RAISE EXCEPTION 'Accès refusé : privilège Super Admin requis.';
    END IF;

    IF length(p_new_password) < 6 THEN
        RAISE EXCEPTION 'Le mot de passe doit comporter au moins 6 caractères.';
    END IF;

    UPDATE auth.users
    SET encrypted_password = crypt(p_new_password, gen_salt('bf')),
        updated_at = now()
    WHERE id = p_user_id;

    INSERT INTO public.audit_log (user_id, action, entity_type, entity_id, details)
    VALUES (auth.uid(), 'password_reset', 'user', p_user_id::text, '{}'::jsonb);

    RETURN true;
END;
$$;

-- Nettoyage défensif des éventuelles colonnes NULL créées manuellement dans auth.users
UPDATE auth.users
SET confirmation_token = COALESCE(confirmation_token, ''),
    recovery_token = COALESCE(recovery_token, ''),
    email_change_token_new = COALESCE(email_change_token_new, ''),
    email_change = COALESCE(email_change, '')
WHERE confirmation_token IS NULL
   OR recovery_token IS NULL
   OR email_change_token_new IS NULL
   OR email_change IS NULL;
