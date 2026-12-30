#!/usr/bin/env node
// account-install.mjs: put Supersuit into Claude Code from app.supersuit.co with the member's
// Supersuit sign-in. No GitHub account, no repo grant, no git credential.
//
//   node account-install.mjs            sign in if needed, then install Supersuit
//   node account-install.mjs --check    say what would happen, change nothing
//   node account-install.mjs --switch   also move a Mac that gets Supersuit from GitHub today
//   node account-install.mjs --no-sign-in   stop instead of signing in (the unattended move in an update)
//   node account-install.mjs --codex    prints the one line: Supersuit runs in Claude Code
//   node account-install.mjs --codex-chief   on a computer with only Codex: sign in, then put Supersuit in Codex
//   node account-install.mjs headers    the marketplace's headersHelper (Claude Code runs this)
//
// Design: "Installing Freedom without GitHub" (2026-10-14) and superproject install-without-github,
// step s08. Server half: continental-works-web src/lib/plugin-releases.ts.
//
// ONE FILE, NODE'S OWN MODULES ONLY. A fresh Mac downloads this alone, before any plugin exists,
// so it cannot import the plugin's libraries. It copies itself to ~/.supersuit/bin, and that copy
// is the headersHelper Claude Code runs before every catalog refresh and zip download.
//
// Measured 2026-11-01 (Claude Code 2.1.316, an empty HOME, github.com cut off, no Anthropic login):
//   - `claude plugin marketplace add <url>` refuses when settings declare the name with a
//     headersHelper ("its source doesn't match its extraKnownMarketplaces entry"), and no CLI flag
//     carries one. So this never runs `marketplace add`: it DECLARES the marketplace in user
//     settings, and a session start registers it (a `claude -p` that then says "Not logged in"
//     still registered it). Then `claude plugin install supersuit@supersuit` downloaded 7.4.0.
//   - A changed declared source is Claude Code's documented replacement path: "Plugins already
//     installed from it now update from the new source." That is what --switch relies on.
//
// The token code below repeats supersuit-auth.mjs's idToken on purpose (a third copy, the analytics
// sender holds the second): this file must run with nothing else on disk. Change the token shape in
// all three, and run tests/account-install.test.mjs, tests/plugin-headers.test.mjs.
import { accessSync, constants, statSync, readFileSync, writeFileSync, existsSync, mkdirSync, copyFileSync, chmodSync, realpathSync, rmSync, readdirSync, lstatSync, readlinkSync, renameSync } from "node:fs";
import { join, dirname, resolve, sep, posix, win32 } from "node:path";
import { homedir, hostname } from "node:os";
import { spawnSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { fileURLToPath } from "node:url";

/** What `--codex` says now (claude-code-as-the-only-orchestrator design, 2026-12-12). This file runs downloaded alone, so
 *  it keeps its own copy of the line; tests/account-install.test.mjs holds it equal to supersuit-harness-setup.mjs's. */
export const ORCHESTRATOR_LINE = "Supersuit runs in Claude Code. Codex runs as a worker that Pluma calls.";

export const MARKETPLACE_URL = "https://app.supersuit.co/api/plugin/marketplace.json";
export const MIN_CLAUDE = "2.1.238";
export const PORTAL_DEFAULT = "https://app.supersuit.co";
const PORTAL = process.env.FREEDOM_PORTAL || PORTAL_DEFAULT;
const API_KEY = process.env.FREEDOM_FIREBASE_API_KEY || "AIzaSyCjDs2AeeYo4s4Osudq6YDwNbjWCqexU_g";
const PROJECT = process.env.FREEDOM_FIREBASE_PROJECT || "cci-paos-analytics";

const home = () => process.env.FREEDOM_HOME || homedir();
const stateDir = () => join(home(), ".supersuit");
const claudeDir = () => process.env.CLAUDE_CONFIG_DIR || join(home(), ".claude");
// Its own copy of supersuit-json-file.mjs's readJsonOrNull: an import of ours breaks this file everywhere it runs alone
// (supersuit-dev#7284; tests/files-that-run-alone.test.mjs starts it in an empty folder).
const readJson = (f) => { try { return JSON.parse(readFileSync(f, "utf8").replace(/^\uFEFF/, "")); } catch { return null; } };

// ── pure decisions, tested ─────────────────────────────────────────────────────────────────────

export function versionAtLeast(text, min) {
  const m = /(\d+)\.(\d+)\.(\d+)/.exec(String(text || ""));
  if (!m) return false;
  const a = m.slice(1).map(Number), b = min.split(".").map(Number);
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] > b[i];
  return true;
}

/**
 * Claude Code runs this through a shell: sh on a Mac; on Windows cmd.exe or Git Bash. Absolute paths,
 * double-quoted, printable ASCII, at most 500 chars. On Windows the paths are written with forward
 * slashes, which both cmd.exe and Git Bash run, and node reads; a backslash there is a path
 * separator to cmd and an escape to bash, so no one quoting is right for both. % (cmd) and $ and `
 * (bash) expand inside double quotes, so a path holding any of them is refused rather than quoted.
 */
