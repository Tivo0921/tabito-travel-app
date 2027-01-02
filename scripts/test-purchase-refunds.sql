-- 返金の反映（#85, 20261216000001_purchase_refunds.sql）を PostgreSQL 上で確かめる。
--
-- 使い方（ローカル Supabase 起動中。DB は使い捨てのローカルに限る）:
--   psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" -v ON_ERROR_STOP=1 -f scripts/test-purchase-refunds.sql
-- 全体を1トランザクションで実行して最後に ROLLBACK するので、データは残らない。
-- 失敗すると ASSERT で止まる。最後まで進めば "ALL PASS" を出す。

BEGIN;

INSERT INTO auth.users (id, email) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'buyer@example.com'),
  ('00000000-0000-0000-0000-0000000000c1', 'creator1@example.com')
ON CONFLICT DO NOTHING;
INSERT INTO public.profiles (id) VALUES
  ('00000000-0000-0000-0000-0000000000a1'),
  ('00000000-0000-0000-0000-0000000000c1')
ON CONFLICT DO NOTHING;
INSERT INTO public.areas (id, name) VALUES ('00000000-0000-0000-0000-00000000aaaa', 'rf-test-area');
INSERT INTO public.guides (id, user_id, location) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000c1', 'Tokyo');
-- d1: 非公開（購入者だけが購入記録経由で読める）、d2: 一部返金用
INSERT INTO public.packages (id, guide_id, area_id, price, status) VALUES
  ('00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-00000000aaaa', 2000, 'draft'),
  ('00000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-00000000aaaa', 1000, 'draft');

INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id, stripe_payment_intent_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', 2000, 'JPY', 'completed', 'cs_rf_1', 'pi_rf_1'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1000, 'JPY', 'completed', 'cs_rf_2', 'pi_rf_2');

CREATE TEMP VIEW t_p AS
  SELECT p.stripe_payment_intent_id AS pi, p.status, p.refunded_amount, p.refunded_at, l.status AS ledger_status
  FROM public.purchases p LEFT JOIN public.revenue_ledger l ON l.purchase_id = p.id;
GRANT SELECT ON t_p TO service_role;

-- 0. 既定値: 返金額 0、返金時刻なし
DO $$
BEGIN
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_1') = 0, 'default 0';
  ASSERT (SELECT refunded_at FROM t_p WHERE pi = 'pi_rf_1') IS NULL, 'default null';
  RAISE NOTICE 'PASS 0: 既定値';
END $$;

-- 1. 返金前は購入者が非公開パッケージを読める
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM public.packages WHERE id = '00000000-0000-0000-0000-0000000000d1') = 1, 'buyer reads d1 before refund';
  RAISE NOTICE 'PASS 1: 返金前は閲覧できる';
END $$;

-- 2. 利用者は関数を呼べない（他人の購入を返金済みにできない）
DO $$
BEGIN
  BEGIN
    PERFORM public.apply_stripe_refund('pi_rf_1', 2000, true);
    RAISE EXCEPTION 'authenticated should not execute';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE public.purchases SET status = 'refunded';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 2: authenticated は実行できない';
END $$;
RESET ROLE;
SET LOCAL ROLE anon;
DO $$
BEGIN
  BEGIN
    PERFORM public.apply_stripe_refund('pi_rf_1', 2000, true);
    RAISE EXCEPTION 'anon should not execute';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 2b: anon は実行できない';
END $$;
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_1') = 'completed', 'still completed after denied calls';
END $$;

-- 3. 一部返金: 累計を記録し、status・台帳は変えない
SET LOCAL ROLE service_role;
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_2', 300, false) = 'partial', 'partial 300';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_2') = 300, 'amount 300';
  ASSERT (SELECT refunded_at FROM t_p WHERE pi = 'pi_rf_2') IS NOT NULL, 'refunded_at set';
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_2') = 'completed', 'status kept';
  ASSERT (SELECT ledger_status FROM t_p WHERE pi = 'pi_rf_2') = 'completed', 'ledger kept';
  RAISE NOTICE 'PASS 3: 一部返金は累計だけ記録';
END $$;

