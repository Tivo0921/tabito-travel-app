import type Stripe from 'stripe';
import { createServiceClient } from '@/lib/supabase/service';

/**
 * Stripe の返金（charge.refunded）を purchases に反映する（service role）。#85
 *
 * 判定と更新は DB 関数 apply_stripe_refund（supabase/migrations/20261216000001_purchase_refunds.sql）
 * が1トランザクションで行う:
 * - 全額返金: status を refunded にする → 閲覧できなくなり、収益分配の台帳も refunded に追従する
 * - 一部返金: refunded_amount（累計）だけ記録する。閲覧は維持し、台帳は変えない
 *   （一部返金の按分はオーナー未決定のため）
 * Stripe の amount_refunded は累計なので、再送・順序の入れ替わりがあっても結果は同じになる。
 */
export type ApplyRefundOutcome = 'refunded' | 'partial' | 'unchanged' | 'not_found';

export type ApplyRefundResult =
  | { ok: true; outcome: ApplyRefundOutcome }
  /** 再送しても直らない（Charge に PaymentIntent が無い・金額が不正） */
  | { ok: false; permanent: true; reason: string }
  /** 一時的な失敗の可能性がある。Webhook は 5xx を返して Stripe に再送させる */
  | { ok: false; permanent: false; code: string | undefined; message?: string };

const OUTCOMES: ReadonlySet<string> = new Set(['refunded', 'partial', 'unchanged', 'not_found']);

export function chargePaymentIntentId(charge: Stripe.Charge): string | null {
  const pi = charge.payment_intent;
  if (!pi) return null;
  return typeof pi === 'string' ? pi : pi.id;
}

export async function applyRefund(charge: Stripe.Charge): Promise<ApplyRefundResult> {
  const paymentIntentId = chargePaymentIntentId(charge);
  if (!paymentIntentId) {
    return { ok: false, permanent: true, reason: 'charge has no payment_intent' };
  }
  const amountRefunded = charge.amount_refunded;
  if (!Number.isSafeInteger(amountRefunded) || amountRefunded < 0) {
    return { ok: false, permanent: true, reason: 'invalid amount_refunded' };
  }

  const service = createServiceClient();
  const { data, error } = await service.rpc('apply_stripe_refund', {
    p_payment_intent_id: paymentIntentId,
    p_amount_refunded: amountRefunded,
    // Stripe は全額返金されると charge.refunded を true にする
    p_fully_refunded: charge.refunded === true,
  });

  if (error) {
    const code = (error as { code?: string }).code;
    // 22023: 関数が引数を拒否した（ここに来る前に弾いているので通常は起きない）
    if (code === '22023') {
      return { ok: false, permanent: true, reason: 'invalid argument' };
    }
    return { ok: false, permanent: false, code, message: (error as { message?: string }).message };
  }
  if (typeof data !== 'string' || !OUTCOMES.has(data)) {
    return { ok: false, permanent: false, code: undefined, message: 'unexpected result from apply_stripe_refund' };
  }
  return { ok: true, outcome: data as ApplyRefundOutcome };
}
