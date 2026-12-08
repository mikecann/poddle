#!/usr/bin/env node
// Runs on tinker-desk, under lockf ~/.blender-queue.lock. The caller supplies a
// base64 JSON config so SSH never has to interpolate scenario names as shell code.
import { spawn } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync, copyFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { command, readJson, verifyPackages, relocatePackages, copyPackages, scenarioResults, copyNightlyScreenshots, missingDrive } from "./e2e-remote-lib.mjs";

const config = process.argv[2] === "--nightly"
  ? { ...readJson(process.argv[3]), nightly: true, suite: "both", args: [], runId: String(Date.now()) }
  : JSON.parse(Buffer.from(process.argv[2], "base64").toString("utf8"));
const { root, repo } = config;
const git = (...args) => command("git", ["-C", repo, ...args]);
const tools = path.dirname(fileURLToPath(import.meta.url));
const startedAt = new Date().toISOString();
git("fetch", "--prune", "origin");
const sha = config.nightly ? git("rev-parse", "origin/main") : config.sha;
if (!/^[a-f0-9]{40}$/.test(sha)) throw new Error("Expected a full commit SHA");
if (!git("for-each-ref", `--contains=${sha}`, "--format=%(refname)", "refs/remotes/origin")) throw new Error("Requested commit is not on origin");
const gone = missingDrive(root);
if (gone) {
  const error = `The work folder's drive (${gone}) isn't connected, so nothing ran. Reconnect it, or reinstall the nightly with E2E_REMOTE_ROOT on another disk.`;
  console.error(`[e2e remote] ${error}`);
  if (config.nightly) {
    // Not marked handled: it runs again the next night, and the issue stays open until it does.
    const report = { sha, status: "failed", suite: config.suite, startedAt, finishedAt: new Date().toISOString(), scenarios: [], error };
    await publishNightly(report, path.join(os.tmpdir(), `poddle-e2e-report-${config.runId}`), null, path.join(tools, "e2e-nightly-report.yml"));
  }
  process.exit(1);
}
mkdirSync(root, { recursive: true });
const lastNightly = path.join(root, "last-nightly-sha");
if (config.nightly && existsSync(lastNightly) && readFileSync(lastNightly, "utf8").trim() === sha) {
  console.log(`[e2e nightly] origin/main is still ${sha}; skipping`);
  process.exit(0);
}
// cron runs copies of this worker and its lib installed in root/tools, and they went stale when
// the scripts changed on main: from 27 Oct every nightly failed looking for the old feedback-chef
// pin (#22). So the nightly refreshes them from the commit it's about to test, then reruns itself.
if (config.nightly && !process.env.E2E_NIGHTLY_REFRESHED) {
  const self = fileURLToPath(import.meta.url);
  let changed = false;
  for (const name of ["e2e-remote-worker.mjs", "e2e-remote-lib.mjs"]) {
    const file = path.join(path.dirname(self), name);
    const latest = git("show", `${sha}:scripts/${name}`) + "\n";
    if (!existsSync(file) || readFileSync(file, "utf8") !== latest) { writeFileSync(file, latest); changed = true; }
  }
  if (changed) {
    console.log(`[e2e nightly] Updated the installed runner scripts to ${sha}; rerunning with them`);
    const child = spawn(process.execPath, [self, ...process.argv.slice(2)], { stdio: "inherit", env: { ...process.env, E2E_NIGHTLY_REFRESHED: "1" } });
    for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => child.kill(signal));
    child.on("close", (code) => process.exit(code ?? 1));
    await new Promise(() => {});
  }
}
const checkout = path.join(root, "worktree");
const output = path.join(root, "results", sha, config.runId);
mkdirSync(output, { recursive: true });
const env = {
  ...process.env, E2E_SIM_RUNTIME: config.simRuntime ?? "27.0",
  E2E_SIM_DEVICE_TYPE: config.simType ?? "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
  PLAYWRIGHT_SKIP_BROWSER_GC: "1",
  PLAYWRIGHT_BROWSERS_PATH: path.join(root, "browsers"),
  PLAYWRIGHT_JSON_OUTPUT_FILE: path.join(checkout, "e2e/.runtime/web-results.json"),
  E2E_SIM_NAME: config.simName ?? "Poddle E2E", E2E_SOURCE_PACKAGES: path.join(root, "SourcePackages"),
  E2E_DERIVED_DATA: path.join(root, "DerivedData"),
  // tinker-desk's /Applications/Xcode.app (26.6) can't build Poddle, so a newer Xcode is
  // named here. When that one's gone (27.1 was replaced by /Applications/Xcode-27.2.app,
  // which xcode-select points at, in Nov 2026), the Mac's selected Xcode is used instead.
  ...(config.developerDir && existsSync(config.developerDir) && { DEVELOPER_DIR: config.developerDir }),
};
if (config.developerDir && !existsSync(config.developerDir)) {
  console.warn(`[e2e worker] ${config.developerDir} is missing; using the selected Xcode (xcode-select -p)`);
}
let active;
// Keep the lock until children have exited, including Xcode/backend subprocesses.
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => {
  if (active?.pid) process.kill(-active.pid, signal);
  else process.exit(1);
});
function run(cmd, args) {
  console.log(`[e2e remote] ${cmd} ${args.join(" ")}`);
  return new Promise((resolve, reject) => {
    active = spawn(cmd, args, { cwd: checkout, env, stdio: "inherit", detached: true });
    active.on("error", reject);
    active.on("close", (code) => { active = undefined; resolve(code ?? 1); });
  });
}
let error;
let exitCode = 1;
try {
  if (!existsSync(checkout)) git("worktree", "add", "--detach", checkout, sha);
  else {
    if (command("git", ["-C", checkout, "rev-parse", "--path-format=absolute", "--git-common-dir"]) !== git("rev-parse", "--path-format=absolute", "--git-common-dir")) throw new Error("Runner worktree belongs to another repo");
    command("git", ["-C", checkout, "checkout", "--detach", "--force", sha]);
    command("git", ["-C", checkout, "clean", "-ffd"]);
  }
  if (config.nightly && !existsSync(path.join(checkout, "scripts/e2e-remote.mjs"))) {
    console.log("[e2e nightly] Waiting for remote-runner changes to land on origin/main; no suite run yet.");
    process.exit(0);
  }
  rmSync(path.join(checkout, "e2e/.runtime"), { recursive: true, force: true });
  if (await run("npm", ["ci", "--no-audit", "--no-fund"]) !== 0) throw new Error("npm ci failed");
  if (config.suite !== "web") {
    const source = config.source ?? env.E2E_SOURCE_PACKAGES;
    relocatePackages(source);
    verifyPackages(checkout, source);
    if (source !== env.E2E_SOURCE_PACKAGES) {
      copyPackages(source, env.E2E_SOURCE_PACKAGES);
    }
    relocatePackages(env.E2E_SOURCE_PACKAGES);
    const workspace = path.join(checkout, "Poddle.xcodeproj/project.xcworkspace/xcshareddata/swiftpm");
    mkdirSync(workspace, { recursive: true });
    copyFileSync(path.join(checkout, "Packages/PoddleKit/Package.resolved"), path.join(workspace, "Package.resolved"));
    console.log("[e2e remote] Swift package checkouts match the committed pins");
  }
  if (config.suite !== "ios" && await run("npx", ["playwright", "install", "chromium"]) !== 0) throw new Error("Playwright browser installation failed");
  const script = `test:e2e${config.suite === "both" ? "" : `:${config.suite}`}`;
  exitCode = await run("npm", ["run", script, "--", ...config.args]);
} catch (failure) {
  error = failure.message;
  console.error(`[e2e remote] ${error}`);
}
const runtime = path.join(checkout, "e2e/.runtime");
const scenarios = scenarioResults(runtime);
// A zero-scenario run must never report green (e.g. a misspelled filter).
for (const suite of config.suite === "both" ? ["web", "ios"] : [config.suite]) {
  if (!scenarios.some((s) => s.suite === suite && s.status !== "skipped")) {
    exitCode = 1;
    error ??= `No completed ${suite} scenarios; inspect the setup/build logs`;
  }
}
if (scenarios.some((s) => s.status === "failed")) exitCode = 1;
const report = { sha, status: exitCode === 0 ? "passed" : "failed", suite: config.suite, startedAt, finishedAt: new Date().toISOString(), scenarios, ...(error ? { error } : {}) };
// Copy only useful diagnostics. world.json and backend/auth configuration stay private.
for (const name of ["ios-failures", "ios.xcresult", "xcodebuild-build.log", "xcodebuild-test.log", "web-results.json", "playwright-results", "playwright-report"]) {
  const file = path.join(runtime, name);
  if (existsSync(file)) cpSync(file, path.join(output, name), { recursive: true });
}
writeFileSync(path.join(output, "latest.json"), JSON.stringify(report, null, 2) + "\n");
console.log(`[e2e remote] ${report.status}: ${scenarios.filter((s) => s.status === "passed").length} passed, ${scenarios.filter((s) => s.status === "failed").length} failed; ${output}`);