-- 4. 再送（同じ累計）は unchanged、古いイベント（小さい累計）でも値は戻らない
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_2', 300, false) = 'unchanged', 'resend unchanged';
  ASSERT public.apply_stripe_refund('pi_rf_2', 100, false) = 'unchanged', 'older event unchanged';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_2') = 300, 'amount not decreased';
  ASSERT public.apply_stripe_refund('pi_rf_2', 600, false) = 'partial', 'second partial';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_2') = 600, 'cumulative overwrite (not 900)';
  RAISE NOTICE 'PASS 4: 冪等・累計で上書き・減らない';
END $$;

-- 5. 累計が購入額に達したら（フラグが false でも）全額返金扱い
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_2', 1000, false) = 'refunded', 'reaches amount';
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_2') = 'refunded', 'status refunded';
  ASSERT (SELECT ledger_status FROM t_p WHERE pi = 'pi_rf_2') = 'refunded', 'ledger follows';
  RAISE NOTICE 'PASS 5: 一部返金の積み上げで全額に達したら refunded';
END $$;

-- 6. 全額返金（Stripe の refunded フラグ）: refunded になり、台帳も追従
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_1', 2000, true) = 'refunded', 'full';
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_1') = 'refunded', 'status refunded';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_1') = 2000, 'amount 2000';
  ASSERT (SELECT ledger_status FROM t_p WHERE pi = 'pi_rf_1') = 'refunded', 'ledger refunded';
  -- 再送しても refunded のまま。completed へは戻らない
  ASSERT public.apply_stripe_refund('pi_rf_1', 2000, true) = 'refunded', 'resend still refunded';
  ASSERT public.apply_stripe_refund('pi_rf_1', 0, false) = 'refunded', 'older event does not revert';
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_1') = 'refunded', 'not reverted';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_1') = 2000, 'amount not reverted';
  RAISE NOTICE 'PASS 6: 全額返金・再送・逆順';
END $$;

-- 7. 存在しない PaymentIntent は not_found、不正な引数は 22023
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_unknown', 100, true) = 'not_found', 'not found';
  BEGIN
    PERFORM public.apply_stripe_refund('pi_rf_1', -1, false);
    RAISE EXCEPTION 'negative should fail';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.apply_stripe_refund('', 1, false);
    RAISE EXCEPTION 'empty pi should fail';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.apply_stripe_refund(NULL, 1, false);
    RAISE EXCEPTION 'null pi should fail';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  RAISE NOTICE 'PASS 7: not_found と引数の検証';
END $$;
RESET ROLE;

-- 8. 全額返金後は購入者が非公開パッケージを読めない。クリエイターの集計からも外れる
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM public.packages WHERE id = '00000000-0000-0000-0000-0000000000d1') = 0, 'buyer cannot read d1 after refund';
  -- 返金状態は購入者本人が自分の購入記録で確かめられる
  ASSERT (SELECT refunded_amount FROM public.purchases WHERE stripe_payment_intent_id = 'pi_rf_1') = 2000, 'buyer sees own refund';
  RAISE NOTICE 'PASS 8: 全額返金後は閲覧できない';
END $$;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', true);
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.get_my_creator_earnings();
  ASSERT r.sales_count = 0 AND r.creator_net = 0, format('refunded excluded, got %s/%s', r.sales_count, r.creator_net);
  RAISE NOTICE 'PASS 9: 返金済みは集計から外れる';
END $$;
RESET ROLE;

-- 10. 同じパッケージを別の購入（重複購入の片方を返金）で持っていれば閲覧は続く
INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id, stripe_payment_intent_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', 2000, 'JPY', 'completed', 'cs_rf_3', 'pi_rf_3');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM public.packages WHERE id = '00000000-0000-0000-0000-0000000000d1') = 1, 'other completed purchase keeps access';
  RAISE NOTICE 'PASS 10: 重複購入の片方を返金しても、残りの購入で閲覧できる';
END $$;
RESET ROLE;

-- 11. CHECK: refunded_amount は負にできない
DO $$
BEGIN
  BEGIN
    UPDATE public.purchases SET refunded_amount = -1 WHERE stripe_payment_intent_id = 'pi_rf_3';
    RAISE EXCEPTION 'negative refunded_amount should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  RAISE NOTICE 'PASS 11: refunded_amount >= 0';
END $$;

