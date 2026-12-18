-- Captura obligatoria y verificable de la aceptación legal en las reservas web.
ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS terms_accepted_at timestamptz,
  ADD COLUMN IF NOT EXISTS terms_version text,
  ADD COLUMN IF NOT EXISTS privacy_version text;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'bookings_legal_consent_complete'
      AND conrelid = 'public.bookings'::regclass
  ) THEN
    ALTER TABLE public.bookings
      ADD CONSTRAINT bookings_legal_consent_complete
      CHECK (
        (terms_accepted_at IS NULL AND terms_version IS NULL AND privacy_version IS NULL)
        OR
        (terms_accepted_at IS NOT NULL AND terms_version IS NOT NULL AND privacy_version IS NOT NULL)
      );
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION private.create_booking_request_v5(
  p_service_ids uuid[], p_design_id uuid, p_starts_at timestamptz,
  p_name text, p_phone text, p_notes text, p_extras jsonb, p_location text,
  p_club_booking_code text, p_use_reward boolean,
  p_terms_accepted boolean, p_privacy_acknowledged boolean,
  p_terms_version text, p_privacy_version text
)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_code text;
BEGIN
  IF p_terms_accepted IS DISTINCT FROM true
     OR p_privacy_acknowledged IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'LEGAL_ACCEPTANCE_REQUIRED';
  END IF;
  IF p_terms_version IS DISTINCT FROM '2026-12-18' THEN
    RAISE EXCEPTION 'TERMS_VERSION_INVALID';
  END IF;
  IF p_privacy_version IS DISTINCT FROM '2026-12-18' THEN
    RAISE EXCEPTION 'PRIVACY_VERSION_INVALID';
  END IF;

  v_code := private.create_booking_request_v4(
    p_service_ids, p_design_id, p_starts_at, p_name, p_phone, p_notes,
    p_extras, p_location, p_club_booking_code, p_use_reward
  );

  UPDATE public.bookings
  SET terms_accepted_at = clock_timestamp(),
      terms_version = p_terms_version,
      privacy_version = p_privacy_version
  WHERE public_code = v_code AND source = 'web';
  IF NOT FOUND THEN RAISE EXCEPTION 'LEGAL_ACCEPTANCE_RECORD_FAILED'; END IF;
  RETURN v_code;
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_booking_request_v5(
  p_service_ids uuid[], p_design_id uuid, p_starts_at timestamptz,
  p_name text, p_phone text, p_notes text, p_extras jsonb, p_location text,
  p_club_booking_code text, p_use_reward boolean,
  p_terms_accepted boolean, p_privacy_acknowledged boolean,
  p_terms_version text, p_privacy_version text
)
RETURNS text LANGUAGE sql SET search_path TO ''
AS $function$
  SELECT private.create_booking_request_v5(
    p_service_ids, p_design_id, p_starts_at, p_name, p_phone, p_notes,
    p_extras, p_location, p_club_booking_code, p_use_reward,
    p_terms_accepted, p_privacy_acknowledged, p_terms_version, p_privacy_version
  );
$function$;

-- Cerrar los endpoints públicos anteriores que no exigían constancia de aceptación.
REVOKE EXECUTE ON FUNCTION public.create_booking_request_v3(
  uuid[], uuid, timestamptz, text, text, text, jsonb, text
) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_booking_request_v4(
  uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.create_booking_request_v5(
  uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean,
  boolean, boolean, text, text
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.create_booking_request_v5(
  uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean,
  boolean, boolean, text, text
) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_booking_request_v5(
  uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean,
  boolean, boolean, text, text
) TO anon, authenticated;
