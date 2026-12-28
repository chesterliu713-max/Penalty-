import { createAuthClient } from "@neon/neon-js/auth";

export const authClient = createAuthClient(import.meta.env.VITE_NEON_AUTH_URL);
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
      await authClient.signUp.email({
        name: email.split("@")[0] || "Player",
        email,
        password,
      });
    } else {
      await authClient.signIn.email({ email, password });
    }
    authPassword.value = "";

    const { data } = await authClient.getSession();
    if (data?.user) {
      renderUser(data.user);
      showMessage(isSignUp ? "Account created and signed in." : "Signed in.");
      return;
    }

    if (isSignUp) {
      showMessage("Account created. Check your email to verify it before signing in.");
      return;
    }

    throw new Error("Sign-in completed, but no active session was returned.");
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
    await authClient.signOut();
    renderUser(null);
    showMessage("Signed out.");
  } catch (error) {
    showMessage(error instanceof Error ? error.message : "Unable to sign out.", true);
  } finally {
    authSignOut.disabled = false;
  }
});

try {
  const { data } = await authClient.getSession();
  renderUser(data?.user ?? null);
  authSubmit.disabled = Boolean(data?.user);
  authModeToggle.disabled = Boolean(data?.user);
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
