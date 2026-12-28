BEGIN;

CREATE TABLE score_profiles (
  user_id text PRIMARY KEY,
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
  ON score_profiles (lower(username));

CREATE TABLE ranked_matches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mode text NOT NULL CHECK (mode IN ('solo', 'p2p')),
  cpu_level text CHECK (cpu_level IN ('easy', 'medium', 'hard')),
  host_id text NOT NULL REFERENCES score_profiles(user_id),
  guest_id text REFERENCES score_profiles(user_id),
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
  created_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  CHECK ((mode = 'solo' AND cpu_level IS NOT NULL AND guest_id IS NULL) OR
         (mode = 'p2p' AND cpu_level IS NULL))
);

CREATE TABLE player_match_records (
  match_id uuid NOT NULL REFERENCES ranked_matches(id),
  player_id text NOT NULL REFERENCES score_profiles(user_id),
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

CREATE TABLE ranked_match_turns (
  match_id uuid NOT NULL REFERENCES ranked_matches(id),
  turn_number integer NOT NULL,
  round integer NOT NULL,
  kicker smallint NOT NULL CHECK (kicker IN (1, 2)),
  shot jsonb NOT NULL,
  dive jsonb NOT NULL,
  outcome text NOT NULL CHECK (outcome IN ('goal', 'saved', 'post', 'miss')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (match_id, turn_number)
);

CREATE INDEX ranked_matches_host_idx ON ranked_matches (host_id, created_at DESC);
CREATE INDEX ranked_matches_guest_idx ON ranked_matches (guest_id, created_at DESC);
CREATE INDEX player_match_records_player_date_idx
  ON player_match_records (player_id, created_at DESC);
CREATE INDEX player_match_records_mode_date_idx
  ON player_match_records (mode, created_at DESC);

COMMIT;