-- 12. 全額返金で、その購入のチャットは read_only になる（一部返金では open のまま）
INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id, stripe_payment_intent_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1000, 'JPY', 'completed', 'cs_rf_4', 'pi_rf_4');
INSERT INTO public.chat_threads (purchase_id, package_id, buyer_id, creator_id)
SELECT id, package_id, user_id, '00000000-0000-0000-0000-0000000000c1' FROM public.purchases WHERE stripe_payment_intent_id = 'pi_rf_4';
SET LOCAL ROLE service_role;
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_4', 100, false) = 'partial', 'partial';
  ASSERT (SELECT t.status FROM public.chat_threads t JOIN public.purchases p ON p.id = t.purchase_id
          WHERE p.stripe_payment_intent_id = 'pi_rf_4') = 'open', 'partial keeps chat open';
  ASSERT public.apply_stripe_refund('pi_rf_4', 1000, true) = 'refunded', 'full';
  ASSERT (SELECT t.status FROM public.chat_threads t JOIN public.purchases p ON p.id = t.purchase_id
          WHERE p.stripe_payment_intent_id = 'pi_rf_4') = 'read_only', 'full makes chat read_only';
  RAISE NOTICE 'PASS 12: 全額返金でチャットは read_only';
END $$;

-- 13. 購入記録より先に返金が届いた場合: 控えておき、後から入る購入記録を refunded にする
DO $$
BEGIN
  ASSERT public.apply_stripe_refund('pi_rf_late', 1500, true) = 'not_found', 'not yet recorded';
  ASSERT public.apply_stripe_refund('pi_rf_late', 0, false) = 'not_found', 'older event';
END $$;
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT amount_refunded FROM public.pending_stripe_refunds WHERE payment_intent_id = 'pi_rf_late') = 1500, 'pending kept max';
  ASSERT (SELECT fully_refunded FROM public.pending_stripe_refunds WHERE payment_intent_id = 'pi_rf_late'), 'pending kept full flag';
END $$;
-- verify / Webhook と同じ形の INSERT（status は completed で来る）
INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id, stripe_payment_intent_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1500, 'JPY', 'completed', 'cs_rf_late', 'pi_rf_late')
ON CONFLICT (stripe_session_id) DO NOTHING;
-- 一部返金の控えなら completed のまま入り、累計だけ入る
INSERT INTO public.pending_stripe_refunds (payment_intent_id, amount_refunded, fully_refunded) VALUES ('pi_rf_late2', 200, false);
INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id, stripe_payment_intent_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1500, 'JPY', 'completed', 'cs_rf_late2', 'pi_rf_late2');
DO $$
BEGIN
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_late') = 'refunded', 'late insert lands refunded';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_late') = 1500, 'late insert amount';
  ASSERT NOT EXISTS (SELECT 1 FROM public.revenue_ledger l JOIN public.purchases p ON p.id = l.purchase_id
                     WHERE p.stripe_payment_intent_id = 'pi_rf_late'), 'refunded insert not in ledger';
  ASSERT (SELECT status FROM t_p WHERE pi = 'pi_rf_late2') = 'completed', 'partial pending keeps completed';
  ASSERT (SELECT refunded_amount FROM t_p WHERE pi = 'pi_rf_late2') = 200, 'partial pending amount';
  ASSERT (SELECT ledger_status FROM t_p WHERE pi = 'pi_rf_late2') = 'completed', 'partial pending ledger';
  RAISE NOTICE 'PASS 13: 先に届いた返金は後から入る購入記録に反映される';
END $$;

-- 14. 利用者は控えを読み書きできない
SET LOCAL ROLE authenticated;
DO $$
BEGIN
  BEGIN
    PERFORM 1 FROM public.pending_stripe_refunds;
    RAISE EXCEPTION 'authenticated should not read pending';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    INSERT INTO public.pending_stripe_refunds (payment_intent_id, amount_refunded, fully_refunded) VALUES ('pi_x', 1, true);
    RAISE EXCEPTION 'authenticated should not insert pending';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 14: 利用者は控えを読み書きできない';
END $$;
RESET ROLE;

DO $$ BEGIN RAISE NOTICE 'ALL PASS'; END $$;
ROLLBACK;
