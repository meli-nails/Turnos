-- Make Club Meli booking-code lookups case-insensitive.
create or replace function public.get_club_meli_progress(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_client_id uuid; v_total integer; v_reward jsonb;
begin
  if p_code is null or length(btrim(p_code)) < 12 or length(btrim(p_code)) > 40 then
    raise exception 'INVALID_BOOKING_CODE';
  end if;
  select b.client_id into v_client_id from public.bookings b
  where upper(b.public_code) = upper(btrim(p_code)) limit 1;
  if v_client_id is null then raise exception 'BOOKING_NOT_FOUND'; end if;
  select count(*)::integer into v_total from public.loyalty_visits where client_id = v_client_id;
  select jsonb_build_object('id',r.id,'discount_percent',r.discount_percent,'earned_at',r.earned_at,
    'expires_at',r.expires_at,'redeemed_at',r.redeemed_at,
    'expired',(r.expires_at<=now() and r.redeemed_at is null),
    'available',(r.expires_at>now() and r.redeemed_at is null))
  into v_reward from public.loyalty_rewards r
  where r.client_id=v_client_id order by r.cycle_number desc limit 1;
  return jsonb_build_object('total_visits',coalesce(v_total,0),
    'cycle_visits',mod(coalesce(v_total,0),4),'visits_to_reward',4-mod(coalesce(v_total,0),4),
    'reward',v_reward);
end;
$$;

create or replace function public.redeem_club_meli_reward(p_reward_id uuid,p_booking_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_reward public.loyalty_rewards%rowtype; v_booking public.bookings%rowtype;
  v_discount numeric(12,2); v_new_price numeric(12,2); v_new_deposit numeric(12,2);
begin
  if not public.is_admin() then raise exception 'NOT_AUTHORIZED'; end if;
  select * into v_reward from public.loyalty_rewards where id=p_reward_id for update;
  if not found then raise exception 'REWARD_NOT_FOUND'; end if;
  if v_reward.redeemed_at is not null then raise exception 'REWARD_ALREADY_REDEEMED'; end if;
  if v_reward.expires_at<=now() then raise exception 'REWARD_EXPIRED'; end if;
  select * into v_booking from public.bookings
  where upper(public_code)=upper(btrim(coalesce(p_booking_code,'')))
    and client_id=v_reward.client_id and status in ('pending','confirmed') and starts_at>now()
  for update;
  if not found then raise exception 'BOOKING_NOT_FOUND_OR_CLIENT_MISMATCH'; end if;
  v_discount:=round(v_booking.price*0.20,2);
  v_new_price:=greatest(0,v_booking.price-v_discount);
  v_new_deposit:=round(v_booking.deposit_amount*0.80,2);
  update public.bookings set price=v_new_price,deposit_amount=v_new_deposit,
    admin_notes=concat_ws(E'\n',nullif(admin_notes,''),'Club Meli: descuento del 20% aplicado ('||v_discount::text||').')
  where id=v_booking.id;
  update public.loyalty_rewards set redeemed_at=now(),redeemed_booking_id=v_booking.id where id=v_reward.id;
  return jsonb_build_object('booking_code',v_booking.public_code,'original_price',v_booking.price,
    'discount_amount',v_discount,'final_price',v_new_price,'reward_id',v_reward.id);
end;
$$;
