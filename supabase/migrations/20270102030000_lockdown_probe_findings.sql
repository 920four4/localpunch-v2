-- Security lockdown after the Jan 1-2 2027 probe (IP 136.143.243.77).
--
-- Findings this closes:
--  1. admin_toggle_business / admin_change_role: `get_my_role() <> 'admin'`
--     is NULL for anonymous callers, so the guard was skipped. Anonymous
--     callers could flip any shop's is_active (role changes were still stopped
--     by trg_profiles_role_guard).
--  2. record_punch_for_customer, redeem_card_for_merchant, reverse_last_punch
--     and find_customer_by_contact were executable by anon/authenticated with
--     no caller check: anyone could punch, redeem or undo on any card, and look
--     up a user id by email or phone.
--  3. admin_recent_signups, platform_stats and merchant_program_stats are
--     owner-rights views readable by anon: signup list, revenue and per-shop
--     stats were public.
--  4. punches / redemptions had INSERT policies WITH CHECK (true): anyone could
--     write punches or redemptions straight into the tables.
--  5. punch_cards_update_own let a customer set their own punch_count /
--     is_complete; punch_cards_insert_own let them insert a full card.
--  6. businesses_owner_all let an owner set is_active / subscription fields on
--     their own shop, skipping payment.
--  7. Throwaway / test email domains could sign up. New ones are now locked
--     (banned) on creation and logged to security_events.
--
-- This migration is safe with the app code as deployed before this PR. The
-- follow-up 20270102040000_lockdown_phase2.sql tightens further and must be
-- applied only after the createAdminClient fix in this PR is live.

-- ---------------------------------------------------------------------------
-- Helper: is this request made with the service-role key?
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_service_role()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT coalesce(auth.role(), '') = 'service_role'
$$;

