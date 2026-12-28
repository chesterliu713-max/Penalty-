import { supabase } from "./supabase.js";

const usernameForm = document.getElementById("username-form");
const usernameInput = document.getElementById("username-input");
const usernameSubmit = document.getElementById("username-submit");
const usernameDisplay = document.getElementById("username-display");
const usernameStatus = document.getElementById("username-status");
const leaderboardOverlay = document.getElementById("leaderboard-overlay");
const leaderboardMessage = document.getElementById("leaderboard-message");
const leaderboardRows = document.getElementById("leaderboard-rows");
const leaderboardRatingHeading = document.getElementById("leaderboard-rating-heading");
const matchHistory = document.getElementById("match-history");
const periodFilter = document.getElementById("leaderboard-period");
const modeFilter = document.getElementById("leaderboard-mode");

let profile = null;
let signedIn = false;
let resolveInitialProfile;
export const initialProfileReady = new Promise((resolve) => {
  resolveInitialProfile = resolve;
});

async function rpc(name, args = {}) {
  const { data, error } = await supabase.rpc(name, args);
  if (error) throw new Error(error.message || "The leaderboard request failed.");
  return data;
}

export function createMatch(mode, cpuLevel = null) {
  return rpc("create_match", { p_mode: mode, p_cpu_level: cpuLevel });
}

export function joinRoom(code) {
  return rpc("join_room", { p_code: code });
}

export function getMatch(matchId) {
  return rpc("get_match", { p_match_id: matchId });
}

export function submitMatchAction(matchId, type, action) {
  return rpc("submit_action", { p_match_id: matchId, p_type: type, p_action: action });
}

export function requestRematch(matchId) {
  return rpc("request_rematch", { p_match_id: matchId });
}

export function cancelMatch(matchId) {
  return rpc("cancel_match", { p_match_id: matchId });
}

function showUsernameStatus(message, isError = false) {
  usernameStatus.textContent = message;
  usernameStatus.classList.toggle("hidden", !message);
  usernameStatus.classList.toggle("text-red-300", isError);
  usernameStatus.classList.toggle("text-emerald-300", !isError);
}

function renderProfile(nextProfile) {
  profile = nextProfile;
  usernameForm.classList.toggle("hidden", !signedIn || Boolean(profile));
  usernameForm.classList.toggle("flex", signedIn && !profile);
  usernameDisplay.classList.toggle("hidden", !profile);
  usernameDisplay.textContent = profile
    ? `${profile.username} • Rating ${profile.rating} • GF ${profile.goalsScored} / GA ${profile.goalsConceded} / GD ${profile.goalDifference}`
    : "";
  window.dispatchEvent(new CustomEvent("ranked-profile-change", { detail: { profile } }));
  if (resolveInitialProfile) {
    resolveInitialProfile(nextProfile);
    resolveInitialProfile = null;
  }
}

export async function getProfile() {
  if (!signedIn) return null;
  const result = await rpc("get_profile");
  renderProfile(result.profile);
  return result.profile;
}

async function loadProfileForSession() {
  try {
    const { data } = await supabase.auth.getSession();
    signedIn = Boolean(data.session?.user);
    if (!signedIn) {
      renderProfile(null);
      showUsernameStatus("");
      return;
    }
    showUsernameStatus("");
    await getProfile();
  } catch (error) {
    signedIn = false;
    renderProfile(null);
    showUsernameStatus(error instanceof Error ? error.message : "Unable to load your player profile.", true);
  }
}

function appendCell(row, value, className = "") {
  const cell = document.createElement("td");
  cell.className = `p-2 ${className}`.trim();
  cell.textContent = String(value);
  row.appendChild(cell);
}

