#!/usr/bin/env bash
# bootstrap.sh — gets the agent alive, then gets out of the way.
#
# This script does FOUR things: Homebrew, Node + Git + jq, Claude Code, and the
# handoff. Everything else about setting up Freedom — the Claude app, the capture
# stack, the GitHub login, your workspace, the plugin, hourly sync, the
# launcher — is done afterwards by the agent, following the install skill it
# fetches at the end.
#
# Why the split is here and not further along:
#
#   Every step that runs BEFORE the agent exists is a step with no recovery.
#   A script has to predict its failures; an agent can read one it has never
#   seen, on a machine nobody tested, and ask you a question instead of dying.
#   The old version of this file ran thirteen steps before handing off, and
#   its own escape hatch was "paste the last twenty lines into your AI chat"
#   — which is the agent doing recovery anyway, just by hand, after the
#   failure, for someone who does not know what they are looking at.
#
#   So the boundary is drawn at the earliest point where an agent can exist.
#   You cannot agent your way to having an agent: something has to install
#   Node and the harness. That part is irreducible, and it is all that is
#   left here.
#
# Idempotent: every step checks before it acts. Running it twice is harmless;
# running it on a half-set-up machine finishes the job.
#
# It orchestrates only official installers (Homebrew's install script and
# Homebrew-reviewed casks). It fetches no binaries itself.
#
# Usage:
#   curl -fsSLo ~/supersuit-install.sh https://supersuit.co/install.sh
#   bash ~/supersuit-install.sh        # the normal path, as the wiki install page hands it out
#   bash bootstrap.sh                  # the same, from a checkout of this repo
#   bash bootstrap.sh --dry-run        # print what would happen, change nothing
#   bash bootstrap.sh --no-launch      # stop before the handoff
#   bash bootstrap.sh --print-handoff  # show the handoff command and exit
#   bash bootstrap.sh --harness codex --dry-run  # the plan for a computer with only Codex, which is not available yet
#   bash bootstrap.sh --try-codex      # ask which AI program Pluma runs in, on a test computer
#
# Executable form of:
#   https://supersuit.wiki/freedom/supersuit-up-workshop/install-your-tools

set -uo pipefail

# The install skill the agent follows once it is alive. Hosted rather than
# shipped, for the same reason the upgrade ledger is hosted: an operator who
# ran an old bootstrap still gets the CURRENT install steps, and the skill can
# be fixed without cutting a template release. It is public and needs no auth,
# which is what keeps the private-repo GitHub login on the agent's side of the
# boundary instead of dragging it back into this script.
#
# SUPERSUIT_INSTALL_SKILL_URL first (supersuit-dev#3353). The old FREEDOM_ name stays an alias for good:
# a member's saved command or setup page must not break. bootstrap.ps1 reads the two the same way.
# The default is the host that serves the file; getfreedom.wiki only redirects there (checked 2026-11-26).
# The path keeps the old skill name until the wiki serves install-supersuit (it answered 404 that day).
INSTALL_SKILL_URL="${SUPERSUIT_INSTALL_SKILL_URL:-${FREEDOM_INSTALL_SKILL_URL:-https://wiki.supersuit.co/skills/install-freedom/SKILL.md}}"
INSTALL_SKILL_FILE="$HOME/.supersuit-install.md"

LOG_FILE="$HOME/.freedom-setup.log"

DRY_RUN=0
NO_LAUNCH=0
PRINT_HANDOFF=0
HARNESS=claude
HARNESS_GIVEN=0
# THE ONE LINE THAT OPENS CODEX TO EVERYBODY (supersuit-dev#7993; Gary Sheng, 2026-12-24). 0 until one real computer with
# only Codex has passed. Then 1: a new Mac is asked, and --harness codex installs. --try-codex opens it for one run.
CODEX_OPEN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --no-launch) NO_LAUNCH=1 ;;
    --print-handoff) PRINT_HANDOFF=1 ;;
    --harness) shift; HARNESS="${1:-}"; HARNESS_GIVEN=1 ;;
    --try-codex) CODEX_OPEN=1 ;;
    -h|--help)
      grep '^#' "$0" | grep -v '^#!' | sed 's/^# \{0,1\}//' | head -38
      exit 0
      ;;
    *) echo "Unknown option: $1 (try --help)"; exit 1 ;;
  esac
  shift
