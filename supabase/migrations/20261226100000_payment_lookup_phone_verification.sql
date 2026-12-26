-- Protect short booking codes: require the phone stored on the matching client.
-- Rate-limit public lookups without persisting raw phone numbers or IP addresses.

create table if not exists private.payment_lookup_rate_limits (
  key_hash text primary key,
  window_started_at timestamptz not null default now(),
  attempts integer not null default 0 check (attempts >= 0)
);

revoke all on table private.payment_lookup_rate_limits from public, anon, authenticated, service_role;

create or replace function public.consume_payment_lookup_attempt(
  p_phone_key text,
  p_ip_key text default null
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_phone_attempts integer;
  v_ip_attempts integer := 0;
begin
  if p_phone_key is null or length(p_phone_key) <> 64 then
    raise exception 'INVALID_RATE_LIMIT_KEY';
  end if;
  if p_ip_key is not null and length(p_ip_key) <> 64 then
    raise exception 'INVALID_RATE_LIMIT_KEY';
  end if;

  insert into private.payment_lookup_rate_limits as current_limit
    (key_hash, window_started_at, attempts)
  values (p_phone_key, now(), 1)
  on conflict (key_hash) do update
    set attempts = case
          when current_limit.window_started_at < now() - interval '15 minutes' then 1
          else current_limit.attempts + 1
        end,
        window_started_at = case
          when current_limit.window_started_at < now() - interval '15 minutes' then now()
          else current_limit.window_started_at
        end
  returning attempts into v_phone_attempts;

  if p_ip_key is not null then
    insert into private.payment_lookup_rate_limits as current_limit
      (key_hash, window_started_at, attempts)
    values (p_ip_key, now(), 1)
    on conflict (key_hash) do update
      set attempts = case
            when current_limit.window_started_at < now() - interval '15 minutes' then 1
            else current_limit.attempts + 1
          end,
          window_started_at = case
            when current_limit.window_started_at < now() - interval '15 minutes' then now()
            else current_limit.window_started_at
          end
    returning attempts into v_ip_attempts;
  end if;

  if pg_catalog.random() < 0.01 then
    delete from private.payment_lookup_rate_limits
    where window_started_at < now() - interval '1 day';
  end if;

  return v_phone_attempts <= 10 and (p_ip_key is null or v_ip_attempts <= 30);
end;
$function$;

revoke all on function public.consume_payment_lookup_attempt(text, text) from public, anon, authenticated;
grant execute on function public.consume_payment_lookup_attempt(text, text) to service_role;
