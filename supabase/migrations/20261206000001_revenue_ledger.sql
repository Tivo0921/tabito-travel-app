-- 収益分配 段階1: 購入時点の分配を、購入者を特定する列を持たない台帳に確定保存する。#19（親: #15）
--
-- これまで purchases は amount しか持たず、手数料率も受取人も保存していなかった。
-- 率を後で変えると過去の購入まで新しい率で計算し直すことになり、
-- 「誰にいくら払う義務があるか」が確定しない。
--
-- 【購入者の退会との関係（2026-12-06 オーナー決定: #19 の選択肢2）】
-- 分配は purchases の列ではなく、別テーブル revenue_ledger に残す。
-- revenue_ledger は購入者の user_id も Stripe の ID も持たない。
-- purchases は従来どおり購入者のアカウント削除で消える（ON DELETE CASCADE）。
-- そのとき台帳の purchase_id だけが NULL になり、金額・分配・受取人は残るので、
-- クリエイターの未払い残高は購入者の退会で減らない。
-- アカウント削除画面の「購入履歴を含むすべてのデータを削除する」という約束とも矛盾しない。
--
-- 分配の計算は DB のトリガーで行う（アプリからは渡さない）:
--   - 書き込み経路（Webhook / checkout verify）の両方で同じ計算になる
--   - このマイグレーションを先に適用し、コードのデプロイが後になっても、
--     旧コードの INSERT のまま台帳に入る（適用とデプロイの間に購入が失敗しない）
--
-- 計算:
--   platform_fee = round(amount * platform_fee_rate)   … 四捨五入（0.5 は切り上げ）
--   creator_net  = amount - platform_fee
--   creator_user_id = 購入時点の packages.guide_id → guides.user_id
-- 通貨は JPY だけを前提にする（packages.currency は現状すべて JPY。amount は円）。
-- 集計関数も JPY の行だけを数える。他の通貨を売るときは単位と集計を見直すこと。
--
-- 返金: 台帳の status は purchases.status に追従する（completed → refunded）。
-- 一部返金・返金額の記録は #85 で扱う。

-- ────────────────────────────────────────────────
-- 1. 台帳
-- ────────────────────────────────────────────────
CREATE TABLE public.revenue_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- 元の購入。購入者が退会して purchases の行が消えると NULL になる
  purchase_id uuid UNIQUE REFERENCES public.purchases ON DELETE SET NULL,
  -- 売れたパッケージ。購入記録が消えたあとパッケージが削除されると NULL になる
  package_id uuid REFERENCES public.packages ON DELETE SET NULL,
  -- 売れた時点の受取人。後でパッケージの所有者が変わっても過去の支払先は動かない。
  -- クリエイターがアカウントを削除したときは guides.user_id と同じく NULL になる
  creator_user_id uuid REFERENCES public.profiles ON DELETE SET NULL,
  -- 円。currency が JPY 以外になったら単位の扱いを見直すこと
  amount integer NOT NULL CONSTRAINT revenue_ledger_amount_nonneg CHECK (amount >= 0),
  currency varchar(3) NOT NULL,
  platform_fee_rate numeric(5,4) NOT NULL
    CONSTRAINT revenue_ledger_rate_range CHECK (platform_fee_rate >= 0 AND platform_fee_rate <= 1),
  platform_fee integer NOT NULL CONSTRAINT revenue_ledger_fee_nonneg CHECK (platform_fee >= 0),
  creator_net integer NOT NULL CONSTRAINT revenue_ledger_net_nonneg CHECK (creator_net >= 0),
  status text NOT NULL CONSTRAINT revenue_ledger_status CHECK (status IN ('completed', 'refunded')),
  sold_at timestamptz NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT revenue_ledger_split_sum CHECK (platform_fee + creator_net = amount)
);

COMMENT ON TABLE public.revenue_ledger IS
  '収益分配の台帳。購入者を特定する列を持たない。purchases が購入者の退会で消えても残る（#19）';
COMMENT ON COLUMN public.revenue_ledger.creator_user_id IS '購入時点の受取人（packages → guides.user_id を焼き付け）';
COMMENT ON COLUMN public.revenue_ledger.platform_fee_rate IS '購入時点のプラットフォーム手数料率（0.1000 = 10%）';
COMMENT ON COLUMN public.revenue_ledger.platform_fee IS 'プラットフォームの取り分。round(amount * platform_fee_rate)';
COMMENT ON COLUMN public.revenue_ledger.creator_net IS 'クリエイターの取り分。amount - platform_fee';
COMMENT ON COLUMN public.revenue_ledger.status IS 'purchases.status に追従する（completed / refunded）';

-- 受取人での集計と、受取人のアカウント削除（ON DELETE SET NULL）の検索に使う
CREATE INDEX revenue_ledger_creator_user_id_idx ON public.revenue_ledger (creator_user_id) INCLUDE (status);
CREATE INDEX revenue_ledger_package_id_idx ON public.revenue_ledger (package_id);

-- 利用者からは読み書きさせない。クリエイターには集計関数だけを見せる。
-- service role も書き込みはトリガー経由だけにする（読むのは振込の照合用に許す）
ALTER TABLE public.revenue_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.revenue_ledger FROM PUBLIC, anon, authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.revenue_ledger FROM service_role;

-- ────────────────────────────────────────────────
-- 2. 購入が completed になったら台帳に記録し、status の変化を追従させる
-- ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.purchases_record_revenue()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_rate numeric(5,4);
  v_fee integer;