if (config.nightly) {
  const workflow = ".github/workflows/e2e-nightly-report.yml";
  await publishNightly(report, path.join(root, "report-worktree"), runtime, existsSync(path.join(checkout, workflow)) ? path.join(checkout, workflow) : path.join(tools, "e2e-nightly-report.yml"));
  // Mark handled only after the results push succeeds; failed pushes retry next launch.
  writeFileSync(lastNightly, sha + "\n");
}
process.exit(exitCode === 0 ? 0 : 1);

async function publishNightly(report, publish, runtime, workflowSource) {
  rmSync(publish, { recursive: true, force: true });
  mkdirSync(publish, { recursive: true });
  const reportGit = (...args) => command("git", ["-C", publish, ...args]);
  reportGit("init", "--quiet");
  reportGit("remote", "add", "origin", git("remote", "get-url", "origin"));
  const branch = git("ls-remote", "--heads", "origin", "e2e-nightly");
  if (branch) {
    reportGit("fetch", "--depth=1", "origin", "e2e-nightly");
    reportGit("checkout", "-B", "e2e-nightly", "FETCH_HEAD");
    reportGit("rm", "-r", "--ignore-unmatch", ".");
  } else reportGit("checkout", "--orphan", "e2e-nightly");
  const images = runtime ? copyNightlyScreenshots(runtime, publish) : {};
  mkdirSync(path.join(publish, "results"), { recursive: true });
  writeFileSync(path.join(publish, "results/latest.json"), JSON.stringify({ ...report, ...images }, null, 2) + "\n");
  // push workflows are loaded from the pushed branch, so the orphan branch must
  // include its reporter too. Use the installed fallback until this lands on main.
  mkdirSync(path.join(publish, ".github/workflows"), { recursive: true });
  copyFileSync(workflowSource, path.join(publish, ".github/workflows/e2e-nightly-report.yml"));
  reportGit("add", ".");
  reportGit("-c", "user.name=Poddle E2E", "-c", "user.email=e2e@poddle.test", "commit", "-m", `E2E ${report.status}: ${sha}`);
  reportGit("push", "origin", "HEAD:refs/heads/e2e-nightly");
}
