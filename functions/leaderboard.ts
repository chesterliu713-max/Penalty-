import { attachDatabasePool } from "@neon/functions";
import { createRemoteJWKSet, jwtVerify } from "jose";
import { Pool, type PoolClient } from "pg";
import {
  CPU_RATINGS,
  advanceShootout,
  cpuPickDive,
  cpuPickShot,
  ratingChange,
  resolveShot,
  validateDive,
  validateShot,
} from "./game-rules.js";

const pool = new Pool({ connectionString: process.env.DATABASE_URL, max: 5 });
attachDatabasePool(pool);

const authBaseUrl = process.env.NEON_AUTH_BASE_URL;
const authJwksUrl = process.env.NEON_AUTH_JWKS_URL;
if (!authBaseUrl || !authJwksUrl) {
  throw new Error("Neon Auth environment is required for the leaderboard Function.");
}
const jwks = createRemoteJWKSet(new URL(authJwksUrl));
const issuer = new URL(authBaseUrl).origin;
const allowedOrigins = new Set([
  "https://chesterliu713-max.github.io",
  "http://localhost:5173",
  "http://127.0.0.1:5173",
  "http://localhost:4173",
  "http://127.0.0.1:4173",
]);

type MatchRow = {
  id: string;
  mode: "solo" | "p2p";
  cpu_level: keyof typeof CPU_RATINGS | null;
  host_id: string;
  guest_id: string | null;
  status: "waiting" | "active" | "finished";
  current_round: number;
  turn_player: 1 | 2;
  sudden_death: boolean;
  scores: number[];
  shots_taken: number[];
  current_shot: Record<string, number> | null;
  current_dive: { dir: string; height: string } | null;
  turn_number: number;
  latest_turn: Record<string, unknown> | null;
};

function response(
  request: Request,
  body: unknown,
  status = 200,
): Response {
  const headers = new Headers({
    "Content-Type": "application/json",
    "Cache-Control": "no-store",
  });
  const origin = request.headers.get("origin");
  if (origin && allowedOrigins.has(origin)) {
    headers.set("Access-Control-Allow-Origin", origin);
    headers.set("Vary", "Origin");
  }
  return new Response(JSON.stringify(body), { status, headers });
}

function corsPreflight(request: Request): Response {
  const headers = new Headers({
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Max-Age": "600",
  });
  const origin = request.headers.get("origin");
  if (origin && allowedOrigins.has(origin)) {
    headers.set("Access-Control-Allow-Origin", origin);
    headers.set("Vary", "Origin");
  }
  return new Response(null, { status: 204, headers });
}

async function authenticatedUser(request: Request): Promise<string | null> {
  const authorization = request.headers.get("authorization");
  if (!authorization?.toLowerCase().startsWith("bearer ")) return null;
  try {
    const { payload } = await jwtVerify(authorization.slice(7), jwks, { issuer });
    return typeof payload.sub === "string" ? payload.sub : null;
  } catch {
    return null;
  }
}

async function jsonBody(request: Request): Promise<Record<string, unknown> | null> {
  try {
    const value: unknown = await request.json();
    return value !== null && typeof value === "object" && !Array.isArray(value)
      ? value as Record<string, unknown>
      : null;
  } catch {
    return null;
  }
}

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function matchSnapshot(match: MatchRow, userId: string, ratingChangeValue?: number) {
  return {
    id: match.id,
    mode: match.mode,
    cpuLevel: match.cpu_level,
    status: match.status,
    round: match.current_round,
    turnPlayer: match.turn_player,
    suddenDeath: match.sudden_death,
    scores: match.scores,
    shotsTaken: match.shots_taken,
    turnNumber: match.turn_number,
    latestTurn: match.latest_turn,
    playerNumber: match.host_id === userId ? 1 : 2,
    ratingChange: ratingChangeValue ?? null,
  };
}

function resultFor(goalsFor: number, goalsAgainst: number): "win" | "loss" | "draw" {
  if (goalsFor > goalsAgainst) return "win";
  if (goalsFor < goalsAgainst) return "loss";
  return "draw";
}

function resultValue(result: "win" | "loss" | "draw"): number {
  return result === "win" ? 1 : result === "draw" ? 0.5 : 0;
}

async function hasProfile(userId: string): Promise<boolean> {
  const result = await pool.query("SELECT 1 FROM score_profiles WHERE user_id = $1", [userId]);
  return Boolean(result.rowCount);
}

