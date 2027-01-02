-- Phase 2 of the Jan 2 2027 lockdown.
--
-- APPLY ONLY AFTER the createAdminClient fix (lib/supabase/server.ts, same PR)
-- is deployed. Before that fix, the server's "admin" client sent the signed-in
-- user's token, so these RPCs ran as `authenticated`; revoking them earlier
-- would break punching, redeeming and undo in the merchant app.
--
-- After the fix every server route calls these as service_role, so signed-in
-- users (including throwaway sign-ups) no longer need to reach them at all.

REVOKE EXECUTE ON FUNCTION public.find_customer_by_contact(text, text) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.record_punch_for_customer(uuid, uuid, text, boolean) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.redeem_card_for_merchant(uuid, uuid, text) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.reverse_last_punch(uuid, uuid) FROM authenticated;

-- Stripe customer id and drip state are also server-only now
-- (/api/stripe/checkout and the merchant-drip cron use the service role).
CREATE OR REPLACE FUNCTION public.businesses_billing_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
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
     OR NEW.stripe_customer_id IS DISTINCT FROM OLD.stripe_customer_id
     OR NEW.stripe_subscription_id IS DISTINCT FROM OLD.stripe_subscription_id
     OR NEW.subscription_status IS DISTINCT FROM OLD.subscription_status
     OR NEW.plan_interval IS DISTINCT FROM OLD.plan_interval
     OR NEW.current_period_end IS DISTINCT FROM OLD.current_period_end
     OR NEW.cancel_at_period_end IS DISTINCT FROM OLD.cancel_at_period_end
     OR NEW.subscription_activated_at IS DISTINCT FROM OLD.subscription_activated_at
     OR NEW.merchant_drip_sent IS DISTINCT FROM OLD.merchant_drip_sent
     OR NEW.owner_id IS DISTINCT FROM OLD.owner_id
  THEN
    RAISE EXCEPTION 'billing_fields_read_only' USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;
