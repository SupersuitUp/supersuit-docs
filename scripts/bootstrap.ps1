# bootstrap.ps1 - the Windows twin of bootstrap.sh: gets the agent alive, then gets out of the way.
#
# Same boundary as the Mac script, for the same reason: everything that runs BEFORE the agent
# exists is a step with no recovery, so this does only what an agent cannot do for itself.
# Node.js, Git for Windows (which brings Git Bash, the shell Claude Code runs its hooks through),
# jq, Claude Code, Claude Desktop (never fatal), and the handoff. Everything else is the install skill it fetches at the end.
#
# Official installers only: winget packages (Claude Code included), and Claude Code's own
# install.ps1 only as the fallback when winget cannot install it. Fetches no binaries itself. Idempotent: every step checks before it acts.
#
# Usage, in PowerShell:
#   irm https://supersuit.co/install.ps1 -OutFile $HOME\supersuit-install.ps1
#   powershell -ExecutionPolicy Bypass -File $HOME\supersuit-install.ps1     (the normal path)
#   supersuit.co serves this file itself, 200 with no redirect: PowerShell 5.1 does not follow a 308.
#   Never `irm ... | iex`: `exit` inside an iex'd script closes the PowerShell window, so a
#   failure would vanish before anyone could read it.
#   .\bootstrap.ps1 -DryRun          print what would happen, change nothing
#   .\bootstrap.ps1 -NoLaunch        stop before the handoff
#   .\bootstrap.ps1 -PrintHandoff    show the handoff command and exit
#   .\bootstrap.ps1 -AllowAdministrator   go on in an Administrator window (an automated run with no other kind)
#
# Written for Windows PowerShell 5.1, which every Windows 10 and 11 machine has; nothing here
# needs PowerShell 7. windows-port superproject, 2026-10-10.
param([switch]$DryRun, [switch]$NoLaunch, [switch]$PrintHandoff, [switch]$AllowAdministrator)

$ErrorActionPreference = "Stop"

# SUPERSUIT_INSTALL_SKILL_URL first (supersuit-dev#3353). The old FREEDOM_ name stays an alias for good:
# a member's saved command or setup page must not break. bootstrap.sh reads the two the same way.
$InstallSkillOverride = if ($env:SUPERSUIT_INSTALL_SKILL_URL) { $env:SUPERSUIT_INSTALL_SKILL_URL } else { $env:FREEDOM_INSTALL_SKILL_URL }
$InstallSkillUrl = if ($InstallSkillOverride) { $InstallSkillOverride } else { "https://wiki.supersuit.co/skills/install-supersuit-windows/SKILL.md" }
# The wiki serves this path itself, 200 with no redirect (checked 2026-11-18, supersuit-dev#3353).
# Never a URL that redirects: Windows PowerShell 5.1's Invoke-WebRequest does not follow a 308 (curl
# on the Mac does; measured 2026-10-10). On 2026-10-17 getfreedom.wiki began answering 308 to
# wiki.supersuit.co and every Windows install died here, so the default is the host that serves the
# file, the old URL is a fallback, and a Location header on any failure is followed by hand.
$InstallSkillUrls = @($InstallSkillUrl)
if (-not $InstallSkillOverride) { $InstallSkillUrls += "https://www.getfreedom.wiki/skills/install-freedom-windows/SKILL.md" }
$InstallSkillFile = Join-Path $HOME ".supersuit-install.md"
$LogFile = Join-Path $HOME ".supersuit-setup.log"

function Log([string]$line) {
  try { Add-Content -Path $LogFile -Value ("{0} {1}" -f (Get-Date -Format s), $line) } catch { }
}

# The per-machine config, found the way every other reader finds it (supersuit-dev#2319): FREEDOM_HOME or
# the home folder, then the state folder stateDirName() picks. .supersuit, unless only .freedom exists,
# or both exist as two real folders (neither is a link), where .freedom wins as it does in node.
# This read .freedom\config.json outright until 2026-11-10, a different file from bootstrap.sh's.
function Supersuit-Config {
  $h = if ($env:FREEDOM_HOME) { $env:FREEDOM_HOME } else { $HOME }
  $neu = Join-Path $h ".supersuit"
  $old = Join-Path $h ".freedom"
  $dir = $neu
  if (-not (Test-Path $neu)) {
    if (Test-Path $old) { $dir = $old }
  } elseif (Test-Path $old) {
    if (-not ((Get-Item $neu -Force).LinkType -or (Get-Item $old -Force).LinkType)) { $dir = $old }
  }
  return (Join-Path $dir "config.json")
}

