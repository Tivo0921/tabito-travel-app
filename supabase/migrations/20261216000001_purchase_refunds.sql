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
--     その購入のチャット（chat_threads）は read_only にする。過去のやり取りは読めるが送信はできない。
-- - 一部返金: refunded_amount に累計を記録するだけ。閲覧は維持し、台帳は変えない。
--     一部返金を手数料・クリエイター取り分にどう按分するかはオーナー未決定（#85 の質問 2・3）。
--     決まるまで台帳には反映しないので、一部返金をした場合は人が台帳とのずれを把握する必要がある。
--
-- 【冪等性・順序】
-- Stripe の charge.refunded は返金額の累計（amount_refunded）を持つ。差分を足さず、
-- 累計で上書きする。同じイベントの再送や、古いイベントが後から届いた場合でも
-- 値が戻らないよう GREATEST を取る。refunded から completed へは戻さない。
--
-- 【購入記録より先に返金が届いた場合】
-- checkout.session.completed の処理が遅れている間に返金されると、購入記録がまだ無い。
-- そのときは返金を pending_stripe_refunds に PaymentIntent ID で控えておき、
-- 後から購入記録が INSERT された時点でトリガーが反映する（後から completed で入って
-- 閲覧できてしまうのを防ぐ）。控えには購入者を特定する列を持たせない。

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

-- 既存の返金済み購入のチャットも、新しい返金と同じく送信できなくする
UPDATE public.chat_threads t
   SET status = 'read_only', updated_at = now()
  FROM public.purchases p
 WHERE p.id = t.purchase_id AND p.status = 'refunded' AND t.status = 'open';

-- ────────────────────────────────────────────────
-- 購入記録より先に届いた返金の控え
-- ────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.pending_stripe_refunds (
  payment_intent_id text PRIMARY KEY,
  amount_refunded integer NOT NULL CONSTRAINT pending_stripe_refunds_amount_nonneg CHECK (amount_refunded >= 0),
  fully_refunded boolean NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.pending_stripe_refunds IS
  '購入記録が無い時点で届いた Stripe の返金。購入記録の INSERT 時に反映する（#85）';

ALTER TABLE public.pending_stripe_refunds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pending_stripe_refunds FROM PUBLIC, anon, authenticated;

-- 購入記録の INSERT 時に控えを反映する。status を refunded にして入れるので、
-- 台帳のトリガー（completed の INSERT だけを記録する）はその購入を記録しない
CREATE OR REPLACE FUNCTION public.purchases_apply_pending_refund()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pending public.pending_stripe_refunds%ROWTYPE;
BEGIN
  IF NEW.stripe_payment_intent_id IS NULL THEN
    RETURN NEW;
  END IF;
  -- apply_stripe_refund と同じ鍵で直列化する。同時に走っても、後から来た側が
  -- 先の側の確定した行を見る（READ COMMITTED は文ごとにスナップショットを取り直す）
  PERFORM pg_advisory_xact_lock(hashtextextended('stripe_pi:' || NEW.stripe_payment_intent_id, 0));
  SELECT * INTO v_pending
    FROM public.pending_stripe_refunds
   WHERE payment_intent_id = NEW.stripe_payment_intent_id;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  NEW.refunded_amount := GREATEST(coalesce(NEW.refunded_amount, 0), v_pending.amount_refunded);
  NEW.refunded_at := coalesce(NEW.refunded_at, v_pending.received_at);
  IF v_pending.fully_refunded
     OR (NEW.amount > 0 AND NEW.refunded_amount >= NEW.amount)
  THEN
    NEW.status := 'refunded';
  END IF;
  -- 先に届いた全額返金は台帳に行を作らない（completed の INSERT だけが記録対象）。
  -- クリエイターの集計は通常経路（refunded 行）と同じ結果になる
  -- 控えは消さない（ON CONFLICT DO NOTHING で INSERT されなかった場合にも失わないため）
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS purchases_apply_pending_refund ON public.purchases;
CREATE TRIGGER purchases_apply_pending_refund
  BEFORE INSERT ON public.purchases
  FOR EACH ROW EXECUTE FUNCTION public.purchases_apply_pending_refund();

REVOKE ALL ON FUNCTION public.purchases_apply_pending_refund() FROM PUBLIC, anon, authenticated;

-- ────────────────────────────────────────────────
-- 返金の反映
--
-- 戻り値:
--   'not_found'  … その PaymentIntent の購入記録が無い（返金は pending_stripe_refunds に控えた）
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

  -- 購入記録の INSERT（purchases_apply_pending_refund）と直列化する
  PERFORM pg_advisory_xact_lock(hashtextextended('stripe_pi:' || p_payment_intent_id, 0));

  SELECT * INTO v_purchase
    FROM public.purchases
   WHERE stripe_payment_intent_id = p_payment_intent_id
   FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.pending_stripe_refunds AS pr (payment_intent_id, amount_refunded, fully_refunded)
    VALUES (p_payment_intent_id, p_amount_refunded, coalesce(p_fully_refunded, false))
    ON CONFLICT (payment_intent_id) DO UPDATE
      SET amount_refunded = GREATEST(pr.amount_refunded, EXCLUDED.amount_refunded),
          fully_refunded = pr.fully_refunded OR EXCLUDED.fully_refunded;
    RETURN 'not_found';
  END IF;

  v_new_refunded := GREATEST(v_purchase.refunded_amount, p_amount_refunded);
  v_full := coalesce(p_fully_refunded, false)
            OR (v_purchase.amount > 0 AND v_new_refunded >= v_purchase.amount);

  IF v_full THEN
    -- 返金済みの購入のチャットは送信できなくする（過去のやり取りは読める）。冪等
    UPDATE public.chat_threads
       SET status = 'read_only', updated_at = now()
     WHERE purchase_id = v_purchase.id AND status = 'open';
  END IF;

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
