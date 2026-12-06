-- Automatic placeholder positions for participants who have not placed any order yet.
-- * They are normal orders (so they show in portfolios and leaderboards) listed in auto_orders,
--   a table no client can read: only the member concerned (my_auto_status) and the organiser
--   (admin_auto_overview) learn which positions are automatic.
-- * The first real order of the member removes all of their automatic orders and positions, as if
--   they had never existed (the engine replays everything from scratch). An automatic position on
--   a stock a teammate wants to open is removed too.
-- * At the end of the challenge automatic orders are ignored and a team (or Competition C
--   portfolio) without real orders gets no rank.

create table if not exists public.auto_orders (
  order_id uuid primary key references public.orders(id) on delete cascade,
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  created_at timestamptz not null default now()
);
alter table public.auto_orders enable row level security;
revoke all on public.auto_orders from anon, authenticated;
create index if not exists auto_orders_team_user on public.auto_orders (team_id, user_id);

create or replace function public.challenge_final()
returns boolean language sql stable security definer set search_path = public as $$
  select (now() at time zone 'Europe/Rome')::date >= (select end_date from public.challenge_settings where id = 1);
$$;

-- removes automatic orders (and their engine-written positions); p_user / p_symbol null = any
create or replace function public.clear_auto_orders(p_team uuid, p_user uuid, p_symbol text default null)
returns int language plpgsql security definer set search_path = public as $$
declare v_ids uuid[]; v_syms text[];
begin
  select array_agg(a.order_id), array_agg(distinct o.symbol) into v_ids, v_syms
  from public.auto_orders a join public.orders o on o.id = a.order_id
  where a.team_id = p_team and (p_user is null or a.user_id = p_user) and (p_symbol is null or o.symbol = p_symbol);
  if v_ids is null then return 0; end if;
  delete from public.positions where order_id = any(v_ids);
  if p_user is not null then
    delete from public.stop_losses where team_id = p_team and created_by = p_user and symbol = any(v_syms);
  end if;
  delete from public.orders where id = any(v_ids);
  return coalesce(array_length(v_ids, 1), 0);
end $$;
revoke execute on function public.clear_auto_orders(uuid, uuid, text) from public, anon, authenticated;

create or replace function public.has_real_orders(p_team uuid, p_user uuid default null)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.orders o
    where o.team_id = p_team and (p_user is null or o.created_by = p_user) and o.status <> 'cancelled'
      and coalesce(o.reject_source, '') <> 'admin'
      and not exists (select 1 from public.auto_orders a where a.order_id = o.id));
$$;
revoke execute on function public.has_real_orders(uuid, uuid) from public, anon, authenticated;

-- generator: up to 10 random long positions per inactive member, within their budget
create or replace function public.generate_auto_positions()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  tm record; mb record; s record;
  v_nav numeric; v_n int; v_budget numeric; v_free numeric; v_cap int; v_k int; v_left int; v_avail int;
  v_w numeric; v_sumw numeric; v_qty numeric; v_t record; v_order uuid;
  v_members int := 0; v_orders int := 0;
