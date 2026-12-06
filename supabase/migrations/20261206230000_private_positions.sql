-- Positions and orders are private: a participant sees only those of their own teams/portfolios
-- (and the organiser sees everything). The leaderboard keeps values and summary metrics only.
drop policy if exists public_read on public.positions;
drop policy if exists own_or_final_positions on public.positions;
drop policy if exists own_positions_any on public.positions;
create policy own_positions_any on public.positions for select to authenticated
  using (team_id in (select public.my_team_ids()));

create or replace function public.participant_moves(p_user uuid)
returns table(id uuid, team text, competition text, symbol text, action text, side text, quantity numeric, status text,
              placed_at timestamptz, exec_date date, executed_date date, executed_price numeric, reject_reason text)
language sql stable security definer set search_path = public as $$
  select o.id, t.name, t.competition, o.symbol, o.action, o.side, o.target_quantity,
         o.status, o.created_at, o.exec_date, o.executed_date, o.executed_price, o.reject_reason
  from public.orders o join public.teams t on t.id = o.team_id
  where o.created_by = p_user
    and not exists (select 1 from public.user_roles r where r.user_id = p_user and r.role = 'admin')
    and (p_user = auth.uid() or public.is_admin() or o.team_id in (select public.my_team_ids()))
  order by o.created_at desc;
$$;

create or replace function public.participant_stocks(p_user uuid)
returns table(team text, competition text, symbol text, currency text, side text, quantity numeric, entry_date date,
              entry_price numeric, exit_date date, exit_price numeric, exit_reason text, last_price numeric, pnl_local numeric)
language sql stable security definer set search_path = public as $$
  select t.name, t.competition, p.symbol, p.currency, p.side, p.quantity, p.entry_date, p.entry_price,
         p.exit_date, p.exit_price, p.exit_reason, p.last_price, p.pnl_local
  from public.positions p join public.orders o on o.id = p.order_id join public.teams t on t.id = p.team_id
  where o.created_by = p_user
    and not exists (select 1 from public.user_roles r where r.user_id = p_user and r.role = 'admin')
    and (p_user = auth.uid() or public.is_admin() or p.team_id in (select public.my_team_ids()))
  order by p.exit_date nulls first, p.entry_date desc;
$$;
revoke execute on function public.participant_moves(uuid) from public, anon;
revoke execute on function public.participant_stocks(uuid) from public, anon;
grant execute on function public.participant_moves(uuid) to authenticated;
grant execute on function public.participant_stocks(uuid) to authenticated;
