-- Switch new web reservation codes to MELI- plus four digits.
-- Existing six-digit and legacy hexadecimal codes remain valid.

CREATE OR REPLACE FUNCTION private.assign_web_booking_code()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_candidate text;
  v_attempt integer := 0;
BEGIN
  IF NEW.source IS DISTINCT FROM 'web' THEN RETURN NEW; END IF;
  LOOP
    v_attempt := v_attempt + 1;
    IF v_attempt > 10000 THEN RAISE EXCEPTION 'MELI_BOOKING_CODE_SPACE_EXHAUSTED'; END IF;
    v_candidate := 'MELI-' || lpad(
      mod((('x' || substr(replace(pg_catalog.gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint),10000)::text,
      4,'0'
    );
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(v_candidate));
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.bookings b WHERE b.public_code = v_candidate);
  END LOOP;
  NEW.public_code := v_candidate;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_club_meli_progress_v2(p_code text, p_phone text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_client_id uuid;
  v_phone text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  v_total integer;
  v_reward jsonb;
  v_rewards jsonb;
  v_available integer;
BEGIN
  IF p_code IS NULL OR length(btrim(p_code)) < 9 OR length(btrim(p_code)) > 40 THEN RAISE EXCEPTION 'INVALID_BOOKING_CODE'; END IF;
  IF length(v_phone) < 8 OR length(v_phone) > 15 THEN RAISE EXCEPTION 'INVALID_PHONE'; END IF;
  SELECT b.client_id INTO v_client_id FROM public.bookings b JOIN public.clients c ON c.id=b.client_id
    WHERE upper(b.public_code)=upper(btrim(p_code)) AND c.phone=v_phone LIMIT 1;
  IF v_client_id IS NULL THEN RAISE EXCEPTION 'BOOKING_NOT_FOUND'; END IF;
  SELECT count(*)::integer INTO v_total FROM public.loyalty_visits WHERE client_id=v_client_id;
  SELECT count(*)::integer INTO v_available FROM public.loyalty_rewards
    WHERE client_id=v_client_id AND redeemed_at IS NULL AND expires_at>now();
  SELECT jsonb_build_object('id',r.id,'discount_percent',r.discount_percent,'earned_at',r.earned_at,
    'expires_at',r.expires_at,'redeemed_at',r.redeemed_at,
    'expired',(r.expires_at<=now() AND r.redeemed_at IS NULL),
    'available',(r.expires_at>now() AND r.redeemed_at IS NULL))
    INTO v_reward FROM public.loyalty_rewards r WHERE r.client_id=v_client_id
    ORDER BY r.cycle_number DESC LIMIT 1;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'cycle_number',r.cycle_number,
    'discount_percent',r.discount_percent,'earned_at',r.earned_at,'expires_at',r.expires_at,
    'redeemed_at',r.redeemed_at,'available',(r.expires_at>now() AND r.redeemed_at IS NULL))
    ORDER BY r.cycle_number DESC),'[]'::jsonb) INTO v_rewards
    FROM public.loyalty_rewards r WHERE r.client_id=v_client_id;
  RETURN jsonb_build_object('total_visits',coalesce(v_total,0),'cycle_visits',mod(coalesce(v_total,0),4),
    'visits_to_reward',4-mod(coalesce(v_total,0),4),'available_rewards',coalesce(v_available,0),
    'reward',v_reward,'rewards',v_rewards);
END;
$function$;

DO $migration$
DECLARE v_definition text;
BEGIN
  SELECT pg_catalog.pg_get_functiondef(
    'private.create_booking_request_v4(uuid[],uuid,timestamp with time zone,text,text,text,jsonb,text,text,boolean)'::regprocedure
  ) INTO v_definition;
  v_definition := replace(v_definition,'length(btrim(p_club_booking_code)) < 11','length(btrim(p_club_booking_code)) < 9');
  IF position('length(btrim(p_club_booking_code)) < 9' in v_definition)=0 THEN
    RAISE EXCEPTION 'Could not update Club Meli booking-code validation.';
  END IF;
  EXECUTE v_definition;
END;
$migration$;