done

# A COMPUTER WITH ONLY CODEX (supersuit-dev#7993). While Codex is not open, this says so here, before anything is
# installed or anyone signs in, and not after both. --dry-run shows the Codex plan at any time.
case "$HARNESS" in
  claude) ;;
  codex)
    if [[ "$DRY_RUN" -eq 0 && "$CODEX_OPEN" -eq 0 ]]; then
      echo "Supersuit cannot set up a computer that has only Codex yet. It needs Claude Code and a Claude account."
      echo "Nothing was installed. With a Claude account, run this again without --harness codex."
      exit 1
    fi ;;
  *) echo "Unknown harness: ${HARNESS:-none given} (claude or codex)"; exit 1 ;;
esac

# ---------- Logging and failure handling ----------

CURRENT_STEP="starting"
STEP_START=0

log_line() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$LOG_FILE"
}

# ---------- Saying what is happening, on three surfaces ----------
#
# WHY THIS IS HERE AT ALL. The handoff below turns every approval prompt off, for the reason
# argued over handoff_cmd: a newcomer cannot tell a dangerous write from an ordinary one, so
# a wall of dialogs only teaches them to click through. That reasoning holds, and it leaves a
# debt. The prompts were the only thing telling them what was happening, and taking them away
# without replacing them leaves someone watching a black terminal install software onto their
# own machine. If you take the prompts away, you owe them a receipt.
#
# Two surfaces, and each covers a case the other cannot:
#   the terminal   carries the explanation, and always works
#   the receipt    ~/Freedom-install-receipt.txt, what changed and how to undo it, kept
# There is no notification banner: its first use raised a macOS permission box, and setup asks
# nothing it does not need (activation audit, task 16b, 2026-12-22).
#
# NOT THE SAME FILE AS $LOG_FILE, and both stay. ~/.freedom-setup.log is a timestamped
# machine log for diagnosing a failed run. The receipt is a plain-text document for the
# person, in their home folder rather than hidden, written for someone who has never opened
# a terminal. Two readers, two artifacts.
#
# The install skill this hands off to writes its own copy of these functions, deliberately.
# Sharing one file across two repos on two release cadences drifts the moment either moves,
# and the skill itself warns about exactly that. The only shared contract is the receipt
# format, which is a plain text file two programs append to, documented by its own header.
#
# NOTHING HERE MAY EVER FAIL THE INSTALL. Every side effect is best-effort.

RECEIPT="$HOME/Freedom-install-receipt.txt"

receipt_init() {
  [[ "$DRY_RUN" -eq 1 || -f "$RECEIPT" ]] && return 0
  {
    echo "SUPERSUIT INSTALL RECEIPT"
    echo "Everything this setup changed on your Mac, in the order it happened."
    echo "Started $(date '+%Y-%m-%d %H:%M')."
    echo ""
    echo "Each entry is written as that step begins, so if setup stops partway"
    echo "through, this still shows you everything it had done by then."
    echo ""
    echo "You can delete this file. Keeping it means you always have a record of"
    echo "what was put on this machine and how to undo any of it."
    echo ""
  } >> "$RECEIPT" 2>/dev/null || true
}

# receipt_add <title> <where> <undo>
receipt_add() {
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  receipt_init
  {
    echo "[$(date '+%H:%M')] $1"
    [[ -n "${2:-}" ]] && echo "        Where: $2"
    [[ -n "${3:-}" ]] && echo "        Undo:  $3"
    echo ""
  } >> "$RECEIPT" 2>/dev/null || true
}

