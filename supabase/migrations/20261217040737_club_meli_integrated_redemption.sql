-- Club Meli: four completed appointments unlock a non-expiring 20% reward.
-- This patch integrates with the existing loyalty_visits / loyalty_rewards ledger.

alter table public.bookings
  add column if not exists club_discount_amount numeric(12,2) not null default 0;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='bookings_club_discount_amount_nonnegative'
      and conrelid='public.bookings'::regclass
  ) then
    alter table public.bookings
      add constraint bookings_club_discount_amount_nonnegative
      check (club_discount_amount >= 0);
  end if;
end $$;

create index if not exists loyalty_rewards_redeemed_booking_id_idx
  on public.loyalty_rewards(redeemed_booking_id);

-- Remove an abandoned duplicate ledger; the existing loyalty_* tables remain canonical.
drop trigger if exists bookings_sync_club_meli on public.bookings;
drop function if exists private.sync_club_meli_booking_status();
drop function if exists public.get_club_access_by_booking_code(text);
drop function if exists public.get_club_card(uuid);
drop function if exists public.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,uuid);
drop function if exists private.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,uuid);
drop table if exists public.club_visits;
drop table if exists public.club_rewards;
alter table public.clients drop column if exists club_access_token;

-- Rewards do not expire.
alter table public.loyalty_rewards
  alter column expires_at set default 'infinity'::timestamptz;
update public.loyalty_rewards
set expires_at='infinity'::timestamptz
where redeemed_at is null;

-- Count a visit only when a booking becomes completed. Restore a reward if its
-- discounted booking is cancelled, rejected, or marked as a no-show.
drop trigger if exists bookings_record_loyalty_visit on public.bookings;
drop function if exists public.record_loyalty_visit_on_completion();

create or replace function private.record_loyalty_visit_on_completion()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_total integer;
  v_cycle integer;
begin
  if new.status='completed' and old.status is distinct from 'completed' then
    insert into public.loyalty_visits(client_id,booking_id,completed_at)
    values(new.client_id,new.id,now())
    on conflict(booking_id) do nothing;

    if found then
      select count(*)::integer into v_total
      from public.loyalty_visits where client_id=new.client_id;

      if v_total>0 and mod(v_total,4)=0 then
        v_cycle:=v_total/4;
        insert into public.loyalty_rewards(
          client_id,cycle_number,discount_percent,earned_at,expires_at
        )
        values(new.client_id,v_cycle,20,now(),'infinity'::timestamptz)
        on conflict(client_id,cycle_number) do nothing;
      end if;
    end if;

  elsif old.status='completed' and new.status is distinct from 'completed' then
    delete from public.loyalty_visits where booking_id=new.id;
    update public.loyalty_rewards
    set redeemed_at=null,redeemed_booking_id=null
    where redeemed_booking_id=new.id;

    select count(*)::integer into v_total
    from public.loyalty_visits where client_id=new.client_id;

    delete from public.loyalty_rewards
    where client_id=new.client_id
      and cycle_number>floor(v_total::numeric/4)::integer
      and redeemed_at is null;

  elsif new.status in ('cancelled','rejected','no_show') then
    update public.loyalty_rewards
    set redeemed_at=null,redeemed_booking_id=null
    where redeemed_booking_id=new.id;
  end if;

  return new;
end;
$function$;

create trigger bookings_record_loyalty_visit
after update of status on public.bookings
for each row
when(old.status is distinct from new.status)
execute function private.record_loyalty_visit_on_completion();

revoke all on function private.record_loyalty_visit_on_completion() from public,anon,authenticated;

-- Backfill already completed appointments and the rewards they earned.
insert into public.loyalty_visits(client_id,booking_id,completed_at)
select b.client_id,b.id,coalesce(b.created_at,now())
from public.bookings b
where b.status='completed'
on conflict(booking_id) do nothing;

insert into public.loyalty_rewards(client_id,cycle_number,discount_percent,earned_at,expires_at)
select v.client_id,cycles.cycle_number,20,now(),'infinity'::timestamptz
from (
  select client_id,floor(count(*)::numeric/4)::integer as earned_cycles
  from public.loyalty_visits group by client_id
) v
cross join lateral generate_series(1,v.earned_cycles) as cycles(cycle_number)
where v.earned_cycles>0
on conflict(client_id,cycle_number) do nothing;

