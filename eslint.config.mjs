import oracles from "@tanstack/eslint-plugin-oracles";
import mikecannLint from "mikecann-lint";

// e2e/ holds Playwright fixtures, whose use() isn't a React hook.
export default [
  ...(await mikecannLint({ root: import.meta.dirname, notReact: ["e2e/**"] })),
  oracles.configs.recommended,
  oracles.configs.production,
  {
    files: ["convex/**/*.ts", "web/src/**/*.{ts,tsx}"],
    plugins: { oracle: oracles },
    rules: { "oracle/probe-form": "error" },
  },
];