begin
  if not (public.is_admin() or current_user in ('postgres', 'service_role')) then raise exception 'Reserved to the organiser'; end if;
  for tm in
    select t.id, t.competition from public.teams t
    where exists (select 1 from public.team_members m where m.team_id = t.id)
  loop
    v_nav := public.team_value_eur(tm.id);
    v_n := greatest(1, (select count(*) from public.team_members where team_id = tm.id));
    -- members still to fill in this team
    select count(*) into v_left from public.team_members m
    where m.team_id = tm.id and not exists (select 1 from public.user_roles r where r.user_id = m.user_id and r.role = 'admin')
      and not public.has_real_orders(tm.id, m.user_id)
      and not exists (select 1 from public.auto_orders a where a.team_id = tm.id and a.user_id = m.user_id);
    continue when v_left = 0;
    for mb in
      select m.user_id from public.team_members m
      where m.team_id = tm.id and not exists (select 1 from public.user_roles r where r.user_id = m.user_id and r.role = 'admin')
        and not public.has_real_orders(tm.id, m.user_id)
        and not exists (select 1 from public.auto_orders a where a.team_id = tm.id and a.user_id = m.user_id)
      order by random()
    loop
      v_free := v_nav - public.exposure_eur(tm.id, null);
      v_budget := least(v_nav / v_n, v_free) * (0.85 + random() * 0.1);
      -- stocks with a recent price and rate, not already held or pending in the team
      create temp table if not exists _auto_universe (symbol text, px numeric, fx numeric, us boolean) on commit drop;
      truncate _auto_universe;
      insert into _auto_universe
      select i.symbol, public.last_px(i.symbol), public.fx_now(i.currency), coalesce(i.exchange_tz, '') = 'America/New_York'
      from public.instruments i
      where i.quote_type = 'EQUITY'
        and (select max(p.date) from public.prices p where p.symbol = i.symbol) >= current_date - 7
        and public.fx_now(i.currency) is not null and public.last_px(i.symbol) > 0
        and not public.team_holds_now(tm.id, i.symbol);
      select count(*) into v_avail from _auto_universe;
      v_cap := least(public.stock_limit_of(tm.id), 10, floor(v_avail::numeric / v_left)::int);
      v_left := v_left - 1;
      continue when v_cap < 1 or v_budget <= 0;
      v_k := least(v_cap, 3 + floor(random() * 8)::int);
      -- random picks, non-US stocks favoured so portfolios are spread across the world
      create temp table if not exists _auto_pick (symbol text, px numeric, fx numeric, w numeric) on commit drop;
      truncate _auto_pick;
      insert into _auto_pick
      select u.symbol, u.px, u.fx, 0.5 + random() from _auto_universe u
      order by random() * (case when u.us then 1 else 0.45 end) limit v_k;
      select sum(w) into v_sumw from _auto_pick;
      for s in select * from _auto_pick loop
        v_qty := floor(v_budget * s.w / v_sumw * s.fx / s.px);
        continue when v_qty < 1;
        select * into v_t from public.order_timing(s.symbol);
        insert into public.orders (team_id, month_n, symbol, action, side, target_quantity, created_by, exec_date, cutoff_at)
        values (tm.id, public.month_of(v_t.exec_date), s.symbol, 'open', 'long', v_qty, mb.user_id, v_t.exec_date, v_t.cutoff_at)
        returning id into v_order;
        insert into public.auto_orders (order_id, team_id, user_id) values (v_order, tm.id, mb.user_id);
        v_orders := v_orders + 1;
      end loop;
      v_members := v_members + 1;
    end loop;
  end loop;
  return jsonb_build_object('members', v_members, 'orders', v_orders);
end $$;
revoke execute on function public.generate_auto_positions() from public, anon;
grant execute on function public.generate_auto_positions() to authenticated;

-- the member: which of my teams hold automatic positions of mine
create or replace function public.my_auto_status()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('team_id', team_id, 'orders', n)), '[]')
  from (select a.team_id, count(*) n from public.auto_orders a where a.user_id = auth.uid() group by a.team_id) x;
$$;
revoke execute on function public.my_auto_status() from public, anon;
grant execute on function public.my_auto_status() to authenticated;

