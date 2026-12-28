import { supabase } from "./supabase.js";

const authForm = document.getElementById("auth-form");
const authEmail = document.getElementById("auth-email");
const authPassword = document.getElementById("auth-password");
const authSubmit = document.getElementById("auth-submit");
const authModeToggle = document.getElementById("auth-mode-toggle");
const authAccountStatus = document.getElementById("auth-account-status");
const authSignedIn = document.getElementById("auth-signed-in");
const authUserEmail = document.getElementById("auth-user-email");
const authSignOut = document.getElementById("auth-sign-out");
const authMessage = document.getElementById("auth-message");
const rankedActions = document.getElementById("ranked-actions");

let isSignUp = true;
let currentUser = null;

function showMessage(message, isError = false) {
  authMessage.textContent = message;
  authMessage.classList.toggle("hidden", !message);
  authMessage.classList.toggle("text-red-300", isError);
  authMessage.classList.toggle("text-emerald-300", !isError);
}

function renderUser(user) {
  currentUser = user;
  const isSignedIn = Boolean(user);
  authForm.classList.toggle("hidden", isSignedIn);
  authModeToggle.classList.toggle("hidden", isSignedIn);
  authSignedIn.classList.toggle("hidden", !isSignedIn);
  authSignedIn.classList.toggle("flex", isSignedIn);
  rankedActions.classList.toggle("hidden", !isSignedIn);
  rankedActions.classList.toggle("flex", isSignedIn);
  authAccountStatus.textContent = isSignedIn
    ? "You are signed in."
    : "Create an account to get started.";
  authUserEmail.textContent = user?.email ?? "";
  window.dispatchEvent(new CustomEvent("auth-state-change", { detail: { user } }));
}

function renderMode() {
  authSubmit.textContent = isSignUp ? "Create account" : "Sign in";
  authPassword.autocomplete = isSignUp ? "new-password" : "current-password";
  authModeToggle.textContent = isSignUp ? "Sign in" : "Create account";
}

authModeToggle.addEventListener("click", () => {
  isSignUp = !isSignUp;
  showMessage("");
  renderMode();
});

authForm.addEventListener("submit", async (event) => {
  event.preventDefault();
  authSubmit.disabled = true;
  authModeToggle.disabled = true;
  showMessage("");

  const email = authEmail.value.trim();
  const password = authPassword.value;

  try {
    if (isSignUp) {
      const { data, error } = await supabase.auth.signUp({
        email,
        password,
        options: { data: { name: email.split("@")[0] || "Player" } },
      });
      if (error) throw error;
      authPassword.value = "";

      if (!data.session) {
        showMessage("Account created. Check your email to verify it before signing in.");
        return;
      }

      renderUser(data.user);
      showMessage("Account created and signed in.");
      return;
    }

    const { data, error } = await supabase.auth.signInWithPassword({ email, password });
    if (error) throw error;
    authPassword.value = "";
    renderUser(data.user);
    showMessage("Signed in.");
  } catch (error) {
    showMessage(error instanceof Error ? error.message : "Unable to complete sign-in.", true);
  } finally {
    authSubmit.disabled = Boolean(currentUser);
    authModeToggle.disabled = Boolean(currentUser);
    renderMode();
  }
});

authSignOut.addEventListener("click", async () => {
  authSignOut.disabled = true;
  showMessage("");

  try {
    const { error } = await supabase.auth.signOut();
    if (error) throw error;
    renderUser(null);
    showMessage("Signed out.");
  } catch (error) {
    showMessage(error instanceof Error ? error.message : "Unable to sign out.", true);
  } finally {
    authSignOut.disabled = false;
  }
});

try {
  const { data, error } = await supabase.auth.getSession();
  if (error) throw error;
  const user = data.session?.user ?? null;
  renderUser(user);
  authSubmit.disabled = Boolean(user);
  authModeToggle.disabled = Boolean(user);
} catch (error) {
  renderUser(null);
  authSubmit.disabled = false;
  authModeToggle.disabled = false;
  showMessage(
    error instanceof Error ? error.message : "Unable to check your sign-in status.",
    true,
  );
} finally {
  renderMode();
}