export function helperCommand(node, script, platform = process.platform) {
  if (platform === "win32") {
    [node, script] = [node, script].map((p) => p.replace(/\\/g, "/"));
    if (/["%$`!]/.test(node + script)) throw new Error("a path with a quote, %, $, ! or backtick cannot be quoted safely");
  } else if (/["\\$`]/.test(node + script)) throw new Error("a path with a quote, backslash, $ or backtick cannot be quoted safely");
  const c = `"${node}" "${script}" headers`;
  if (c.length > 500 || !/^[\x20-\x7e]+$/.test(c) || / {4}/.test(c)) throw new Error("the helper command breaks Claude Code's rules");
  return c;
}

/**
 * The command that opens a page in the default browser. On Windows `explorer <url>` opened nothing
 * on the Dell (2026-11-02), and `cmd /c start` splits a URL at its &; rundll32's protocol handler
 * takes the URL whole.
 */
export function openCommand(url, platform = process.platform) {
  if (platform === "win32") return ["rundll32", ["url.dll,FileProtocolHandler", url]];
  return [platform === "darwin" ? "open" : "xdg-open", [url]];
}

/** The user settings with Supersuit's account marketplace declared and its plugin switched on. */
export function withAccountMarketplace(settings, helper) {
  const s = structuredClone(settings || {});
  s.extraKnownMarketplaces = { ...(s.extraKnownMarketplaces || {}),
    supersuit: { source: { source: "url", url: MARKETPLACE_URL, headersHelper: helper }, autoUpdate: true } };
  s.enabledPlugins = { ...(s.enabledPlugins || {}), "supersuit@supersuit": true };
  return s;
}

/** Where Claude Code gets Supersuit from today: null, or { kind, account }. */
export function knownSupersuit(dir = claudeDir()) {
  const k = readJson(join(dir, "plugins", "known_marketplaces.json"));
  const src = k?.supersuit?.source;
  if (!src) return null;
  return { kind: src.source, account: src.source === "url" && src.url === MARKETPLACE_URL };
}

/** The folder Claude Code installed Supersuit into, from its install record, or null. */
export function supersuitInstallPath(dir = claudeDir()) {
  const rows = readJson(join(dir, "plugins", "installed_plugins.json"))?.plugins?.["supersuit@supersuit"];
  const row = Array.isArray(rows) ? (rows.find((r) => r?.scope === "user") || rows[0]) : null;
  return row?.installPath && existsSync(row.installPath) ? row.installPath : null;
}

/**
 * Put ~/.supersuit/bin/supersuit-lib (and the ~/.supersuit/plugin link) in place NOW, not at the next
 * session event (supersuit-dev#1655, reported by Tres Davis). Only the plugin's session-alive hook
 * ever wrote the resolver, and a plugin installed mid-session has no hooks running until
 * /reload-plugins, so every skill step that calls supersuit-lib failed in the very session that
 * installed it. This runs that same hook from the copy just installed, once, with liveness off
 * (FREEDOM_SESSION_ALIVE=off) and CLAUDE_PLUGIN_ROOT emptied, so there is one writer of the resolver
 * and this file still imports nothing. -> true when supersuit-lib is there afterwards.
 */
/**
 * The bash that runs the hook: on Windows Git's bash.exe by its full path, since a bare `bash` from
 * PowerShell is the WSL launcher in System32 or nothing. The rule of bashShell in
 * .agents/lib/supersuit-which.mjs, inlined because this file imports only node's modules. Elsewhere
 * plain `bash` from PATH, as before.
 */
export function hookBash({ platform = process.platform, env = process.env, exists = existsSync } = {}) {
  if (platform !== "win32") return "bash";
  return [env.CLAUDE_CODE_GIT_BASH_PATH,
    env.ProgramFiles && win32.join(env.ProgramFiles, "Git", "bin", "bash.exe"),
    env.LOCALAPPDATA && win32.join(env.LOCALAPPDATA, "Programs", "Git", "bin", "bash.exe"),
  ].filter(Boolean).find((p) => exists(p)) ?? "bash";
}

export function primeResolver(installPath, { home: h = home(), env = process.env } = {}) {
  const hook = installPath ? join(installPath, "hooks", "session-alive.sh") : null;
  if (hook && existsSync(hook)) {
    spawnSync(hookBash({ env }), [hook], { input: "", stdio: ["pipe", "ignore", "ignore"], timeout: 30_000,
      env: { ...env, HOME: h, FREEDOM_HOME: h, CLAUDE_PLUGIN_ROOT: "", FREEDOM_SESSION_ALIVE: "off" } });
  }
  return existsSync(join(h, ".supersuit", "bin", "supersuit-lib"));
}

const TOKEN = /^[A-Za-z0-9._-]+$/;
export const headerJson = (t) => (typeof t === "string" && TOKEN.test(t) ? JSON.stringify({ Authorization: `Bearer ${t}` }) + "\n" : "");

// ── the token, as supersuit-auth.mjs mints it ──────────────────────────────────────────────────

export async function idToken(dir = stateDir()) {
  const auth = readJson(join(dir, "auth.json"));
  if (!auth?.refreshToken || !auth?.apiKey) return null;
  const cacheFile = join(dir, "token-cache.json");
  const c = readJson(cacheFile);
  if (c?.token && c.exp > Date.now() + 60_000 && c.account === auth.account) return c.token;
  const r = await fetch(`https://securetoken.googleapis.com/v1/token?key=${auth.apiKey}`, {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: `grant_type=refresh_token&refresh_token=${encodeURIComponent(auth.refreshToken)}`,
    signal: AbortSignal.timeout(4000),
  });
  if (!r.ok) return null;
  const d = await r.json();
  if (!d.id_token) return null;
  try {
    writeFileSync(cacheFile, JSON.stringify({ token: d.id_token, account: auth.account,
      exp: Date.now() + Number(d.expires_in || 3600) * 1000 }), { mode: 0o600 });
  } catch { /* the cache is an optimisation */ }
  return d.id_token;
}

// ── the install ────────────────────────────────────────────────────────────────────────────────

const say = (s = "") => process.stderr.write(`  ${s}\n`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// The daily update runs from launchd with a short PATH, so it names the binary it found.
const claudeBin = () => process.env.FREEDOM_CLAUDE_BIN || "claude";
// The rule of .agents/lib/supersuit-claude-command.mjs, inlined because this file runs downloaded on its own and imports
// only node's modules: on Windows a node-script stand-in (.mjs/.js/.cjs) runs as this node with the script first.
const claudeCommand = (bin, args = []) => (process.platform === "win32" && /\.(m|c)?js$/i.test(String(bin))
  ? { cmd: process.execPath, args: [bin, ...args] } : { cmd: bin, args: [...args] });

function claude(args, opts = {}) {
  const c = claudeCommand(claudeBin(), args);
  const r = spawnSync(c.cmd, c.args, { encoding: "utf8", timeout: 300_000, ...opts });
  return { code: r.error ? 127 : r.status, out: `${r.stdout || ""}${r.stderr || ""}` };
}

/** Device sign-in, the same flow as login.mjs: a code approved in the browser, the credential minted here. */
async function signIn() {
  const start = await (await fetch(`${PORTAL}/api/device/start`, { method: "POST",
    headers: { "Content-Type": "application/json" }, body: JSON.stringify({ hostname: hostname() }),
    signal: AbortSignal.timeout(10000) })).json();
  say(`Your code: ${start.userCode}`);
  say(`Approve it in the browser page that names that code: ${start.verifyUrlComplete}`);
  const [opener, openArgs] = openCommand(start.verifyUrlComplete);
  spawnSync(opener, openArgs, { stdio: "ignore" });
  const deadline = start.expiresAt ?? Date.now() + 10 * 60_000;
  const every = Math.max(1, Number(start.interval) || 2) * 1000;
  while (Date.now() < deadline) {
    await sleep(every);
    let d;
    try {
      d = await (await fetch(`${PORTAL}/api/device/poll`, { method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ deviceCode: start.deviceCode }), signal: AbortSignal.timeout(10000) })).json();
    } catch { continue; }
    if (d.status === "pending") continue;
    if (d.status !== "approved") throw new Error(`the sign-in was ${d.status}; run this again for a fresh code`);
    const x = await fetch(`https://identitytoolkit.googleapis.com/v1/accounts:signInWithCustomToken?key=${API_KEY}`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: d.customToken, returnSecureToken: true }), signal: AbortSignal.timeout(10000) });
    const t = await x.json().catch(() => ({}));
    if (!x.ok || !t.refreshToken) throw new Error("approved, but the credential exchange failed; run this again");
    mkdirSync(stateDir(), { recursive: true });
    writeFileSync(join(stateDir(), "auth.json"), JSON.stringify({ account: d.account, email: d.email ?? null,
      refreshToken: t.refreshToken, project: PROJECT, apiKey: API_KEY, linkedAt: new Date().toISOString() }, null, 2) + "\n",
      { mode: 0o600 });
    return d.email || d.account;
  }
  throw new Error("the code expired unapproved; run this again for a fresh one");
}