# HOW MUCH PLUMA MAY DO (supersuit-dev#8590). The same question, in the same words, as bootstrap.sh: asked once, on a new PC,
# before anything is installed. No answer is the safety check. A PC that is already set up is not asked and keeps what it has.
function Test-SetUpBefore {
  $h = if ($env:FREEDOM_HOME) { $env:FREEDOM_HOME } else { $HOME }
  foreach ($d in @(".supersuit", ".freedom")) {
    if (Test-Path (Join-Path $h "$d\identity.md")) { return $true }
    if (Test-Path (Join-Path $h "$d\state\full-update.json")) { return $true }
  }
  $s = Join-Path $h ".claude\settings.json"
  if (Test-Path $s) { return [bool](Select-String -Path $s -Pattern '"defaultMode"\s*:\s*"bypassPermissions"' -Quiet) }
  return $false
}
function Test-AccessRecorded {
  $cfg = Supersuit-Config
  if (-not (Test-Path $cfg)) { return $false }
  return [bool](Select-String -Path $cfg -Pattern '"(access|permissionMode)"\s*:' -Quiet)
}
function Save-Access([string]$answer, [bool]$asked) {
  $words = "Works with a safety check"; $mode = "auto"
  if ($answer -eq "1") { $words = "Works freely"; $mode = "bypassPermissions" }
  if ($answer -eq "3") { $words = "Starts small" }
  $f = Supersuit-Config
  New-Item -ItemType Directory -Force -Path (Split-Path $f) | Out-Null
  $c = $null
  if (Test-Path $f) { $c = Get-Content -Raw -Path $f | ConvertFrom-Json }
  if (-not $c) { $c = New-Object PSObject }
  $c | Add-Member -Force -NotePropertyName access -NotePropertyValue $words
  $c | Add-Member -Force -NotePropertyName accessAsked -NotePropertyValue $asked
  $c | Add-Member -Force -NotePropertyName permissionMode -NotePropertyValue $mode
  # No byte order mark: Node's JSON.parse refuses one, and PowerShell 5.1's -Encoding UTF8 writes it.
  [IO.File]::WriteAllText($f, ($c | ConvertTo-Json -Depth 20) + "`n", (New-Object Text.UTF8Encoding($false)))
}
function Ask-Access {
  Write-Host ""
  Write-Host "How much may Pluma do on this computer?"
  Write-Host "You can change this at any time. Just tell Pluma."
  Write-Host ""
  Write-Host "  1  Pluma works freely  (recommended)"
  Write-Host "     Pluma does the work without stopping at each step. This is the"
  Write-Host "     fastest way. She is told to ask before she sends, spends or"
  Write-Host "     deletes, but nothing else on the computer stops her."
  Write-Host ""
  Write-Host "  2  Pluma works with a safety check"
  Write-Host "     A second check looks at each risky step and can stop it."
  Write-Host "     Sometimes it stops a safe step too, and then Pluma asks."
  Write-Host ""
  Write-Host "  3  Pluma starts small"
  Write-Host "     The safety check is on. Pluma works only with the files and notes"
  Write-Host "     you give her. She does not ask for your mail, texts, browser or"
  Write-Host "     screen until you want something that needs them."
  Write-Host ""
  $a = "$(Read-Host 'Type 1, 2 or 3. With no answer, Pluma uses the safety check')".Trim()
  if (@("1", "2", "3") -notcontains $a) { $a = "2" }
  Save-Access $a $true
  Write-Host (@{ "1" = "Pluma works freely."; "2" = "Pluma works with a safety check."; "3" = "Pluma starts small." }[$a])
}

function Supersuit-Mode {
  $m = $env:FREEDOM_PERMISSION_MODE
  if (-not $m) {
    $cfg = Supersuit-Config
    if (Test-Path $cfg) {
      $hit = Select-String -Path $cfg -Pattern '"permissionMode"\s*:\s*"([A-Za-z]+)"' | Select-Object -First 1
      if ($hit) { $m = $hit.Matches[0].Groups[1].Value }
    }
  }
  # A new PC nobody has answered for yet: the safety check, never the largest permission (supersuit-dev#8590).
  if ((-not $m) -and (-not (Test-SetUpBefore)) -and (-not (Test-AccessRecorded))) { $m = "auto" }
  if (@("bypassPermissions", "acceptEdits", "auto", "default", "plan") -notcontains $m) { $m = "bypassPermissions" }
  return $m
}

# The same words bootstrap.sh hands over, so both installs open the same conversation.
$HandoffPrompt = "Read $InstallSkillFile and follow it exactly. It is the Supersuit install skill. It is run TOGETHER with the person who invited them, who should be on a call or in the room; the skill's first section asks, and if they are not, you stop there and say so, running nothing."
function Handoff-Command { return ('claude --permission-mode {0} "{1}"' -f (Supersuit-Mode), $HandoffPrompt) }

if ($PrintHandoff) { Handoff-Command; exit 0 }

if ($env:OS -ne "Windows_NT") {
  Write-Host "This is the Windows bootstrap. On a Mac, run bootstrap.sh instead."
  exit 1
}

# winget installs to places the current session's PATH has never heard of. Re-read it from the
# registry after each install rather than asking them to open a new window halfway through.
function Refresh-Path {
  $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
}

function Have([string]$cmd) { return [bool](Get-Command $cmd -ErrorAction SilentlyContinue) }