function matchOutcome(match: MatchRow, shot: Record<string, number>, dive: { dir: string; height: string }) {
  const cpuKeeps = match.mode === "solo" && match.turn_player === 1;
  const keeperMultiplier = match.mode === "solo" ? (cpuKeeps ? 0.82 : 1.32) : 1;
  return resolveShot(shot, dive, keeperMultiplier);
}

async function completeMatch(
  client: PoolClient,
  match: MatchRow,
  scores: number[],
  shotsTaken: number[],
  latestTurn: Record<string, unknown>,
) {
  const hostResult = resultFor(scores[0], scores[1]);
  const playerIds = match.mode === "p2p"
    ? [match.host_id, match.guest_id!].sort()
    : [match.host_id];
  const lockedProfiles = await client.query(
    `SELECT user_id, username, rating FROM score_profiles
     WHERE user_id = ANY($1::text[]) ORDER BY user_id FOR UPDATE`,
    [playerIds],
  );
  const profiles = new Map(
    lockedProfiles.rows.map((row: { user_id: string; username: string; rating: number }) => [row.user_id, row]),
  );
  const host = profiles.get(match.host_id);
  if (!host) throw new Error("The ranked match owner no longer has a profile.");
  const guest = match.mode === "p2p" ? profiles.get(match.guest_id!) : undefined;
  if (match.mode === "p2p" && !guest) throw new Error("The multiplayer opponent profile is missing.");

  const opponentRating = match.mode === "solo"
    ? CPU_RATINGS[match.cpu_level!]
    : Number(guest!.rating);
  if (!Number.isFinite(opponentRating)) throw new Error("The multiplayer opponent profile is missing.");

  const goalMargin = Math.abs(scores[0] - scores[1]);
  const hostChange = ratingChange(host.rating, opponentRating, resultValue(hostResult), goalMargin);
  const hostAfter = host.rating + hostChange;
  const finishedAt = new Date();

  await client.query(
    `INSERT INTO player_match_records
       (match_id, player_id, opponent_username, mode, cpu_level, goals_scored, goals_conceded,
        rating_before, rating_change, rating_after, result, created_at)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)`,
    [
      match.id, host.user_id,
      match.mode === "solo" ? `CPU (${match.cpu_level})` : guest!.username,
      match.mode, match.cpu_level, scores[0], scores[1], host.rating, hostChange, hostAfter,
      hostResult, finishedAt,
    ],
  );
  await client.query(
    `UPDATE score_profiles
     SET rating = $2, goals_scored = goals_scored + $3, goals_conceded = goals_conceded + $4,
         wins = wins + $5, losses = losses + $6, draws = draws + $7
     WHERE user_id = $1`,
    [
      host.user_id, hostAfter, scores[0], scores[1],
      Number(hostResult === "win"), Number(hostResult === "loss"), Number(hostResult === "draw"),
    ],
  );

  let guestChange: number | null = null;
  if (match.mode === "p2p") {
    const guestResult = resultFor(scores[1], scores[0]);
    guestChange = ratingChange(guest!.rating, host.rating, resultValue(guestResult), goalMargin);
    const guestAfter = guest!.rating + guestChange;

    await client.query(
      `INSERT INTO player_match_records
         (match_id, player_id, opponent_username, mode, cpu_level, goals_scored, goals_conceded,
          rating_before, rating_change, rating_after, result, created_at)
       VALUES ($1, $2, $3, 'p2p', NULL, $4, $5, $6, $7, $8, $9, $10)`,
      [
        match.id, guest!.user_id, host.username, scores[1], scores[0], guest!.rating,
        guestChange, guestAfter, guestResult, finishedAt,
      ],
    );
    await client.query(
      `UPDATE score_profiles
       SET rating = $2, goals_scored = goals_scored + $3, goals_conceded = goals_conceded + $4,
           wins = wins + $5, losses = losses + $6, draws = draws + $7
       WHERE user_id = $1`,
      [
        guest!.user_id, guestAfter, scores[1], scores[0],
        Number(guestResult === "win"), Number(guestResult === "loss"), Number(guestResult === "draw"),
      ],
    );
  }

  const completedTurn: Record<string, unknown> = {
    ...latestTurn,
    finished: true,
    ratingChanges: match.mode === "p2p"
      ? { 1: hostChange, 2: guestChange }
      : { 1: hostChange },
  };
  await client.query(
    `UPDATE ranked_matches
     SET status = 'finished', scores = $2, shots_taken = $3, turn_number = $4,
         latest_turn = $5, finished_at = $6, current_shot = NULL, current_dive = NULL
     WHERE id = $1`,
    [match.id, scores, shotsTaken, Number(completedTurn.number), JSON.stringify(completedTurn), finishedAt],
  );
}

