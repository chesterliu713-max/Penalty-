-- Penalty Shootout: schema, row level security, and RPC API.

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;

CREATE TABLE public.score_profiles (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  username text NOT NULL,
  rating integer NOT NULL DEFAULT 1000,
  goals_scored integer NOT NULL DEFAULT 0,
  goals_conceded integer NOT NULL DEFAULT 0,
  wins integer NOT NULL DEFAULT 0,
  losses integer NOT NULL DEFAULT 0,
  draws integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX score_profiles_username_lower_idx
  ON public.score_profiles (lower(username));

CREATE TABLE public.ranked_matches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mode text NOT NULL CHECK (mode IN ('solo', 'p2p')),
  cpu_level text CHECK (cpu_level IN ('easy', 'medium', 'hard')),
  host_id uuid NOT NULL REFERENCES public.score_profiles(user_id),
  guest_id uuid REFERENCES public.score_profiles(user_id),
  status text NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'active', 'finished')),
  current_round integer NOT NULL DEFAULT 1,
  turn_player smallint NOT NULL DEFAULT 1 CHECK (turn_player IN (1, 2)),
  sudden_death boolean NOT NULL DEFAULT false,
  scores integer[] NOT NULL DEFAULT ARRAY[0, 0],
  shots_taken integer[] NOT NULL DEFAULT ARRAY[0, 0],
  current_shot jsonb,
  current_dive jsonb,
  turn_number integer NOT NULL DEFAULT 0,
  latest_turn jsonb,
  room_code text CHECK (room_code IS NULL OR room_code ~ '^[0-9]{4}$'),
  rematch_of uuid REFERENCES public.ranked_matches(id),
  rematch_match_id uuid REFERENCES public.ranked_matches(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  CHECK ((mode = 'solo' AND cpu_level IS NOT NULL AND guest_id IS NULL AND room_code IS NULL) OR
         (mode = 'p2p' AND cpu_level IS NULL))
);

CREATE UNIQUE INDEX ranked_matches_waiting_room_code_idx
  ON public.ranked_matches (room_code)
  WHERE mode = 'p2p' AND status = 'waiting' AND room_code IS NOT NULL;

CREATE TABLE public.player_match_records (
  match_id uuid NOT NULL REFERENCES public.ranked_matches(id),
  player_id uuid NOT NULL REFERENCES public.score_profiles(user_id),
  opponent_username text NOT NULL,
  mode text NOT NULL CHECK (mode IN ('solo', 'p2p')),
  cpu_level text CHECK (cpu_level IN ('easy', 'medium', 'hard')),
  goals_scored integer NOT NULL,
  goals_conceded integer NOT NULL,
  goal_difference integer GENERATED ALWAYS AS (goals_scored - goals_conceded) STORED,
  rating_before integer NOT NULL,
  rating_change integer NOT NULL,
  rating_after integer NOT NULL,
  result text NOT NULL CHECK (result IN ('win', 'loss', 'draw')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, player_id)
);

CREATE TABLE public.ranked_match_turns (
  match_id uuid NOT NULL REFERENCES public.ranked_matches(id),
  turn_number integer NOT NULL,
  round integer NOT NULL,
  kicker smallint NOT NULL CHECK (kicker IN (1, 2)),
  shot jsonb NOT NULL,
  dive jsonb NOT NULL,
  outcome text NOT NULL CHECK (outcome IN ('goal', 'saved', 'post', 'miss')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, turn_number)
);

CREATE INDEX ranked_matches_host_idx ON public.ranked_matches (host_id, created_at DESC);
CREATE INDEX ranked_matches_guest_idx ON public.ranked_matches (guest_id, created_at DESC);
CREATE INDEX player_match_records_player_date_idx
  ON public.player_match_records (player_id, created_at DESC);
CREATE INDEX player_match_records_mode_date_idx
  ON public.player_match_records (mode, created_at DESC);

-- Row level security -------------------------------------------------------

ALTER TABLE public.score_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ranked_matches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.player_match_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ranked_match_turns ENABLE ROW LEVEL SECURITY;

CREATE POLICY score_profiles_select_authenticated
  ON public.score_profiles FOR SELECT TO authenticated
  USING (true);

CREATE POLICY ranked_matches_select_participant
  ON public.ranked_matches FOR SELECT TO authenticated
  USING (auth.uid() = host_id OR auth.uid() = guest_id);

CREATE POLICY player_match_records_select_own
  ON public.player_match_records FOR SELECT TO authenticated
  USING (auth.uid() = player_id);