function Step([string]$title, [string]$what) {
  Write-Host ""
  Write-Host "==> $title"
  Write-Host "    $what"
  Log "step: $title"
}

function Fail([string]$why) {
  Write-Host ""
  Write-Host "    Something went wrong: $why"
  Write-Host "    The full log is at $LogFile. Run this script again; it picks up where it stopped."
  # Antivirus is the most common cause on Windows and nothing said so (supersuit-dev#886): a fresh
  # download held by a scan ("being used by another process"), an unsigned exe quarantined, a
  # script refused with "Access is denied".
  Write-Host "    If Windows Security or another antivirus showed a block, or the error says 'being used by"
  Write-Host "    another process' or 'Access is denied': open Windows Security, Protection history, allow"
  Write-Host "    the item it blocked, and run this script again."
  # A work PC's own policy (Intune, WDAC, app control) refuses the same way and no antivirus screen
  # shows it (supersuit-dev#2837). When that is winget, Stop-WingetBlocked says so and writes the IT ask.
  Write-Host "    On a work PC, your company's device management can block installs too: then your IT has to"
  Write-Host "    allow them. If it is winget they block, this script says so and writes the request for you."
  Log "FAILED: $why"
  exit 1
}

# A WINDOW OPENED AS ADMINISTRATOR (supersuit-dev#8989). winget refuses a per-user package there ("The requested operation
# is not permitted from an administrator context on packages installed within the user scope"), so jq failed in winget's
# own words and nothing said the window was the cause. Stop before anything is asked or installed, and say what to do.
# A PC where EVERY window is elevated has no normal window to send anyone to, so it goes on: the built-in Administrator
# account (its id ends in -500), Windows Sandbox's own account (-504), and a PC with User Account Control turned off.
function Get-WindowFacts {
  $me = [Security.Principal.WindowsIdentity]::GetCurrent()
  $admin = (New-Object Security.Principal.WindowsPrincipal($me)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  $uac = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -ErrorAction SilentlyContinue).EnableLUA
  return @{ Admin = $admin; Sid = "$($me.User.Value)"; Uac = $uac }
}
function Test-AdministratorWindow {
  try { $f = Get-WindowFacts } catch { return $false }
  if (-not $f.Admin) { return $false }
  if ($f.Sid -match "-50[04]$") { return $false }
  if ($f.Uac -eq 0) { return $false }
  return $true
}
function Stop-AdministratorWindow {
  Write-Host ""
  Write-Host "    This PowerShell window was opened as Administrator. Supersuit installs for you, not for the whole PC,"
  Write-Host "    and Windows refuses some of those installs from an Administrator window. Nothing was installed."
  Write-Host ""
  Write-Host "    1. Close this window."
  Write-Host "    2. Click Start, type PowerShell, and press Enter. Do not choose 'Run as administrator'."
  Write-Host "    3. Run this line:"
  Write-Host "       powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`""
  Log "stopped: opened as Administrator"
  exit 1
}

# A MANAGED PC THAT BLOCKS WINGET (supersuit-dev#2837, 2026-11-14). On an Entra-joined PC, company
# policy (Intune app control, WDAC, AutoElevate, a Defender rule) can refuse Windows Package Manager:
# Start-Process answers "This command cannot be run due to the error: Access is denied.", a direct
# call is denied the same way, and running as administrator does not help. Until this, the run
# printed that stack trace and went on to the next winget install, denied again, and the operator
# wrote his IT a request by hand on the call. Gary: "lets forever remember to make sure that windows
# people etc always get unblocked to succeed with supersuit". So: detect it once, stop once, and
# leave exactly the request that unblocks them, on screen and in a file they can email as it is.
# A tool already on PATH never needs winget, so a PC where IT installed the tools finishes with none.
$ItRequestFile = Join-Path $HOME "supersuit-it-request.txt"
# What the installer needs from winget, by the command that proves it. The doctor reads the
# "Tools still needed:" line of the request file back (supersuit-setup-probes.mjs wingetBlockedState).
$NeededTools = [ordered]@{
  "node"    = "OpenJS.NodeJS.LTS (Node.js LTS)"
  "git"     = "Git.Git (Git for Windows, which brings Git Bash)"
  "jq"      = "jqlang.jq (jq)"
  "python3" = "Python.Python.3.12 (Python 3.12, installed per-user)"
  "claude"  = "Anthropic.ClaudeCode (Claude Code)"
}
$script:WingetBlocked = $null

# Freedom's scripts call `python3` by that name: 65 times across the skills, and from node, whose
# spawn finds only a real .exe by bare name. A stock Windows PC has no python3 at all, or the
# Microsoft Store stub that opens the Store instead of running (exit 9009). Defined up here because
# the blocked-winget check reads it before the Python step runs.
function Real-Python3 {
  if (-not (Have "python3")) { return $false }
  try { $v = & python3 --version 2>&1; return ($LASTEXITCODE -eq 0 -and "$v" -match "^Python 3") } catch { return $false }
}