-- the organiser: every participant with their status
create or replace function public.admin_auto_overview()
returns table (team_id uuid, team_name text, competition text, user_id uuid, member text, auto_orders int, real_orders int, status text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Reserved to the organiser'; end if;
  return query
  select t.id, t.name, t.competition, m.user_id, public.member_label(t.id, m.user_id),
    (select count(*)::int from public.auto_orders a where a.team_id = t.id and a.user_id = m.user_id),
    (select count(*)::int from public.orders o where o.team_id = t.id and o.created_by = m.user_id and o.status <> 'cancelled'
       and not exists (select 1 from public.auto_orders a where a.order_id = o.id)),
    case when public.has_real_orders(t.id, m.user_id) then 'active'
         when exists (select 1 from public.auto_orders a where a.team_id = t.id and a.user_id = m.user_id) then 'automatic'
         else 'none' end
  from public.team_members m join public.teams t on t.id = m.team_id
  order by t.competition, t.name, 2;
end $$;
revoke execute on function public.admin_auto_overview() from public, anon;
grant execute on function public.admin_auto_overview() to authenticated;

-- copying A/B picks into Competition C copies only real picks
create or replace function public.member_picks(p_team uuid, p_user uuid)
returns table(symbol text, side text, qty numeric) language sql stable security definer set search_path = public as $$
  select distinct on (s.symbol) s.symbol, s.side, s.qty from (
    select o.symbol, o.side, o.target_quantity as qty, 1 as pri, o.created_at as at
    from public.orders o
    where o.team_id = p_team and o.created_by = p_user and o.status = 'pending' and o.action in ('open', 'change')
      and not exists (select 1 from public.auto_orders a where a.order_id = o.id)
    union all
    select p.symbol, p.side, p.quantity, 2, p.entry_date::timestamptz
    from public.positions p join public.orders o on o.id = p.order_id
    where p.team_id = p_team and p.exit_date is null and o.created_by = p_user
      and not exists (select 1 from public.auto_orders a where a.order_id = o.id)
  ) s
  where s.qty > 0
  order by s.symbol, s.pri, s.at desc;
$$;

-- engine input: automatic orders are ignored once the challenge is over
create or replace function public.engine_input()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'settings', (select to_jsonb(s) from public.challenge_settings s where id = 1),
    'months', (select coalesce(jsonb_agg(to_jsonb(m) order by m.n), '[]') from public.challenge_months m),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'competition', t.competition, 'violations', t.violations)), '[]') from public.teams t),
    'instruments', (select coalesce(jsonb_agg(to_jsonb(i)), '[]') from public.instruments i),
    'orders', (select coalesce(jsonb_agg(to_jsonb(o)), '[]') from public.orders o
               where o.status <> 'cancelled' and coalesce(o.reject_source, '') <> 'admin'
                 and not (public.challenge_final() and exists (select 1 from public.auto_orders a where a.order_id = o.id))),
    'transfers', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.transfer_orders x
                  where x.status <> 'cancelled' and coalesce(x.reject_source, '') <> 'admin'),
    'prices', (select coalesce(jsonb_agg(jsonb_build_array(p.symbol, p.date, p.close, p.source)), '[]') from public.prices p),
    'events', (select coalesce(jsonb_agg(to_jsonb(e)), '[]') from public.corporate_events e),
    'fx', (select coalesce(jsonb_agg(jsonb_build_array(f.currency, f.date, f.rate, f.source)), '[]') from public.fx_rates f),
    'stops', (select coalesce(jsonb_agg(jsonb_build_object('team_id', s.team_id, 'symbol', s.symbol, 'stop_price', s.stop_price,
                                                            'exec_date', s.exec_date, 'created_at', s.created_at, 'kind', s.kind)), '[]') from public.stop_losses s),
    'last_yahoo', (select coalesce(jsonb_object_agg(symbol, d), '{}') from (select symbol, max(date) d from public.prices where source = 'yahoo' group by symbol) q),
    'last_ecb', (select coalesce(jsonb_object_agg(currency, d), '{}') from (select currency, max(date) d from public.fx_rates where source = 'ecb' group by currency) q)
  );
$$;

-- ranks: once the challenge is over, a team without real orders is not ranked
create or replace function public.final_rank_fix()
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.challenge_final() then return; end if;
  update public.metrics m set rank_in_competition = null where not public.has_real_orders(m.team_id);
  update public.metrics m set rank_in_competition = r.rk
  from (select m2.team_id, rank() over (partition by t.competition order by m2.total_return desc)::int rk
        from public.metrics m2 join public.teams t on t.id = m2.team_id where m2.rank_in_competition is not null) r
  where r.team_id = m.team_id;
end $$;
revoke execute on function public.final_rank_fix() from public, anon, authenticated;