async function submitAction(userId: string, matchId: string, body: Record<string, unknown>) {
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    const matchResult = await client.query<MatchRow>(
      "SELECT * FROM ranked_matches WHERE id = $1 FOR UPDATE",
      [matchId],
    );
    if (!matchResult.rowCount) {
      await client.query("ROLLBACK");
      return { status: 404, body: { error: "Match not found." } };
    }

    const match = matchResult.rows[0];
    if (match.status !== "active") {
      await client.query("ROLLBACK");
      return { status: 409, body: { error: "This match is not accepting actions." } };
    }
    const playerNumber = match.host_id === userId ? 1 : match.guest_id === userId ? 2 : 0;
    if (!playerNumber) {
      await client.query("ROLLBACK");
      return { status: 403, body: { error: "You are not a participant in this match." } };
    }
    if (match.mode === "p2p" && !match.guest_id) {
      await client.query("ROLLBACK");
      return { status: 409, body: { error: "Wait for the other player to join." } };
    }

    const isKicker = playerNumber === match.turn_player;
    const actionType = body.type;
    let shot = match.current_shot;
    let dive = match.current_dive;

    if (isKicker && actionType === "shot" && !shot) {
      shot = validateShot(body.action);
      if (!shot) {
        await client.query("ROLLBACK");
        return { status: 400, body: { error: "Invalid shot input." } };
      }
    } else if (!isKicker && actionType === "dive" && !dive) {
      dive = validateDive(body.action);
      if (!dive) {
        await client.query("ROLLBACK");
        return { status: 400, body: { error: "Invalid keeper input." } };
      }
    } else {
      await client.query("ROLLBACK");
      return { status: 409, body: { error: "That action is not available for your turn." } };
    }

    if (match.mode === "solo") {
      if (isKicker) {
        dive = cpuPickDive(shot!, match.cpu_level!);
      } else {
        shot = cpuPickShot(match.cpu_level!);
      }
    }

    if (!shot || !dive) {
      await client.query(
        "UPDATE ranked_matches SET current_shot = $2, current_dive = $3 WHERE id = $1",
        [match.id, shot ? JSON.stringify(shot) : null, dive ? JSON.stringify(dive) : null],
      );
      await client.query("COMMIT");
      const updated = { ...match, current_shot: shot, current_dive: dive };
      return { status: 200, body: matchSnapshot(updated, userId) };
    }

    const outcome = matchOutcome(match, shot, dive);
    const scores = [...match.scores];
    const shotsTaken = [...match.shots_taken];
    const scoringIndex = match.turn_player - 1;
    shotsTaken[scoringIndex]++;
    if (outcome === "goal") scores[scoringIndex]++;

    const completedTurn = {
      number: match.turn_number + 1,
      round: match.current_round,
      kicker: match.turn_player,
      shot,
      dive,
      outcome,
      goal: outcome === "goal",
      finished: false,
    };

    await client.query(
      `INSERT INTO ranked_match_turns (match_id, turn_number, round, kicker, shot, dive, outcome)
       VALUES ($1, $2, $3, $4, $5, $6, $7)`,
      [
        match.id, completedTurn.number, completedTurn.round, completedTurn.kicker,
        JSON.stringify(shot), JSON.stringify(dive), outcome,
      ],
    );

    const progression = advanceShootout(
      scores,
      shotsTaken,
      match.turn_player,
      match.sudden_death,
      match.current_round,
    );

    if (progression.finished) {
      await completeMatch(client, match, scores, shotsTaken, completedTurn);
    } else {
      await client.query(
        `UPDATE ranked_matches
         SET scores = $2, shots_taken = $3, turn_number = $4, latest_turn = $5,
             turn_player = $6, current_round = $7, sudden_death = $8,
             current_shot = NULL, current_dive = NULL
         WHERE id = $1`,
        [
          match.id, scores, shotsTaken, completedTurn.number, JSON.stringify(completedTurn),
          progression.turnPlayer, progression.round, progression.suddenDeath,
        ],
      );
    }
    await client.query("COMMIT");
    const refreshed = await pool.query<MatchRow>(
      "SELECT * FROM ranked_matches WHERE id = $1",
      [match.id],
    );
    const finalMatch = refreshed.rows[0];
    const ratingChanges = finalMatch.latest_turn?.ratingChanges as Record<string, number> | undefined;
    const ratingChangeValue = finalMatch.status === "finished"
      ? Number(ratingChanges?.[String(finalMatch.host_id === userId ? 1 : 2)] ?? 0)
      : undefined;
    return { status: 200, body: matchSnapshot(finalMatch, userId, ratingChangeValue) };
  } catch (error) {
    await client.query("ROLLBACK").catch(() => undefined);
    throw error;
  } finally {
    client.release();
  }
}