-- Private implementation: a reservation code is the client-side access key.
create or replace function private.get_club_meli_progress(p_code text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_client_id uuid;
  v_total integer;
  v_reward jsonb;
  v_rewards jsonb;
  v_available integer;
begin
  if p_code is null or length(btrim(p_code))<12 or length(btrim(p_code))>40 then
    raise exception 'INVALID_BOOKING_CODE';
  end if;

  select b.client_id into v_client_id
  from public.bookings b
  where lower(b.public_code)=lower(btrim(p_code))
  limit 1;
  if v_client_id is null then raise exception 'BOOKING_NOT_FOUND'; end if;

  select count(*)::integer into v_total
  from public.loyalty_visits where client_id=v_client_id;

  select count(*)::integer into v_available
  from public.loyalty_rewards
  where client_id=v_client_id and redeemed_at is null and expires_at>now();

  select jsonb_build_object(
    'id',r.id,
    'discount_percent',r.discount_percent,
    'earned_at',r.earned_at,
    'expires_at',r.expires_at,
    'redeemed_at',r.redeemed_at,
    'expired',(r.expires_at<=now() and r.redeemed_at is null),
    'available',(r.expires_at>now() and r.redeemed_at is null)
  ) into v_reward
  from public.loyalty_rewards r
  where r.client_id=v_client_id
  order by r.cycle_number desc
  limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id',r.id,
    'cycle_number',r.cycle_number,
    'discount_percent',r.discount_percent,
    'earned_at',r.earned_at,
    'expires_at',r.expires_at,
    'redeemed_at',r.redeemed_at,
    'available',(r.expires_at>now() and r.redeemed_at is null)
  ) order by r.cycle_number desc),'[]'::jsonb)
  into v_rewards
  from public.loyalty_rewards r where r.client_id=v_client_id;

  return jsonb_build_object(
    'total_visits',coalesce(v_total,0),
    'cycle_visits',mod(coalesce(v_total,0),4),
    'visits_to_reward',4-mod(coalesce(v_total,0),4),
    'available_rewards',coalesce(v_available,0),
    'reward',v_reward,
    'rewards',v_rewards
  );
end;
$function$;

drop function if exists public.get_club_meli_progress(text);
create function public.get_club_meli_progress(p_code text)
returns jsonb
language sql
security invoker
set search_path to ''
as $function$
  select private.get_club_meli_progress(p_code);
$function$;

-- Atomic online booking + redemption. Discount applies to the service/design
-- price only; extras are excluded. Cancellation restores the reward via trigger.
create or replace function private.create_booking_request_v4(
  p_service_ids uuid[],
  p_design_id uuid,
  p_starts_at timestamptz,
  p_name text,
  p_phone text,
  p_notes text,
  p_extras jsonb,
  p_location text,
  p_club_booking_code text,
  p_use_reward boolean
)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_phone text:=regexp_replace(coalesce(p_phone,''),'[^0-9]','','g');
  v_client_id uuid;
  v_reward_id uuid;
  v_discount_percent integer;
  v_booking_id uuid;
  v_code text;
  v_price numeric(12,2);
  v_extra_total numeric(12,2);
  v_discount numeric(12,2);
  v_new_price numeric(12,2);
  v_new_deposit numeric(12,2);
  v_deposit_percent integer;
begin
  if coalesce(p_use_reward,false) then
    if p_club_booking_code is null or length(btrim(p_club_booking_code))<12 then
      raise exception 'CLUB_BOOKING_CODE_REQUIRED';
    end if;

    select b.client_id into v_client_id
    from public.bookings b
    join public.clients c on c.id=b.client_id
    where lower(b.public_code)=lower(btrim(p_club_booking_code))
      and c.phone=v_phone
    limit 1;
    if v_client_id is null then raise exception 'CLUB_BOOKING_CODE_INVALID'; end if;

    select r.id,r.discount_percent into v_reward_id,v_discount_percent
    from public.loyalty_rewards r
    where r.client_id=v_client_id and r.redeemed_at is null and r.expires_at>now()
    order by r.cycle_number
    limit 1
    for update;
    if v_reward_id is null then raise exception 'CLUB_REWARD_UNAVAILABLE'; end if;
    if v_discount_percent<>20 then raise exception 'CLUB_REWARD_INVALID'; end if;
  end if;

  v_code:=private.create_booking_request_v3(
    p_service_ids,p_design_id,p_starts_at,p_name,p_phone,p_notes,p_extras,p_location
  );

  if coalesce(p_use_reward,false) then
    select b.id,b.price,b.extra_total into v_booking_id,v_price,v_extra_total
    from public.bookings b where b.public_code=v_code;

    v_discount:=round(greatest(v_price-coalesce(v_extra_total,0),0)*v_discount_percent/100.0,2);
    if v_discount<=0 then raise exception 'CLUB_DISCOUNT_INVALID'; end if;

    select bs.deposit_percent into v_deposit_percent
    from public.business_settings bs where bs.id=1;

    v_new_price:=greatest(v_price-v_discount,0);
    v_new_deposit:=round(v_new_price*coalesce(v_deposit_percent,0)/100.0,2);

    update public.bookings
    set price=v_new_price,
        deposit_amount=v_new_deposit,
        club_discount_amount=v_discount,
        admin_notes=concat_ws(E'\n',nullif(admin_notes,''),'Club Meli: 20% aplicado sobre servicios/diseño.')
    where id=v_booking_id;

    update public.payments
    set amount=v_new_deposit
    where booking_id=v_booking_id and kind='sena' and status='pendiente';

    update public.loyalty_rewards
    set redeemed_at=now(),redeemed_booking_id=v_booking_id
    where id=v_reward_id and redeemed_at is null;
    if not found then raise exception 'CLUB_REWARD_UNAVAILABLE'; end if;
  end if;

  return v_code;