# The tools in $NeededTools this PC does not have yet, by command name.
function Missing-Tools {
  $m = @()
  foreach ($t in $NeededTools.Keys) {
    if ($t -eq "python3") { if (-not (Real-Python3)) { $m += $t } }
    elseif (-not (Have $t)) { $m += $t }
  }
  return $m
}

# True when an error is Windows refusing to start a program: "Access is denied" (Win32 error 5,
# HRESULT 0x80070005), in English or not, at any depth of the exception chain.
function Test-AccessDenied($err) {
  $e = $err
  if ($e -is [System.Management.Automation.ErrorRecord]) { $e = $e.Exception }
  while ($e) {
    if ($e -is [System.ComponentModel.Win32Exception] -and $e.NativeErrorCode -eq 5) { return $true }
    if ($e.HResult -eq -2147024891) { return $true }
    if ("$($e.Message)" -match "Access is denied|0x80070005") { return $true }
    $e = $e.InnerException
  }
  return $false
}

# Whether company policy blocks winget on this PC: one direct call (`winget --version`), asked once
# per run and remembered. No winget at all is not "blocked"; that has its own message.
function Test-WingetBlocked {
  if ($null -ne $script:WingetBlocked) { return $script:WingetBlocked }
  $script:WingetBlocked = $false
  $cmd = Get-Command winget -ErrorAction SilentlyContinue
  if (-not $cmd) { return $false }
  try { $null = & $cmd.Source --version }
  catch {
    if (Test-AccessDenied $_) { $script:WingetBlocked = $true; Log "winget blocked (direct call): $($_.Exception.Message)" }
  }
  return $script:WingetBlocked
}

# The request for IT, word for word: on screen, and in $ItRequestFile so it can be emailed as it is.
function It-Request([string[]]$missing) {
  $who = "$env:USERNAME on $env:COMPUTERNAME"
  $lines = @(
    "Subject: Please allow Windows Package Manager (winget) for my account, or install a few tools",
    "",
    "Hello,",
    "",
    "I am setting up Supersuit, an AI work tool, on my PC ($who). Company policy on this PC blocks Windows Package Manager (winget): it fails with 'Access is denied', also when run as administrator.",
    "",
    "Could you do one of these two things?",
    "",
    "Option A: allow Windows Package Manager (App Installer, package family Microsoft.DesktopAppInstaller_8wekyb3d8bbwe) for my user account.",
    "",
    "Option B: install these packages for me and put them on my PATH:"
  )
  foreach ($t in $missing) { $lines += "  - $($NeededTools[$t])" }
  $lines += @(
    "",
    "Either way, please confirm that node, git, python and claude can run from my user profile, and that Git Bash (C:\Program Files\Git\bin\bash.exe) is not blocked.",
    "",
    "Thank you.",
    "",
    "Tools still needed: $($missing -join ', ')"
  )
  return $lines
}

# Stop ONCE, say plainly what blocks the install, print the IT request and save it. Never a retry
# of the next winget install, which would be denied the same way.
function Stop-WingetBlocked([string]$detail) {
  $missing = @(Missing-Tools)
  if ($missing.Count -eq 0) { $missing = @($NeededTools.Keys) }
  $request = It-Request $missing
  $saved = $true
  try { Set-Content -Path $ItRequestFile -Value $request -Encoding UTF8 } catch { $saved = $false }
  Log "WINGET BLOCKED by company policy: $detail; still needed: $($missing -join ', ')"
  Write-Host ""
  Write-Host "    Your company's policy blocks Windows Package Manager (winget) on this PC, so this installer"
  Write-Host "    cannot install $($missing -join ', ')."
  Write-Host "    Running as administrator will not help: your IT has to allow it. Send them this request:"
  Write-Host ""
  foreach ($l in $request) { Write-Host "      $l" }
  Write-Host ""
  if ($saved) { Write-Host "    The same request is saved at $ItRequestFile , ready to email as it is." }
  Write-Host "    When IT has done either option, run this script again. It skips every tool already"
  Write-Host "    installed, so a PC where IT installed them finishes without winget."
  exit 1
}

