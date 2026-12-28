export const CPU_RATINGS = Object.freeze({
  easy: 800,
  medium: 1000,
  hard: 1200,
});

export function resolveShot(shot, dive, keeperMultiplier = 1) {
  const x = shot.aimX;
  const y = shot.aimY + (shot.power > 0.93 ? (shot.power - 0.93) * 4.2 : 0);
  const keeperX = dive.dir === "left" ? -0.66 : dive.dir === "right" ? 0.66 : 0;
  const keeperY = dive.height === "high" ? 0.64 : 0.26;
  const reachX = (dive.dir === "center" ? 0.24 : 0.34) * keeperMultiplier;
  const reachY = 0.3 * keeperMultiplier;
  const saved =
    Math.abs(x - keeperX) <= reachX &&
    Math.abs(y - keeperY) <= reachY &&
    Math.abs(x) <= 1 &&
    y <= 1;
  const hitPost =
    (Math.abs(Math.abs(x) - 1) < 0.07 && y <= 1.03) ||
    (Math.abs(x) <= 1.03 && Math.abs(y - 1) < 0.07);

  if (saved) return "saved";
  if (hitPost) return "post";
  if (Math.abs(x) < 0.98 && y >= 0 && y < 0.98) return "goal";
  return "miss";
}

export function ratingChange(rating, opponentRating, actualResult, goalMargin) {
  const expected = 1 / (1 + 10 ** ((opponentRating - rating) / 400));
  const marginMultiplier = 1 + 0.1 * Math.min(Math.max(goalMargin - 1, 0), 4);
  return Math.round(32 * (actualResult - expected) * marginMultiplier);
}

export function advanceShootout(scores, shotsTaken, turnPlayer, suddenDeath, round) {
  const nextTurnPlayer = turnPlayer === 1 ? 2 : 1;
  const nextRound = round + (turnPlayer === 2 ? 1 : 0);
  let nextSuddenDeath = suddenDeath;
  let finished =
    !suddenDeath &&
    shotsTaken[0] <= 5 &&
    shotsTaken[1] <= 5 &&
    (scores[0] > scores[1] + 5 - shotsTaken[1] ||
      scores[1] > scores[0] + 5 - shotsTaken[0]);

  if (turnPlayer === 2 && shotsTaken[0] >= 5 && shotsTaken[1] >= 5) {
    if (scores[0] !== scores[1]) finished = true;
    else nextSuddenDeath = true;
  }

  return { finished, turnPlayer: nextTurnPlayer, round: nextRound, suddenDeath: nextSuddenDeath };
}

export function validateShot(value) {
  if (!value || typeof value !== "object") return null;
  const { aimX, aimY, curl, power } = value;
  if (
    !Number.isFinite(aimX) || aimX < -1.15 || aimX > 1.15 ||
    !Number.isFinite(aimY) || aimY < 0.08 || aimY > 1.18 ||
    !Number.isFinite(curl) || curl < -1 || curl > 1 ||
    !Number.isFinite(power) || power < 0.28 || power > 1
  ) return null;
  return { aimX, aimY, curl, power };
}

export function validateDive(value) {
  if (!value || typeof value !== "object") return null;
  if (!["left", "center", "right"].includes(value.dir)) return null;
  if (!["low", "high"].includes(value.height)) return null;
  return { dir: value.dir, height: value.height };
}

export function cpuPickDive(shot, difficulty, random = Math.random) {
  const accuracy = difficulty === "easy" ? 0.14 : difficulty === "medium" ? 0.3 : 0.48;
  const willGuessRight = random() < accuracy;
  if (willGuessRight) {
    return {
      dir: shot.aimX < -0.25 ? "left" : shot.aimX > 0.25 ? "right" : "center",
      height: shot.aimY > 0.52 ? "high" : "low",
    };
  }
  const dirs = ["left", "center", "right"];
  return { dir: dirs[Math.floor(random() * dirs.length)], height: random() > 0.5 ? "high" : "low" };
}

export function cpuPickShot(difficulty, random = Math.random) {
  const missChance = difficulty === "easy" ? 0.32 : difficulty === "medium" ? 0.18 : 0.08;
  const edgeMargin = difficulty === "easy" ? 0.65 : difficulty === "medium" ? 0.78 : 0.85;
  let aimX = (random() * 2 - 1) * edgeMargin;
  const aimY = 0.2 + random() * 0.56;
  const curl = (random() * 0.9 - 0.45) * (difficulty === "hard" ? 1 : 0.5);
  const power = 0.54 + random() * 0.2;
  if (random() < missChance) aimX = random() > 0.5 ? 1.18 : -1.18;
  return { aimX, aimY, curl, power };
}
