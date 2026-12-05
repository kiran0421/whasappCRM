-- ============================================================
-- 068: promo codes get a per-workspace limit next to the total limit.
--
--   max_per_account   how many payments ONE workspace may use the code
--                     on (default 1). For example 3: a code good for
--                     three renewals of the same workspace.
--   max_redemptions   (unchanged) total uses across all workspaces,
--                     NULL = unlimited. For example 300.
--
-- Until now promo_redemptions had UNIQUE (promo_code_id, account_id),
-- which hard-wired "once per workspace". That constraint is dropped and
-- the limit is checked by billing_promo_check and enforced again, under
-- a row lock on the code, by billing_record_redemption.
--
-- A code limited to new sign-ups is still effectively once per
-- workspace: a workspace has only one first plan.
-- Safe to run more than once.
-- ============================================================

ALTER TABLE promo_codes ADD COLUMN IF NOT EXISTS max_per_account INTEGER NOT NULL DEFAULT 1;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.promo_codes'::regclass
       AND conname = 'promo_codes_max_per_account_check'
  ) THEN
    ALTER TABLE promo_codes
      ADD CONSTRAINT promo_codes_max_per_account_check CHECK (max_per_account BETWEEN 1 AND 100);
  END IF;
END $$;

-- Drop the once-per-workspace unique constraint, whatever it is named.
DO $$
DECLARE
  c TEXT;
BEGIN
  FOR c IN
    SELECT conname FROM pg_constraint
     WHERE conrelid = 'public.promo_redemptions'::regclass AND contype = 'u'
  LOOP
    EXECUTE format('ALTER TABLE promo_redemptions DROP CONSTRAINT %I', c);
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS idx_promo_redemptions_code_account
  ON promo_redemptions (promo_code_id, account_id);

-- Same signature and result as in 066; only the per-workspace rule changes.
CREATE OR REPLACE FUNCTION billing_promo_check(p_code TEXT, p_plan_id UUID, p_account_id UUID, p_stage TEXT)
RETURNS TABLE (ok BOOLEAN, reason TEXT, promo_id UUID, promo_code TEXT, percent_off INTEGER)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_promo promo_codes%ROWTYPE;
  v_used  INTEGER;
BEGIN
  SELECT * INTO v_promo FROM promo_codes WHERE code = upper(btrim(coalesce(p_code, '')));
  IF NOT FOUND OR NOT v_promo.is_active THEN
    RETURN QUERY SELECT FALSE, 'not_found', NULL::UUID, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  IF v_promo.expires_at IS NOT NULL AND v_promo.expires_at <= NOW() THEN
    RETURN QUERY SELECT FALSE, 'expired', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  IF v_promo.max_redemptions IS NOT NULL AND v_promo.redemption_count >= v_promo.max_redemptions THEN
    RETURN QUERY SELECT FALSE, 'used_up', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  IF v_promo.applies_to = 'new' AND p_stage <> 'new' THEN
    RETURN QUERY SELECT FALSE, 'new_only', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  IF v_promo.applies_to = 'renewal' AND p_stage <> 'renewal' THEN
    RETURN QUERY SELECT FALSE, 'renewal_only', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  IF v_promo.plan_ids IS NOT NULL AND NOT (p_plan_id = ANY (v_promo.plan_ids)) THEN
    RETURN QUERY SELECT FALSE, 'not_for_plan', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  SELECT count(*) INTO v_used FROM promo_redemptions r
   WHERE r.promo_code_id = v_promo.id AND r.account_id = p_account_id;
  IF v_used >= coalesce(v_promo.max_per_account, 1) THEN
    RETURN QUERY SELECT FALSE, 'already_used', v_promo.id, NULL::TEXT, NULL::INTEGER; RETURN;
  END IF;
  RETURN QUERY SELECT TRUE, NULL::TEXT, v_promo.id, v_promo.code, v_promo.percent_off;
END;
$$;

-- Records one use. Called once per completed payment (payments are
-- completed exactly once), so every call is a real use. The code row is
-- locked so concurrent payments count one after the other.
CREATE OR REPLACE FUNCTION billing_record_redemption(
  p_promo_id UUID, p_account_id UUID, p_plan_id UUID, p_percent INTEGER, p_stage TEXT, p_user UUID
)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF p_promo_id IS NULL THEN RETURN; END IF;
  PERFORM 1 FROM promo_codes WHERE id = p_promo_id FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  INSERT INTO promo_redemptions (promo_code_id, account_id, plan_id, percent_off, stage, redeemed_by)
  VALUES (p_promo_id, p_account_id, p_plan_id, p_percent, p_stage, p_user);
  UPDATE promo_codes SET redemption_count = redemption_count + 1, updated_at = NOW()
   WHERE id = p_promo_id;
END;
$$;

REVOKE ALL ON FUNCTION billing_promo_check(TEXT, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION billing_record_redemption(UUID, UUID, UUID, INTEGER, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION billing_promo_check(TEXT, UUID, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION billing_record_redemption(UUID, UUID, UUID, INTEGER, TEXT, UUID) TO service_role;
