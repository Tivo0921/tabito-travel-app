// 使い方: ローカル Supabase 起動中に
//   eval "$(supabase status -o env | grep -E "^(API_URL|ANON_KEY|SERVICE_ROLE_KEY)=")" && API_URL=$API_URL ANON_KEY=$ANON_KEY SERVICE_ROLE_KEY=$SERVICE_ROLE_KEY node scripts/test-revenue-split.mjs
// 収益分配の台帳（#19）を Supabase API 経由で確かめる。ローカル DB 専用。SQL 単体の確認は scripts/test-revenue-split.sql
import { createClient } from '@supabase/supabase-js';
const URL = process.env.API_URL, ANON = process.env.ANON_KEY, SR = process.env.SERVICE_ROLE_KEY;
const service = createClient(URL, SR, { auth: { persistSession: false } });
let fail = 0;
const check = (name, ok, detail) => { console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ' — ' + detail : ''}`); if (!ok) fail++; };

// 受取人が分かるパッケージ（guides.user_id が入っているもの）を使う
const { data: pkg, error: pErr } = await service
  .from('packages').select('id, guides!inner(user_id)').not('guides.user_id', 'is', null).limit(1).single();
if (pErr) throw pErr;
const creatorId = pkg.guides.user_id;

const stamp = Date.now();
const mk = async (email) => {
  const { data, error } = await service.auth.admin.createUser({ email, password: 'pw-123456!', email_confirm: true });
  if (error) throw error;
  await service.from('profiles').upsert({ id: data.user.id });
  const c = createClient(URL, ANON, { auth: { persistSession: false } });
  await c.auth.signInWithPassword({ email, password: 'pw-123456!' });
  return { id: data.user.id, client: c };
};
const buyer = await mk(`rs-buyer-${stamp}@example.com`);
const stranger = await mk(`rs-other-${stamp}@example.com`);
let buyerDeleted = false;
const sids = [`cs_rs_${stamp}_1`, `cs_rs_${stamp}_2`];

try {
  const ledgerOf = async (sid) => {
    const { data: p } = await service.from('purchases').select('id').eq('stripe_session_id', sid).single();
    const { data } = await service.from('revenue_ledger').select('*').eq('purchase_id', p?.id).maybeSingle();
    return { purchaseId: p?.id, row: data };
  };

  // 1. verify / webhook と同じ upsert（分配は渡さない）で台帳に入る
  const base = { user_id: buyer.id, package_id: pkg.id, currency: 'JPY', status: 'completed' };
  let r = await service.from('purchases').upsert({ ...base, amount: 1005, stripe_session_id: sids[0] }, { onConflict: 'stripe_session_id', ignoreDuplicates: true });
  check('service role: 分配なしで購入を INSERT できる', !r.error, r.error?.message);
  const { row } = await ledgerOf(sids[0]);
  check('1005円 → 手数料101 / 取り分904', row?.platform_fee === 101 && row?.creator_net === 904, JSON.stringify(row && { f: row.platform_fee, n: row.creator_net }));
  check('受取人は購入時点のパッケージ所有者', row?.creator_user_id === creatorId);
  check('台帳に購入者の列が無い', row && !('user_id' in row) && !('stripe_session_id' in row));

  // 2. 同じ session の再送は二重に記録されない
  await service.from('purchases').upsert({ ...base, amount: 1005, stripe_session_id: sids[0] }, { onConflict: 'stripe_session_id', ignoreDuplicates: true });
  const { count } = await service.from('revenue_ledger').select('id', { count: 'exact', head: true }).eq('purchase_id', (await ledgerOf(sids[0])).purchaseId);
  check('再送しても台帳は1行', count === 1, String(count));

  // 3. service role でも台帳は直接書き換えられない
  r = await service.from('revenue_ledger').update({ creator_net: 1 }).eq('id', row?.id);
  check('台帳の UPDATE は拒否される', !!r.error, r.error?.code ?? 'UPDATE成功してしまった');
  r = await service.from('revenue_ledger').delete().eq('id', row?.id);
  check('台帳の DELETE は拒否される', !!r.error, r.error?.code ?? 'DELETE成功してしまった');

  // 4. 集計関数: 無関係の利用者は 0、匿名は呼べない、ログイン利用者は台帳を読めない
  const s = await stranger.client.rpc('get_my_creator_earnings');
  check('無関係の利用者の集計は 0', !s.error && s.data?.[0]?.sales_count === 0, s.error?.message);
  const anon = createClient(URL, ANON, { auth: { persistSession: false } });
  const a = await anon.rpc('get_my_creator_earnings');
  check('anon は集計関数を呼べない', !!a.error, a.error?.code ?? '呼べてしまった');
  const l = await stranger.client.from('revenue_ledger').select('id');
  check('ログイン利用者は台帳を読めない', !!l.error || (l.data ?? []).length === 0, l.error?.code);

  // 5. 他人は purchases の行を読めない（購入者の user_id がクリエイターにも見えない）
  const { data: seen } = await stranger.client.from('purchases').select('id').in('stripe_session_id', sids);
  check('他人は購入行を読めない', (seen ?? []).length === 0);

  // 6. 購入者が退会すると購入行は消え、台帳は purchase_id だけ NULL で残る
  r = await service.from('purchases').insert({ ...base, amount: 2000, stripe_session_id: sids[1] });
  const { row: row2 } = await ledgerOf(sids[1]);
  await service.auth.admin.deleteUser(buyer.id);
  buyerDeleted = true;
  const { data: after } = await service.from('revenue_ledger').select('purchase_id, creator_net, creator_user_id').eq('id', row2?.id).single();
  check('購入者の退会後も分配は残る', after?.purchase_id === null && after?.creator_net === 1800 && after?.creator_user_id === creatorId, JSON.stringify(after));
} finally {
  await service.from('purchases').delete().in('stripe_session_id', sids);
  if (!buyerDeleted) await service.auth.admin.deleteUser(buyer.id);
  await service.auth.admin.deleteUser(stranger.id);
  // 台帳の行は消せない設計なので、このテストで作った台帳の行はローカル DB に残る（受取人の集計に乗る）
}
process.exit(fail ? 1 : 0);