/** A node that survives a Homebrew upgrade (the Cellar path does not). */
function stableNode() {
  for (const p of ["/opt/homebrew/bin/node", "/usr/local/bin/node"]) if (existsSync(p)) return p;
  return process.execPath;
}

/** Start one session so Claude Code registers the declared marketplace. It may say "Not logged in"; that is fine. */
async function registerDeclared() {
  const c = claudeCommand(claudeBin(), ["-p", "reply ok"]);
  const child = spawn(c.cmd, c.args, { stdio: "ignore",
    // FREEDOM_AUTO_UPDATE=off: this session loads the Supersuit hooks, and an update it started would
    // run this move again from inside the move.
    env: { ...process.env, CLAUDE_CODE_SYNC_PLUGIN_INSTALL: "1", FREEDOM_AUTO_UPDATE: "off" } });
  let exitedAt = null;
  child.on("exit", () => { exitedAt = Date.now(); });
  const until = Date.now() + 120_000;
  while (Date.now() < until && !knownSupersuit()?.account) {
    await sleep(2000);
    if (exitedAt && Date.now() - exitedAt > 15_000) break;   // gone, and nothing registered since
  }
  try { child.kill(); } catch { /* already gone */ }
  return knownSupersuit()?.account === true;
}

/**
 * The one lock for an update of Codex and for `supersuit chief` (codexUpdateLock in supersuit-codex.mjs), on the same file and in words of
 * its own. -> a release function, or null when another one has it. One that a program left there when it died is not taken over here: the
 * next update or command does that, with its care for two at the same moment. Throws when the lock cannot be written.
 */