function renderPlayers(players) {
  leaderboardRows.replaceChildren();
  if (players.length === 0) {
    leaderboardMessage.textContent = "No players have ranked results yet.";
    return;
  }

  players.forEach((player, index) => {
    const row = document.createElement("tr");
    if (player.username === profile?.username) row.className = "bg-emerald-500/10";
    appendCell(row, `${index + 1}. ${player.username}`, "font-bold");
    appendCell(row, player.rating);
    appendCell(row, `${player.wins}-${player.losses}-${player.draws}`);
    appendCell(row, player.goalsScored);
    appendCell(row, player.goalsConceded);
    appendCell(row, player.goalDifference, player.goalDifference < 0 ? "text-red-300" : "text-emerald-300");
    appendCell(row, player.matches);
    leaderboardRows.appendChild(row);
  });
}

function renderMatches(matches) {
  matchHistory.replaceChildren();
  if (matches.length === 0) {
    const empty = document.createElement("p");
    empty.className = "text-slate-400";
    empty.textContent = "No matches for these filters yet.";
    matchHistory.appendChild(empty);
    return;
  }
  for (const match of matches) {
    const row = document.createElement("p");
    row.className = "rounded-xl border border-white/10 bg-slate-950/40 px-3 py-2";
    const date = new Date(match.createdAt).toLocaleDateString();
    const mode = match.mode === "solo" ? `CPU ${match.cpuLevel}` : "Multiplayer";
    const difference = match.goalDifference > 0 ? `+${match.goalDifference}` : match.goalDifference;
    row.textContent =
      `${date} • ${mode} vs ${match.opponentUsername} • ${match.goalsScored}-${match.goalsConceded} (GD ${difference}) • ${match.result.toUpperCase()} • ${match.ratingChange >= 0 ? "+" : ""}${match.ratingChange} rating`;
    matchHistory.appendChild(row);
  }
}

export async function loadLeaderboard() {
  if (!leaderboardOverlay) return;
  leaderboardRatingHeading.textContent =
    periodFilter.value === "all" && modeFilter.value === "all" ? "Rating" : "Rating Δ";
  leaderboardMessage.textContent = "Loading leaderboard…";
  leaderboardRows.replaceChildren();
  matchHistory.replaceChildren();
  try {
    if (!profile) {
      leaderboardMessage.textContent = signedIn
        ? "Choose a username to appear on the leaderboard."
        : "Sign in and choose a username to view ranked results.";
      return;
    }
    const args = { p_period: periodFilter.value, p_mode: modeFilter.value };
    const [board, history] = await Promise.all([
      rpc("get_leaderboard", args),
      rpc("get_match_history", args),
    ]);
    leaderboardMessage.textContent = `${board.players.length} ranked player${board.players.length === 1 ? "" : "s"}`;
    renderPlayers(board.players);
    renderMatches(history.matches);
  } catch (error) {
    leaderboardMessage.textContent = error instanceof Error ? error.message : "Unable to load leaderboard.";
  }
}

usernameForm.addEventListener("submit", async (event) => {
  event.preventDefault();
  usernameSubmit.disabled = true;
  showUsernameStatus("");
  try {
    const result = await rpc("create_profile", { p_username: usernameInput.value.trim() });
    renderProfile(result.profile);
    showUsernameStatus("Username saved. It cannot be changed.", false);
  } catch (error) {
    showUsernameStatus(error instanceof Error ? error.message : "Unable to save username.", true);
  } finally {
    usernameSubmit.disabled = false;
  }
});

document.getElementById("open-leaderboard-btn").addEventListener("click", () => {
  leaderboardOverlay.classList.remove("hidden");
  void loadLeaderboard();
});
document.getElementById("leaderboard-close-btn").addEventListener("click", () => {
  leaderboardOverlay.classList.add("hidden");
});
periodFilter.addEventListener("change", () => void loadLeaderboard());
modeFilter.addEventListener("change", () => void loadLeaderboard());
window.addEventListener("auth-state-change", (event) => {
  signedIn = Boolean(event.detail.user);
  if (!signedIn) showUsernameStatus("");
  void loadProfileForSession();
});

void loadProfileForSession();