end;
$function$;

drop function if exists public.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,uuid);
create or replace function public.create_booking_request_v4(
  p_service_ids uuid[],
  p_design_id uuid,
  p_starts_at timestamptz,
  p_name text,
  p_phone text,
  p_notes text,
  p_extras jsonb,
  p_location text,
  p_club_booking_code text,
  p_use_reward boolean
)
returns text
language sql
security invoker
set search_path to ''
as $function$
  select private.create_booking_request_v4(
    p_service_ids,p_design_id,p_starts_at,p_name,p_phone,p_notes,p_extras,p_location,
    p_club_booking_code,p_use_reward
  );
$function$;

-- Admin fallback for bookings arranged outside the website.
create or replace function private.redeem_club_meli_reward(p_reward_id uuid,p_booking_code text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_reward public.loyalty_rewards%rowtype;
  v_booking public.bookings%rowtype;
  v_discount numeric(12,2);
  v_new_price numeric(12,2);
  v_new_deposit numeric(12,2);
  v_deposit_percent integer;
begin
  if not public.is_admin() then raise exception 'NOT_AUTHORIZED'; end if;
  select * into v_reward from public.loyalty_rewards where id=p_reward_id for update;
  if not found then raise exception 'REWARD_NOT_FOUND'; end if;
  if v_reward.redeemed_at is not null then raise exception 'REWARD_ALREADY_REDEEMED'; end if;
  if v_reward.expires_at<=now() then raise exception 'REWARD_EXPIRED'; end if;

  select * into v_booking from public.bookings
  where lower(public_code)=lower(btrim(coalesce(p_booking_code,'')))
    and client_id=v_reward.client_id
    and status in ('pending','confirmed')
    and starts_at>now()
  for update;
  if not found then raise exception 'BOOKING_NOT_FOUND_OR_CLIENT_MISMATCH'; end if;
  if coalesce(v_booking.club_discount_amount,0)>0 then raise exception 'BOOKING_ALREADY_DISCOUNTED'; end if;

  v_discount:=round(greatest(v_booking.price-coalesce(v_booking.extra_total,0),0)*v_reward.discount_percent/100.0,2);
  if v_discount<=0 then raise exception 'CLUB_DISCOUNT_INVALID'; end if;
  v_new_price:=greatest(0,v_booking.price-v_discount);
  select deposit_percent into v_deposit_percent from public.business_settings where id=1;
  v_new_deposit:=round(v_new_price*coalesce(v_deposit_percent,0)/100.0,2);

  update public.bookings
  set price=v_new_price,deposit_amount=v_new_deposit,club_discount_amount=v_discount,
      admin_notes=concat_ws(E'\n',nullif(admin_notes,''),'Club Meli: descuento del '||v_reward.discount_percent::text||'% aplicado ('||v_discount::text||').')
  where id=v_booking.id;
  update public.payments set amount=v_new_deposit
  where booking_id=v_booking.id and kind='sena' and status='pendiente';
  update public.loyalty_rewards set redeemed_at=now(),redeemed_booking_id=v_booking.id
  where id=v_reward.id;

  return jsonb_build_object('booking_code',v_booking.public_code,'original_price',v_booking.price,
    'discount_amount',v_discount,'final_price',v_new_price,'reward_id',v_reward.id);
end;
$function$;

drop function if exists public.redeem_club_meli_reward(uuid,text);
create function public.redeem_club_meli_reward(p_reward_id uuid,p_booking_code text)
returns jsonb
language sql
security invoker
set search_path to ''
as $function$
  select private.redeem_club_meli_reward(p_reward_id,p_booking_code);
$function$;

revoke all on function public.get_club_meli_progress(text) from public;
revoke all on function public.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,text,boolean) from public;
revoke all on function public.redeem_club_meli_reward(uuid,text) from public,anon;
grant usage on schema private to anon,authenticated;
grant execute on function private.get_club_meli_progress(text) to anon,authenticated;
grant execute on function private.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,text,boolean) to anon,authenticated;
grant execute on function private.redeem_club_meli_reward(uuid,text) to authenticated;
grant execute on function public.get_club_meli_progress(text) to anon,authenticated;
grant execute on function public.create_booking_request_v4(uuid[],uuid,timestamptz,text,text,text,jsonb,text,text,boolean) to anon,authenticated;
grant execute on function public.redeem_club_meli_reward(uuid,text) to authenticated;