# step_begin <title> [doing] [changes] [not-touched] [undo]
#
# The four-line block is the whole safety measure. `Not touched:` is the line that converts a
# list of operations into a boundary, and it is the one that will get dropped first if this is
# ever a documented format rather than a function.
step_begin() {
  CURRENT_STEP="$1"
  STEP_START=$(date +%s)
  echo ""
  echo "==> $1"
  if [[ -n "${2:-}" || -n "${3:-}" || -n "${4:-}" ]]; then
    echo ""
    [[ -n "${2:-}" ]] && echo "    Doing:        $2"
    [[ -n "${3:-}" ]] && echo "    Changes:      $3"
    [[ -n "${4:-}" ]] && echo "    Not touched:  $4"
    echo ""
  fi
  log_line "BEGIN $1"
  receipt_add "$1" "${3:-}" "${5:-}"
}

# NO step_look HERE, deliberately. All four steps below change something, so a read-only
# variant would be dead code in a script whose whole job is four writes. The install skill
# this hands off to DOES have one (`say_look`) and uses it five times, because most of its
# steps only look. Saying "nothing changes" out loud is not filler there: someone who only
# ever hears that phrase when it is true will believe "installing" when that is.

step_done() {
  local elapsed=$(($(date +%s) - STEP_START))
  [[ -n "${1:-}" ]] && echo "    Done:         $1"
  log_line "OK    $CURRENT_STEP (${elapsed}s)"
}

on_fail() {
  log_line "FAIL  $CURRENT_STEP"
  echo ""
  echo "=================================================="
  echo "  Setup hit a problem during: $CURRENT_STEP"
  echo ""
  # The receipt is written per step as each begins, so it is an accurate account of what
  # exists even now. This is the case it was built for: the moment they most need to know
  # what is on their machine is the moment the thing telling them has just failed.
  if [[ -f "$RECEIPT" ]]; then
    echo "  Nothing is in a broken state. What setup had already"
    echo "  done is written down in:"
    echo "    $RECEIPT"
    echo ""
  fi
  echo "  This is normal and fixable. Copy the last twenty"
  echo "  lines of output above (and the log at $LOG_FILE)"
  echo "  and paste them into your AI chat (Claude, ChatGPT,"
  echo "  Gemini) with the question: \"I was running the Supersuit"
  echo "  bootstrap script and got this. What do I do?\""
  echo ""
  echo "  Then run this script again. It picks up where it"
  echo "  left off; finished steps are skipped."
  echo "=================================================="
  exit 1
}

run() { # run <command...> — executes, or narrates under --dry-run
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "    [dry-run] would run: $*"
    return 0
  fi
  "$@" || on_fail
}

