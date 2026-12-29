-- Lightweight keepalive ping so the free project does not pause from inactivity.

CREATE TABLE public.keepalive (
  id smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  pinged_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.keepalive (id) VALUES (1)
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.keepalive ENABLE ROW LEVEL SECURITY;

CREATE POLICY keepalive_select_anyone
  ON public.keepalive FOR SELECT TO anon, authenticated
  USING (true);

REVOKE ALL ON TABLE public.keepalive FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.keepalive TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.keepalive_ping()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pinged_at timestamptz;
BEGIN
  UPDATE public.keepalive
     SET pinged_at = now()
   WHERE id = 1
  RETURNING pinged_at INTO v_pinged_at;

  RETURN jsonb_build_object('ok', true, 'pingedAt', v_pinged_at);
END;
$$;

REVOKE ALL ON FUNCTION public.keepalive_ping() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.keepalive_ping() TO anon, authenticated;
