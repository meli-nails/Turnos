-- Meli Nails: turnos espaciados cada dos horas y consulta de horarios ocupados.
alter table public.business_settings
  drop constraint if exists business_settings_slot_interval_min_check;
alter table public.business_settings
  add constraint business_settings_slot_interval_min_check
  check (slot_interval_min = any (array[15, 20, 30, 60, 120]));

update public.business_settings
set slot_interval_min = 120
where id = 1;

create or replace function private.get_booking_slots_v3(
  p_service_ids uuid[], p_design_id uuid, p_date date
)
returns table(starts_at timestamptz, local_time text, is_available boolean)
language plpgsql stable security definer set search_path = ''
as $function$
declare
  s public.business_settings%rowtype;
  wh public.working_hours%rowtype;
  v_ids uuid[] := coalesce(p_service_ids, '{}'::uuid[]);
  v_duration integer;
  v_count integer;
  v_today date;
  v_design_price numeric(12,2);
begin
  if p_date is null or cardinality(v_ids) > 2 then return; end if;
  if cardinality(v_ids) <> (
    select count(distinct selected.service_id)::integer
    from unnest(v_ids) as selected(service_id)
  ) then return; end if;
  if cardinality(v_ids) > 0 and p_design_id is not null then return; end if;
  if cardinality(v_ids) = 0 and p_design_id is null then return; end if;

  select * into s from public.business_settings bs where bs.id = 1;
  if not found then return; end if;

  if cardinality(v_ids) > 0 then
    select count(*)::integer, coalesce(sum(sv.duration_min), 0)::integer
      into v_count, v_duration
    from unnest(v_ids) as selected(service_id)
    join public.services sv on sv.id = selected.service_id
      and sv.is_active and not sv.is_sample;
    if v_count <> cardinality(v_ids) or v_duration < 5 or v_duration > 600 then return; end if;
  else
    select d.duration_min, d.price into v_duration, v_design_price
    from public.designs d where d.id = p_design_id and d.is_available and not d.is_sample;
    if not found or coalesce(v_design_price, 0) <= 0
       or v_duration is null or v_duration < 15 or v_duration > 480 then return; end if;
  end if;

  v_today := (now() at time zone s.timezone)::date;
  if p_date < v_today or p_date > v_today + s.max_advance_days then return; end if;

  select * into wh from public.working_hours w
  where w.weekday = extract(dow from p_date)::integer;
  if not found or not wh.is_open then return; end if;

  return query
  select c.st, to_char(c.local_ts, 'HH24:MI'),
    (
      c.st >= now() + make_interval(hours => s.min_notice_hours)
      and (
        wh.break_start is null or wh.break_end is null
        or c.local_ts::time >= wh.break_end
        or (c.local_ts + make_interval(mins => v_duration))::time <= wh.break_start
      )
      and not exists (
        select 1 from public.bookings b
        where b.status in ('pending', 'confirmed', 'completed')
          and b.starts_at < c.en and b.ends_at > c.st
      )
      and not exists (
        select 1 from public.time_blocks tb
        where tb.starts_at < c.en and tb.ends_at > c.st
      )
    ) as is_available
  from (
    select g.local_ts,
      (g.local_ts at time zone s.timezone) as st,
      (g.local_ts at time zone s.timezone) + make_interval(mins => v_duration) as en
    from generate_series(
      p_date + wh.open_time,
      p_date + wh.close_time - make_interval(mins => v_duration),
      make_interval(mins => greatest(coalesce(s.slot_interval_min, 120), 120))
    ) as g(local_ts)
  ) c
  order by c.st;
end
$function$;

revoke all on function private.get_booking_slots_v3(uuid[], uuid, date) from public, anon, authenticated;

create or replace function public.get_booking_slots_v3(
  p_service_ids uuid[], p_design_id uuid, p_date date
)
returns table(starts_at timestamptz, local_time text, is_available boolean)
language sql stable security definer set search_path = ''
as $function$
  select * from private.get_booking_slots_v3(p_service_ids, p_design_id, p_date);
$function$;

revoke all on function public.get_booking_slots_v3(uuid[], uuid, date) from public;
grant execute on function public.get_booking_slots_v3(uuid[], uuid, date) to anon, authenticated;