function chiefLock(h) {
  const file = join(h, ".supersuit", "state", "codex-update.lock"), nonce = `${process.pid}-${Math.random().toString(36).slice(2)}`;
  try { writeFileSync(file, JSON.stringify({ pid: process.pid, at: new Date().toISOString(), nonce }), { flag: "wx" }); }
  catch (e) { if (e?.code === "EEXIST") return null; throw e; }
  return () => { if (readJson(file)?.nonce === nonce) rmSync(file, { force: true }); };
}

/**
 * Its own copy of listClaudeCode in supersuit-chiefs.mjs. The person put Supersuit in Claude Code, and the record of chief agent
 * harnesses (~/.supersuit/state/chiefs.json) lists only Codex: Claude Code is a chief beside it, and an earlier `supersuit chief
 * remove claude` is over. The default does not move. No record, or one that this file cannot read, is left as it is.
 * The record is read again under the lock, and one that took Claude Code off meanwhile is left as it is too.
 * -> "listed", "busy" (an update or a command has the lock), or null: nothing to write.
 */
export function listClaudeCode({ home: h = home() } = {}) {
  const file = join(h, ".supersuit", "state", "chiefs.json");
  const codexAlone = () => { const r = readJson(file); return r?.version === 1 && r.chiefs && typeof r.chiefs === "object" && !Array.isArray(r.chiefs) && !r.chiefs["claude-code"] ? r : null; };
  const was = codexAlone();
  if (!was) return null;
  const release = chiefLock(h);
  if (!release) return "busy";
  try {
    const r = codexAlone();
    if (!r || r.left?.["claude-code"] !== was.left?.["claude-code"]) return null;
    const { "claude-code": _ended, ...left } = r.left ?? {};
    const chiefs = { ...r.chiefs, "claude-code": { since: new Date().toISOString(), guardSeen: null, program: null, version: null, finished: true } };
    const tmp = `${file}.${process.pid}.tmp`;
    writeFileSync(tmp, `${JSON.stringify({ version: 1, chiefs, ...(Object.keys(left).length ? { left } : {}) }, null, 2)}\n`);
    renameSync(tmp, file);
    return "listed";
  } finally { release(); }
}

