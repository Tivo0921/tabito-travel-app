-- Stripe の返金を購入記録に反映する。#85（関連: #60 Webhook, #19 収益分配の台帳）
--
-- Webhook（app/api/stripe/webhook）が charge.refunded を受けたら、
-- service role で apply_stripe_refund() を呼ぶ。
--
-- 【扱い】
-- - 全額返金: purchases.status を 'refunded' にする。
--     閲覧の RLS（20261111000001_purchased_package_access.sql）と購入済み判定は
--     status = 'completed' だけを見るので、その購入による閲覧はできなくなる。
--     収益分配の台帳は既存トリガー（purchases_record_revenue）が status を追従させ、
--     クリエイターの集計（get_my_creator_earnings は completed だけ数える）から外れる。
--     分配の取り消しは「元の分配をそのまま取り消す」だけで、新しい率や按分は決めない。
-- - 一部返金: refunded_amount に累計を記録するだけ。閲覧は維持し、台帳は変えない。
--     一部返金を手数料・クリエイター取り分にどう按分するかはオーナー未決定（#85 の質問 2・3）。
--     決まるまで台帳には反映しないので、一部返金をした場合は人が台帳とのずれを把握する必要がある。
--
-- 【冪等性・順序】
-- Stripe の charge.refunded は返金額の累計（amount_refunded）を持つ。差分を足さず、
-- 累計で上書きする。同じイベントの再送や、古いイベントが後から届いた場合でも
-- 値が戻らないよう GREATEST を取る。refunded から completed へは戻さない。

ALTER TABLE public.purchases
  ADD COLUMN IF NOT EXISTS refunded_amount integer NOT NULL DEFAULT 0
    CONSTRAINT purchases_refunded_amount_nonneg CHECK (refunded_amount >= 0),
  ADD COLUMN IF NOT EXISTS refunded_at timestamptz;

COMMENT ON COLUMN public.purchases.refunded_amount IS
  'Stripe で返金された額の累計（円）。charge.refunded の amount_refunded を反映する（#85）';
COMMENT ON COLUMN public.purchases.refunded_at IS
  '返金額が最後に増えた時刻（#85）';

-- 既存の refunded 行（手動で status を変えたもの）は全額返金済みとみなす
UPDATE public.purchases
   SET refunded_amount = amount
 WHERE status = 'refunded' AND refunded_amount = 0 AND amount > 0;

-- ────────────────────────────────────────────────
-- 返金の反映
--
-- 戻り値:
--   'not_found'  … その PaymentIntent の購入記録が無い
--   'refunded'   … 全額返金として status を refunded にした（すでに refunded の場合も含む）
--   'partial'    … 一部返金として累計だけ記録した
--   'unchanged'  … 返金額が増えていない（再送・順序の入れ替わり）
-- ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.apply_stripe_refund(
  p_payment_intent_id text,
  p_amount_refunded integer,
  p_fully_refunded boolean
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_purchase public.purchases%ROWTYPE;
  v_new_refunded integer;
  v_full boolean;
BEGIN
  IF p_payment_intent_id IS NULL OR p_payment_intent_id = '' THEN
    RAISE EXCEPTION 'payment_intent_id is required' USING ERRCODE = '22023';
  END IF;
  IF p_amount_refunded IS NULL OR p_amount_refunded < 0 THEN
    RAISE EXCEPTION 'amount_refunded must be >= 0' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_purchase
    FROM public.purchases
   WHERE stripe_payment_intent_id = p_payment_intent_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN 'not_found';
  END IF;

  v_new_refunded := GREATEST(v_purchase.refunded_amount, p_amount_refunded);
  v_full := coalesce(p_fully_refunded, false)
            OR (v_purchase.amount > 0 AND v_new_refunded >= v_purchase.amount);

  IF v_new_refunded = v_purchase.refunded_amount
     AND (NOT v_full OR v_purchase.status = 'refunded')
  THEN
    RETURN CASE WHEN v_purchase.status = 'refunded' THEN 'refunded' ELSE 'unchanged' END;
  END IF;

  UPDATE public.purchases
     SET refunded_amount = v_new_refunded,
         refunded_at = CASE WHEN v_new_refunded > v_purchase.refunded_amount
                            THEN now() ELSE refunded_at END,
         -- status の変更は台帳のトリガー（purchases_record_revenue）が追従する
         status = CASE WHEN v_full THEN 'refunded' ELSE status END
   WHERE id = v_purchase.id;

  RETURN CASE WHEN v_full THEN 'refunded' ELSE 'partial' END;
END;
$$;

COMMENT ON FUNCTION public.apply_stripe_refund(text, integer, boolean) IS
  'Stripe の charge.refunded を purchases に反映する。service role（Webhook）専用（#85）';

REVOKE ALL ON FUNCTION public.apply_stripe_refund(text, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_stripe_refund(text, integer, boolean) TO service_role;
