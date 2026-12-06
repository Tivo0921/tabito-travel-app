-- 収益分配の台帳（#19, 20261206000001_revenue_ledger.sql）を PostgreSQL 上で確かめる。
--
-- 使い方（ローカル Supabase 起動中。DB は使い捨てのローカルに限る）:
--   psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" -v ON_ERROR_STOP=1 -f scripts/test-revenue-split.sql
-- 全体を1トランザクションで実行して最後に ROLLBACK するので、データは残らない。
-- 失敗すると ASSERT で止まる。最後まで進めば "ALL PASS" を出す。

BEGIN;

-- テスト用データ
INSERT INTO auth.users (id, email) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'buyer@example.com'),
  ('00000000-0000-0000-0000-0000000000a2', 'buyer2@example.com'),
  ('00000000-0000-0000-0000-0000000000c1', 'creator1@example.com'),
  ('00000000-0000-0000-0000-0000000000c2', 'creator2@example.com'),
  ('00000000-0000-0000-0000-0000000000f1', 'other@example.com')
ON CONFLICT DO NOTHING;
INSERT INTO public.profiles (id) VALUES
  ('00000000-0000-0000-0000-0000000000a1'),
  ('00000000-0000-0000-0000-0000000000a2'),
  ('00000000-0000-0000-0000-0000000000c1'),
  ('00000000-0000-0000-0000-0000000000c2'),
  ('00000000-0000-0000-0000-0000000000f1')
ON CONFLICT DO NOTHING;
INSERT INTO public.areas (id, name) VALUES ('00000000-0000-0000-0000-00000000aaaa', 'rs-test-area');
INSERT INTO public.guides (id, user_id, location) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000c1', 'Tokyo'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000c2', 'Osaka');
INSERT INTO public.packages (id, guide_id, area_id, price, status) VALUES
  ('00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-00000000aaaa', 2000, 'published'),
  ('00000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-00000000aaaa', 1005, 'published');

CREATE TEMP VIEW t_ledger AS
  SELECT p.stripe_session_id AS sid, l.*
  FROM public.revenue_ledger l LEFT JOIN public.purchases p ON p.id = l.purchase_id;

-- 1. 通常の購入: 2000円 → 運営 200 / クリエイター 1800、受取人は c1
INSERT INTO public.purchases (user_id, package_id, amount, currency, status, stripe_session_id)
VALUES ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', 2000, 'JPY', 'completed', 'cs_rs_1');
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM t_ledger WHERE sid = 'cs_rs_1';
  ASSERT r.platform_fee_rate = 0.1, 'rate should be 0.1';
  ASSERT r.platform_fee = 200, format('fee 2000 -> 200, got %s', r.platform_fee);
  ASSERT r.creator_net = 1800, format('net 2000 -> 1800, got %s', r.creator_net);
  ASSERT r.creator_user_id = '00000000-0000-0000-0000-0000000000c1', 'creator should be c1';
  ASSERT r.package_id = '00000000-0000-0000-0000-0000000000d1', 'package kept';
  ASSERT r.status = 'completed', 'status completed';
  RAISE NOTICE 'PASS 1: 2000円の分配と受取人';
END $$;

-- 2. 端数: 1005円 → 101 / 904、1004 → 100、1 → 0 / 1、0 → 0。pending は台帳に入らない
INSERT INTO public.purchases (user_id, package_id, amount, status, stripe_session_id) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1005, 'completed', 'cs_rs_2'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1004, 'completed', 'cs_rs_3'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 1, 'completed', 'cs_rs_4'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 0, 'completed', 'cs_rs_5'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d2', 5, 'pending', 'cs_rs_6');
DO $$
BEGIN
  ASSERT (SELECT platform_fee FROM t_ledger WHERE sid = 'cs_rs_2') = 101, '1005 -> 101';
  ASSERT (SELECT creator_net  FROM t_ledger WHERE sid = 'cs_rs_2') = 904, '1005 -> 904';
  ASSERT (SELECT platform_fee FROM t_ledger WHERE sid = 'cs_rs_3') = 100, '1004 -> 100';
  ASSERT (SELECT platform_fee FROM t_ledger WHERE sid = 'cs_rs_4') = 0, '1 -> 0';
  ASSERT (SELECT creator_net  FROM t_ledger WHERE sid = 'cs_rs_4') = 1, '1 -> net 1';
  ASSERT (SELECT platform_fee + creator_net FROM t_ledger WHERE sid = 'cs_rs_5') = 0, '0 -> 0';
  ASSERT NOT EXISTS (SELECT 1 FROM t_ledger WHERE sid = 'cs_rs_6'), 'pending is not recorded';
  RAISE NOTICE 'PASS 2: 端数の四捨五入・0円・pending は記録しない';