async function install({ check, switchFromGithub, noSignIn }) {
  const v = claude(["--version"]);
  if (v.code !== 0) throw new Error("Claude Code is not installed (`claude --version` did not run)");
  if (!versionAtLeast(v.out, MIN_CLAUDE)) throw new Error(`Claude Code ${v.out.trim()} is too old; update it to ${MIN_CLAUDE} or later (\`claude update\`)`);
  say(`Claude Code ${v.out.trim().split(" ")[0]} found`);

  const known = knownSupersuit();
  if (known && !known.account && !switchFromGithub) {
    say(`This computer already gets Supersuit from ${known.kind === "github" ? "GitHub" : known.kind}; nothing was changed.`);
    say("Run again with --switch to get it from your Supersuit account instead.");
    return 0;
  }
  if (check) { say(known?.account ? "Supersuit already comes from your Supersuit account" : "would sign in, declare the account marketplace and install Supersuit"); return 0; }

  if (!readJson(join(stateDir(), "auth.json"))?.refreshToken) {
    if (noSignIn) throw new Error("not signed in to Supersuit; nothing was changed");
    say(`Signed in as ${await signIn()}`);
  } else say("Already signed in to Supersuit");
  if (!(await idToken())) throw new Error("this computer's Supersuit sign-in did not give a token; sign in again (delete ~/.supersuit/auth.json, then run this again)");

  const bin = join(stateDir(), "bin");
  mkdirSync(bin, { recursive: true });
  const helperFile = join(bin, "supersuit-account.mjs");
  // Checked under another name, then moved over the old one: a helper that does not work must never replace one that does,
  // because every later update of this computer runs it first (supersuit-dev#7284).
  const staged = join(bin, `supersuit-account.${process.pid}.next.mjs`);
  try {
    copyFileSync(realpathSync(fileURLToPath(import.meta.url)), staged);
    chmodSync(staged, 0o755);
    // Run it the way Claude Code will: sh on a Mac, the system shell (cmd.exe) on Windows.
    const command = helperCommand(stableNode(), staged);
    const probe = process.platform === "win32"
      ? spawnSync(command, { shell: true, encoding: "utf8", timeout: 10_000 })
      : spawnSync("sh", ["-c", command], { encoding: "utf8", timeout: 10_000 });
    if (probe.status !== 0 || !headerJson(JSON.parse(probe.stdout || "{}").Authorization?.slice(7))) throw new Error("the sign-in helper did not print a header; nothing was changed in Claude Code");
    renameSync(staged, helperFile);
  } finally { rmSync(staged, { force: true }); }
  const helper = helperCommand(stableNode(), helperFile);

  const settingsFile = join(claudeDir(), "settings.json");
  mkdirSync(claudeDir(), { recursive: true });
  const before = existsSync(settingsFile) ? readJson(settingsFile) : {};
  if (before === null) throw new Error(`${settingsFile} is not valid JSON; fix it, then run this again`);
  // Claude Code's two records of the source, as they stand. A failure below puts both back, byte for
  // byte: a Mac declaring one source and registered to another is worse than a Mac that did not move.
  const knownFile = join(claudeDir(), "plugins", "known_marketplaces.json");
  const undo = [settingsFile, knownFile].map((f) => [f, existsSync(f) ? readFileSync(f) : null]);
  writeFileSync(settingsFile, JSON.stringify(withAccountMarketplace(before, helper), null, 2) + "\n");
  let ver;
  try {
    say(`Supersuit's marketplace declared in ${settingsFile}`);

    if (!knownSupersuit()?.account && !(await registerDeclared())) {
      throw new Error("Claude Code did not register the marketplace; open Claude Code once (it registers it at start), then run this again");
    }
    say("Claude Code registered the marketplace at app.supersuit.co");
    const up = claude(["plugin", "marketplace", "update", "supersuit"]);
    if (up.code !== 0) throw new Error(`refreshing the marketplace failed: ${up.out.trim().split("\n").pop()}`);
    const inst = claude(["plugin", "install", "supersuit@supersuit", "--scope", "user"]);
    if (inst.code !== 0 && !/already/i.test(inst.out)) throw new Error(`installing Supersuit failed: ${inst.out.trim().split("\n").pop()}`);
    const list = claude(["plugin", "list"]).out;
    ver = /supersuit@supersuit[\s\S]*?Version:\s*(\S+)/.exec(list)?.[1];
    if (!ver) throw new Error("Claude Code reported the install, but `claude plugin list` does not show supersuit@supersuit");
  } catch (e) {
    for (const [f, bytes] of undo) { if (bytes === null) rmSync(f, { force: true }); else writeFileSync(f, bytes); }
    throw e;
  }
  say(`Supersuit ${ver} installed from your Supersuit account. Updates come the same way.`);
  let listed = null;
  try { listed = listClaudeCode(); } catch (e) { say(`The record of your chief agent harnesses could not be written (${e.message}). To add Claude Code to it, run: supersuit chief claude`); }
  if (listed === "listed") say("Claude Code is a chief agent harness on this computer now, beside Codex. Your default harness did not move.");
  if (listed === "busy") say("Supersuit is in Claude Code now, but the record of your chief agent harnesses did not change, because an update of Codex or a `supersuit chief` command has its lock. In a few minutes, run: supersuit chief claude");
  if (primeResolver(supersuitInstallPath())) say("Its skills can run in this session: ~/.supersuit/bin/supersuit-lib is in place");
  else say("Run /reload-plugins (or open a new Claude Code session) before using a skill: ~/.supersuit/bin/supersuit-lib is not in place yet");
  return 0;
}

// ── Codex on a Mac with no Claude Code (supersuit-dev#3458) ────────────────────────────────
// Codex has no signed-in web marketplace, but it installs from a local folder. The account server
// already gives a signed-in member each release: a catalog naming a zip and its sha256, and the zip
// as a 302 to a five-minute signed link (continental-works-web src/lib/plugin-releases.ts). So the
// release repository stays private, and the member's sign-in is the only thing that opens this path.
// The folder is the same ~/.supersuit/codex-source a Mac with Claude Code uses (supersuit-codex.mjs).

/** The root plugin's zip in the members' catalog. Refuses anything that is not on the account server. Pure. */
export function pluginArchive(catalog, portal = PORTAL) {
  const p = (catalog?.plugins || []).find((x) => x?.name === "supersuit" && x?.source?.source === "archive");
  if (!p) throw new Error("the catalog from your Supersuit account has no Supersuit release in it");
  const { url, sha256 } = p.source;
  if (!/^\d+\.\d+\.\d+$/.test(String(p.version))) throw new Error("the catalog names no usable version");
  if (!/^[0-9a-f]{64}$/.test(String(sha256))) throw new Error("the catalog gives no usable checksum for the release");
  let same = false;
  try { same = new URL(url).origin === new URL(portal).origin; } catch { /* refused below */ }
  if (!same) throw new Error("the catalog names a release that is not on the account server");
  return { version: p.version, url, sha256 };
}

/**
 * The zip's bytes. The redirect is followed by hand so the sign-in goes to the account server only:
 * the signed link needs no header, and it belongs to another site.
 */
