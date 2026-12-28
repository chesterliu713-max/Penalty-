import test from "node:test";
import assert from "node:assert/strict";
import {
  CPU_RATINGS,
  advanceShootout,
  ratingChange,
  resolveShot,
  validateDive,
  validateShot,
} from "./game-rules.js";

test("CPU difficulty maps to increasing opponent ratings", () => {
  assert.deepEqual(CPU_RATINGS, { easy: 800, medium: 1000, hard: 1200 });
});

test("a larger goal margin scales the signed rating change up to its cap", () => {
  const oneGoalWin = ratingChange(1000, 1000, 1, 1);
  const fourGoalWin = ratingChange(1000, 1000, 1, 4);
  const cappedWin = ratingChange(1000, 1000, 1, 9);
  const heavyLoss = ratingChange(1000, 1000, 0, 9);

  assert.equal(oneGoalWin, 16);
  assert.ok(fourGoalWin > oneGoalWin);
  assert.equal(cappedWin, 22);
  assert.equal(heavyLoss, -22);
});

test("server-side shot resolution returns goal, save, post, and miss outcomes", () => {
  const shot = (aimX, aimY) => ({ aimX, aimY, curl: 0, power: 0.7 });
  assert.equal(resolveShot(shot(0.9, 0.5), { dir: "center", height: "low" }), "goal");
  assert.equal(resolveShot(shot(0.1, 0.26), { dir: "center", height: "low" }), "saved");
  assert.equal(resolveShot(shot(1, 0.5), { dir: "center", height: "low" }), "post");
  assert.equal(resolveShot(shot(1.1, 0.5), { dir: "center", height: "low" }), "miss");
});

test("ranked actions reject values outside game input bounds", () => {
  assert.equal(validateShot({ aimX: 2, aimY: 0.5, curl: 0, power: 0.7 }), null);
  assert.deepEqual(validateDive({ dir: "left", height: "high" }), { dir: "left", height: "high" });
  assert.equal(validateDive({ dir: "north", height: "high" }), null);
});

test("shootout stops after a clinch and enters sudden death after a tied fifth pair", () => {
  assert.equal(advanceShootout([4, 0], [4, 3], 1, false, 4).finished, true);
  assert.deepEqual(
    advanceShootout([3, 3], [5, 5], 2, false, 5),
    { finished: false, turnPlayer: 1, round: 6, suddenDeath: true },
  );
  assert.equal(advanceShootout([4, 3], [6, 5], 2, true, 6).finished, true);
});