-- ---------------------------------------------------------------------------
-- 1. Admin RPCs: NULL-safe guard, no anon execute
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_change_role(p_user_id uuid, p_role text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF get_my_role() IS DISTINCT FROM 'admin' THEN
    RETURN jsonb_build_object('error', 'not_admin');
  END IF;

  IF p_role NOT IN ('customer', 'merchant', 'admin') THEN
    RETURN jsonb_build_object('error', 'invalid_role');
  END IF;

  UPDATE profiles SET role = p_role WHERE id = p_user_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'user_not_found');
  END IF;

  RETURN jsonb_build_object('success', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_toggle_business(p_business_id uuid, p_is_active boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF get_my_role() IS DISTINCT FROM 'admin' THEN
    RETURN jsonb_build_object('error', 'not_admin');
  END IF;

  UPDATE businesses SET is_active = p_is_active WHERE id = p_business_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'business_not_found');
  END IF;

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_change_role(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_toggle_business(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_change_role(uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_toggle_business(uuid, boolean) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 2. Merchant RPCs: caller must be the service role or the merchant involved
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.find_customer_by_contact(p_phone text DEFAULT NULL, p_email text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id UUID;
  v_phone_digits TEXT;
BEGIN
  IF NOT is_service_role() AND coalesce(get_my_role(), '') NOT IN ('merchant', 'admin') THEN
    RETURN NULL;
  END IF;

  IF p_phone IS NOT NULL AND length(p_phone) > 0 THEN
    v_phone_digits := regexp_replace(p_phone, '[^0-9]', '', 'g');
    SELECT id INTO v_id FROM auth.users
    WHERE phone = v_phone_digits
       OR phone = right(v_phone_digits, 10)
       OR phone = '1' || right(v_phone_digits, 10)
    LIMIT 1;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;

  IF p_email IS NOT NULL AND length(p_email) > 0 THEN
    SELECT id INTO v_id FROM auth.users WHERE lower(email) = lower(p_email) LIMIT 1;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;

  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_punch_for_customer(
  p_customer_id uuid,
  p_program_id uuid,
  p_source text DEFAULT 'manual',
  p_override boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_card        punch_cards%ROWTYPE;
  v_program     loyalty_programs%ROWTYPE;
  v_owner       UUID;
  v_last_at     TIMESTAMPTZ;
  v_new_count   INT;
  v_complete    BOOLEAN;
  v_token_hash  TEXT := encode(
    sha256((p_source || ':' || gen_random_uuid()::text)::bytea),
    'hex'
  );
BEGIN
  IF p_customer_id IS NULL THEN
    RETURN jsonb_build_object('error', 'customer_id required');
  END IF;

  SELECT * INTO v_program FROM loyalty_programs
  WHERE id = p_program_id AND is_active = TRUE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Program not found or inactive');
  END IF;

  SELECT owner_id INTO v_owner FROM businesses WHERE id = v_program.business_id;
  IF NOT is_service_role() AND auth.uid() IS DISTINCT FROM v_owner THEN
    RETURN jsonb_build_object('error', 'not_authorized');
  END IF;

  INSERT INTO punch_cards (customer_id, program_id)
  VALUES (p_customer_id, p_program_id)
  ON CONFLICT (customer_id, program_id) DO NOTHING;

  SELECT * INTO v_card FROM punch_cards
  WHERE customer_id = p_customer_id AND program_id = p_program_id
  FOR UPDATE;

  IF v_card.is_complete THEN
    RETURN jsonb_build_object('error', 'Card already complete — redeem your reward!');
  END IF;

  IF NOT p_override AND v_program.punch_cooldown_hours > 0 THEN
    SELECT MAX(punched_at) INTO v_last_at FROM punches WHERE card_id = v_card.id;
    IF v_last_at IS NOT NULL
       AND v_last_at > NOW() - make_interval(hours => v_program.punch_cooldown_hours)
    THEN
      RETURN jsonb_build_object(
        'error', 'cooldown',
        'message', 'This customer was punched here recently.'
      );
    END IF;
  END IF;

  INSERT INTO punches (card_id, token_hash) VALUES (v_card.id, v_token_hash);

  v_new_count := v_card.punch_count + 1;
  v_complete  := v_new_count >= v_program.punches_required;

  UPDATE punch_cards
  SET punch_count = v_new_count, is_complete = v_complete
  WHERE id = v_card.id;

  RETURN jsonb_build_object(
    'success',          TRUE,
    'punch_count',      v_new_count,
    'punches_required', v_program.punches_required,
    'is_complete',      v_complete,
    'card_id',          v_card.id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.redeem_card_for_merchant(p_card_id uuid, p_merchant_id uuid, p_notes text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_card       punch_cards%ROWTYPE;
  v_program    loyalty_programs%ROWTYPE;
  v_business   businesses%ROWTYPE;
  v_profile    profiles%ROWTYPE;
  v_redemption UUID;
BEGIN
  IF p_card_id IS NULL OR p_merchant_id IS NULL THEN
    RETURN jsonb_build_object('error', 'card_id and merchant_id required');
  END IF;

  SELECT * INTO v_card FROM punch_cards WHERE id = p_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Card not found');
  END IF;

  -- Caller must be the service role or the merchant named. Until the
  -- createAdminClient fix is live, /api/redeem-confirm can still arrive here
  -- carrying the signed-in customer's own session, so the card's customer is
  -- also accepted. Phase 2 removes that allowance.
  IF NOT is_service_role()
     AND auth.uid() IS DISTINCT FROM p_merchant_id
     AND auth.uid() IS DISTINCT FROM v_card.customer_id
  THEN
    RETURN jsonb_build_object('error', 'not_authorized');
  END IF;

  SELECT * INTO v_program FROM loyalty_programs WHERE id = v_card.program_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Program not found');
  END IF;

  SELECT * INTO v_business FROM businesses WHERE id = v_program.business_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Business not found');
  END IF;

  IF v_business.owner_id <> p_merchant_id THEN
    RETURN jsonb_build_object('error', 'This card belongs to a different shop');
  END IF;

  IF NOT v_business.is_active THEN
    RETURN jsonb_build_object('error', 'Your shop isn''t active');
  END IF;

  IF NOT v_card.is_complete THEN
    RETURN jsonb_build_object('error', 'Card isn''t complete yet — nothing to redeem');
  END IF;

  INSERT INTO redemptions (card_id, approved_by, notes)
  VALUES (v_card.id, p_merchant_id, p_notes)
  RETURNING id INTO v_redemption;

  UPDATE punch_cards SET punch_count = 0, is_complete = FALSE WHERE id = v_card.id;

  SELECT * INTO v_profile FROM profiles WHERE id = v_card.customer_id;

  RETURN jsonb_build_object(
    'success',       TRUE,
    'redemption_id', v_redemption,
    'customer_name', COALESCE(v_profile.display_name, 'Customer'),
    'program_name',  v_program.name,
    'reward',        v_program.reward_description,
    'business_name', v_business.name
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.reverse_last_punch(p_card_id uuid, p_merchant_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_card        punch_cards%ROWTYPE;
  v_program     loyalty_programs%ROWTYPE;
  v_business    businesses%ROWTYPE;
  v_punch_id    UUID;
  v_punch_at    TIMESTAMPTZ;
  v_last_redeem TIMESTAMPTZ;
  v_new_count   INT;
BEGIN
  IF p_card_id IS NULL OR p_merchant_id IS NULL THEN
    RETURN jsonb_build_object('error', 'card_id and merchant_id required');
  END IF;

  IF NOT is_service_role() AND auth.uid() IS DISTINCT FROM p_merchant_id THEN
    RETURN jsonb_build_object('error', 'not_authorized');
  END IF;

  SELECT * INTO v_card FROM punch_cards WHERE id = p_card_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Card not found');
  END IF;

  SELECT * INTO v_program FROM loyalty_programs WHERE id = v_card.program_id;
  SELECT * INTO v_business FROM businesses WHERE id = v_program.business_id;
  IF v_business.owner_id IS DISTINCT FROM p_merchant_id THEN
    RETURN jsonb_build_object('error', 'This card belongs to a different shop');
  END IF;

  SELECT id, punched_at INTO v_punch_id, v_punch_at
  FROM punches WHERE card_id = v_card.id
  ORDER BY punched_at DESC LIMIT 1;

  IF v_punch_id IS NULL THEN
    RETURN jsonb_build_object('error', 'No punches to undo');
  END IF;

  SELECT MAX(redeemed_at) INTO v_last_redeem FROM redemptions WHERE card_id = v_card.id;
  IF v_last_redeem IS NOT NULL AND v_punch_at <= v_last_redeem THEN
    RETURN jsonb_build_object(
      'error', 'Nothing to undo — the last punch was already part of a redeemed reward'
    );
  END IF;

  DELETE FROM punches WHERE id = v_punch_id;

  v_new_count := GREATEST(0, v_card.punch_count - 1);

  UPDATE punch_cards
  SET punch_count = v_new_count,
      is_complete = (v_new_count >= v_program.punches_required)
  WHERE id = v_card.id;

  RETURN jsonb_build_object(
    'success',          TRUE,
    'punch_count',      v_new_count,
    'punches_required', v_program.punches_required,
    'is_complete',      (v_new_count >= v_program.punches_required)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.find_customer_by_contact(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_punch_for_customer(uuid, uuid, text, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.redeem_card_for_merchant(uuid, uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.reverse_last_punch(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.find_customer_by_contact(text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.record_punch_for_customer(uuid, uuid, text, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.redeem_card_for_merchant(uuid, uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reverse_last_punch(uuid, uuid) TO authenticated, service_role;

-- Customer-facing RPCs need a signed-in user anyway.
REVOKE ALL ON FUNCTION public.record_punch(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.redeem_card(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_punch(uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.redeem_card(uuid, text) TO authenticated, service_role;

-- Trigger-only / maintenance functions are not API endpoints.
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.profiles_role_guard() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cleanup_expired_tokens() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Stats / admin views: only the right caller sees rows; no anon access
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.admin_recent_signups AS
  SELECT p.id,
         p.role,
         p.display_name,
         p.phone,
         p.created_at,
         p.marketing_consent,
         b.id AS business_id,
         b.name AS business_name,
         b.slug AS business_slug,
         b.is_active AS business_is_active,
         b.subscription_status,
         b.plan_interval,
         b.current_period_end
  FROM profiles p
  LEFT JOIN businesses b ON b.owner_id = p.id
  WHERE is_service_role() OR get_my_role() = 'admin'
  ORDER BY p.created_at DESC;

CREATE OR REPLACE VIEW public.platform_stats AS
  SELECT
    (SELECT count(*) FROM businesses) AS total_businesses,
    (SELECT count(*) FROM businesses WHERE is_active) AS active_businesses,
    (SELECT count(*) FROM businesses WHERE subscription_status = 'active') AS paid_merchants,
    (SELECT count(*) FROM businesses WHERE subscription_status = 'trialing') AS trialing_merchants,
    (SELECT count(*) FROM businesses WHERE subscription_status = 'past_due') AS past_due_merchants,
    (SELECT count(*) FROM businesses WHERE subscription_status = 'canceled') AS canceled_merchants,
    (SELECT count(*) FROM businesses WHERE subscription_status IS NULL AND is_active = false) AS unactivated_merchants,
    (SELECT COALESCE(sum(CASE WHEN plan_interval = 'month' THEN 6000
                              WHEN plan_interval = 'year' THEN 5000
                              ELSE 0 END), 0::bigint)
       FROM businesses WHERE subscription_status = ANY (ARRAY['active', 'trialing'])) AS mrr_cents,
    (SELECT count(*) FROM profiles WHERE role = 'customer') AS total_customers,
    (SELECT count(*) FROM profiles WHERE role = 'merchant') AS total_merchants,
    (SELECT count(*) FROM punches) AS total_punches,
    (SELECT count(*) FROM redemptions) AS total_redemptions,
    (SELECT count(*) FROM profiles WHERE role = 'customer' AND created_at > now() - interval '7 days') AS new_customers_7d,
    (SELECT count(*) FROM businesses WHERE created_at > now() - interval '7 days') AS new_businesses_7d,
    (SELECT count(*) FROM businesses
      WHERE subscription_status = ANY (ARRAY['active', 'trialing'])
        AND created_at > now() - interval '7 days') AS new_paid_7d
  WHERE is_service_role() OR get_my_role() = 'admin';

CREATE OR REPLACE VIEW public.merchant_program_stats AS
  SELECT lp.id AS program_id,
         lp.business_id,
         lp.name AS program_name,
         lp.punches_required,
         count(DISTINCT pc.customer_id) AS total_customers,
         count(p.id) AS total_punches,
         count(r.id) AS total_redemptions,
         count(CASE WHEN pc.is_complete THEN 1 ELSE NULL::integer END) AS completed_cards
  FROM loyalty_programs lp
  LEFT JOIN punch_cards pc ON pc.program_id = lp.id
  LEFT JOIN punches p ON p.card_id = pc.id
  LEFT JOIN redemptions r ON r.card_id = pc.id
  WHERE is_service_role()
     OR get_my_role() = 'admin'
     OR EXISTS (SELECT 1 FROM businesses b WHERE b.id = lp.business_id AND b.owner_id = auth.uid())
  GROUP BY lp.id, lp.business_id, lp.name, lp.punches_required;

REVOKE ALL ON public.admin_recent_signups FROM anon, authenticated;
REVOKE ALL ON public.platform_stats FROM anon, authenticated;
REVOKE ALL ON public.merchant_program_stats FROM anon, authenticated;
GRANT SELECT ON public.admin_recent_signups TO authenticated;
GRANT SELECT ON public.platform_stats TO authenticated;
GRANT SELECT ON public.merchant_program_stats TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. punches / redemptions: written only by the SECURITY DEFINER RPCs
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS punches_service_insert ON public.punches;
DROP POLICY IF EXISTS redemptions_service_insert ON public.redemptions;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.punches FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.redemptions FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- 5. punch_cards: customers can't edit counts or create pre-filled cards
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS punch_cards_update_own ON public.punch_cards;
DROP POLICY IF EXISTS punch_cards_insert_own ON public.punch_cards;
CREATE POLICY punch_cards_insert_own ON public.punch_cards
  FOR INSERT
  WITH CHECK (auth.uid() = customer_id AND punch_count = 0 AND is_complete = false);
-- UPDATE/DELETE grants stay: with punch_cards_update_own gone, RLS leaves
-- them to punch_cards_admin_all only.

-- ---------------------------------------------------------------------------
-- 6. businesses: billing / activation fields are set only by the server
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.businesses_billing_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Server (service role), admins, and direct DB sessions (migrations,
  -- SECURITY DEFINER code run without a JWT) may change anything.
  IF is_service_role()
     OR get_my_role() = 'admin'
     OR (auth.uid() IS NULL AND auth.role() IS NULL)
  THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    NEW.is_active := false;
    NEW.stripe_subscription_id := NULL;
    NEW.subscription_status := NULL;
    NEW.plan_interval := NULL;
    NEW.current_period_end := NULL;
    NEW.cancel_at_period_end := false;
    NEW.subscription_activated_at := NULL;
    NEW.stripe_customer_id := NULL;
    NEW.merchant_drip_sent := '{}'::jsonb;
    RETURN NEW;
  END IF;

  IF NEW.is_active IS DISTINCT FROM OLD.is_active
     OR NEW.stripe_subscription_id IS DISTINCT FROM OLD.stripe_subscription_id
     OR NEW.subscription_status IS DISTINCT FROM OLD.subscription_status
     OR NEW.plan_interval IS DISTINCT FROM OLD.plan_interval
     OR NEW.current_period_end IS DISTINCT FROM OLD.current_period_end
     OR NEW.cancel_at_period_end IS DISTINCT FROM OLD.cancel_at_period_end
     OR NEW.subscription_activated_at IS DISTINCT FROM OLD.subscription_activated_at
     OR NEW.owner_id IS DISTINCT FROM OLD.owner_id
  THEN
    RAISE EXCEPTION 'billing_fields_read_only' USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.businesses_billing_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_businesses_billing_guard ON public.businesses;
CREATE TRIGGER trg_businesses_billing_guard
  BEFORE INSERT OR UPDATE ON public.businesses
  FOR EACH ROW
  EXECUTE FUNCTION public.businesses_billing_guard();

-- ---------------------------------------------------------------------------
-- 7. Lock sign-ups from throwaway / test email domains, and log them
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.security_events (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at  timestamptz NOT NULL DEFAULT now(),
  kind        text NOT NULL,
  user_id     uuid,
  email       text,
  detail      jsonb NOT NULL DEFAULT '{}'::jsonb
);
ALTER TABLE public.security_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.security_events FROM anon, authenticated;
CREATE INDEX IF NOT EXISTS security_events_created_at_idx ON public.security_events (created_at DESC);

CREATE OR REPLACE FUNCTION public.is_throwaway_email(p_email text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN p_email IS NULL OR position('@' IN p_email) = 0 THEN false
    ELSE (
      lower(split_part(p_email, '@', 2)) ~ (
        '(^|\.)('
        || 'mailinator\.com|mailinator\.net|mailinator2\.com|'
        || 'guerrillamail\.[a-z.]+|guerrillamailblock\.com|sharklasers\.com|grr\.la|pokemail\.net|spam4\.me|'
        || 'yopmail\.[a-z.]+|10minutemail\.[a-z.]+|temp-mail\.[a-z.]+|tempmail\.[a-z.]+|tempmailo\.com|'
        || 'trashmail\.[a-z.]+|dispostable\.com|getnada\.com|maildrop\.cc|mohmal\.com|'
        || 'throwawaymail\.com|fakeinbox\.com|emailondeck\.com|mailnesia\.com|mintemail\.com|'
        || 'spamgourmet\.com|mailcatch\.com|moakt\.com|tmail\.ws|tmpmail\.(org|net)|'
        || 'burnermail\.io|33mail\.com|mytemp\.email|inboxkitten\.com|discard\.email|'
        || 'example\.(com|org|net)'
        || ')$'
      )
      OR lower(split_part(p_email, '@', 2)) ~ '\.(example|test|invalid|localhost|local)$'
    )
  END
$$;

CREATE OR REPLACE FUNCTION public.lock_throwaway_signup()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF is_throwaway_email(NEW.email) THEN
    NEW.banned_until := 'infinity';
    INSERT INTO public.security_events (kind, user_id, email, detail)
    VALUES ('throwaway_signup_locked', NEW.id, NEW.email,
            jsonb_build_object('domain', lower(split_part(NEW.email, '@', 2))));
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_throwaway_signup() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_lock_throwaway_signup ON auth.users;
CREATE TRIGGER trg_lock_throwaway_signup
  BEFORE INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.lock_throwaway_signup();