async function downloadZip(url, token, fetchImpl) {
  const first = await fetchImpl(url, { headers: { Authorization: `Bearer ${token}` }, redirect: "manual", signal: AbortSignal.timeout(30_000) });
  let res = first;
  if (first.status >= 300 && first.status < 400) {
    const to = first.headers.get("location") || "";
    if (!to.startsWith("https://")) throw new Error("the account server did not send the release over https");
    res = await fetchImpl(to, { signal: AbortSignal.timeout(300_000) });
  }
  if (!res.ok) throw new Error(`the release download was refused (HTTP ${res.status})`);
  return Buffer.from(await res.arrayBuffer());
}

/** Throws when a link inside `root` points out of it. A checksum proves the zip; this bounds what it can reach. */
function refuseLinksOut(root) {
  const base = realpathSync(root);
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const f = join(d, name), st = lstatSync(f);
      if (st.isDirectory()) walk(f);
      else if (st.isSymbolicLink()) {
        const to = resolve(dirname(f), readlinkSync(f));
        if (to !== base && !to.startsWith(base + sep)) throw new Error("the release holds a link to a place outside its own folder");
      }
    }
  };
  walk(base);
}

/** Put `next` where `dir` is. The old folder is set aside first and comes back when the move fails, so there is always one.
 *  supersuit-codex.mjs has the same function: this file is downloaded alone, so it imports nothing of Supersuit's. */
export function swapFolder(next, dir) {
  const old = `${dir}.old-${process.pid}`;
  rmSync(old, { recursive: true, force: true });
  if (existsSync(dir)) renameSync(dir, old);
  try { renameSync(next, dir); }
  catch (e) { if (existsSync(old)) renameSync(old, dir); throw e; }
  try { rmSync(old, { recursive: true, force: true }); } catch { /* the new one is in place; a leftover old folder undoes nothing */ }
}

/**
 * Put the newest release in ~/.supersuit/codex-source. The folder changes only after the checksum,
 * the manifest version and the marketplace file all pass. `again`: get it also when that release is there already, for a caller that
 * must know what is in the folder. -> { dir, version, changed }: `changed` is false for the same release.
 */
export async function installCodexSource({ home: h = home(), token, portal = PORTAL, fetchImpl = fetch, run = spawnSync, platform = process.platform, again = false } = {}) {
  if (platform === "win32") throw new Error("this install path is for a Mac");
  if (!token) throw new Error("not signed in to Supersuit");
  const r = await fetchImpl(`${portal}/api/plugin/marketplace.json`, { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(30_000) });
  if (!r.ok) throw new Error(`your Supersuit account could not read the release catalog (HTTP ${r.status})`);
  const { version, url, sha256 } = pluginArchive(await r.json(), portal);
  const dir = join(h, ".supersuit", "codex-source");
  let have = null;
  try { have = readFileSync(join(dir, ".source-version"), "utf8").trim(); } catch { /* no copy yet */ }
  const same = have === version && existsSync(join(dir, ".claude-plugin", "marketplace.json"));
  if (same && !again) return { dir, version, changed: false };

  const zip = await downloadZip(url, token, fetchImpl);
  if (createHash("sha256").update(zip).digest("hex") !== sha256) throw new Error("the download does not match the release's checksum, so nothing was changed");
  mkdirSync(dirname(dir), { recursive: true });
  const tmp = `${dir}.new-${process.pid}`, zipFile = `${dir}.zip-${process.pid}`;
  try {
    rmSync(tmp, { recursive: true, force: true });
    mkdirSync(tmp);
    writeFileSync(zipFile, zip, { mode: 0o600 });
    const x = run("unzip", ["-q", zipFile, "-d", tmp], { stdio: "ignore", timeout: 300_000 });
    if (x.error || x.status !== 0) throw new Error("the release could not be unpacked");
    refuseLinksOut(tmp);
    if (!existsSync(join(tmp, ".claude-plugin", "marketplace.json"))) throw new Error("the release has no marketplace file for Codex to read");
    const inZip = readJson(join(tmp, ".claude-plugin", "plugin.json"))?.version;
    if (inZip !== version) throw new Error(`the release says it is ${inZip}, and the catalog says ${version}`);
    writeFileSync(join(tmp, ".source-version"), `${version}\n`);
    swapFolder(tmp, dir);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
    rmSync(zipFile, { force: true });
  }
  return { dir, version, changed: !same };
}

/** What a member with Codex as the only program does without. From scripts/harness-eval (its claude-only outcome) and
 *  supersuit-chief.mjs (the recurrents Codex cannot limit). The installer prints it last, as it promised at the start. */
export const ONLY_IN_CLAUDE = Object.freeze([
  "Timed work that may use only some tools",
  "The Claude app's own list of supersessions",
  "Claude in Chrome",
]);

/**
 * How the downloaded release makes Codex the default, from the text of its supersuit-chief.mjs: its arguments, or null when
 * it cannot on a new computer. This file is published on its own, so the release can be older than it: the first one
 * this setup worked with (2026-12-25) has no `--default`, and plain `codex` moves the default there. One from before that
 * needs a workspace, which is not here yet.
 */
const chiefArgs = (text) => (text.includes("--default") ? ["codex", "--default"] : text.includes("NO_WORKSPACE") ? ["codex"] : null);

