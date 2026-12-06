-- 23/5 trading (from Sunday 6 December 2026, 21:00 New York): Nasdaq, NYSE Arca and Cboe EDGX
-- trade US stocks overnight, and overnight trades carry the NEXT session's date. The official
-- close is still the 16:00 closing auction. A Yahoo daily bar dated for a session whose close
-- has not happened yet must never become a closing price: orders and valuations would use an
-- overnight price. Guard at the database level, so it holds for every writer (engine, GitHub
-- fallback): a Yahoo price is stored only once the close of its date has passed on its exchange
-- (time zone and closing time of the instrument; default Europe/Rome 17:30, as next_close()).
-- Manual prices are not affected. Existing data is not touched.
create or replace function public.upsert_market_data(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare n_p int; n_e int; n_f int; n_skip int;
begin
  with x as (
    select x->>0 as symbol, (x->>1)::date as date, (x->>2)::numeric as close
    from jsonb_array_elements(coalesce(p->'prices', '[]')) x
  ), ok as (
    select x.* from x left join public.instruments i on i.symbol = x.symbol
    where now() >= ((x.date + coalesce(i.close_time, time '17:30')) at time zone coalesce(i.exchange_tz, 'Europe/Rome'))
  )
  insert into public.prices (symbol, date, close, source, updated_at)
  select symbol, date, close, 'yahoo', now() from ok
  on conflict (symbol, date, source) do update set close = excluded.close, updated_at = now();
  get diagnostics n_p = row_count;
  n_skip := jsonb_array_length(coalesce(p->'prices', '[]')) - n_p;
  insert into public.corporate_events (symbol, date, type, value, source)
  select x->>0, (x->>1)::date, x->>2, (x->>3)::numeric, 'yahoo' from jsonb_array_elements(coalesce(p->'events', '[]')) x
  on conflict (symbol, date, type, source) do update set value = excluded.value;
  get diagnostics n_e = row_count;
  insert into public.fx_rates (currency, date, rate, source)
  select x->>0, (x->>1)::date, (x->>2)::numeric, 'ecb' from jsonb_array_elements(coalesce(p->'fx', '[]')) x
  on conflict (currency, date, source) do update set rate = excluded.rate;
  get diagnostics n_f = row_count;
  return jsonb_build_object('prices', n_p, 'prices_not_closed_yet', n_skip, 'events', n_e, 'fx', n_f);
end $$;