# Every winget install runs through here, straight on this console, and returns its exit code (#727).
# Until 2026-10-19 each was piped to Out-Null, which swallowed winget's own download bar: on a
# throttled wifi the Claude Code step sat with nothing on screen and slow looked exactly like hung.
# Merely dropping the pipe is not enough, because a native command called inside a function (or
# whose output PowerShell collects) has its stdout read line by line, and the bar redraws itself
# with carriage returns, so it would still not show. Start-Process -NoNewWindow hands winget this
# console's own handles, so the bar is drawn by winget itself whatever called it. `--silent` hides
# the package's installer window, not that bar. The Handle read before waiting is the Windows
# PowerShell 5.1 workaround for an ExitCode that otherwise comes back empty.
# -Optional (Claude Code, which has a fallback, and Claude Desktop, which is never fatal): a block
# returns "blocked" instead of stopping the run.
# ANOTHER INSTALL IS RUNNING (supersuit-dev#8310). Windows Installer runs one install at a time. While
# an update or a second installer holds it, winget answers "Another installation is already in
# progress. Try again later.": its own code 0x8A150102 (APPINSTALLER_CLI_ERROR_INSTALL_INSTALL_IN_PROGRESS,
# -1978334974 as the Int32 ExitCode reads it), or Windows Installer's 1618 (ERROR_INSTALL_ALREADY_RUNNING).
# That is temporary, and the run used to stop on it ("Python did not install"). So on those two codes
# only: say so in one line, wait, and try again, for up to 10 minutes. Every other code is returned as before.
$WingetBusyCodes = @(1618, -1978334974)
$WingetBusyWaitSeconds = 30
$WingetBusyMaxSeconds = 600
function Invoke-Winget([string[]]$wingetArgs, [switch]$Optional) {
  if (Test-WingetBlocked) { if ($Optional) { return "blocked" }; Stop-WingetBlocked "winget $($wingetArgs -join ' ')" }
  $exe = (Get-Command winget -ErrorAction Stop).Source
  $waited = 0
  while ($true) {
    try {
      $p = Start-Process -FilePath $exe -ArgumentList $wingetArgs -NoNewWindow -PassThru
    } catch {
      if (Test-AccessDenied $_) {
        $script:WingetBlocked = $true
        Log "winget blocked (Start-Process): $($_.Exception.Message)"
        if ($Optional) { return "blocked" }
        Stop-WingetBlocked "Start-Process winget: $($_.Exception.Message)"
      }
      throw
    }
    $null = $p.Handle
    $p.WaitForExit()
    if ($WingetBusyCodes -notcontains $p.ExitCode) { return $p.ExitCode }
    $code = $p.ExitCode
    if ($waited -ge $WingetBusyMaxSeconds) {
      Log "winget $($wingetArgs -join ' '): another install was still running after $waited seconds (exit $code)"
      if ($Optional) { return $code }
      Fail "Windows was still finishing another install after $([int]($waited / 60)) minutes, so this one could not start. Let that install finish (a Windows update, or another installer that is open), then run this script again."
    }
    Write-Host "    Windows is finishing another install. Waiting for it."
    Log "winget $($wingetArgs -join ' '): another install is in progress (exit $code); trying again in $WingetBusyWaitSeconds seconds"
    Start-Sleep -Seconds $WingetBusyWaitSeconds
    $waited += $WingetBusyWaitSeconds
  }
}

function Winget-Install([string]$id, [string]$label) {
  if ($DryRun) { Write-Host "    [dry-run] would run: winget install --id $id --source winget"; return }
  Write-Host "    installing $label (winget shows the download below)..."
  $null = Invoke-Winget @("install", "--id", $id, "--source", "winget", "--exact", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity")
  # winget exits non-zero when the package is already present and up to date; the check that
  # matters is whether the command resolves afterwards, which the caller makes.
  Refresh-Path
}

Write-Host "=================================================="
Write-Host "  Supersuit BOOTSTRAP (Windows)"
if ($DryRun) { Write-Host "  DRY RUN: nothing will be installed or changed." }
Write-Host "  A few installs, then your agent takes over."
Write-Host "  Log: $LogFile"
Write-Host "=================================================="
if ((-not $AllowAdministrator) -and (Test-AdministratorWindow)) { Stop-AdministratorWindow }
Log "=== bootstrap.ps1 run started (dry_run=$DryRun) ==="

if ((-not $DryRun) -and (-not (Test-SetUpBefore)) -and (-not (Test-AccessRecorded))) {
  try { if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) { Ask-Access } else { Save-Access "2" $false } }
  catch { Log "access: could not record the answer ($_)" }
}

# A window opened before an earlier run (or this one's parent) carries a stale PATH, so read the
# registry first: otherwise a second run reinstalls Claude Code it cannot see (CI, 2026-10-10).
Refresh-Path

# Winget is needed only for a tool that is missing. Node, Git and Python have no other way in, so
# if one of them is missing and winget is blocked, stop here, once, before any install
# (supersuit-dev#2837). jq is optional and Claude Code has Anthropic's installer as its fallback.
$missingAtStart = @(Missing-Tools)
$needWinget = @($missingAtStart | Where-Object { @("node", "git", "python3") -contains $_ })
Log "missing at start: $($missingAtStart -join ', ')"
if ($needWinget.Count -gt 0) {
  if (-not (Have "winget")) {
    Fail "winget (the Windows package manager) is missing. Install 'App Installer' from the Microsoft Store, then run this again."
  }
  if (Test-WingetBlocked) {
    if ($DryRun) { Write-Host "    [dry-run] company policy blocks winget here; a real run would stop and write the IT request to $ItRequestFile" }
    else { Stop-WingetBlocked "winget --version, with $($needWinget -join ', ') missing" }
  }
}

