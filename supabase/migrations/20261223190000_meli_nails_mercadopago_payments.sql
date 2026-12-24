-- Meli Nails: trazabilidad de Checkout Pro y saldo automático al acreditarse la seña.
alter table public.payments
  add column if not exists mp_order_id text,
  add column if not exists mp_payment_id text,
  add column if not exists mp_checkout_url text,
  add column if not exists mp_order_status text,
  add column if not exists mp_idempotency_key text;

alter table public.payments alter column mp_idempotency_key set default (gen_random_uuid()::text);
update public.payments set mp_idempotency_key = gen_random_uuid()::text where mp_idempotency_key is null;

create unique index if not exists payments_mp_order_id_uidx on public.payments (mp_order_id) where mp_order_id is not null;
create unique index if not exists payments_booking_kind_sena_saldo_uidx on public.payments (booking_id, kind) where kind in ('sena', 'saldo');

create or replace function private.create_balance_after_deposit()
returns trigger language plpgsql security definer set search_path = ''
as $function$
declare v_balance numeric(12,2);
begin
  if new.kind <> 'sena' or new.status <> 'recibido' or old.status is not distinct from new.status then return new; end if;
  update public.payments set paid_at = coalesce(paid_at, clock_timestamp()) where id = new.id and paid_at is null;
  select greatest(round(b.price - b.deposit_amount, 2), 0) into v_balance from public.bookings b where b.id = new.booking_id;
  if coalesce(v_balance, 0) > 0 then
    insert into public.payments (booking_id, client_id, kind, amount, status, note)
    values (new.booking_id, new.client_id, 'saldo', v_balance, 'pendiente', 'Saldo restante del servicio (70%).')
    on conflict (booking_id, kind) where kind in ('sena', 'saldo') do nothing;
  end if;
  return new;
end;
$function$;
revoke all on function private.create_balance_after_deposit() from public, anon, authenticated;
drop trigger if exists payments_create_balance_after_deposit on public.payments;
create trigger payments_create_balance_after_deposit after update of status on public.payments
for each row when (old.status is distinct from new.status and new.kind = 'sena' and new.status = 'recibido')
execute function private.create_balance_after_deposit();

insert into public.payments (booking_id, client_id, kind, amount, status, note)
select b.id, b.client_id, 'saldo', greatest(round(b.price - b.deposit_amount, 2), 0), 'pendiente', 'Saldo restante del servicio (70%).'
from public.bookings b join public.payments s on s.booking_id = b.id and s.kind = 'sena' and s.status = 'recibido'
where b.price > b.deposit_amount
on conflict (booking_id, kind) where kind in ('sena', 'saldo') do nothing;

create or replace function public.get_booking_payment_status(p_code text)
returns jsonb language plpgsql stable security definer set search_path = ''
as $function$
declare
  v_booking public.bookings%rowtype;
  v_deposit public.payments%rowtype;
  v_balance public.payments%rowtype;
  v_deposit_status text := 'pendiente';
  v_balance_status text := 'bloqueado';
  v_deposit_amount numeric(12,2) := 0;
  v_balance_amount numeric(12,2) := 0;
  v_paid numeric(12,2) := 0;
begin
  if p_code is null or length(btrim(p_code)) < 12 or length(btrim(p_code)) > 40 then raise exception 'INVALID_BOOKING_CODE'; end if;
  select b.* into v_booking from public.bookings b where lower(b.public_code) = lower(btrim(p_code)) limit 1;
  if not found then raise exception 'BOOKING_NOT_FOUND'; end if;
  select p.* into v_deposit from public.payments p where p.booking_id = v_booking.id and p.kind = 'sena' order by p.created_at desc limit 1;
  if found then v_deposit_status := v_deposit.status; v_deposit_amount := v_deposit.amount;
  else v_deposit_amount := v_booking.deposit_amount; end if;
  select p.* into v_balance from public.payments p where p.booking_id = v_booking.id and p.kind = 'saldo' order by p.created_at desc limit 1;
  v_balance_amount := coalesce(v_balance.amount, greatest(round(v_booking.price - v_booking.deposit_amount, 2), 0));
  if v_deposit_status = 'recibido' then
    v_balance_status := case when v_balance_amount <= 0 then 'recibido' else coalesce(v_balance.status, 'pendiente') end;
  end if;
  select coalesce(sum(p.amount),0)::numeric(12,2) into v_paid from public.payments p
  where p.booking_id = v_booking.id and p.kind in ('sena','saldo') and p.status = 'recibido';
  return jsonb_build_object(
    'code',v_booking.public_code,
    'service',coalesce(nullif(v_booking.design_name,''),nullif(v_booking.service_name,''),'Servicio Meli Nails'),
    'booking_date',v_booking.starts_at,
    'booking_status',v_booking.status,
    'total_amount',v_booking.price,
    'deposit_amount',v_deposit_amount,
    'deposit_status',v_deposit_status,
    'deposit_paid_at',v_deposit.paid_at,
    'balance_amount',v_balance_amount,
    'balance_status',v_balance_status,
    'balance_paid_at',v_balance.paid_at,
    'total_paid',v_paid,
    'remaining_amount',greatest(round(v_booking.price-v_paid,2),0),
    'booking_closed',v_booking.status in ('cancelled','rejected','no_show'),
    'can_pay_deposit',v_deposit_status='pendiente' and v_booking.status not in ('cancelled','rejected','no_show'),
    'can_pay_balance',v_deposit_status='recibido' and v_balance_status='pendiente'
       and v_booking.status not in ('cancelled','rejected','no_show')
  );
end;
$function$;
revoke all on function public.get_booking_payment_status(text) from public;
-- La consulta pública se realiza mediante la Edge Function meli-payment-status.
revoke all on function public.get_booking_payment_status(text) from public, anon, authenticated;
comment on function public.get_booking_payment_status(text) is 'Consulta pública mínima de pagos autorizada por código de reserva; no expone datos personales.';