END $$;

-- 3. pending → completed になった時点で記録する（5円 → 0.5 は切り上げで 1）。二重には入らない
UPDATE public.purchases SET status = 'completed' WHERE stripe_session_id = 'cs_rs_6';
UPDATE public.purchases SET status = 'completed' WHERE stripe_session_id = 'cs_rs_6';
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM t_ledger WHERE sid = 'cs_rs_6') = 1, 'recorded once';
  ASSERT (SELECT platform_fee FROM t_ledger WHERE sid = 'cs_rs_6') = 1, '5 -> 1';
  RAISE NOTICE 'PASS 3: pending から completed への変化で1回だけ記録';
END $$;

-- 4. 負の金額は拒否（購入の INSERT ごと失敗する）
DO $$
BEGIN
  BEGIN
    INSERT INTO public.purchases (user_id, package_id, amount, status, stripe_session_id)
    VALUES ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', -1, 'completed', 'cs_rs_neg');
    RAISE EXCEPTION 'negative amount should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  ASSERT NOT EXISTS (SELECT 1 FROM public.purchases WHERE stripe_session_id = 'cs_rs_neg'), 'no purchase row';
  RAISE NOTICE 'PASS 4: 負の金額を拒否';
END $$;

-- 5. 所有者が変わっても過去の受取人は動かない。新しい購入は新しい所有者
UPDATE public.packages SET guide_id = '00000000-0000-0000-0000-0000000000b2'
WHERE id = '00000000-0000-0000-0000-0000000000d1';
INSERT INTO public.purchases (user_id, package_id, amount, status, stripe_session_id)
VALUES ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', 2000, 'completed', 'cs_rs_8');
DO $$
BEGIN
  ASSERT (SELECT creator_user_id FROM t_ledger WHERE sid = 'cs_rs_1') = '00000000-0000-0000-0000-0000000000c1', 'old purchase keeps c1';
  ASSERT (SELECT creator_user_id FROM t_ledger WHERE sid = 'cs_rs_8') = '00000000-0000-0000-0000-0000000000c2', 'new purchase goes to c2';
  RAISE NOTICE 'PASS 5: 所有者変更後も過去の受取人は固定';
END $$;

-- 6. 台帳の分配は UPDATE できず、行も消せない（テーブル所有者でも）。返金は status に追従する
DO $$
DECLARE v_id uuid := (SELECT id FROM t_ledger WHERE sid = 'cs_rs_1');
BEGIN
  BEGIN
    UPDATE public.revenue_ledger SET platform_fee = 0, creator_net = 2000 WHERE id = v_id;
    RAISE EXCEPTION 'fee update should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE public.revenue_ledger SET creator_user_id = '00000000-0000-0000-0000-0000000000f1' WHERE id = v_id;
    RAISE EXCEPTION 'creator update should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE public.revenue_ledger SET amount = 1 WHERE id = v_id;
    RAISE EXCEPTION 'amount update should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM public.revenue_ledger WHERE id = v_id;
    RAISE EXCEPTION 'delete should fail';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE public.purchases SET status = 'refunded' WHERE stripe_session_id = 'cs_rs_8';
  ASSERT (SELECT status FROM t_ledger WHERE sid = 'cs_rs_8') = 'refunded', 'refund follows';
  RAISE NOTICE 'PASS 6: 分配は不変・削除不可、返金は status に追従';
END $$;

-- 7. 売上集計: c1 本人には completed かつ受取人 c1 の分だけ → cs_rs_1 の 1件 2000/200/1800
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', true);
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.get_my_creator_earnings();
  ASSERT r.sales_count = 1, format('c1 count 1, got %s', r.sales_count);
  ASSERT r.gross_amount = 2000 AND r.platform_fee = 200 AND r.creator_net = 1800 AND r.unpaid_net = 1800,
    format('c1 sums, got %s/%s/%s/%s', r.gross_amount, r.platform_fee, r.creator_net, r.unpaid_net);
  RAISE NOTICE 'PASS 7: クリエイター本人の集計';
END $$;

-- 8. c2: completed は cs_rs_2..6（1005+1004+1+0+5）。refunded の cs_rs_8 は含めない
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c2', true);
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.get_my_creator_earnings();
  ASSERT r.sales_count = 5, format('c2 count 5, got %s', r.sales_count);
  ASSERT r.gross_amount = 2015 AND r.platform_fee = 202 AND r.creator_net = 1813,
    format('c2 sums, got %s/%s/%s', r.gross_amount, r.platform_fee, r.creator_net);
  RAISE NOTICE 'PASS 8: refunded を含めない';
END $$;