CREATE POLICY ranked_match_turns_select_participant
  ON public.ranked_match_turns FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.ranked_matches m
    WHERE m.id = ranked_match_turns.match_id
      AND (m.host_id = auth.uid() OR m.guest_id = auth.uid())
  ));

REVOKE ALL ON TABLE
  public.score_profiles,
  public.ranked_matches,
  public.player_match_records,
  public.ranked_match_turns
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE
  public.score_profiles,
  public.ranked_matches,
  public.player_match_records,
  public.ranked_match_turns
TO authenticated;

-- Enable realtime row changes for matches.
ALTER PUBLICATION supabase_realtime ADD TABLE public.ranked_matches;

-- Game rules helpers (private schema) ---------------------------------------

CREATE OR REPLACE FUNCTION private.validated_shot(p_value jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  aim_x numeric;
  aim_y numeric;
  curl_v numeric;
  power_v numeric;
BEGIN
  IF p_value IS NULL OR jsonb_typeof(p_value) <> 'object' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_value->'aimX') IS DISTINCT FROM 'number'
     OR jsonb_typeof(p_value->'aimY') IS DISTINCT FROM 'number'
     OR jsonb_typeof(p_value->'curl') IS DISTINCT FROM 'number'
     OR jsonb_typeof(p_value->'power') IS DISTINCT FROM 'number' THEN
    RETURN NULL;
  END IF;
  aim_x := (p_value->>'aimX')::numeric;
  aim_y := (p_value->>'aimY')::numeric;
  curl_v := (p_value->>'curl')::numeric;
  power_v := (p_value->>'power')::numeric;
  IF aim_x < -1.15 OR aim_x > 1.15
     OR aim_y < 0.08 OR aim_y > 1.18
     OR curl_v < -1 OR curl_v > 1
     OR power_v < 0.28 OR power_v > 1 THEN
    RETURN NULL;
  END IF;
  RETURN jsonb_build_object(
    'aimX', aim_x::double precision,
    'aimY', aim_y::double precision,
    'curl', curl_v::double precision,
    'power', power_v::double precision
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.validated_dive(p_value jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  dir text;
  height text;
BEGIN
  IF p_value IS NULL OR jsonb_typeof(p_value) <> 'object' THEN
    RETURN NULL;
  END IF;
  dir := p_value->>'dir';
  height := p_value->>'height';
  IF dir IS NULL OR dir NOT IN ('left', 'center', 'right') THEN
    RETURN NULL;
  END IF;
  IF height IS NULL OR height NOT IN ('low', 'high') THEN
    RETURN NULL;
  END IF;
  RETURN jsonb_build_object('dir', dir, 'height', height);
END;
$$;

CREATE OR REPLACE FUNCTION private.resolve_shot(
  p_shot jsonb,
  p_dive jsonb,
  p_keeper_multiplier double precision DEFAULT 1
)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  x double precision;
  y double precision;
  power_v double precision;
  keeper_x double precision;
  keeper_y double precision;
  reach_x double precision;
  reach_y double precision;
  saved boolean;
  hit_post boolean;
BEGIN
  x := (p_shot->>'aimX')::double precision;
  power_v := (p_shot->>'power')::double precision;
  y := (p_shot->>'aimY')::double precision
       + CASE WHEN power_v > 0.93 THEN (power_v - 0.93) * 4.2 ELSE 0 END;
  keeper_x := CASE p_dive->>'dir'
    WHEN 'left' THEN -0.66
    WHEN 'right' THEN 0.66
    ELSE 0
  END;
  keeper_y := CASE p_dive->>'height'
    WHEN 'high' THEN 0.64
    ELSE 0.26
  END;
  reach_x := (CASE WHEN p_dive->>'dir' = 'center' THEN 0.24 ELSE 0.34 END) * p_keeper_multiplier;
  reach_y := 0.3 * p_keeper_multiplier;
  saved := abs(x - keeper_x) <= reach_x
    AND abs(y - keeper_y) <= reach_y
    AND abs(x) <= 1
    AND y <= 1;
  hit_post := (abs(abs(x) - 1) < 0.07 AND y <= 1.03)
    OR (abs(x) <= 1.03 AND abs(y - 1) < 0.07);
  IF saved THEN
    RETURN 'saved';
  END IF;
  IF hit_post THEN
    RETURN 'post';
  END IF;
  IF abs(x) < 0.98 AND y >= 0 AND y < 0.98 THEN
    RETURN 'goal';
  END IF;
  RETURN 'miss';
END;
$$;

CREATE OR REPLACE FUNCTION private.rating_change(
  p_rating integer,
  p_opponent_rating integer,
  p_actual_result double precision,
  p_goal_margin integer
)
RETURNS integer
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  expected double precision;
  margin_multiplier double precision;
BEGIN
  expected := 1.0 / (
    1.0 + power(10.0::double precision, (p_opponent_rating - p_rating)::double precision / 400.0)
  );
  margin_multiplier := 1.0 + 0.1 * least(greatest(p_goal_margin - 1, 0), 4);
  RETURN floor(32.0 * (p_actual_result - expected) * margin_multiplier + 0.5)::integer;
END;
$$;

CREATE OR REPLACE FUNCTION private.advance_shootout(
  p_scores integer[],
  p_shots_taken integer[],
  p_turn_player integer,
  p_sudden_death boolean,
  p_round integer
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  next_turn integer := CASE WHEN p_turn_player = 1 THEN 2 ELSE 1 END;
  next_round integer := p_round + CASE WHEN p_turn_player = 2 THEN 1 ELSE 0 END;
  next_sudden_death boolean := p_sudden_death;
  finished boolean;
BEGIN
  finished := (NOT p_sudden_death)
    AND p_shots_taken[1] <= 5
    AND p_shots_taken[2] <= 5
    AND (
      p_scores[1] > p_scores[2] + 5 - p_shots_taken[2]
      OR p_scores[2] > p_scores[1] + 5 - p_shots_taken[1]
    );

  IF p_turn_player = 2 AND p_shots_taken[1] >= 5 AND p_shots_taken[2] >= 5 THEN
    IF p_scores[1] <> p_scores[2] THEN
      finished := true;
    ELSE
      next_sudden_death := true;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'finished', finished,
    'turnPlayer', next_turn,
    'round', next_round,
    'suddenDeath', next_sudden_death
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.cpu_pick_dive(p_shot jsonb, p_difficulty text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
  accuracy double precision;
  dirs text[] := ARRAY['left', 'center', 'right'];
  aim_x double precision := (p_shot->>'aimX')::double precision;
  aim_y double precision := (p_shot->>'aimY')::double precision;
  chosen_dir text;
  chosen_height text;
BEGIN
  accuracy := CASE p_difficulty
    WHEN 'easy' THEN 0.14
    WHEN 'medium' THEN 0.3
    ELSE 0.48
  END;
  IF random() < accuracy THEN
    chosen_dir := CASE
      WHEN aim_x < -0.25 THEN 'left'
      WHEN aim_x > 0.25 THEN 'right'
      ELSE 'center'
    END;
    chosen_height := CASE WHEN aim_y > 0.52 THEN 'high' ELSE 'low' END;
    RETURN jsonb_build_object('dir', chosen_dir, 'height', chosen_height);
  END IF;
  chosen_dir := dirs[floor(random() * 3)::integer + 1];
  chosen_height := CASE WHEN random() > 0.5 THEN 'high' ELSE 'low' END;
  RETURN jsonb_build_object('dir', chosen_dir, 'height', chosen_height);
END;
$$;

CREATE OR REPLACE FUNCTION private.cpu_pick_shot(p_difficulty text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
  miss_chance double precision;
  edge_margin double precision;
  aim_x double precision;
  aim_y double precision;
  curl_v double precision;
  power_v double precision;
BEGIN
  miss_chance := CASE p_difficulty
    WHEN 'easy' THEN 0.32
    WHEN 'medium' THEN 0.18
    ELSE 0.08
  END;
  edge_margin := CASE p_difficulty
    WHEN 'easy' THEN 0.65
    WHEN 'medium' THEN 0.78
    ELSE 0.85
  END;
  aim_x := (random() * 2 - 1) * edge_margin;
  aim_y := 0.2 + random() * 0.56;
  curl_v := (random() * 0.9 - 0.45) * CASE WHEN p_difficulty = 'hard' THEN 1 ELSE 0.5 END;
  power_v := 0.54 + random() * 0.2;
  IF random() < miss_chance THEN
    aim_x := CASE WHEN random() > 0.5 THEN 1.18 ELSE -1.18 END;
  END IF;
  RETURN jsonb_build_object(
    'aimX', aim_x,
    'aimY', aim_y,
    'curl', curl_v,
    'power', power_v
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.result_for(p_goals_for integer, p_goals_against integer)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN p_goals_for > p_goals_against THEN 'win'
    WHEN p_goals_for < p_goals_against THEN 'loss'
    ELSE 'draw'
  END;
$$;

CREATE OR REPLACE FUNCTION private.result_value(p_result text)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN p_result = 'win' THEN 1.0 WHEN p_result = 'draw' THEN 0.5 ELSE 0.0 END;
$$;

CREATE OR REPLACE FUNCTION private.match_snapshot(
  p_match public.ranked_matches,
  p_user_id uuid,
  p_rating_change integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
  SELECT jsonb_build_object(
    'id', p_match.id,
    'mode', p_match.mode,
    'cpuLevel', p_match.cpu_level,
    'status', p_match.status,
    'round', p_match.current_round,
    'turnPlayer', p_match.turn_player,
    'suddenDeath', p_match.sudden_death,
    'scores', to_jsonb(p_match.scores),
    'shotsTaken', to_jsonb(p_match.shots_taken),
    'turnNumber', p_match.turn_number,
    'latestTurn', p_match.latest_turn,
    'playerNumber', CASE WHEN p_match.host_id = p_user_id THEN 1 ELSE 2 END,
    'ratingChange', p_rating_change,
    'roomCode', p_match.room_code,
    'rematchMatchId', p_match.rematch_match_id
  );
$$;

-- Public RPC API ------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.get_profile()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  RETURN jsonb_build_object('profile', (
    SELECT jsonb_build_object(
      'username', p.username,
      'rating', p.rating,
      'goalsScored', p.goals_scored,
      'goalsConceded', p.goals_conceded,
      'goalDifference', p.goals_scored - p.goals_conceded,
      'wins', p.wins,
      'losses', p.losses,
      'draws', p.draws
    )
    FROM public.score_profiles p
    WHERE p.user_id = v_uid
  ));
END;
$$;

CREATE OR REPLACE FUNCTION public.create_profile(p_username text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_username text := btrim(coalesce(p_username, ''));
  v_profile public.score_profiles;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  IF v_username !~ '^[A-Za-z0-9_]{3,20}$' THEN
    RAISE EXCEPTION 'Use 3–20 letters, numbers, or underscores.';
  END IF;
  BEGIN
    INSERT INTO public.score_profiles (user_id, username)
    VALUES (v_uid, v_username)
    RETURNING * INTO v_profile;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'That username is already taken.';
  END;
  RETURN jsonb_build_object('profile', jsonb_build_object(
    'username', v_profile.username,
    'rating', v_profile.rating,
    'goalsScored', v_profile.goals_scored,
    'goalsConceded', v_profile.goals_conceded,
    'goalDifference', v_profile.goals_scored - v_profile.goals_conceded,
    'wins', v_profile.wins,
    'losses', v_profile.losses,
    'draws', v_profile.draws
  ));
END;
$$;

CREATE OR REPLACE FUNCTION public.get_leaderboard(
  p_mode text DEFAULT 'all',
  p_period text DEFAULT 'all'
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_filters text := 'r.player_id = p.user_id';
  v_rating_expr text;
  v_result jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  p_mode := coalesce(p_mode, 'all');
  p_period := coalesce(p_period, 'all');
  IF p_mode NOT IN ('all', 'solo', 'p2p') OR p_period NOT IN ('all', 'week', 'month') THEN
    RAISE EXCEPTION 'Invalid leaderboard filter.';
  END IF;
  IF p_mode <> 'all' THEN
    v_filters := v_filters || format(' AND r.mode = %L', p_mode);
  END IF;
  IF p_period = 'week' THEN
    v_filters := v_filters || ' AND r.created_at >= now() - interval ''7 days''';
  ELSIF p_period = 'month' THEN
    v_filters := v_filters || ' AND r.created_at >= now() - interval ''30 days''';
  END IF;
  v_rating_expr := CASE
    WHEN p_mode = 'all' AND p_period = 'all' THEN 'p.rating'
    ELSE 'COALESCE(SUM(r.rating_change), 0)::int'
  END;

  EXECUTE format($sql$
    SELECT jsonb_build_object(
      'players',
      COALESCE(
        jsonb_agg(
          row_to_json(t)
          ORDER BY t.rating DESC, t."goalDifference" DESC, t.username ASC
        ),
        '[]'::jsonb
      )
    )
    FROM (
      SELECT p.username, %s AS rating,
             COALESCE(SUM(r.goals_scored), 0)::int AS "goalsScored",
             COALESCE(SUM(r.goals_conceded), 0)::int AS "goalsConceded",
             (COALESCE(SUM(r.goals_scored), 0) - COALESCE(SUM(r.goals_conceded), 0))::int AS "goalDifference",
             COUNT(r.match_id)::int AS matches,
             COUNT(*) FILTER (WHERE r.result = 'win')::int AS wins,
             COUNT(*) FILTER (WHERE r.result = 'loss')::int AS losses,
             COUNT(*) FILTER (WHERE r.result = 'draw')::int AS draws
      FROM public.score_profiles p
      LEFT JOIN public.player_match_records r ON %s
      GROUP BY p.user_id
      ORDER BY p.rating DESC, "goalDifference" DESC, p.username ASC
      LIMIT 100
    ) t
  $sql$, v_rating_expr, v_filters) INTO v_result;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_match_history(
  p_mode text DEFAULT 'all',
  p_period text DEFAULT 'all'
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_filters text := 'player_id = $1';
  v_result jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  p_mode := coalesce(p_mode, 'all');
  p_period := coalesce(p_period, 'all');
  IF p_mode NOT IN ('all', 'solo', 'p2p') OR p_period NOT IN ('all', 'week', 'month') THEN
    RAISE EXCEPTION 'Invalid match-history filter.';
  END IF;
  IF p_mode <> 'all' THEN
    v_filters := v_filters || format(' AND mode = %L', p_mode);
  END IF;
  IF p_period = 'week' THEN
    v_filters := v_filters || ' AND created_at >= now() - interval ''7 days''';
  ELSIF p_period = 'month' THEN
    v_filters := v_filters || ' AND created_at >= now() - interval ''30 days''';
  END IF;

  EXECUTE format($sql$
    SELECT jsonb_build_object(
      'matches',
      COALESCE(
        jsonb_agg(row_to_json(t) ORDER BY t."createdAt" DESC),
        '[]'::jsonb
      )
    )
    FROM (
      SELECT opponent_username AS "opponentUsername", mode, cpu_level AS "cpuLevel",
             goals_scored AS "goalsScored", goals_conceded AS "goalsConceded",
             goal_difference AS "goalDifference", rating_change AS "ratingChange",
             rating_after AS "ratingAfter", result, created_at AS "createdAt"
      FROM public.player_match_records
      WHERE %s
      ORDER BY created_at DESC
      LIMIT 50
    ) t
  $sql$, v_filters) INTO v_result USING v_uid;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_match(
  p_mode text,
  p_cpu_level text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_code text;
  v_match public.ranked_matches;
  v_attempt integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.score_profiles WHERE user_id = v_uid) THEN
    RAISE EXCEPTION 'Choose a unique username before playing ranked matches.';
  END IF;
  IF p_mode IS NULL OR p_mode NOT IN ('solo', 'p2p') THEN
    RAISE EXCEPTION 'Invalid match settings.';
  END IF;

  IF p_mode = 'solo' THEN
    IF p_cpu_level IS NULL OR p_cpu_level NOT IN ('easy', 'medium', 'hard') THEN
      RAISE EXCEPTION 'Invalid match settings.';
    END IF;
    INSERT INTO public.ranked_matches (mode, cpu_level, host_id, status)
    VALUES ('solo', p_cpu_level, v_uid, 'active')
    RETURNING * INTO v_match;
    RETURN private.match_snapshot(v_match, v_uid, NULL);
  END IF;

  IF p_cpu_level IS NOT NULL THEN
    RAISE EXCEPTION 'Invalid match settings.';
  END IF;

  DELETE FROM public.ranked_matches
   WHERE mode = 'p2p'
     AND status = 'waiting'
     AND created_at < now() - interval '30 minutes';

  FOR v_attempt IN 1..50 LOOP
    v_code := (1000 + floor(random() * 9000))::integer::text;
    BEGIN
      INSERT INTO public.ranked_matches (mode, host_id, status, room_code)
      VALUES ('p2p', v_uid, 'waiting', v_code)
      RETURNING * INTO v_match;
      RETURN private.match_snapshot(v_match, v_uid, NULL);
    EXCEPTION WHEN unique_violation THEN
      -- The 4-digit code is already used by a waiting room; pick another.
    END;
  END LOOP;
  RAISE EXCEPTION 'Could not create a room code. Please try again.';
END;
$$;

CREATE OR REPLACE FUNCTION public.join_room(p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_code text := regexp_replace(coalesce(p_code, ''), '[^0-9]', '', 'g');
  v_match public.ranked_matches;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  IF length(v_code) <> 4 THEN
    RAISE EXCEPTION 'Please enter a 4-digit room code.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.score_profiles WHERE user_id = v_uid) THEN
    RAISE EXCEPTION 'Choose a unique username before playing ranked matches.';
  END IF;

  SELECT * INTO v_match
    FROM public.ranked_matches
   WHERE mode = 'p2p'
     AND status = 'waiting'
     AND room_code = v_code
     AND host_id <> v_uid
     AND created_at > now() - interval '30 minutes'
   ORDER BY created_at DESC
   LIMIT 1
   FOR UPDATE SKIP LOCKED;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'This room is unavailable or you cannot join it.';
  END IF;

  UPDATE public.ranked_matches
     SET guest_id = v_uid,
         status = 'active'
   WHERE id = v_match.id
   RETURNING * INTO v_match;

  RETURN private.match_snapshot(v_match, v_uid, NULL);
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_match(p_match_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  DELETE FROM public.ranked_matches
   WHERE id = p_match_id
     AND mode = 'p2p'
     AND status = 'waiting'
     AND host_id = v_uid;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_match(p_match_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_match public.ranked_matches;
  v_rating_change integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  SELECT * INTO v_match
    FROM public.ranked_matches
   WHERE id = p_match_id
     AND (host_id = v_uid OR guest_id = v_uid);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Match not found.';
  END IF;
  IF v_match.status = 'finished' THEN
    SELECT rating_change INTO v_rating_change
      FROM public.player_match_records
     WHERE match_id = v_match.id AND player_id = v_uid;
  END IF;
  RETURN private.match_snapshot(v_match, v_uid, v_rating_change);
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_action(
  p_match_id uuid,
  p_type text,
  p_action jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_match public.ranked_matches;
  v_player_number integer;
  v_is_kicker boolean;
  v_shot jsonb;
  v_dive jsonb;
  v_validated jsonb;
  v_multiplier double precision;
  v_outcome text;
  v_scores integer[];
  v_shots integer[];
  v_index integer;
  v_turn jsonb;
  v_progression jsonb;
  v_host public.score_profiles;
  v_guest public.score_profiles;
  v_host_result text;
  v_guest_result text;
  v_opponent_rating integer;
  v_goal_margin integer;
  v_host_change integer;
  v_guest_change integer;
  v_host_after integer;
  v_guest_after integer;
  v_finished_at timestamptz;
  v_previous_host_rating integer;
  v_previous_guest_rating integer;
  v_final public.ranked_matches;
  v_caller_change integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;

  SELECT * INTO v_match
    FROM public.ranked_matches
   WHERE id = p_match_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Match not found.';
  END IF;
  IF v_match.status <> 'active' THEN
    RAISE EXCEPTION 'This match is not accepting actions.';
  END IF;
  v_player_number := CASE
    WHEN v_match.host_id = v_uid THEN 1
    WHEN v_match.guest_id = v_uid THEN 2
    ELSE 0
  END;
  IF v_player_number = 0 THEN
    RAISE EXCEPTION 'You are not a participant in this match.';
  END IF;
  IF v_match.mode = 'p2p' AND v_match.guest_id IS NULL THEN
    RAISE EXCEPTION 'Wait for the other player to join.';
  END IF;

  v_is_kicker := v_player_number = v_match.turn_player;
  v_shot := v_match.current_shot;
  v_dive := v_match.current_dive;

  IF v_is_kicker AND p_type = 'shot' AND v_shot IS NULL THEN
    v_validated := private.validated_shot(p_action);
    IF v_validated IS NULL THEN
      RAISE EXCEPTION 'Invalid shot input.';
    END IF;
    v_shot := v_validated;
  ELSIF (NOT v_is_kicker) AND p_type = 'dive' AND v_dive IS NULL THEN
    v_validated := private.validated_dive(p_action);
    IF v_validated IS NULL THEN
      RAISE EXCEPTION 'Invalid keeper input.';
    END IF;
    v_dive := v_validated;
  ELSE
    RAISE EXCEPTION 'That action is not available for your turn.';
  END IF;

  IF v_match.mode = 'solo' THEN
    IF v_is_kicker THEN
      v_dive := private.cpu_pick_dive(v_shot, v_match.cpu_level);
    ELSE
      v_shot := private.cpu_pick_shot(v_match.cpu_level);
    END IF;
  END IF;

  IF v_shot IS NULL OR v_dive IS NULL THEN
    UPDATE public.ranked_matches
       SET current_shot = v_shot,
           current_dive = v_dive
     WHERE id = v_match.id;
    v_match.current_shot := v_shot;
    v_match.current_dive := v_dive;
    RETURN private.match_snapshot(v_match, v_uid, NULL);
  END IF;

  v_multiplier := CASE
    WHEN v_match.mode = 'solo' THEN
      CASE WHEN v_match.turn_player = 1 THEN 0.82 ELSE 1.32 END
    ELSE 1
  END;
  v_outcome := private.resolve_shot(v_shot, v_dive, v_multiplier);

  v_scores := v_match.scores;
  v_shots := v_match.shots_taken;
  v_index := v_match.turn_player;
  v_shots[v_index] := v_shots[v_index] + 1;
  IF v_outcome = 'goal' THEN
    v_scores[v_index] := v_scores[v_index] + 1;
  END IF;

  v_turn := jsonb_build_object(
    'number', v_match.turn_number + 1,
    'round', v_match.current_round,
    'kicker', v_match.turn_player,
    'shot', v_shot,
    'dive', v_dive,
    'outcome', v_outcome,
    'goal', v_outcome = 'goal',
    'finished', false
  );

  INSERT INTO public.ranked_match_turns (match_id, turn_number, round, kicker, shot, dive, outcome)
  VALUES (
    v_match.id,
    (v_turn->>'number')::integer,
    (v_turn->>'round')::integer,
    (v_turn->>'kicker')::integer,
    v_shot,
    v_dive,
    v_outcome
  );

  v_progression := private.advance_shootout(
    v_scores,
    v_shots,
    v_match.turn_player,
    v_match.sudden_death,
    v_match.current_round
  );

  IF (v_progression->>'finished')::boolean THEN
    v_host_result := private.result_for(v_scores[1], v_scores[2]);
    IF v_match.mode = 'p2p' THEN
      -- Lock both profiles in a stable order to avoid deadlocks.
      PERFORM 1
        FROM public.score_profiles
       WHERE user_id IN (v_match.host_id, v_match.guest_id)
       ORDER BY user_id
       FOR UPDATE;
      SELECT * INTO v_host FROM public.score_profiles WHERE user_id = v_match.host_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'The ranked match owner no longer has a profile.';
      END IF;
      SELECT * INTO v_guest FROM public.score_profiles WHERE user_id = v_match.guest_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'The multiplayer opponent profile is missing.';
      END IF;
      v_opponent_rating := v_guest.rating;
      v_guest_result := private.result_for(v_scores[2], v_scores[1]);
    ELSE
      PERFORM 1 FROM public.score_profiles WHERE user_id = v_match.host_id FOR UPDATE;
      SELECT * INTO v_host FROM public.score_profiles WHERE user_id = v_match.host_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'The ranked match owner no longer has a profile.';
      END IF;
      v_opponent_rating := CASE v_match.cpu_level
        WHEN 'easy' THEN 800
        WHEN 'medium' THEN 1000
        ELSE 1200
      END;
    END IF;
    IF v_opponent_rating IS NULL THEN
      RAISE EXCEPTION 'The multiplayer opponent profile is missing.';
    END IF;

    v_previous_host_rating := v_host.rating;
    v_goal_margin := abs(v_scores[1] - v_scores[2]);
    v_host_change := private.rating_change(
      v_host.rating,
      v_opponent_rating,
      private.result_value(v_host_result),
      v_goal_margin
    );
    v_host_after := v_host.rating + v_host_change;
    v_finished_at := now();

    INSERT INTO public.player_match_records
      (match_id, player_id, opponent_username, mode, cpu_level, goals_scored, goals_conceded,
       rating_before, rating_change, rating_after, result, created_at)
    VALUES (
      v_match.id,
      v_host.user_id,
      CASE WHEN v_match.mode = 'solo' THEN format('CPU (%s)', v_match.cpu_level) ELSE v_guest.username END,
      v_match.mode,
      v_match.cpu_level,
      v_scores[1],
      v_scores[2],
      v_host.rating,
      v_host_change,
      v_host_after,
      v_host_result,
      v_finished_at
    );

    UPDATE public.score_profiles
       SET rating = v_host_after,
           goals_scored = goals_scored + v_scores[1],
           goals_conceded = goals_conceded + v_scores[2],
           wins = wins + CASE WHEN v_host_result = 'win' THEN 1 ELSE 0 END,
           losses = losses + CASE WHEN v_host_result = 'loss' THEN 1 ELSE 0 END,
           draws = draws + CASE WHEN v_host_result = 'draw' THEN 1 ELSE 0 END
     WHERE user_id = v_host.user_id;

    IF v_match.mode = 'p2p' THEN
      v_guest_change := private.rating_change(
        v_guest.rating,
        v_previous_host_rating,
        private.result_value(v_guest_result),
        v_goal_margin
      );
      v_guest_after := v_guest.rating + v_guest_change;

      INSERT INTO public.player_match_records
        (match_id, player_id, opponent_username, mode, cpu_level, goals_scored, goals_conceded,
         rating_before, rating_change, rating_after, result, created_at)
      VALUES (
        v_match.id,
        v_guest.user_id,
        v_host.username,
        'p2p',
        NULL,
        v_scores[2],
        v_scores[1],
        v_guest.rating,
        v_guest_change,
        v_guest_after,
        v_guest_result,
        v_finished_at
      );

      UPDATE public.score_profiles
         SET rating = v_guest_after,
             goals_scored = goals_scored + v_scores[2],
             goals_conceded = goals_conceded + v_scores[1],
             wins = wins + CASE WHEN v_guest_result = 'win' THEN 1 ELSE 0 END,
             losses = losses + CASE WHEN v_guest_result = 'loss' THEN 1 ELSE 0 END,
             draws = draws + CASE WHEN v_guest_result = 'draw' THEN 1 ELSE 0 END
       WHERE user_id = v_guest.user_id;

      v_turn := v_turn || jsonb_build_object(
        'finished', true,
        'ratingChanges', jsonb_build_object('1', v_host_change, '2', v_guest_change)
      );
    ELSE
      v_turn := v_turn || jsonb_build_object(
        'finished', true,
        'ratingChanges', jsonb_build_object('1', v_host_change)
      );
    END IF;

    UPDATE public.ranked_matches
       SET status = 'finished',
           scores = v_scores,
           shots_taken = v_shots,
           turn_number = (v_turn->>'number')::integer,
           latest_turn = v_turn,
           finished_at = v_finished_at,
           current_shot = NULL,
           current_dive = NULL
     WHERE id = v_match.id;

    SELECT * INTO v_final FROM public.ranked_matches WHERE id = v_match.id;
    v_caller_change := CASE
      WHEN v_final.host_id = v_uid THEN v_host_change
      ELSE v_guest_change
    END;
    RETURN private.match_snapshot(v_final, v_uid, v_caller_change);
  END IF;

  UPDATE public.ranked_matches
     SET scores = v_scores,
         shots_taken = v_shots,
         turn_number = (v_turn->>'number')::integer,
         latest_turn = v_turn,
         turn_player = (v_progression->>'turnPlayer')::smallint,
         current_round = (v_progression->>'round')::integer,
         sudden_death = (v_progression->>'suddenDeath')::boolean,
         current_shot = NULL,
         current_dive = NULL
   WHERE id = v_match.id;

  SELECT * INTO v_final FROM public.ranked_matches WHERE id = v_match.id;
  RETURN private.match_snapshot(v_final, v_uid, NULL);
END;
$$;

CREATE OR REPLACE FUNCTION public.request_rematch(p_match_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_old public.ranked_matches;
  v_next public.ranked_matches;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Sign in to use ranked play.';
  END IF;
  SELECT * INTO v_old
    FROM public.ranked_matches
   WHERE id = p_match_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Match not found.';
  END IF;
  IF v_old.host_id <> v_uid AND v_old.guest_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'You are not a participant in this match.';
  END IF;
  IF v_old.mode <> 'p2p' OR v_old.status <> 'finished' OR v_old.guest_id IS NULL THEN
    RAISE EXCEPTION 'A rematch is only available after a multiplayer match.';
  END IF;
  IF v_old.rematch_match_id IS NOT NULL THEN
    SELECT * INTO v_next FROM public.ranked_matches WHERE id = v_old.rematch_match_id;
    IF FOUND AND v_next.status <> 'finished' THEN
      RETURN private.match_snapshot(v_next, v_uid, NULL);
    END IF;
    IF FOUND THEN
      RAISE EXCEPTION 'That rematch has already been played.';
    END IF;
  END IF;

  INSERT INTO public.ranked_matches (mode, host_id, guest_id, status, rematch_of)
  VALUES ('p2p', v_old.host_id, v_old.guest_id, 'active', v_old.id)
  RETURNING * INTO v_next;

  UPDATE public.ranked_matches
     SET rematch_match_id = v_next.id
   WHERE id = v_old.id;

  RETURN private.match_snapshot(v_next, v_uid, NULL);
END;
$$;

-- Function privileges -------------------------------------------------------

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC;

REVOKE ALL ON FUNCTION public.get_profile() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_profile(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_leaderboard(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_match_history(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_match(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.join_room(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_match(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_match(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_action(uuid, text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.request_rematch(uuid) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.get_profile() TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_profile(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_leaderboard(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_match_history(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_match(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.join_room(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_match(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_match(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_action(uuid, text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.request_rematch(uuid) TO authenticated;