const isProgram = (platform) => (f) => {
  try { if (!statSync(f).isFile()) return false; if (platform !== "win32") accessSync(f, constants.X_OK); return true; }
  catch { return platform === "win32" && /[\\/]WindowsApps[\\/][^\\/]+$/i.test(f) && Boolean(lstatSync(f, { throwIfNoEntry: false })); }
};
/**
 * Its own copy of codexCommand in supersuit-codex.mjs, for `--codex-chief`: the Codex to start, as [command, ...arguments]. A plain
 * "codex" does not start on Windows after `npm install -g @openai/codex`, which puts codex.cmd on the PATH: node starts no batch
 * file. The release that this file downloads starts Codex by the same rule. tests/codex-cmd-shim-windows.test.mjs holds them equal.
 */
export function codexProgram({ env = process.env, home: h = home(), platform = process.platform, node = process.execPath, isFile = isProgram(platform) } = {}) {
  const named = String(env.SUPERSUIT_CODEX_BIN ?? env.FREEDOM_CODEX_BIN ?? "").trim(), own = String(env.CODEX_MANAGED_PACKAGE_ROOT ?? "").trim(), win = platform === "win32", P = win ? win32 : posix;
  if (named) return [named];
  if (own && isFile(P.join(own, "bin", "codex.js"))) return [node, P.join(own, "bin", "codex.js")];
  const exts = win ? [...String(env.PATHEXT || ".COM;.EXE;.BAT;.CMD").split(";").filter(Boolean).map((e) => e.toLowerCase()), ""] : [""];
  const inDirs = (dirs) => dirs.filter(Boolean).flatMap((d) => exts.map((e) => P.join(d, `codex${e}`))).find(isFile);
  const onPath = inDirs(String(env[Object.keys(env).find((k) => (win ? k.toUpperCase() : k) === "PATH")] ?? "").split(win ? ";" : ":").map((d) => d.trim().replace(/^"(.*)"$/, "$1")));
  const found = onPath ?? inDirs(win ? [env.LOCALAPPDATA && P.join(env.LOCALAPPDATA, "Microsoft", "WinGet", "Links"), env.ProgramFiles && P.join(env.ProgramFiles, "WinGet", "Links")]
    : ["/opt/homebrew/bin", "/usr/local/bin", P.join(h, ".local", "bin")]);
  if (found && win && /\.(cmd|bat)$/i.test(found)) {
    const js = P.join(P.dirname(found), "node_modules", "@openai", "codex", "bin", "codex.js");
    if (isFile(js)) return [node, js];
  }
  if (found) return [onPath ? "codex" : found];
  // The Codex inside the ChatGPT app is the last one. With none, the plain name, which then does not start.
  const app = "ChatGPT.app/Contents/Resources/codex-cli/bin/codex";
  return [(platform === "darwin" && [P.join("/Applications", app), P.join(h, "Applications", app)].find(isFile)) || "codex"];
}

/** Its own copy of claudeProgram in supersuit-chief-program.mjs, as a yes or no: is the program of Claude Code found here? */
function claudeFound({ home: h, claudeAt, env }) {
  if (env.FREEDOM_CLAUDE_BIN) return existsSync(env.FREEDOM_CLAUDE_BIN);
  const bin = join(h, ".local", "bin"), nvm = join(h, ".nvm", "versions", "node"), versions = existsSync(nvm) ? readdirSync(nvm).map((v) => join(nvm, v, "bin")) : [];
  return [bin, "/opt/homebrew/bin", "/usr/local/bin", join(claudeAt, "local"), ...versions, ...String(env.PATH ?? env.Path ?? "").split(process.platform === "win32" ? ";" : ":")]
    .filter(Boolean).some((d) => ["claude", "claude.exe", "claude.cmd"].some((f) => existsSync(join(d, f)))) || existsSync(join(h, ".supersuit", "bin", "claude-current"));
}

/**
 * Supersuit on a new computer whose owner has only Codex (supersuit-dev#7993): sign in, download the release into the
 * folder Codex installs from, then the ONE command (supersuit-chief.mjs), which puts Supersuit in Codex, sees a guard work
 * there, and only then makes Codex the default harness. The release's own files do the work, so this file adds no second
 * way. The chiefHarness flag goes on for this computer alone. A computer whose Claude Code has Supersuit is refused, but not
 * when the person took Claude Code off (`supersuit chief remove claude`; "left" in ~/.supersuit/state/chiefs.json).
 */