async function handle(request: Request, userId: string): Promise<Response> {
  const url = new URL(request.url);
  const parts = url.pathname.split("/").filter(Boolean);

  if (request.method === "GET" && parts.length === 1 && parts[0] === "profile") {
    const profile = await pool.query(
      `SELECT username, rating, goals_scored AS "goalsScored",
              goals_conceded AS "goalsConceded", goals_scored - goals_conceded AS "goalDifference",
              wins, losses, draws
       FROM score_profiles WHERE user_id = $1`,
      [userId],
    );
    return response(request, { profile: profile.rows[0] ?? null });
  }

  if (request.method === "POST" && parts.length === 1 && parts[0] === "profile") {
    const body = await jsonBody(request);
    const username = typeof body?.username === "string" ? body.username.trim() : "";
    if (!/^[A-Za-z0-9_]{3,20}$/.test(username)) {
      return response(request, { error: "Use 3–20 letters, numbers, or underscores." }, 400);
    }
    try {
      const created = await pool.query(
        `INSERT INTO score_profiles (user_id, username)
         VALUES ($1, $2)
         RETURNING username, rating, goals_scored AS "goalsScored",
                   goals_conceded AS "goalsConceded", goals_scored - goals_conceded AS "goalDifference",
                   wins, losses, draws`,
        [userId, username],
      );
      return response(request, { profile: created.rows[0] }, 201);
    } catch (error) {
      if (typeof error === "object" && error !== null && "code" in error && error.code === "23505") {
        return response(request, { error: "That username is already taken." }, 409);
      }
      throw error;
    }
  }

  if (request.method === "GET" && parts.length === 1 && parts[0] === "leaderboard") {
    const mode = url.searchParams.get("mode") ?? "all";
    const period = url.searchParams.get("period") ?? "all";
    if (!["all", "solo", "p2p"].includes(mode) || !["all", "week", "month"].includes(period)) {
      return response(request, { error: "Invalid leaderboard filter." }, 400);
    }
    const filters = ["r.player_id = p.user_id"];
    const values: string[] = [];
    if (mode !== "all") {
      values.push(mode);
      filters.push(`r.mode = $${values.length}`);
    }
    if (period !== "all") {
      filters.push(`r.created_at >= now() - interval '${period === "week" ? "7 days" : "30 days"}'`);
    }
    const ratingExpression = mode === "all" && period === "all"
      ? "p.rating"
      : "COALESCE(SUM(r.rating_change), 0)::int";
    const rows = await pool.query(
      `SELECT p.username, ${ratingExpression} AS rating, COALESCE(SUM(r.goals_scored), 0)::int AS "goalsScored",
              COALESCE(SUM(r.goals_conceded), 0)::int AS "goalsConceded",
              (COALESCE(SUM(r.goals_scored), 0) - COALESCE(SUM(r.goals_conceded), 0))::int AS "goalDifference",
              COUNT(r.match_id)::int AS matches,
              COUNT(*) FILTER (WHERE r.result = 'win')::int AS wins,
              COUNT(*) FILTER (WHERE r.result = 'loss')::int AS losses,
              COUNT(*) FILTER (WHERE r.result = 'draw')::int AS draws
       FROM score_profiles p
       LEFT JOIN player_match_records r ON ${filters.join(" AND ")}
       GROUP BY p.user_id
       ORDER BY p.rating DESC, "goalDifference" DESC, p.username ASC
       LIMIT 100`,
      values,
    );
    return response(request, { players: rows.rows });
  }

  if (request.method === "GET" && parts.length === 1 && parts[0] === "matches") {
    const mode = url.searchParams.get("mode") ?? "all";
    const period = url.searchParams.get("period") ?? "all";
    if (!["all", "solo", "p2p"].includes(mode) || !["all", "week", "month"].includes(period)) {
      return response(request, { error: "Invalid match-history filter." }, 400);
    }
    const filters = ["player_id = $1"];
    const values: Array<string> = [userId];
    if (mode !== "all") {
      values.push(mode);
      filters.push(`mode = $${values.length}`);
    }
    if (period !== "all") {
      filters.push(`created_at >= now() - interval '${period === "week" ? "7 days" : "30 days"}'`);
    }
    const rows = await pool.query(
      `SELECT opponent_username AS "opponentUsername", mode, cpu_level AS "cpuLevel",
              goals_scored AS "goalsScored", goals_conceded AS "goalsConceded",
              goal_difference AS "goalDifference", rating_change AS "ratingChange",
              rating_after AS "ratingAfter", result, created_at AS "createdAt"
       FROM player_match_records
       WHERE ${filters.join(" AND ")}
       ORDER BY created_at DESC
       LIMIT 50`,
      values,
    );
    return response(request, { matches: rows.rows });
  }

  if (request.method === "POST" && parts.length === 1 && parts[0] === "matches") {
    if (!(await hasProfile(userId))) {
      return response(request, { error: "Choose a unique username before playing ranked matches." }, 428);
    }
    const body = await jsonBody(request);
    const mode = body?.mode;
    const cpuLevel = body?.cpuLevel;
    if (
      (mode !== "solo" && mode !== "p2p") ||
      (mode === "solo" && !Object.hasOwn(CPU_RATINGS, cpuLevel as string)) ||
      (mode === "p2p" && cpuLevel !== undefined && cpuLevel !== null)
    ) {
      return response(request, { error: "Invalid match settings." }, 400);
    }
    const created = await pool.query<MatchRow>(
      `INSERT INTO ranked_matches (mode, cpu_level, host_id, status)
       VALUES ($1, $2, $3, $4)
       RETURNING *`,
      [mode, mode === "solo" ? cpuLevel : null, userId, mode === "solo" ? "active" : "waiting"],
    );
    return response(request, matchSnapshot(created.rows[0], userId), 201);
  }

  if (
    request.method === "POST" &&
    parts.length === 3 &&
    parts[0] === "matches" &&
    parts[2] === "join"
  ) {
    if (!isUuid(parts[1])) return response(request, { error: "Invalid match id." }, 400);
    if (!(await hasProfile(userId))) {
      return response(request, { error: "Choose a unique username before playing ranked matches." }, 428);
    }
    const joined = await pool.query<MatchRow>(
      `UPDATE ranked_matches
       SET guest_id = $2, status = 'active'
       WHERE id = $1 AND mode = 'p2p' AND status = 'waiting'
         AND host_id <> $2
       RETURNING *`,
      [parts[1], userId],
    );
    if (!joined.rowCount) return response(request, { error: "This room is unavailable or you cannot join it." }, 409);
    return response(request, matchSnapshot(joined.rows[0], userId), 200);
  }

  if (
    request.method === "POST" &&
    parts[0] === "matches" &&
    parts.length === 3 &&
    parts[2] === "action" &&
    isUuid(parts[1])
  ) {
    const body = await jsonBody(request);
    if (!body) return response(request, { error: "Invalid action payload." }, 400);
    const result = await submitAction(userId, parts[1], body);
    return response(request, result.body, result.status);
  }

  if (parts[0] === "matches" && parts.length === 2 && isUuid(parts[1])) {
    const matchResult = await pool.query<MatchRow>(
      "SELECT * FROM ranked_matches WHERE id = $1 AND (host_id = $2 OR guest_id = $2)",
      [parts[1], userId],
    );
    if (!matchResult.rowCount) return response(request, { error: "Match not found." }, 404);
    const match = matchResult.rows[0];
    if (request.method === "GET") {
      const ownRecord = match.status === "finished"
        ? await pool.query(
          "SELECT rating_change FROM player_match_records WHERE match_id = $1 AND player_id = $2",
          [match.id, userId],
        )
        : null;
      return response(request, matchSnapshot(
        match,
        userId,
        ownRecord?.rows[0]?.rating_change === undefined
          ? undefined
          : Number(ownRecord.rows[0].rating_change),
      ));
    }
  }

  return response(request, { error: "Not found." }, 404);
}

export default async function handler(request: Request): Promise<Response> {
  if (request.method === "OPTIONS") return corsPreflight(request);
  const origin = request.headers.get("origin");
  if (origin && !allowedOrigins.has(origin)) {
    return response(request, { error: "Origin is not allowed." }, 403);
  }
  const userId = await authenticatedUser(request);
  if (!userId) return response(request, { error: "Sign in to use ranked play." }, 401);
  try {
    return await handle(request, userId);
  } catch (error) {
    console.error("Leaderboard request failed", error);
    return response(request, { error: "The leaderboard service could not complete the request." }, 500);
  }
}