BEGIN
  IF NEW.status = 'completed'
     AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'completed')
     AND NOT EXISTS (SELECT 1 FROM public.revenue_ledger l WHERE l.purchase_id = NEW.id)
  THEN
    IF NEW.amount IS NULL OR NEW.amount < 0 THEN
      RAISE EXCEPTION 'purchases.amount must be >= 0' USING ERRCODE = '23514';
    END IF;
    -- 率は呼び出し側からは受け取らず、ここで決める（現在は 10%）
    v_rate := 0.1000;
    v_fee := round(NEW.amount * v_rate)::integer;

    INSERT INTO public.revenue_ledger
      (purchase_id, package_id, creator_user_id, amount, currency,
       platform_fee_rate, platform_fee, creator_net, status, sold_at)
    SELECT NEW.id, NEW.package_id,
           -- 受取人は購入時点の所有者を引く
           (SELECT g.user_id
              FROM public.packages pk
              JOIN public.guides g ON g.id = pk.guide_id
             WHERE pk.id = NEW.package_id),
           NEW.amount, NEW.currency, v_rate, v_fee, NEW.amount - v_fee,
           'completed', NEW.purchased_at;
  ELSIF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status
        AND NEW.status IN ('completed', 'refunded')
  THEN
    UPDATE public.revenue_ledger SET status = NEW.status WHERE purchase_id = NEW.id;
  END IF;
  RETURN NULL;
END;
$$;

CREATE TRIGGER purchases_record_revenue
  AFTER INSERT OR UPDATE OF status ON public.purchases
  FOR EACH ROW EXECUTE FUNCTION public.purchases_record_revenue();

-- ────────────────────────────────────────────────
-- 3. 確定した分配は変えさせない・消させない
--    許すのは status の変更と、外部キーの ON DELETE SET NULL による NULL 化だけ
-- ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.revenue_ledger_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'revenue_ledger rows cannot be deleted' USING ERRCODE = '23514';
  END IF;
  IF NEW.amount IS DISTINCT FROM OLD.amount
     OR NEW.currency IS DISTINCT FROM OLD.currency
     OR NEW.platform_fee_rate IS DISTINCT FROM OLD.platform_fee_rate
     OR NEW.platform_fee IS DISTINCT FROM OLD.platform_fee
     OR NEW.creator_net IS DISTINCT FROM OLD.creator_net
     OR NEW.sold_at IS DISTINCT FROM OLD.sold_at
     OR NEW.recorded_at IS DISTINCT FROM OLD.recorded_at
     OR NEW.id IS DISTINCT FROM OLD.id
     OR (NEW.purchase_id IS DISTINCT FROM OLD.purchase_id AND NEW.purchase_id IS NOT NULL)
     OR (NEW.package_id IS DISTINCT FROM OLD.package_id AND NEW.package_id IS NOT NULL)
     OR (NEW.creator_user_id IS DISTINCT FROM OLD.creator_user_id AND NEW.creator_user_id IS NOT NULL)
  THEN
    RAISE EXCEPTION 'revenue_ledger split is immutable' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER revenue_ledger_guard
  BEFORE UPDATE OR DELETE ON public.revenue_ledger
  FOR EACH ROW EXECUTE FUNCTION public.revenue_ledger_guard();

-- トリガー関数は直接呼ばれるものではないので、利用者からの EXECUTE を外す
REVOKE ALL ON FUNCTION public.purchases_record_revenue() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.revenue_ledger_guard() FROM PUBLIC, anon, authenticated;

-- ────────────────────────────────────────────────
-- 4. 既存の completed の購入を台帳に入れる（現状はテスト決済のみ。率は既定の 10%）
-- ────────────────────────────────────────────────
INSERT INTO public.revenue_ledger
  (purchase_id, package_id, creator_user_id, amount, currency,
   platform_fee_rate, platform_fee, creator_net, status, sold_at)
SELECT p.id, p.package_id, g.user_id, p.amount, p.currency,
       0.1000, round(p.amount * 0.1000)::integer, p.amount - round(p.amount * 0.1000)::integer,
       p.status, p.purchased_at
FROM public.purchases p
LEFT JOIN public.packages pk ON pk.id = p.package_id
LEFT JOIN public.guides g ON g.id = pk.guide_id
WHERE p.status IN ('completed', 'refunded') AND p.amount >= 0;

-- ────────────────────────────────────────────────
-- 5. クリエイター本人の売上集計
--
-- 台帳は利用者から読めない。集計値だけを返す関数にする。
-- 振込の記録はまだ無いので、unpaid_net は「確定した取り分の合計」と同じ。
-- 振込記録（段階2以降）を入れたら、ここから振込済みを差し引く。
-- ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_my_creator_earnings()
RETURNS TABLE (
  sales_count integer,
  gross_amount bigint,
  platform_fee bigint,
  creator_net bigint,
  unpaid_net bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    count(*)::integer,
    coalesce(sum(l.amount), 0)::bigint,
    coalesce(sum(l.platform_fee), 0)::bigint,
    coalesce(sum(l.creator_net), 0)::bigint,
    coalesce(sum(l.creator_net), 0)::bigint
  FROM public.revenue_ledger l
  WHERE (SELECT auth.uid()) IS NOT NULL
    AND l.creator_user_id = (SELECT auth.uid())
    AND l.status = 'completed'
    AND l.currency = 'JPY';
$$;

REVOKE ALL ON FUNCTION public.get_my_creator_earnings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_creator_earnings() TO authenticated;