create or replace function public.engine_write(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.positions where true;
  insert into public.positions (team_id, symbol, currency, side, quantity, entry_date, entry_price, exit_date, exit_price,
    exit_reason, open_month, close_month, order_id, last_price, value_local, value_eur, pnl_local, pnl_eur)
  select (x->>'teamId')::uuid, x->>'symbol', x->>'currency', x->>'side', (x->>'quantity')::numeric, (x->>'entryDate')::date,
    (x->>'entryPrice')::numeric, (x->>'exitDate')::date, (x->>'exitPrice')::numeric, x->>'exitReason', (x->>'openMonth')::int,
    (x->>'closeMonth')::int, (x->>'orderId')::uuid, (x->>'lastPrice')::numeric, (x->>'valueLocal')::numeric,
    (x->>'valueEur')::numeric, (x->>'pnlLocal')::numeric, (x->>'pnlEur')::numeric
  from jsonb_array_elements(p->'positions') x;

  delete from public.cash_ledger where true;
  insert into public.cash_ledger (team_id, date, currency, amount, kind, ref)
  select (x->>'teamId')::uuid, (x->>'date')::date, x->>'currency', (x->>'amount')::numeric, x->>'kind', x->>'ref'
  from jsonb_array_elements(p->'ledger') x;

  delete from public.nav_daily where true;
  insert into public.nav_daily select (x->>'teamId')::uuid, (x->>'date')::date, (x->>'navEur')::numeric
  from jsonb_array_elements(p->'navDaily') x;

  delete from public.benchmark_daily where true;
  insert into public.benchmark_daily select (x->>'date')::date, (x->>'valueEur')::numeric
  from jsonb_array_elements(p->'benchmarkDaily') x;

  delete from public.nav_monthly where true;
  insert into public.nav_monthly select (x->>'teamId')::uuid, (x->>'monthN')::int, (x->>'valuationDate')::date, (x->>'navEur')::numeric
  from jsonb_array_elements(p->'navMonthly') x;

  delete from public.benchmark_monthly where true;
  insert into public.benchmark_monthly select (x->>'monthN')::int, (x->>'valuationDate')::date, (x->>'valueEur')::numeric
  from jsonb_array_elements(p->'benchmarkMonthly') x;

  delete from public.subportfolios where true;
  insert into public.subportfolios select (x->>'teamId')::uuid, (x->>'asOf')::date, x->>'currency', (x->>'cashLocal')::numeric,
    (x->>'positionsValueLocal')::numeric, (x->>'totalLocal')::numeric, (x->>'fxRate')::numeric, (x->>'totalEur')::numeric
  from jsonb_array_elements(p->'subportfolios') x;

  delete from public.metrics where true;
  insert into public.metrics select (x->>'teamId')::uuid, (x->>'asOf')::date, (x->>'monthsCompleted')::int, (x->>'nav')::numeric,
    (x->>'totalReturn')::numeric, (x->>'rankInCompetition')::int, (x->>'benchmarkReturn')::numeric, (x->>'excessReturn')::numeric,
    (x->>'volatility')::numeric, (x->>'sharpe')::numeric, (x->>'sortino')::numeric, (x->>'beta')::numeric,
    (x->>'trackingError')::numeric, (x->>'maxDrawdown')::numeric, (x->>'calmar')::numeric, (x->>'operations')::int,
    (x->>'maxWeight')::numeric, (x->>'hhi')::numeric, coalesce(x->'currencyExposure', '{}'), (x->>'violations')::int, (x->>'investedShare')::numeric
  from jsonb_array_elements(p->'metrics') x;
  perform public.final_rank_fix();

  -- order and transfer status (never touches cancelled or admin-rejected rows)
  update public.orders o set
    status = u->>'status',
    executed_date = (u->>'executedDate')::date,
    executed_price = (u->>'executedPrice')::numeric,
    reject_reason = u->>'rejectReason',
    reject_source = case when u->>'status' = 'rejected' then 'engine' else null end,
    updated_at = now()
  from jsonb_array_elements(p->'orderUpdates') u
  where o.id = (u->>'id')::uuid and o.status <> 'cancelled' and coalesce(o.reject_source, '') <> 'admin';

  update public.transfer_orders t set
    status = u->>'status',
    executed_date = (u->>'executedDate')::date,
    rate = (u->>'rate')::numeric,
    reject_reason = u->>'rejectReason',
    reject_source = case when u->>'status' = 'rejected' then 'engine' else null end
  from jsonb_array_elements(p->'transferUpdates') u
  where t.id = (u->>'id')::uuid and t.status <> 'cancelled' and coalesce(t.reject_source, '') <> 'admin';
end $$;

-- orders: a member's first real order removes their automatic positions; opening a stock held
-- by a teammate's automatic position removes that position
create or replace function public.place_order_for(v_team uuid, p_symbol text, p_action text, p_side text, p_quantity numeric)
returns orders language plpgsql security definer set search_path = public as $$
declare
  v_instr public.instruments;
  v_t record;
  v_end date := (select end_date from public.challenge_settings where id = 1);
  v_holds boolean;
  v_row public.orders;
  v_limit int; v_used int;
  v_nav numeric; v_n int; v_new numeric; v_after numeric; v_before_me numeric; v_before_team numeric;
  v_admin boolean := public.is_admin();
  v_other uuid;
  v_split boolean;
begin
  if v_team is null then raise exception 'You are not a member of any team'; end if;
  select * into v_instr from public.instruments where symbol = p_symbol;
  if v_instr.symbol is null then raise exception 'Unknown instrument %: search and select it first', p_symbol; end if;
  if v_instr.quote_type <> 'EQUITY' then raise exception 'Only listed stocks are allowed'; end if;
  if p_action not in ('open', 'close', 'change') then raise exception 'Invalid action'; end if;
  if p_action in ('open', 'change') then
    if p_side not in ('long', 'short') then raise exception 'Choose Buy (long) or Sell short'; end if;
    if p_quantity is null or p_quantity <= 0 or p_quantity <> trunc(p_quantity) then
      raise exception 'Quantity must be a positive whole number of shares';
    end if;
  else
    p_side := null; p_quantity := null;
  end if;

  -- automatic positions (auto_orders)
  if not v_admin and auth.uid() is not null
     and exists (select 1 from public.auto_orders a where a.team_id = v_team and a.user_id = auth.uid()) then
    if p_action in ('close', 'change') and exists (
      select 1 from public.auto_orders a join public.orders o on o.id = a.order_id
      where a.team_id = v_team and a.user_id = auth.uid() and o.symbol = p_symbol) then
      raise exception 'The position on % was created automatically: place your own order on any stock and all the automatic positions will disappear.', p_symbol;
    end if;
    perform public.clear_auto_orders(v_team, auth.uid());
  end if;
  if p_action = 'open' then perform public.clear_auto_orders(v_team, null, p_symbol); end if;

  select * into v_t from public.order_timing(p_symbol);
  if v_t.exec_date > v_end then raise exception 'The challenge is over: no more orders can be placed'; end if;

  if not v_admin then
    select o.created_by into v_other from public.orders o
    where o.team_id = v_team and o.symbol = p_symbol and o.status = 'pending' and o.cutoff_at > now()
      and o.created_by is distinct from auth.uid()
    order by o.created_at desc limit 1;
    if found then
      raise exception '% already has an order pending on %: each member manages only their own positions.', public.member_label(v_team, v_other), p_symbol;
    end if;
    if p_action in ('close', 'change') and not public.can_manage_position(v_team, p_symbol, auth.uid()) then
      raise exception 'The position on % belongs to %: each member can change or close only their own positions.',
        p_symbol, public.member_label(v_team, public.position_owner(v_team, p_symbol));
    end if;
  end if;

  v_before_me := public.exposure_eur(v_team, auth.uid());
  v_before_team := public.exposure_eur(v_team, null);

  update public.orders set status = 'cancelled', reject_reason = 'replaced by a newer order', updated_at = now()
  where team_id = v_team and symbol = p_symbol and status = 'pending' and cutoff_at > now();

  v_holds := public.team_holds_now(v_team, p_symbol);
  if p_action = 'open' and v_holds then
    if not v_admin and public.position_owner(v_team, p_symbol) is distinct from auth.uid() then
      raise exception 'The team already holds % (opened by %): each member manages only their own positions.', p_symbol, public.member_label(v_team, public.position_owner(v_team, p_symbol));
    end if;
    raise exception 'You already hold % : change the quantity or close the position', p_symbol;
  end if;
  if p_action in ('close', 'change') and not v_holds then
    raise exception 'The team does not hold %', p_symbol;
  end if;

  if not v_admin then
    if p_action = 'open' then
      v_limit := public.stock_limit_of(v_team);
      v_used := public.member_stock_count(v_team, auth.uid());
      if v_used >= v_limit then
        raise exception 'You already hold % different stocks: the limit is % per member. Close one first.', v_used, v_limit;
      end if;
    end if;
    if p_action in ('open', 'change') then
      v_new := public.order_value_eur(p_symbol, p_quantity);
      if v_new is null then
        raise exception 'No price or exchange rate available yet for %: try again in a few minutes', p_symbol;
      end if;
      v_nav := public.team_value_eur(v_team);
      v_n := greatest(1, (select count(*) from public.team_members where team_id = v_team));
      v_split := coalesce((select budget_split from public.teams where id = v_team), true);
      if v_split then
        v_after := public.exposure_eur(v_team, auth.uid(), p_symbol) + v_new;
        if v_after > v_nav / v_n + 0.01 and v_after > v_before_me + 0.01 then
          raise exception 'Over budget: with this order you would have € % invested, but your budget is € % (team value € % / % members). Lower the quantity or reduce another position first.',
            to_char(round(v_after), 'FM999,999,999,999'), to_char(floor(v_nav / v_n), 'FM999,999,999,999'),
            to_char(round(v_nav), 'FM999,999,999,999'), v_n;
        end if;
      end if;
      v_after := public.exposure_eur(v_team, null, p_symbol) + v_new;
      if v_after > v_nav + 0.01 and v_after > v_before_team + 0.01 then
        raise exception 'Over budget: the team would have € % invested, more than its value of € %. Lower the quantity or reduce another position first.',
          to_char(round(v_after), 'FM999,999,999,999'), to_char(round(v_nav), 'FM999,999,999,999');
      end if;
    end if;
  end if;

  insert into public.orders (team_id, month_n, symbol, action, side, target_quantity, created_by, exec_date, cutoff_at)
  values (v_team, public.month_of(v_t.exec_date), p_symbol, p_action, p_side, p_quantity, auth.uid(), v_t.exec_date, v_t.cutoff_at)
  returning * into v_row;
  return v_row;
end $$;