# The handoff command, in one place so --print-handoff and the launch below
# can never drift apart.
#
# `--permission-mode bypassPermissions` deliberately, NOT
# --dangerously-skip-permissions. This used to hand off `auto`, on the reasoning
# that an installer runs on the machine of someone new to all of this who will
# approve whatever they are shown, so the classifier should stay in the loop.
#
# What that argument missed is what the prompts actually teach. A newcomer
# cannot tell a dangerous write from an ordinary one that merely looks dangerous
# out of context, so the classifier does not hand them a judgement they can
# make; it hands them a wall of approvals during the one session where nothing
# is working yet and they have no way to evaluate any of it. What they learn
# from that is to click through, which is the habit `auto` was meant to prevent,
# taught faster.
#
# So the installer and the `freedom` launcher run the same mode again. Which
# door you came in should not change what the agent may do, which is what
# #26 was filed about; this keeps that property with the value flipped.
#
# --dangerously-skip-permissions is still refused. It is the same posture
# spelled as a warning, and test-setup-scripts.sh asserts it never appears.
#
# The mode is READ rather than baked in, since #227. bootstrap usually runs on a
# machine with no ~/.supersuit/config.json yet, so in the ordinary case this IS the
# default; what it buys is the re-run. An operator who has recorded `auto` and
# re-bootstraps is not quietly put back on bypass by an installer that predates
# their decision. The parse matches lib/supersuit-permission-mode.mjs exactly, and
# test-setup-scripts.sh checks that rather than trusting it.
# HOW MUCH PLUMA MAY DO (supersuit-dev#8590). Asked once, on a new Mac, before anything is installed: the mode is fixed
# when a session starts, so Pluma cannot ask it in the session this script opens. No answer is the safety check. A Mac that
# is already set up is not asked and nothing changes there. The words and the recorded values are the ones in
# .agents/lib/supersuit-access.mjs, which this script cannot read; tests/access-question-8590.test.mjs holds them together.
set_up_before() {
  local h="${FREEDOM_HOME:-$HOME}" f
  for f in .supersuit .freedom; do
    [ -e "$h/$f/identity.md" ] || [ -e "$h/$f/state/full-update.json" ] && return 0
  done
  grep -q '"defaultMode"[[:space:]]*:[[:space:]]*"bypassPermissions"' "$h/.claude/settings.json" 2>/dev/null
}
access_recorded() { grep -Eq '"(access|permissionMode)"[[:space:]]*:' "${FREEDOM_HOME:-$HOME}/.supersuit/config.json" 2>/dev/null; }
# record_access <1|2|3> <true|false: was a person asked>
record_access() {
  local words mode f="${FREEDOM_HOME:-$HOME}/.supersuit/config.json"
  case "$1" in
    1) words="Works freely"; mode=bypassPermissions ;;
    3) words="Starts small"; mode=auto ;;
    *) words="Works with a safety check"; mode=auto ;;
  esac
  mkdir -p "$(dirname "$f")" || return 1
  if [ ! -s "$f" ]; then
    printf '{\n  "access": "%s",\n  "accessAsked": %s,\n  "permissionMode": "%s"\n}\n' "$words" "$2" "$mode" > "$f"
    return
  fi
  # A config an earlier, stopped install left: keep every other key in it. With no Node yet, the first update settles it.
  command -v node >/dev/null 2>&1 || return 0
  node -e 'const fs=require("fs"),[f,access,asked,permissionMode]=process.argv.slice(1);const c=JSON.parse(fs.readFileSync(f,"utf8"));fs.writeFileSync(f,JSON.stringify({...c,access,accessAsked:asked==="true",permissionMode},null,2)+"\n")' "$f" "$words" "$2" "$mode"
}
ask_access() {
  local answer=""
  echo ""
  echo "How much may Pluma do on this computer?"
  echo "You can change this at any time. Just tell Pluma."
  echo ""
  echo "  1  Pluma works freely  (recommended)"
  echo "     Pluma does the work without stopping at each step. This is the"
  echo "     fastest way. She is told to ask before she sends, spends or"
  echo "     deletes, but nothing else on the computer stops her."
  echo ""
  echo "  2  Pluma works with a safety check"
  echo "     A second check looks at each risky step and can stop it."
  echo "     Sometimes it stops a safe step too, and then Pluma asks."
  echo ""
  echo "  3  Pluma starts small"
  echo "     The safety check is on. Pluma works only with the files and notes"
  echo "     you give her. She does not ask for your mail, texts, browser or"
  echo "     screen until you want something that needs them."
  echo ""
  printf 'Type 1, 2 or 3. With no answer, Pluma uses the safety check: '
  read -r answer || answer=""
  answer="$(printf '%s' "$answer" | tr -d '[:space:]')"
  case "$answer" in 1|2|3) ;; *) answer=2 ;; esac
  record_access "$answer" true || return 0
  case "$answer" in
    1) echo "Pluma works freely." ;;
    2) echo "Pluma works with a safety check." ;;
    3) echo "Pluma starts small." ;;
  esac
}
freedom_mode() {
  # `:-` is load-bearing: this script runs under `set -u`, and a bare expansion of an unset
  # override aborted the function mid-way and emitted an EMPTY --permission-mode.
  local m="${FREEDOM_PERMISSION_MODE:-}"
  [ -z "$m" ] && m="$(sed -n 's/.*"permissionMode"[[:space:]]*:[[:space:]]*"\([A-Za-z]*\)".*/\1/p' \
    "${FREEDOM_HOME:-$HOME}/.supersuit/config.json" 2>/dev/null | head -1)"
  # A new Mac nobody has answered for yet: the safety check, never the largest permission (supersuit-dev#8590).
  [ -z "$m" ] && ! set_up_before && ! access_recorded && m=auto
  case "$m" in bypassPermissions|acceptEdits|auto|default|plan) ;; *) m=bypassPermissions ;; esac
  printf '%s' "$m"
}
# One prompt, used by the exec at the end and by --print-handoff, so the two cannot disagree.
HANDOFF_PROMPT="Read \$INSTALL_SKILL_FILE and follow it exactly. It is the Supersuit install skill. It is run TOGETHER with the person who invited them, who should be on a call or in the room; the skill's first section asks, and if they are not, you stop there and say so, running nothing."
handoff_prompt() {
  printf '%s' "${HANDOFF_PROMPT//\$INSTALL_SKILL_FILE/$INSTALL_SKILL_FILE}"
  [[ "$HARNESS" == codex ]] && printf '%s' " This person runs Supersuit in Codex only and has no Claude account, so take the skill's Codex-first branch."
  return 0
}
# Codex's own words for the same recorded choice: full access where Claude Code would run on bypass, else it asks.
codex_access() { case "$(freedom_mode)" in bypassPermissions) printf '%s' "-s danger-full-access -a never" ;; *) printf '%s' "-s workspace-write -a on-request" ;; esac; }
# WHERE THE AGENT OPENS: never the home folder (supersuit-dev#7552). Claude Code lists every folder below the one it
# opens in, before anyone types, and a new Terminal window is in the home folder. So on a new Mac, macOS asked for
# music, network volumes and iCloud, which this install never uses. It opens in the workspace this Mac records, else in
# an empty folder of its own. Every path the install skill uses is absolute, so the folder changes nothing else.
start_dir() {
  local w
  w="$(sed -n 's/.*"workspace"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    "${FREEDOM_HOME:-$HOME}/.supersuit/config.json" 2>/dev/null | head -1)"
  case "$w" in \~/*) w="$HOME/${w#??}" ;; esac
  if [ -n "$w" ] && [ -d "$w" ]; then printf '%s' "$w"; else printf '%s' "$HOME/.supersuit-install"; fi
}
handoff_cmd() {
  printf 'mkdir -p "%s" && cd "%s" && ' "$(start_dir)" "$(start_dir)"
  if [[ "$HARNESS" == codex ]]; then printf 'codex %s "%s"\n' "$(codex_access)" "$(handoff_prompt)"; return; fi
  printf 'claude --permission-mode %s "%s"\n' "$(freedom_mode)" "$(handoff_prompt)"
}

if [[ "$PRINT_HANDOFF" -eq 1 ]]; then
  handoff_cmd
  exit 0
fi

# ---------- Platform gate ----------

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This bootstrap is for macOS."
  echo "On Windows, run scripts/bootstrap.ps1 in PowerShell instead."
  echo "On Linux, follow the manual steps at:"
  echo "  https://supersuit.wiki/freedom/supersuit-up-workshop/install-your-tools"
  exit 1
fi

OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo 0)"
if [[ "${OS_VERSION%%.*}" -lt 13 ]]; then
  echo "macOS $OS_VERSION is below the macOS 13 floor for these tools."
  echo "Run Software Update first (System Settings > General > Software Update),"
  echo "then run this script again."
  exit 1
fi

# ---------- Which AI program ----------
#
# Asked only on a new Mac with a person at the keyboard. A Mac that has Claude Code, a piped run and a dry run get no
# question, and their setup is the same as before. Return, or anything that is not 2, is Claude Code.
ask_harness() {
  local answer=""
  echo ""
  echo "Which AI program will Pluma run in?"
  echo ""
  echo "  1  Claude Code  (recommended)"
  echo "     You have a Claude account, or will make one."
  echo ""
  echo "  2  Codex"
  echo "     You have a ChatGPT account and no Claude account."
  echo ""
  printf 'Press Return for 1, or type 2: '
  read -r answer || answer=""
  [[ "$answer" =~ ^[[:space:]]*2[[:space:]]*$ ]] || return 0
  HARNESS=codex
  echo ""
  echo "Codex it is. Nothing from Claude will be installed."
  echo ""
  echo "Setup will:"
  echo "  1  Install Codex"
  echo "  2  Open it, so you can sign in to ChatGPT"
  echo "  3  Put Supersuit in Codex"
  echo ""
  echo "Some parts work only in Claude Code for now."
  echo "Setup lists them at the end."
  echo ""
  printf 'Press Return to start. '
  read -r answer || true
}
if [[ "$CODEX_OPEN" -eq 1 && "$HARNESS_GIVEN" -eq 0 && "$DRY_RUN" -eq 0 && -t 0 ]] \
  && ! command -v claude >/dev/null 2>&1 && [[ ! -x "$HOME/.local/bin/claude" ]]; then
  ask_harness
fi

# ---------- How much Pluma may do ----------
if [[ "$DRY_RUN" -eq 0 ]] && ! set_up_before && ! access_recorded; then
  if [[ -t 0 ]]; then ask_access; else record_access 2 false || true; fi
fi

echo "=================================================="
echo "  Supersuit BOOTSTRAP"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "  DRY RUN: nothing will be installed or changed."
fi
echo "  Four steps, then your agent takes over."
echo "  Log: $LOG_FILE"
echo "=================================================="
log_line "=== bootstrap run started (dry_run=$DRY_RUN) ==="

# ---------- Step 1: Homebrew ----------

# Ask for the Mac password BEFORE the Homebrew installer runs, because that installer cannot.
#
# It is run with NONINTERACTIVE=1 below, deliberately: its interactive form stops at "Press
# RETURN/ENTER to continue or any other key to abort", and in the Claude app's terminal panel
# the keypress does not register as Enter, so it cancels itself (freedom-dev#585). But
# NONINTERACTIVE=1 also makes it call `sudo -n`, which never prompts. On a Mac with no Homebrew
# the prefix lives under a folder only an administrator can create, so with no password already
# given it stops with "Insufficient permissions to install Homebrew". The line printed just
# above the install has always promised a password prompt; nothing was asking.
#
# `sudo -v` asks once and keeps the answer for the installer that follows in this terminal.
# Never fatal: if it cannot ask (no terminal) or they are not an administrator, Homebrew's own
# check runs next and says so in its own words, which is exactly what happened before.
prime_sudo() {
  sudo -n -v 2>/dev/null && return 0          # already answered in this terminal
  sudo -v && return 0
  echo "    could not confirm your Mac password here; carrying on, and Homebrew"
  echo "    will say so if it needs it."
  return 0
}

step_begin "Homebrew (the Mac package manager)" \
  "installing the tool that installs everything else on a Mac" \
  "a new folder for Homebrew, and one line added to ~/.zprofile so your shell can find it" \
  "any app you already have, and nothing existing is upgraded or replaced" \
  "see https://github.com/homebrew/install#uninstall-homebrew"
BREW_BIN=""
if command -v brew >/dev/null 2>&1; then
  BREW_BIN="$(command -v brew)"
  echo "    already installed: $(brew --version | head -1)"
elif [[ -x /opt/homebrew/bin/brew ]]; then
  BREW_BIN="/opt/homebrew/bin/brew"
  echo "    installed but not on PATH — repairing"
elif [[ -x /usr/local/bin/brew ]]; then
  BREW_BIN="/usr/local/bin/brew"
  echo "    installed but not on PATH — repairing"
else
  echo "    not found — installing via the official Homebrew installer."
  echo "    You may be asked for your Mac login password. Your typing is"
  echo "    invisible while you type it. That is normal."
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "    [dry-run] would run the official Homebrew install script"
  else
    prime_sudo
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || on_fail
    if [[ -x /opt/homebrew/bin/brew ]]; then BREW_BIN="/opt/homebrew/bin/brew"; else BREW_BIN="/usr/local/bin/brew"; fi
  fi
fi

# Put brew on PATH for this shell and every future one.
if [[ -n "$BREW_BIN" && "$DRY_RUN" -eq 0 ]]; then
  eval "$("$BREW_BIN" shellenv)"
  ZPROFILE="$HOME/.zprofile"
  if ! grep -qs 'brew shellenv' "$ZPROFILE"; then
    echo "eval \"\$($BREW_BIN shellenv)\"" >> "$ZPROFILE"
    echo "    added Homebrew to PATH in ~/.zprofile"
  fi
fi
step_done "Homebrew is on this Mac and your shell can find it"

# ---------- Step 2: Node and Git ----------
#
# Only what the harness itself needs to run. The GitHub CLI used to be
# installed here too, but nothing before the handoff uses it: it exists for
# the private-repo login and the workspace, both of which are now the agent's
# job. It installs `gh` itself, and can actually recover when the login fails
# on a managed work device.

# jq joins node and git because capture depends on it and its absence is SILENT: both
# readers' sync.sh print "jq: command not found" and exit 0 with an empty result, which
# reads as a clean "0 new" run. A fresh machine that reaches capture without it gets a
# relationship manager that reports success and stays empty (#53, @yyabdi).
step_begin "Node.js, Git and jq (what the harness runs on)" \
  "installing the three building blocks Supersuit itself runs on" \
  "three command line tools, installed by Homebrew" \
  "nothing you have installed yourself; if you already have any of these, they are left alone" \
  "brew uninstall node git jq"
for formula in node git jq; do
  if command -v "$formula" >/dev/null 2>&1; then
    echo "    $formula already installed: $("$formula" --version 2>/dev/null | head -1)"
  else
    echo "    installing $formula..."
    run brew install "$formula"
  fi
done
step_done "Node.js, Git and jq are installed"

# ---------- Step 3: Claude Code ----------

if [[ "$HARNESS" == codex ]]; then
  step_begin "Codex (the agent)" \
    "installing the agent that does the rest of the setup and that you will talk to afterwards" \
    "the Codex command, from Homebrew's reviewed build" \
    "your files; installing it does not sign you in to anything or read anything" \
    "brew uninstall --cask codex"
  if command -v codex >/dev/null 2>&1; then
    echo "    already installed: $(codex --version 2>/dev/null | head -1)"
  else
    echo "    installing via Homebrew cask..."
    run brew install --cask codex
  fi
  step_done "Codex is installed; nothing is signed in yet"
else
step_begin "Claude Code (the agent)" \
  "installing the agent that does the rest of the setup and that you will talk to afterwards" \
  "the Claude Code app, from Homebrew's reviewed and signed build" \
  "your files; installing it does not sign you in to anything or read anything" \
  "brew uninstall --cask claude-code"
if command -v claude >/dev/null 2>&1; then
  echo "    already installed: $(claude --version 2>/dev/null | head -1)"
else
  echo "    installing via Homebrew cask (reviewed, signed binary)..."
  run brew install --cask claude-code
fi
step_done "Claude Code is installed; nothing is signed in yet"
fi

# ---------- Step 4: Fetch the install skill ----------
#
# Fetched BEFORE the launch, and failing here is fatal on purpose. Handing an
# agent a prompt that points at a file which does not exist is the worst of
# both worlds: it looks like it worked, then wanders.

step_begin "The install skill" \
  "downloading the written instructions the agent follows for the rest of the setup" \
  "one text file at $INSTALL_SKILL_FILE" \
  "anything else; this is a document, not a program, and you can open and read it" \
  "rm $INSTALL_SKILL_FILE"
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "    [dry-run] would fetch $INSTALL_SKILL_URL"
  echo "    [dry-run] would write $INSTALL_SKILL_FILE"
else
  if ! curl -fsSL "$INSTALL_SKILL_URL" -o "$INSTALL_SKILL_FILE"; then
    echo "    could not fetch the install skill from:"
    echo "      $INSTALL_SKILL_URL"
    echo "    Check your internet connection and run this script again."
    on_fail
  fi
  # A 200 that returns a login page or an error body is still a failure, and it
  # is the one that gets through. Prove it is the skill, not merely bytes.
  if ! head -20 "$INSTALL_SKILL_FILE" | grep -qi 'install-freedom'; then
    echo "    the URL returned something that is not the install skill."
    # Truncated hard: a minified HTML page is ONE line, so head -5 prints the
    # entire document at someone who cannot read it anyway.
    echo "    What came back instead (first 200 characters):"
    head -c 200 "$INSTALL_SKILL_FILE" | tr -d '\n' | sed 's/^/      /'
    echo ""
    rm -f "$INSTALL_SKILL_FILE"
    on_fail
  fi
  echo "    fetched ($(wc -l < "$INSTALL_SKILL_FILE" | tr -d ' ') lines)"
fi
step_done "the install skill is on disk, and you can open it and read it"

# ---------- Handoff ----------

echo ""
echo "=================================================="
echo "  Foundation ready."
echo ""
echo "    Homebrew      $(command -v brew >/dev/null 2>&1 && echo ok || echo MISSING)"
echo "    Node.js       $(command -v node >/dev/null 2>&1 && node --version || echo MISSING)"
echo "    Git           $(command -v git  >/dev/null 2>&1 && echo ok || echo MISSING)"
if [[ "$HARNESS" == codex ]]; then
echo "    Codex         $(command -v codex >/dev/null 2>&1 && echo ok || echo MISSING)"
else
echo "    Claude Code   $(command -v claude >/dev/null 2>&1 && echo ok || echo MISSING)"
fi
echo ""
echo "  Everything else is done by your agent, which can"
echo "  see what actually happens on this machine and ask"
echo "  you when something is not what it expected."
echo ""
echo "  It will tell you what it is doing at every step, and"
echo "  write it down in Freedom-install-receipt.txt in your"
echo "  home folder, with how to undo any of it."
echo ""
echo "  The first launch opens a browser so you can sign in."
echo "=================================================="
log_line "=== foundation complete, handing off ==="

if [[ "$NO_LAUNCH" -eq 1 || "$DRY_RUN" -eq 1 ]]; then
  echo ""
  echo "  Not launching. When you are ready, run:"
  echo ""
  echo "    $(handoff_cmd)"
  echo ""
  exit 0
fi

AGENT_BIN=claude; AGENT_NAME="Claude Code"
[[ "$HARNESS" == codex ]] && { AGENT_BIN=codex; AGENT_NAME="Codex"; }
if ! command -v "$AGENT_BIN" >/dev/null 2>&1; then
  echo ""
  echo "  $AGENT_NAME is installed but not on this shell's PATH yet."
  echo "  Open a NEW terminal window and run:"
  echo ""
  echo "    $(handoff_cmd)"
  echo ""
  exit 0
fi

# THE INSTALL IS ONE HALF OF A CO-BUILD MEETING, never a solo run. The skill's first section
# asks whether the person who invited them is on with them and refuses to continue when the
# answer is no; the prompt says so too, so the agent does not read that section as a
# formality. A new operator followed the skill alone on 2026-09-19, dead-ended at the editor
# and filed four defects from a bare terminal in his first hour (Gary: "let's not allow people
# to manually install").
START_DIR="$(start_dir)"
mkdir -p "$START_DIR" && cd "$START_DIR" || echo "  Could not open $START_DIR, so your agent opens here instead."
# shellcheck disable=SC2046  # two flags and their values, split on purpose
[[ "$HARNESS" == codex ]] && exec codex $(codex_access) "$(handoff_prompt)"
exec claude --permission-mode "$(freedom_mode)" "$(handoff_prompt)"
