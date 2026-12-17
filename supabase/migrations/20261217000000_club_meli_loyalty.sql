-- Club Meli: four completed appointments unlock a 20% reward valid for 30 days.
create table if not exists public.loyalty_visits (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id) on delete cascade,
  booking_id uuid not null unique references public.bookings(id) on delete cascade,
  completed_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

create table if not exists public.loyalty_rewards (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.clients(id) on delete cascade,
  cycle_number integer not null check (cycle_number > 0),
  discount_percent smallint not null default 20 check (discount_percent = 20),
  earned_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '30 days'),
  redeemed_at timestamptz,
  redeemed_booking_id uuid references public.bookings(id) on delete set null,
  unique (client_id, cycle_number),
  check ((redeemed_at is null) = (redeemed_booking_id is null))
);

create index if not exists loyalty_visits_client_completed_idx on public.loyalty_visits(client_id, completed_at desc);
create index if not exists loyalty_rewards_client_expiry_idx on public.loyalty_rewards(client_id, expires_at desc);

alter table public.loyalty_visits enable row level security;
alter table public.loyalty_rewards enable row level security;

drop policy if exists loyalty_visits_admin_all on public.loyalty_visits;
create policy loyalty_visits_admin_all on public.loyalty_visits
  for all to authenticated using ((select public.is_admin()))
  with check ((select public.is_admin()));

drop policy if exists loyalty_rewards_admin_all on public.loyalty_rewards;
create policy loyalty_rewards_admin_all on public.loyalty_rewards
  for all to authenticated using ((select public.is_admin()))
  with check ((select public.is_admin()));

create or replace function public.record_loyalty_visit_on_completion()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_total integer; v_cycle integer;
begin
  if new.status = 'completed' and old.status is distinct from 'completed' then
    insert into public.loyalty_visits(client_id, booking_id, completed_at)
    values (new.client_id, new.id, now()) on conflict (booking_id) do nothing;
    if found then
      select count(*)::integer into v_total from public.loyalty_visits where client_id = new.client_id;
      if v_total > 0 and mod(v_total, 4) = 0 then
        v_cycle := v_total / 4;
        insert into public.loyalty_rewards(client_id, cycle_number, discount_percent, earned_at, expires_at)
        values (new.client_id, v_cycle, 20, now(), now() + interval '30 days')
        on conflict (client_id, cycle_number) do nothing;
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists bookings_record_loyalty_visit on public.bookings;
create trigger bookings_record_loyalty_visit after update of status on public.bookings
for each row execute function public.record_loyalty_visit_on_completion();

create or replace function public.get_club_meli_progress(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_client_id uuid; v_total integer; v_reward jsonb;
begin
  if p_code is null or length(btrim(p_code)) < 12 or length(btrim(p_code)) > 40 then
    raise exception 'INVALID_BOOKING_CODE';
  end if;
  select b.client_id into v_client_id from public.bookings b
  where b.public_code = upper(btrim(p_code)) limit 1;
  if v_client_id is null then raise exception 'BOOKING_NOT_FOUND'; end if;
  select count(*)::integer into v_total from public.loyalty_visits where client_id = v_client_id;
  select jsonb_build_object(
    'id', r.id, 'discount_percent', r.discount_percent, 'earned_at', r.earned_at,
    'expires_at', r.expires_at, 'redeemed_at', r.redeemed_at,
    'expired', (r.expires_at <= now() and r.redeemed_at is null),
    'available', (r.expires_at > now() and r.redeemed_at is null)
  ) into v_reward from public.loyalty_rewards r
  where r.client_id = v_client_id order by r.cycle_number desc limit 1;
  return jsonb_build_object(
    'total_visits', coalesce(v_total, 0),
    'cycle_visits', mod(coalesce(v_total, 0), 4),
    'visits_to_reward', 4 - mod(coalesce(v_total, 0), 4),
    'reward', v_reward
  );
end;
$$;

create or replace function public.redeem_club_meli_reward(p_reward_id uuid, p_booking_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_reward public.loyalty_rewards%rowtype; v_booking public.bookings%rowtype;
  v_discount numeric(12,2); v_new_price numeric(12,2); v_new_deposit numeric(12,2);
begin
  if not public.is_admin() then raise exception 'NOT_AUTHORIZED'; end if;
  select * into v_reward from public.loyalty_rewards where id = p_reward_id for update;
  if not found then raise exception 'REWARD_NOT_FOUND'; end if;
  if v_reward.redeemed_at is not null then raise exception 'REWARD_ALREADY_REDEEMED'; end if;
  if v_reward.expires_at <= now() then raise exception 'REWARD_EXPIRED'; end if;
  select * into v_booking from public.bookings
  where public_code = upper(btrim(coalesce(p_booking_code, '')))
    and client_id = v_reward.client_id and status in ('pending', 'confirmed') and starts_at > now()
  for update;
  if not found then raise exception 'BOOKING_NOT_FOUND_OR_CLIENT_MISMATCH'; end if;
  v_discount := round(v_booking.price * 0.20, 2);
  v_new_price := greatest(0, v_booking.price - v_discount);
  v_new_deposit := round(v_booking.deposit_amount * 0.80, 2);
  update public.bookings set price = v_new_price, deposit_amount = v_new_deposit,
    admin_notes = concat_ws(E'\n', nullif(admin_notes, ''), 'Club Meli: descuento del 20% aplicado (' || v_discount::text || ').')
  where id = v_booking.id;
  update public.loyalty_rewards set redeemed_at = now(), redeemed_booking_id = v_booking.id where id = v_reward.id;
  return jsonb_build_object('booking_code', v_booking.public_code, 'original_price', v_booking.price,
    'discount_amount', v_discount, 'final_price', v_new_price, 'reward_id', v_reward.id);
end;
$$;

revoke all on function public.get_club_meli_progress(text) from public;
grant execute on function public.get_club_meli_progress(text) to anon, authenticated;
revoke all on function public.redeem_club_meli_reward(uuid, text) from public, anon;
grant execute on function public.redeem_club_meli_reward(uuid, text) to authenticated;

comment on table public.loyalty_visits is 'Una visita por reserva efectivamente completada; booking_id único evita duplicados.';
comment on table public.loyalty_rewards is 'Club Meli: 20% de descuento, vence 30 días después de desbloquearse.';