Step "Node.js and Git (what the harness runs on)" "Git for Windows brings Git Bash, which Claude Code runs Supersuit's hooks through."
if (Have "node") { Write-Host "    node already installed: $(node --version)" } else { Winget-Install "OpenJS.NodeJS.LTS" "Node.js" }
if (Have "git") { Write-Host "    git already installed: $(git --version)" } else { Winget-Install "Git.Git" "Git for Windows" }
if (Have "jq") { Write-Host "    jq already installed" } elseif (-not (Have "winget") -or (Test-WingetBlocked)) { Write-Host "    jq skipped: winget is not available here (Supersuit runs without it; it is in the IT request)" } else { Winget-Install "jqlang.jq" "jq" }
if (-not $DryRun) {
  foreach ($c in @("node", "git")) { if (-not (Have $c)) { Fail "$c did not install (winget finished but '$c' is not on PATH)." } }
}
# A company workspace has paths over 260 characters; without this a clone fails "Filename too long" and leaves thousands of files missing.
if ((-not $DryRun) -and (Have "git")) { git config --global core.longpaths true }

# Python from winget, then a hard link python3.exe beside python.exe (same folder, so it finds its
# DLLs), and that folder ahead of WindowsApps in the User PATH so the Store stub never wins
# (Real-Python3 is defined above). windows-port, 2026-10-10.
Step "Python 3 (what many of Supersuit's scripts run on)" "Python from winget, and a python3 command that is the real thing rather than the Store shortcut."
if (Real-Python3) {
  Write-Host "    python3 already works: $(python3 --version 2>&1)"
} elseif ($DryRun) {
  Write-Host "    [dry-run] would install Python 3.12 and add python3.exe beside python.exe"
} else {
  $exe = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "Programs\Python") -Filter python.exe -Recurse -Depth 1 -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
  if (-not $exe) {
    Write-Host "    installing Python 3.12..."
    $null = Invoke-Winget @("install", "--id", "Python.Python.3.12", "--source", "winget", "--exact", "--scope", "user", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity")
    $exe = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "Programs\Python") -Filter python.exe -Recurse -Depth 1 -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
  }
  if (-not $exe) { Fail "Python did not install (no python.exe under $env:LOCALAPPDATA\Programs\Python)." }
  $dir = $exe.DirectoryName
  $py3 = Join-Path $dir "python3.exe"
  if (-not (Test-Path $py3)) { New-Item -ItemType HardLink -Path $py3 -Target $exe.FullName | Out-Null; Write-Host "    added python3.exe beside $($exe.FullName)" }
  $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
  $parts = @($userPath -split ";" | Where-Object { $_ -and $_ -ne $dir -and $_ -ne (Join-Path $dir "Scripts") })
  [Environment]::SetEnvironmentVariable("Path", (@($dir, (Join-Path $dir "Scripts")) + $parts) -join ";", "User")
  Refresh-Path
  # The registry User PATH comes after the Machine PATH; put Python first in this session too.
  $env:Path = "$dir;$env:Path"
  if (-not (Real-Python3)) { Fail "python3 still does not run after installing Python to $dir." }
  Write-Host "    python3 works: $(python3 --version 2>&1)"
}