-- 9. 売上の無い利用者は 0 件 0 円（行は1行返る）
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000f1', true);
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.get_my_creator_earnings();
  ASSERT r.sales_count = 0 AND r.gross_amount = 0 AND r.unpaid_net = 0, 'no sales -> zeros';
  RAISE NOTICE 'PASS 9: 売上なしは 0';
END $$;

-- 10. ログイン利用者は台帳を読めず書けない。クリエイターも購入者の行は読めない
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', true);
DO $$
BEGIN
  BEGIN
    PERFORM 1 FROM public.revenue_ledger;
    RAISE EXCEPTION 'authenticated should not read ledger';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    INSERT INTO public.revenue_ledger (amount, currency, platform_fee_rate, platform_fee, creator_net, status, sold_at, creator_user_id)
    VALUES (100, 'JPY', 0, 0, 100, 'completed', now(), '00000000-0000-0000-0000-0000000000c1');
    RAISE EXCEPTION 'authenticated should not insert ledger';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  ASSERT (SELECT count(*) FROM public.purchases) = 0, 'creator c1 cannot read buyer rows';
  RAISE NOTICE 'PASS 10: 利用者は台帳を読み書きできず、購入者の行も読めない';
END $$;
RESET ROLE;

-- 11. 匿名は集計関数を呼べない
SET LOCAL ROLE anon;
DO $$
BEGIN
  BEGIN
    PERFORM public.get_my_creator_earnings();
    RAISE EXCEPTION 'anon should not execute';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 11: anon は集計関数を実行できない';
END $$;
RESET ROLE;

-- 12. service role は台帳を読めるが、直接は書けない（記録はトリガー経由だけ）
SET LOCAL ROLE service_role;
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM public.revenue_ledger WHERE creator_user_id IS NOT NULL) >= 7, 'service can read';
  BEGIN
    UPDATE public.revenue_ledger SET status = 'refunded';
    RAISE EXCEPTION 'service should not update ledger';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM public.revenue_ledger;
    RAISE EXCEPTION 'service should not delete ledger';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 12: service role は読めるが直接は書けない';
END $$;
-- service role の購入記録（Webhook と同じ経路）でも台帳に入る
INSERT INTO public.purchases (user_id, package_id, amount, status, stripe_session_id)
VALUES ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000d2', 3000, 'completed', 'cs_rs_9');
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT creator_net FROM t_ledger WHERE sid = 'cs_rs_9') = 2700, 'service insert recorded';
  RAISE NOTICE 'PASS 13: service role の購入記録でも台帳に入る';
END $$;

-- 14. 購入者が退会すると purchases は消えるが、台帳の分配と受取人は残る（purchase_id だけ NULL）
DELETE FROM public.profiles WHERE id = '00000000-0000-0000-0000-0000000000a2';
DO $$
BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM public.purchases WHERE stripe_session_id = 'cs_rs_9'), 'purchase deleted';
  ASSERT (SELECT count(*) FROM public.revenue_ledger
          WHERE purchase_id IS NULL AND amount = 3000 AND creator_net = 2700
            AND creator_user_id = '00000000-0000-0000-0000-0000000000c2') = 1, 'ledger kept without buyer';
  RAISE NOTICE 'PASS 14: 購入者の退会後も分配は残る';
END $$;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c2', true);
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM public.get_my_creator_earnings();
  ASSERT r.sales_count = 6 AND r.creator_net = 4513, format('c2 after buyer left, got %s/%s', r.sales_count, r.creator_net);
  RAISE NOTICE 'PASS 15: 購入者の退会でクリエイターの残高は減らない';
END $$;
RESET ROLE;

-- 16. 台帳に購入者を特定する列が無い
DO $$
BEGIN
  ASSERT NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'revenue_ledger'
      AND column_name IN ('user_id', 'buyer_id', 'stripe_session_id', 'stripe_payment_intent_id')
  ), 'ledger must not have buyer columns';
  RAISE NOTICE 'PASS 16: 台帳に購入者の列が無い';
END $$;

-- 17. クリエイターがアカウントを削除しても台帳は残り、受取人だけ NULL になる
DELETE FROM public.profiles WHERE id = '00000000-0000-0000-0000-0000000000c2';
DO $$
BEGIN
  ASSERT (SELECT creator_user_id FROM t_ledger WHERE sid = 'cs_rs_2') IS NULL, 'creator nulled';
  ASSERT (SELECT creator_net FROM t_ledger WHERE sid = 'cs_rs_2') = 904, 'net kept';
  RAISE NOTICE 'PASS 17: 受取人のアカウント削除で NULL、分配は残る';
END $$;

DO $$ BEGIN RAISE NOTICE 'ALL PASS'; END $$;
ROLLBACK;