export async function installCodexChief({ home: h = home(), noSignIn = false, run = spawnSync, login = signIn, token = idToken, download = installCodexSource, tell = say, claude: claudeAt = claudeDir(), env = process.env, codex = codexProgram({ env, home: h }) } = {}) {
  const record = readJson(join(h, ".supersuit", "state", "chiefs.json"));
  const inClaude = !record?.left?.["claude-code"] && readJson(join(claudeAt, "plugins", "installed_plugins.json"))?.plugins?.["supersuit@supersuit"]?.length;
  const settings = () => readJson(join(h, ".supersuit", "config.json"));
  // Both chiefs, and no program of Claude Code. It can also be off the PATH, so the person says which it is.
  if (inClaude && record?.chiefs?.codex && !claudeFound({ home: h, claudeAt, env })) {
    throw new Error(`Claude Code on this computer already has Supersuit, so nothing was changed. Supersuit cannot find the program of Claude Code, \`claude\`, on this computer. If you do not use Claude Code any more, run: ${String(settings()?.harness ?? "").trim() === "codex" && record.chiefs.codex.guardSeen && record.chiefs.codex.finished !== false ? "" : "supersuit chief codex --default. Then run: "}supersuit chief remove claude`);
  }
  if (inClaude) throw new Error(`Claude Code on this computer already has Supersuit, so nothing was changed. ${settings()?.chiefHarness === true ? "To make Codex the default harness, run: supersuit chief codex --default" : "To see your chief agent harnesses, run: supersuit chief"}`);
  const [program, ...first] = codex, ask = (...args) => run(program, [...first, ...args], { encoding: "utf8", timeout: 20_000 });
  const v = ask("--version");
  if (v.error || v.status !== 0) throw new Error("Codex is not installed (`codex --version` did not run)");
  if (ask("login", "status").status !== 0) throw new Error("Codex is not signed in; run `codex login`, then run this again");
  if (!readJson(join(h, ".supersuit", "auth.json"))?.refreshToken) {
    if (noSignIn) throw new Error("not signed in to Supersuit; nothing was changed");
    tell(`Signed in as ${await login()}`);
  } else tell("Already signed in to Supersuit");
  const got = await download({ home: h, token: await token() });
  tell(`Supersuit ${got.version} downloaded from your Supersuit account`);
  const lib = (file, ...args) => run(process.execPath, [join(got.dir, ".agents", "lib", file), ...args], { encoding: "utf8", timeout: 600_000 });
  // The answer is on the first stream. The other one can hold a line about the test session.
  const last = (r) => ((r.stdout || "").trim() || (r.stderr || "").trim()).split("\n").pop();
  const again = "To go on, run this setup again.";
  let args = null;
  try { args = chiefArgs(readFileSync(join(got.dir, ".agents", "lib", "supersuit-chief.mjs"), "utf8")); } catch { /* a release from before the command */ }
  if (!args) throw new Error(`This release of Supersuit (${got.version}) cannot run in Codex on a new computer. Nothing was changed in Codex. When a newer release is out, run this setup again.`);
  const on = lib("supersuit-feature-flags.mjs", "on", "chiefHarness");
  if (on.status !== 0) throw new Error(`Codex could not be switched on for this computer: ${last(on)}`);
  tell("Putting Supersuit in Codex. This plays one short test there.");
  const moved = lib("supersuit-chief.mjs", ...args);
  // The message can name the `supersuit` command, which a new computer may not have yet.
  if (moved.status !== 0) throw new Error(`${last(moved).replace(/\.?$/, ".")} ${again}`);
  if (String(settings()?.harness ?? "").trim() !== "codex") throw new Error(`Supersuit is in Codex, but Codex is not the default harness yet. ${again}`);
  tell(last(moved));
  tell("These parts work only in Claude Code for now:");
  for (const part of ONLY_IN_CLAUDE) tell(`  - ${part}`);
  return 0;
}

// Inline, not supersuit-is-main.mjs: a fresh Mac downloads this file alone (see the header), so it
// cannot import the helper. Same rule restated, the eval check included (#1033): under `node -e`
// argv[1] is the first extra argument, which can be this file's own path, and nothing is main.
const isMain = (() => {
  if (process.execArgv.some((a) => /^(?:-e|-p|-pe|--eval|--print)(?:=|$)/.test(a))) return false;
  try { return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url)); } catch { return false; }
})();
if (isMain) {
  const args = process.argv.slice(2);
  // --help prints the header's usage and writes nothing (#2208). Inline, not supersuit-cli-help.mjs,
  // for the same reason as isMain above: importing it broke the download-alone install on 2026-11-09.
  if (args.includes("--help") || args.includes("-h")) {
    const head = readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1);
    process.stdout.write(head.slice(0, head.findIndex((l) => !l.startsWith("//") || l.startsWith("// Design:"))).map((l) => l.replace(/^\/\/ ?/, "")).join("\n") + "\n");
  } else if (args[0] === "headers") {
    // stdout is Claude Code's: the JSON object and not one byte more.
    let line = "";
    try { line = headerJson(await idToken()); } catch { line = ""; }
    process.stdout.write(line);
    process.exitCode = line ? 0 : 1;
  } else {
    try {
      if (args.includes("--codex-chief")) {
        process.exitCode = await installCodexChief({ noSignIn: args.includes("--no-sign-in") });
      } else if (args.includes("--codex")) {
        say(`${ORCHESTRATOR_LINE} Install Claude Code, then run: node account-install.mjs`);
        process.exitCode = 1;
      } else {
        process.exitCode = await install({ check: args.includes("--check"), switchFromGithub: args.includes("--switch"), noSignIn: args.includes("--no-sign-in") });
      }
    } catch (e) {
      say(`Stopped: ${e.message}`);
      process.exitCode = 1;
    }
  }
}
