import { defineConfig, loadEnv } from "vite";

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), "NEON_AUTH_BASE_URL");
  const authUrl = env.NEON_AUTH_BASE_URL;

  if (!authUrl) {
    throw new Error("NEON_AUTH_BASE_URL must be set in .env.local or the build environment.");
  }

  return {
    base: "/Penalty-/",
    define: {
      "import.meta.env.VITE_NEON_AUTH_URL": JSON.stringify(authUrl),
    },
  };
});