# Claude Code from winget first, and Anthropic's install.ps1 only when winget cannot do it. Live on a
# Dell, 2026-10-17: `irm https://claude.ai/install.ps1 | iex` died with "Failed to download binary:
# The process cannot access the file ...\.claude\downloads\claude-2.1.302-win32-x64.exe because it
# is being used by another process", while `winget install Anthropic.ClaudeCode` fetched the same
# 2.1.302 cleanly. Gary: "Install using winget moving forward. Irm flakier."
# winget puts claude.exe behind a link in WinGet\Links and adds that folder to the User PATH, which
# this session has not read; Refresh-Path reads it, and Find-WingetClaude looks in the folders
# themselves when the PATH entry is missing.
function Find-WingetClaude {
  $dirs = @(
    (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links"),
    (Join-Path $env:ProgramFiles "WinGet\Links")
  )
  foreach ($d in $dirs) { if ($d -and (Test-Path (Join-Path $d "claude.exe"))) { return $d } }
  $pkg = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages") -Filter claude.exe -Recurse -Depth 2 -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match "Anthropic\.ClaudeCode" } | Select-Object -First 1
  if ($pkg) { return $pkg.DirectoryName }
  return $null
}
# Put a folder on the User PATH (persisted, so a new window finds it) and on this session's.
function Add-UserPath([string]$dir, [string]$what = "claude") {
  $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
  if (($userPath -split ";") -notcontains $dir) {
    [Environment]::SetEnvironmentVariable("Path", (($userPath.TrimEnd(";") + ";" + $dir).TrimStart(";")), "User")
    Write-Host "    added $dir to your PATH so new windows find $what"
    Log "added $dir to User PATH"
  }
  Refresh-Path
}
# Git's bin folder on the User PATH (supersuit-dev#2240): Git for Windows adds only Git\cmd, so `bash` from PowerShell
# or Codex said "not recognized". bin holds git, bash and sh and nothing else, so it shadows nothing. The User PATH
# comes after the Machine PATH: where System32\bash.exe (the WSL launcher) exists it still answers first, and only an
# admin could change that, so Supersuit's own commands never rely on the word (.agents/bin/git-bash-command.cmd).
function Find-GitBin {
  $git = Get-Command git -ErrorAction SilentlyContinue
  if (-not $git) { return $null }
  $dir = Split-Path $git.Source -Parent
  foreach ($i in 1..3) {
    if (-not $dir) { return $null }
    if (Test-Path (Join-Path $dir "bin\bash.exe")) { return (Join-Path $dir "bin") }
    $dir = Split-Path $dir -Parent
  }
  return $null
}
if (-not $DryRun) {
  $gitBin = Find-GitBin
  if ($gitBin) { Add-UserPath $gitBin "bash" } else { Log "no bash.exe found near git; PATH left alone" }
}

Step "Claude Code (the agent)" "the agent that does the rest of the setup, installed with winget (Anthropic's own Windows installer only if winget cannot)."
if (Have "claude") {
  Write-Host "    claude already installed: $(claude --version)"
} elseif ($DryRun) {
  Write-Host "    [dry-run] would run: winget install --id Anthropic.ClaudeCode --source winget -e --accept-source-agreements --accept-package-agreements"
  Write-Host "    [dry-run] and only if that fails, Claude Code's official installer (claude.ai/install.ps1)"
} else {
  $via = $null
  if ((Have "winget") -and -not (Test-WingetBlocked)) {
    # The biggest download of the run, and the first thing a Windows operator watches (#727): say
    # when it started and what moving looks like, then let winget draw its own bar (Invoke-Winget).
    Write-Host "    installing Claude Code with winget, started $(Get-Date -Format t). The download bar below shows it moving."
    Write-Host "    On a slow connection this can take several minutes. A bar that stops for more than five means check the network."
    $wingetExit = Invoke-Winget @("install", "--id", "Anthropic.ClaudeCode", "--source", "winget", "-e", "--accept-source-agreements", "--accept-package-agreements", "--silent", "--disable-interactivity") -Optional
    Log "winget install Anthropic.ClaudeCode exited $wingetExit"
    # Non-zero also means "already installed"; what counts is whether claude resolves afterwards.
    Refresh-Path
    if (-not (Have "claude")) { $found = Find-WingetClaude; if ($found) { Add-UserPath $found } }
    if (Have "claude") { $via = "winget" } else { Write-Host "    winget did not leave a working claude (exit $wingetExit); trying Anthropic's installer instead." }
  } else {
    Write-Host "    winget is not available here (missing, or blocked by company policy); using Anthropic's installer instead."
  }
  if (-not $via) {
    # It throws on a failed download (the 2026-10-17 lock); catch it so the run ends in Fail's message.
    # It shows no download progress of its own, so say when it started and that quiet is expected.
    Write-Host "    running Anthropic's installer, started $(Get-Date -Format t). It downloads Claude Code with nothing on screen; on a slow connection that can take several minutes."
    try { Invoke-RestMethod https://claude.ai/install.ps1 | Invoke-Expression } catch { Log "install.ps1 failed: $_"; Write-Host "    Anthropic's installer failed: $_" }
    Refresh-Path
    # Claude Code's installer puts claude.exe in ~\.local\bin and leaves adding that to PATH to
    # the person, through System Properties (measured 2026-10-10). Done here, for the User PATH, so
    # a new window finds `claude` and nobody has to edit environment variables by hand.
    $localBin = Join-Path $HOME ".local\bin"
    if (Test-Path (Join-Path $localBin "claude.exe")) { Add-UserPath $localBin }
    if (Have "claude") { $via = "Anthropic's installer (claude.ai/install.ps1)" }
  }
  if (-not $via -and $script:WingetBlocked) { Stop-WingetBlocked "Claude Code: winget blocked and Anthropic's installer left no claude" }
  if (-not $via) { Fail "Claude Code did not install: neither winget nor Anthropic's installer left 'claude' on PATH." }
  Write-Host "    claude installed with $($via): $(claude --version)"
  Log "Claude Code installed via $via"
}

# Claude Desktop, so the setup can move out of this terminal as soon as the terminal-only part is
# done. Its Code tab runs the same Claude Code, and it has a built-in browser (the Browser pane)
# the agent can click and type in; computer use treats browsers as view-only, so without it every
# web step of the setup (Google Cloud's console, a sign-in) came back to the operator as a click
# list. Gary, 2026-10-25, live during a Windows install whose agent told the operator the app
# "isn't part of this install": "we have to move to the claude app asap after the terminal shit -
# CLAUDE DESKTOP APP - and it should be auto downloaded". winget's Anthropic.Claude is the MSIX
# Anthropic publishes at downloads.claude.ai (x64 and ARM64), the package family below.
# NEVER fatal: Claude Code is what the setup needs to start, and a missing app is said plainly
# with the download page, not a failed install.
$ClaudeDesktopFamily = "Claude_pzs8sxrjxfjjc"
$ClaudeDesktopDownload = "https://claude.com/download"
function Have-ClaudeDesktop {
  try {
    if (Get-AppxPackage -Name "Claude" -ErrorAction SilentlyContinue | Where-Object { $_.PackageFamilyName -eq $ClaudeDesktopFamily }) { return $true }
  } catch { }
  # The installer before the MSIX put the app in the user's own AppData.
  return (Test-Path (Join-Path $env:LOCALAPPDATA "AnthropicClaude\claude.exe"))
}
Step "Claude Desktop (where the rest of the setup happens)" "the Claude app. Its Code tab is where Supersuit runs from the end of this setup on, with a built-in browser your agent can work in. Installed with winget."
if (Have-ClaudeDesktop) {
  Write-Host "    Claude Desktop already installed"
} elseif ($DryRun) {
  Write-Host "    [dry-run] would run: winget install --id Anthropic.Claude --source winget --exact"
  Write-Host "    [dry-run] and if that fails, say so and carry on (download page: $ClaudeDesktopDownload)"
} else {
  Write-Host "    installing Claude Desktop with winget, started $(Get-Date -Format t). The download bar below shows it moving."
  $desktopExit = "not run"
  if (-not (Have "winget")) { $desktopExit = "winget is not available" }
  else { try { $desktopExit = Invoke-Winget @("install", "--id", "Anthropic.Claude", "--source", "winget", "--exact", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity") -Optional } catch { $desktopExit = "error: $_" } }
  if ($desktopExit -eq "blocked") { $desktopExit = "blocked by company policy" }
  Log "winget install Anthropic.Claude exited $desktopExit"
  if (Have-ClaudeDesktop) {
    Write-Host "    Claude Desktop installed"
    Log "Claude Desktop installed via winget"
  } else {
    Write-Host "    Claude Desktop did not install (winget: $desktopExit). The setup carries on without it for now."
    Write-Host "    Before the end of setup, install it from $ClaudeDesktopDownload ; your agent will remind you."
    Log "Claude Desktop NOT installed (winget: $desktopExit); continuing"
  }
}

Step "The install skill" "the written instructions the agent follows for the rest of the setup: one text file at $InstallSkillFile."
if ($DryRun) {
  Write-Host "    [dry-run] would fetch the install skill"
} else {
  $fetched = $null; $lastError = ""
  foreach ($u in $InstallSkillUrls) {
    try { Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $InstallSkillFile -ErrorAction Stop; $fetched = $u; break }
    catch {
      $lastError = $_.Exception.Message
      $loc = $null
      try { $loc = $_.Exception.Response.Headers["Location"] } catch { }
      if ($loc) {
        try { Invoke-WebRequest -UseBasicParsing -Uri $loc -OutFile $InstallSkillFile -ErrorAction Stop; $fetched = $loc; break }
        catch { $lastError = $_.Exception.Message }
      }
      Log "install skill fetch failed at ${u}: $lastError"
    }
  }
  if (-not $fetched) { Fail "could not fetch the install skill from $($InstallSkillUrls -join ' or ') ($lastError)" }
  $InstallSkillUrl = $fetched
  $head = (Get-Content $InstallSkillFile -TotalCount 20) -join "`n"
  # Either name: the file served at the new path still calls itself install-freedom-windows (supersuit-dev#3353).
  if ($head -notmatch "install-(freedom|supersuit)") {
    Remove-Item $InstallSkillFile -ErrorAction SilentlyContinue
    Fail "the URL returned something that is not the install skill: $InstallSkillUrl"
  }
  Write-Host "    fetched ($((Get-Content $InstallSkillFile).Count) lines)"
}

Write-Host ""
Write-Host "=================================================="
Write-Host "  Foundation ready."
foreach ($c in @("node", "git", "python3", "claude")) { Write-Host ("    {0,-12}{1}" -f $c, $(if (Have $c) { "ok" } else { "MISSING" })) }
Write-Host ("    {0,-12}{1}" -f "Claude app", $(if (Have-ClaudeDesktop) { "ok" } else { "not yet (install from $ClaudeDesktopDownload)" }))
Write-Host ""
Write-Host "  Everything else is done by your agent, which can see what"
Write-Host "  actually happens on this machine and ask you when something"
Write-Host "  is not what it expected. The first launch opens a browser so"
Write-Host "  you can sign in."
Write-Host ""
Write-Host "  It starts here in the terminal for a few steps, then moves you"
Write-Host "  into the Claude app (its Code tab), where it has its own"
Write-Host "  browser and finishes the setup with you."
Write-Host "=================================================="
Log "=== foundation complete, handing off ==="

if ($NoLaunch -or $DryRun) {
  Write-Host ""
  Write-Host "  Not launching. When you are ready, run:"
  Write-Host ""
  Write-Host "    $(Handoff-Command)"
  exit 0
}
& claude --permission-mode (Supersuit-Mode) $HandoffPrompt
