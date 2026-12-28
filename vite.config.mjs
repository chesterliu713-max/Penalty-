import { defineConfig, loadEnv } from "vite";

export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), "");
  const authUrl = env.NEON_AUTH_BASE_URL;
  const branchId = env.NEON_BRANCH_ID;
  const functionHostSuffix = env.NEON_FUNCTION_HOST_SUFFIX;

  if (!authUrl) {
    throw new Error("NEON_AUTH_BASE_URL must be set in .env.local or the build environment.");
  }
  if (!branchId || !functionHostSuffix) {
    throw new Error("NEON_BRANCH_ID and NEON_FUNCTION_HOST_SUFFIX must be set for the leaderboard API.");
  }

  return {
    base: "/Penalty-/",
    define: {
      "import.meta.env.VITE_NEON_AUTH_URL": JSON.stringify(authUrl),
      "import.meta.env.VITE_LEADERBOARD_API_URL": JSON.stringify(
        `https://${branchId}-leaderboard${functionHostSuffix}`,
      ),
    },
  };
});
