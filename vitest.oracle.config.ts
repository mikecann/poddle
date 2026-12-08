import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    environment: "node",
    include: ["tests/**/*oracle*.test.ts"],
    server: { deps: { inline: ["convex-test", "@convex-dev/feedback"] } },
  },
});
