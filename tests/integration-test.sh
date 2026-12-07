#!/usr/bin/env bash
#
# Integration test for the dotfiles installer.
# (Approach borrowed from venkatamutyala/dotfiles, which this repo was forked from.)
#
# Runs the real installer end-to-end against the local checkout and asserts what a
# fresh VM should end up with, plus a regression check for every bug that has
# reached a VM so far.
#
# Designed to run as root inside a fresh Debian container with the repo mounted
# read-only at /repo -- see tests/run-in-docker.sh and the CI workflow. It uses a
# throwaway $HOME and stubs `claude` and `gh`, so it downloads no Claude binary,
# needs no credentials and never touches real dotfiles.
#
# Env:
#   REPO   path to the repo checkout (default: /repo)

set -euo pipefail

REPO="${REPO:-/repo}"
export DEBIAN_FRONTEND=noninteractive
export TERM="${TERM:-xterm}"
HOME="$(mktemp -d)"; export HOME
WORK="$(mktemp -d)"
unset TMUX CLAUDECODE GH_PAT GITHUB_TOKEN BROWSER

note() { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }
check() { local what="$1"; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }

note "Install prerequisites (zsh git curl tmux vim jq)"
apt-get update -qq
apt-get install -y -qq zsh git curl ca-certificates tmux vim jq bsdutils >/dev/null
printf 'using: '; zsh --version; printf 'using: '; tmux -V

note "Static checks"
for f in install claude-memory-sync zshrc fernandoataoldotcom-functions.zsh; do
  check "zsh -n parses $f" zsh -n "$REPO/$f"
done
check "claude-settings.json is valid JSON" jq -e . "$REPO/claude-settings.json" >/dev/null
check "vscode-machine-settings.json is valid JSON" jq -e . "$REPO/vscode-machine-settings.json" >/dev/null
r_tag="$(env -u REPO_RAW DOTFILES_REF='v9.9.9-test' DOTFILES_RESOLVE_ONLY=1 zsh "$REPO/install" 2>/dev/null | grep '^REPO_RAW=')"
[ "$r_tag" = "REPO_RAW=https://raw.githubusercontent.com/fernandoataoldotcom/github_dotfiles/v9.9.9-test" ] \
  && pass "DOTFILES_REF resolves REPO_RAW to that tag's raw URL" || fail "tag resolution wrong: $r_tag"
r_ovr="$(REPO_RAW="file://$REPO" DOTFILES_REF='v1' DOTFILES_RESOLVE_ONLY=1 zsh "$REPO/install" 2>/dev/null | grep '^REPO_RAW=')"
[ "$r_ovr" = "REPO_RAW=file://$REPO" ] \
  && pass "explicit REPO_RAW overrides DOTFILES_REF" || fail "REPO_RAW override failed: $r_ovr"
[ ! -e "$HOME/.oh-my-zsh" ] && pass "dry run made no changes" || fail "DOTFILES_RESOLVE_ONLY installed something"

note "Version selection (default newest tag, rollback escape hatches)"
newest="$(git ls-remote --tags --refs https://github.com/fernandoataoldotcom/github_dotfiles | awk -F/ '{print $NF}' | sort -rV | head -1)"
# With a terminal and nothing typed: must not wait for a menu (stdin is /dev/null, so
# a prompt would block until the timeout).
r_def="$(cd "$WORK" && timeout 60 script -qec "DOTFILES_RESOLVE_ONLY=1 zsh '$REPO/install'" /dev/null </dev/null | tr -d '\r' | grep '^REPO_RAW=' || true)"
[ "$r_def" = "REPO_RAW=https://raw.githubusercontent.com/fernandoataoldotcom/github_dotfiles/$newest" ] \
  && pass "with a terminal, installs the newest tag ($newest) without prompting" || fail "default resolution: '$r_def'"
DOTFILES_PICK=1 DOTFILES_RESOLVE_ONLY=1 zsh "$REPO/install" >/dev/null 2>&1 \
  && fail "DOTFILES_PICK without a terminal should refuse" || pass "DOTFILES_PICK without a terminal refuses instead of hanging"
# Rollback: the chosen tag's OWN installer must run, with REPO_RAW pointing at it.
raw="$WORK/raw"; mkdir -p "$raw/fernandoataoldotcom/github_dotfiles/v0.0.1-old"
printf '%s\n' 'print -r -- "OLD-INSTALLER REPO_RAW=$REPO_RAW ARGS=$*"' > "$raw/fernandoataoldotcom/github_dotfiles/v0.0.1-old/install"
out="$(DOTFILES_RAW_BASE="file://$raw" DOTFILES_REF=v0.0.1-old zsh "$REPO/install" 2>&1)"
grep -qx "OLD-INSTALLER REPO_RAW=file://$raw/fernandoataoldotcom/github_dotfiles/v0.0.1-old ARGS=" <<<"$out" \
  && pass "DOTFILES_REF=<tag> runs that tag's installer, pointed at that tag's files" || fail "rollback hand-over: $out"
out="$(DOTFILES_RAW_BASE="file://$raw" zsh -s -- v0.0.1-old < "$REPO/install" 2>&1)"
grep -q "^OLD-INSTALLER REPO_RAW=file://$raw/fernandoataoldotcom/github_dotfiles/v0.0.1-old" <<<"$out" \
  && pass "'zsh -s -- <tag>' does the same" || fail "positional rollback: $out"
DOTFILES_RAW_BASE="file://$raw" DOTFILES_REF=v9.9.9-missing zsh "$REPO/install" >/dev/null 2>&1 \
  && fail "a missing tag should abort" || pass "a tag that does not exist aborts before changing anything"
[ ! -e "$HOME/.oh-my-zsh" ] && pass "none of the above changed \$HOME" || fail "version-selection checks installed something"

note "Stub claude and gh; seed a fake memory remote"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/claude" <<'STUB'
#!/bin/sh
echo "$*" >> "$HOME/claude-calls.log"
case "$1 ${2:-}" in
  "auth status") echo '{"loggedIn": true}' ;;
  "--version ")  echo "0.0.0-stub (Claude Code)" ;;
esac
STUB
cat > "$HOME/.local/bin/gh" <<'STUB'
#!/bin/sh
echo "$*" >> "$HOME/gh-calls.log"
case "$1 ${2:-}" in
  "auth status") exit 0 ;;
  "config list") echo "clipboard=enabled" ;;
  "api user")    echo "${FAKE_GH_LOGIN:-ci-user}" ;;
  "auth token")  echo "${FAKE_GH_TOKEN:-gho_stub}" ;;
  "repo clone")  [ -z "${FAKE_CLONE_ERR:-}" ] || { echo "$FAKE_CLONE_ERR" >&2; exit 1; }
                 exec git clone -q "$FAKE_MEMORY_REMOTE" "$4" ;;
  "repo view")   echo PRIVATE ;;
esac
STUB
chmod +x "$HOME/.local/bin/claude" "$HOME/.local/bin/gh"
export PATH="$HOME/.local/bin:$PATH"
export FAKE_MEMORY_REMOTE="$WORK/memory-remote.git"
git init -q --bare -b main "$FAKE_MEMORY_REMOTE"
git config --global user.name null          # what `yolo` writes for a profile with no name
git config --global init.defaultBranch main

# What the VM image already puts in the VS Code machine settings; must survive the merge.
VSM="$HOME/.vscode-server/data/Machine/settings.json"
mkdir -p "${VSM%/*}"
echo '{"workbench.colorTheme": "Dark 2026", "security.workspace.trust.enabled": false}' > "$VSM"

note "Run the installer against the LOCAL checkout (no terminal attached)"
REPO_RAW="file://$REPO" zsh "$REPO/install" 2>&1 | tee "$WORK/install.log"

note "Post-install: shell, plugins, pins"
check "oh-my-zsh installed" test -d "$HOME/.oh-my-zsh"
omz_ref="$(grep -E '^OMZ_REF=' "$REPO/install" | head -1 | cut -d'"' -f2)"
[ "$(git -C "$HOME/.oh-my-zsh" rev-parse HEAD)" = "$omz_ref" ] \
  && pass "Oh-My-Zsh pinned at $omz_ref" || fail "Oh-My-Zsh not at pinned ref"
for p in zsh-syntax-highlighting zsh-autosuggestions you-should-use; do
  check "zsh plugin cloned: $p" test -d "$HOME/.oh-my-zsh/custom/plugins/$p/.git"
done
ysu_want="$(grep -oE 'YOU_SHOULD_USE_SHA="[0-9a-f]{40}"' "$REPO/install" | grep -oE '[0-9a-f]{40}')"
[ "$(git -C "$HOME/.oh-my-zsh/custom/plugins/you-should-use" rev-parse HEAD)" = "$ysu_want" ] \
  && pass "you-should-use verified at pinned SHA" || fail "you-should-use SHA mismatch"
for f in .zshrc .tmux.conf .tmux-cheatsheet.txt .vimrc .config/htop/htoprc .vim/autoload/plug.vim; do
  check "installed ~/$f" test -s "$HOME/$f"
done
tmux -L cfg -f "$HOME/.tmux.conf" new-session -d 'sleep 30' 2>"$WORK/tmux-cfg.err" \
  && [ ! -s "$WORK/tmux-cfg.err" ] && pass "tmux.conf loads without errors" || fail "tmux.conf: $(cat "$WORK/tmux-cfg.err")"
keys="$(tmux -L cfg list-keys -T prefix)"
grep -q 'prefix *N *command-prompt.*select-pane -T' <<<"$keys" && grep -q -- '-r -T prefix *o ' <<<"$keys" \
  && grep -q 'prefix *? *display-popup.*tmux-cheatsheet' <<<"$keys" \
  && pass "tmux: N names a pane, o repeats, ? opens the cheat sheet" || fail "tmux bindings missing"
[ "$(tmux -L cfg show -gv pane-border-status)" = top ] && pass "tmux: pane titles on the borders" || fail "pane-border-status not top"
[ "$(tmux -L cfg show -gv focus-events)" = on ] && pass "tmux: focus events reach programs" || fail "focus-events not on"
tmux -L cfg kill-server
zsh -ic 'echo interactive-ok' 2>/dev/null | grep -qx interactive-ok \
  && pass "interactive zsh loads cleanly with the new config" || fail "interactive zsh failed to load"

note "Post-install: Claude Code"
grep -qx 'install stable' "$HOME/claude-calls.log" \
  && pass "preinstalled claude is moved to the stable channel" || fail "installer did not run 'claude install stable'"
grep -q '^auth login' "$HOME/claude-calls.log" \
  && fail "installer tried to sign in although already signed in" || pass "sign-in skipped when already signed in"
s="$HOME/.claude/settings.json"
[ "$(jq -r .autoUpdatesChannel "$s")" = stable ] && pass "settings: autoUpdatesChannel=stable" || fail "autoUpdatesChannel not stable"
[ "$(jq -r .autoMemoryDirectory "$s")" = '~/.claude-memory/memory' ] && pass "settings: autoMemoryDirectory set" || fail "autoMemoryDirectory wrong"
[ "$(jq -r 'has("model")' "$s")" = false ] && pass "settings: no pinned model" || fail "settings pin a model"
for r in 'Read(~/.snowflake/**)' 'Edit(~/.snowflake/**)' 'Read(~/.ssh/**)' 'Edit(~/.ssh/**)' \
         'Read(~/.claude/.credentials.json)' 'Read(~/.git-credentials)' 'Bash(gh auth token)' \
         'Bash(gh auth token *)' 'Bash(kubectl *get *secret*)' 'Bash(kubectl *describe *secret*)'; do
  jq -e --arg r "$r" '.permissions.deny | index($r)' "$s" >/dev/null \
    && pass "settings: deny $r" || fail "settings: $r not denied"
done
for r in 'Read(//**/.env)' 'Edit(//**/.env)'; do
  jq -e --arg r "$r" '.permissions.ask | index($r)' "$s" >/dev/null \
    && pass "settings: ask before $r" || fail "settings: $r does not ask"
done
for h in SessionStart Stop SessionEnd; do
  jq -e --arg h "$h" '.hooks[$h][0].hooks[0].command | test("claude-memory-sync")' "$s" >/dev/null \
    && pass "settings: $h hook runs claude-memory-sync" || fail "$h hook missing"
done
check "claude-memory-sync installed and executable" test -x "$HOME/.local/bin/claude-memory-sync"
jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command | test("gitleaks-guard")' "$s" >/dev/null \
  && pass "settings: PreToolUse(Bash) hook runs the gitleaks guard" || fail "gitleaks PreToolUse hook missing"
check "gitleaks guard installed and executable" test -x "$HOME/.claude/hooks/gitleaks-guard.sh"
[ "$(jq -r .statusLine.command "$s")" = '"$HOME/.claude/statusline.sh"' ] && pass "settings: status line wired" || fail "statusLine not wired"
sl="$WORK/sl-repo"; git init -q -b feat/x "$sl"
out="$(jq -n --arg d "$sl" '{model: {display_name: "Opus"}, workspace: {current_dir: $d}, context_window: {used_percentage: 42.7}}' | "$HOME/.claude/statusline.sh")"
[ "$out" = "Opus | sl-repo (feat/x) | ctx 42%" ] && pass "status line: model | dir (branch) | ctx %" || fail "status line printed: $out"
out="$(jq -n '{model: {display_name: "Opus"}, workspace: {current_dir: "/tmp"}, context_window: {used_percentage: null}}' | "$HOME/.claude/statusline.sh")"
[ "$out" = "Opus | tmp" ] && pass "status line: no branch or ctx when absent" || fail "status line printed: $out"
grep -qx '@~/.claude-memory/context/preferences.md' "$HOME/.claude/CLAUDE.md" \
  && pass "personal ~/.claude/CLAUDE.md imports the shared preferences" || fail "~/.claude/CLAUDE.md missing or without the import"

note "Post-install: GitHub-dependent steps"
# Must come before the login, which starts at the first `auth status`.
clip_at="$(grep -nx 'config set clipboard disabled' "$HOME/gh-calls.log" | head -1 | cut -d: -f1 || true)"
status_at="$(grep -nx 'auth status' "$HOME/gh-calls.log" | head -1 | cut -d: -f1 || true)"
[ -n "$clip_at" ] && [ -n "$status_at" ] && [ "$clip_at" -lt "$status_at" ] \
  && pass "gh's clipboard copy of the login code is turned off before login" \
  || fail "gh clipboard copy not turned off before login (line ${clip_at:-none}, login at ${status_at:-none})"
[ "$(git config --global user.name)" = ci-user ] \
  && pass "git user.name 'null' repaired from the GitHub login" || fail "user.name is '$(git config --global user.name)'"
check "memory repo cloned to ~/.claude-memory" test -d "$HOME/.claude-memory/.git"
check "memory/ directory created" test -d "$HOME/.claude-memory/memory"
grep -qx 'MEMORY.md merge=union' "$HOME/.claude-memory/.gitattributes" \
  && pass "MEMORY.md is union-merged" || fail ".gitattributes missing"
grep -qx 'claude-code-version merge=union' "$HOME/.claude-memory/.gitattributes" \
  && pass "claude-code-version is union-merged" || fail "claude-code-version not union-merged"

note "Dependency check (silent unless something is missing)"
grep -q 'Missing tools on this VM.*kubectl' "$WORK/install.log" \
  && pass "reports kubectl as missing in this container" || fail "missing kubectl was not reported"
grep 'Missing tools on this VM' "$WORK/install.log" | grep -qE '(: |, )(vim|jq|gh)(,|$)' \
  && fail "reported a tool that is present" || pass "does not report tools that are present"
grep -q 'Install deps yourself' "$WORK/install.log" \
  && fail "old unconditional deps line is back" || pass "no unconditional deps line"

note "gitleaks guard (PreToolUse hook; docker stubbed)"
GUARD="$HOME/.claude/hooks/gitleaks-guard.sh"
gl="$WORK/gl"
# A fresh repo with one clean commit; the hook runs as if Claude's cwd were $gl.
fresh() { rm -rf "$gl" "$WORK/gl-remote.git"; git init -q "$gl"; git -C "$gl" config user.email ci@example.com
          echo base > "$gl/t.txt"; git -C "$gl" add t.txt; git -C "$gl" commit -q -m init; }
hook() { jq -n --arg c "$1" --arg d "$gl" '{tool_input: {command: $c}, cwd: $d}' | "$GUARD" 2>"$WORK/guard.err"; }
blocks()  { if hook "$1"; then fail "allowed: $1"; else pass "blocks: $1"; fi; }
allows()  { if hook "$1"; then pass "allows: $1"; else fail "blocked: $1 ($(cat "$WORK/guard.err"))"; fi; }
fresh; echo clean > "$gl/clean.txt"; git -C "$gl" add clean.txt
hook 'git commit -m x' && fail "committed without docker" \
  || { grep -q 'needs docker' "$WORK/guard.err" && pass "no docker: commit is blocked, not waved through" || fail "no-docker message: $(cat "$WORK/guard.err")"; }
# Without jq only git commits are blocked, not every Bash command (review finding).
nojq="$WORK/nojq"; mkdir -p "$nojq"; ln -sf "$(command -v cat)" "$nojq/cat"
jq -n '{tool_input: {command: "ls -la"}}' | PATH="$nojq" /bin/bash "$GUARD" 2>/dev/null \
  && pass "no jq: other commands still run" || fail "no jq: blocked a non-git command"
jq -n '{tool_input: {command: "git commit -m x"}}' | PATH="$nojq" /bin/bash "$GUARD" 2>/dev/null \
  && fail "no jq: a commit went through unscanned" || pass "no jq: commits are blocked"
# Stub gitleaks: any added line containing FAKE_SECRET is a finding at that line.
# `docker info` reads no stdin, so it exits 0 like a reachable daemon. DOCKER_DOWN=1
# makes every call exit 1, as the real CLI does when the daemon is unreachable.
stub_docker() {
cat > "$HOME/.local/bin/docker" <<'STUB'
#!/bin/sh
[ "${DOCKER_DOWN:-}" = 1 ] && { echo "failed to connect to the docker API" >&2; exit 1; }
n="$(LC_ALL=C awk '/FAKE_SECRET/ { print NR; exit }')"
[ -z "$n" ] && { echo '[]'; exit 0; }
echo "[{\"StartLine\": $n, \"RuleID\": \"fake-rule\"}]"; exit 1
STUB
chmod +x "$HOME/.local/bin/docker"
}
stub_docker
allows 'ls -la'
allows 'git commit -m x'
echo 'token=FAKE_SECRET' > "$gl/leak.txt"
allows 'git commit -m x'                     # untracked and not added: not committed
hook 'git add -A && git commit -m x' && fail "git add -A && commit with a secret was allowed" \
  || { grep -q 'leak.txt (fake-rule)' "$WORK/guard.err" && pass "add + commit: blocked, names the file and rule" || fail "block message: $(cat "$WORK/guard.err")"; }
mkdir -p "$gl/src"
blocks 'cd src && git add -A && cd .. && git commit -m x'
blocks 'git add -A && git -C . commit -m x'
git -C "$gl" add leak.txt
blocks "cd /tmp && git -C $gl commit -m x"
blocks 'true;git commit -m x'
blocks 'make||git commit -m x'
blocks '/usr/bin/git commit -m x'
blocks 'echo msg | git commit -F -'
blocks 'env GIT_EDITOR=true git commit'
blocks 'if true; then git commit -m x; fi'
blocks 'git --git-dir .git --work-tree . commit -m x'
fresh; echo 'token=FAKE_SECRET' >> "$gl/t.txt"
blocks 'git commit -m x t.txt'               # unstaged edit committed by path
blocks 'git commit -am x'
fresh; git init -q --bare "$WORK/gl-remote.git"; git -C "$gl" remote add origin "$WORK/gl-remote.git"
git -C "$gl" push -q origin HEAD:main 2>/dev/null
allows 'git push'
echo 'token=FAKE_SECRET' > "$gl/leak.txt"; git -C "$gl" add leak.txt; git -C "$gl" commit -q -m leak
blocks 'git push'
git -C "$gl" reset -q --hard HEAD~1; git -C "$gl" checkout -q --detach
echo 'token=FAKE_SECRET' > "$gl/leak.txt"; git -C "$gl" add leak.txt; git -C "$gl" commit -q -m detached
blocks 'git push origin HEAD:main'          # detached HEAD, not on any branch
git -C "$gl" tag v1; git -C "$gl" checkout -q -; git -C "$gl" reflog expire --expire=now --all
blocks 'git push origin v1'                 # tag outside every branch
fresh; echo 'token=FAKE_SECRET' > "$gl/leak.txt"; git -C "$gl" add leak.txt; git -C "$gl" commit -q -m leak
blocks "git push $WORK/elsewhere.git main"   # no remote configured, push to a URL
# One NUL byte makes git call a file binary and GNU grep print "binary file matches"
# instead of the lines: either one alone let a secret through unscanned.
fresh; printf 'token=FAKE_SECRET\n\000\n' > "$gl/nul.txt"
blocks 'git add -A && git commit -m x'       # untracked file, read by sed
git -C "$gl" add nul.txt
blocks 'git commit -m x'                     # staged binary file, read by git diff
git -C "$gl" commit -q -m nul; git init -q --bare "$WORK/gl-remote.git"; git -C "$gl" remote add origin "$WORK/gl-remote.git"
blocks 'git push'                            # unpushed binary file, read by git log
fresh; echo clean > "$gl/clean.txt"; git -C "$gl" add clean.txt
DOCKER_DOWN=1 hook 'git commit -m x' && fail "daemon down: commit went through" \
  || { grep -q 'daemon is not reachable' "$WORK/guard.err" && pass "daemon down: blocked as a scan that cannot run, not as a finding" || fail "daemon-down message: $(cat "$WORK/guard.err")"; }
rm "$HOME/.local/bin/docker"

note "zshrc regressions"
[ "$(zsh -ic 't -V' 2>/dev/null)" = "$(tmux -V)" ] \
  && pass "'t <args>' is plain tmux (v2.0.0 turned 't ls' into a new session)" || fail "'t -V' is not 'tmux -V'"
[ -n "$(zsh -ic 'cd /tmp' 2>/dev/null)" ] && pass "cd lists the directory for a human" || fail "cd no longer lists"
[ -z "$(CLAUDECODE=1 zsh -ic 'cd /tmp' 2>/dev/null)" ] \
  && pass "cd prints nothing inside Claude Code" || fail "cd lists inside Claude Code"
[ "$(zsh -ic 'cd /nonexistent-dir 2>/dev/null; echo $?' 2>/dev/null | tail -1)" = 1 ] \
  && pass "cd keeps its exit status" || fail "cd lost its exit status"

note "claude session colors"
# Seven live sessions use every color but cyan. A dead session that was cyan, and
# cyan quoted inside a message, must not count.
mkdir -p "$HOME/.claude/sessions" "$HOME/.claude/projects/p"
pids=()
for c in red blue green yellow purple orange pink; do
  sleep 300 & pids+=("$!")
  echo "{\"sessionId\":\"s-$c\"}" > "$HOME/.claude/sessions/$!.json"
  echo "{\"type\":\"agent-color\",\"agentColor\":\"$c\",\"sessionId\":\"s-$c\"}" > "$HOME/.claude/projects/p/s-$c.jsonl"
done
echo '{"type":"assistant","message":"set {\"type\":\"agent-color\",\"agentColor\":\"cyan\"}"}' >> "$HOME/.claude/projects/p/s-red.jsonl"
echo '{"sessionId":"s-dead"}' > "$HOME/.claude/sessions/999999.json"
echo '{"type":"agent-color","agentColor":"cyan","sessionId":"s-dead"}' > "$HOME/.claude/projects/p/s-dead.jsonl"
touch -d '2 hours ago' "$HOME"/.claude/projects/p/*.jsonl
picks="$(for i in 1 2 3 4 5; do zsh -ic '_claude_pick_color' 2>/dev/null; done | sort -u)"
[ "$picks" = cyan ] && pass "picks the one color no live session uses" || fail "picked: $picks"
zsh -ic '_claude_pick_color' 2>&1 >/dev/null | grep -q 'looks different' \
  && fail "warned with the internals intact" || pass "no warning when the internals look as expected"
zsh -ic 'claude' >/dev/null 2>&1
[ "$(tail -n 1 "$HOME/claude-calls.log")" = "/color cyan" ] && pass "bare claude starts with /color" || fail "bare claude ran: $(tail -n 1 "$HOME/claude-calls.log")"
# The stub records no color, as if Claude Code stopped writing agent-color entries.
zsh -ic '_claude_pick_color' 2>&1 >/dev/null | grep -q 'not in any transcript' \
  && pass "warns when the last launch's color never reached a transcript" || fail "no canary warning"
echo '{"type":"agent-color","agentColor":"cyan","sessionId":"s-new"}' > "$HOME/.claude/projects/p/s-new.jsonl"
zsh -ic '_claude_pick_color' 2>&1 >/dev/null | grep -q 'looks different' \
  && fail "canary warned after the color was recorded" || pass "canary clears once the color is recorded"
sleep 300 & pids+=("$!"); echo '{"id":"renamed"}' > "$HOME/.claude/sessions/$!.json"
zsh -ic '_claude_pick_color' 2>&1 >/dev/null | grep -q 'has no sessionId' \
  && pass "warns when a session file has no sessionId" || fail "no warning for a changed session file"
zsh -ic 'claude -p hi' >/dev/null 2>&1
[ "$(tail -n 1 "$HOME/claude-calls.log")" = "-p hi" ] && pass "claude with arguments passes through" || fail "claude -p ran: $(tail -n 1 "$HOME/claude-calls.log")"
CLAUDECODE=1 zsh -ic 'claude' >/dev/null 2>&1
[ -z "$(tail -n 1 "$HOME/claude-calls.log")" ] && pass "claude inside Claude Code gets no /color" || fail "inside Claude Code ran: $(tail -n 1 "$HOME/claude-calls.log")"
kill "${pids[@]}" 2>/dev/null || true
rm -rf "$HOME/.claude/sessions" "$HOME/.claude/projects/p" "$HOME/.cache/claude-session-color"

note "Shell hand-off under a terminal, script piped on stdin (as curl|zsh does)"
# The commands on script's stdin are typed into the pty and read by the shell the
# installer execs. v2.0.0 gave that shell /dev/tty as stdin, which tmux refuses.
# Keep them on ONE line: the shell reads a whole line before running it, but while
# tmux is attached it reads the pty too and can swallow a later line, leaving the
# shell waiting for an `exit` it never gets (flaked once on bookworm in CI).
tmux -L handoff new-session -d -s probe 'sleep 120'
printf '%s\n' 'tty > "$HOME/handoff-tty"; env | grep -E "^(REPO_RAW|REPO_SLUG|DOTFILES_[A-Z_]+|CLAUDE_CHANNEL|MEMORY_REPO)=" > "$HOME/handoff-env"; TERM=xterm tmux -L handoff attach -t probe \; detach-client >/dev/null 2>"$HOME/handoff-tmux-err"; echo $? > "$HOME/handoff-tmux-rc"; exit' \
  | timeout 600 script -qec "cat '$REPO/install' | REPO_RAW='file://$REPO' DOTFILES_REF=v0.0.0-test DOTFILES_PICK=1 zsh" /dev/null >"$WORK/handoff.log" 2>&1 \
  || { tail -20 "$WORK/handoff.log"; fail "installer under a terminal did not finish"; }
tmux -L handoff kill-server 2>/dev/null || true
case "$(cat "$HOME/handoff-tty" 2>/dev/null)" in
  /dev/pts/*) pass "handed-off shell has the real terminal on stdin ($(cat "$HOME/handoff-tty"))" ;;
  *) fail "handed-off shell stdin is '$(cat "$HOME/handoff-tty" 2>/dev/null)'" ;;
esac
[ "$(cat "$HOME/handoff-tmux-rc" 2>/dev/null)" = 0 ] \
  && pass "tmux attaches from the handed-off shell" || fail "tmux failed: $(cat "$HOME/handoff-tmux-err" 2>/dev/null)"
# The installer runs with REPO_RAW (and, for a tag, DOTFILES_REF) set. If the shell it hands
# over to keeps them, every later `curl ... | zsh` from that shell honors REPO_RAW as an
# explicit override and reinstalls the same old tag (v2.8.0 stayed after v2.9.0 shipped).
# DOTFILES_REF and DOTFILES_PICK are set too (REPO_RAW makes the installer ignore them), so
# the check covers every knob, not only the one that bit us.
[ -e "$HOME/handoff-env" ] && [ ! -s "$HOME/handoff-env" ] \
  && pass "handed-off shell does not inherit the installer's settings (REPO_RAW, DOTFILES_*, ...)" \
  || fail "handed-off shell inherited: $(cat "$HOME/handoff-env" 2>/dev/null || echo 'no probe output')"

note "VS Code machine settings"
[ "$(jq -r '."workbench.secondarySideBar.defaultVisibility"' "$VSM")" = hidden ] \
  && pass "chat sidebar hidden by default" || fail "defaultVisibility is not hidden: $(cat "$VSM")"
[ "$(jq -r '."workbench.colorTheme"' "$VSM")" = "Dark 2026" ] && [ "$(jq -r '."security.workspace.trust.enabled"' "$VSM")" = false ] \
  && pass "keys already in the file are kept" || fail "existing VS Code settings lost: $(cat "$VSM")"
ls "$HOME"/.dotfiles-backup-*/.vscode-server/data/Machine/settings.json >/dev/null 2>&1 \
  && pass "original VS Code settings backed up" || fail "VS Code settings not backed up"

note "Idempotency and backups"
before="$(sha256sum "$HOME/.zshrc" "$HOME/.claude/settings.json" "$VSM")"
REPO_RAW="file://$REPO" zsh "$REPO/install" >/dev/null 2>&1 || fail "re-run failed"
[ "$before" = "$(sha256sum "$HOME/.zshrc" "$HOME/.claude/settings.json" "$VSM")" ] \
  && pass "re-run leaves ~/.zshrc, settings.json and VS Code settings identical" || fail "re-run changed config files"
ls -d "$HOME"/.dotfiles-backup-* >/dev/null 2>&1 && pass "timestamped backup directory created" || fail "no backup directory"
check "re-run keeps the memory clone" test -d "$HOME/.claude-memory/.git"
printf '{\n  // a comment makes this JSONC\n  "editor.fontSize": 14,\n}\n' > "$VSM"; jsonc="$(sha256sum "$VSM")"
REPO_RAW="file://$REPO" zsh "$REPO/install" >"$WORK/jsonc.log" 2>&1 || fail "re-run with JSONC VS Code settings failed"
[ "$jsonc" = "$(sha256sum "$VSM")" ] && grep -q "is not plain JSON" "$WORK/jsonc.log" \
  && pass "JSONC VS Code settings left alone, with a warning" || fail "JSONC VS Code settings were changed or not warned about"

note "Older refs without the newer files"
# A ref from before claude-memory-sync / claude-CLAUDE.md existed must install with a
# warning for each, never claim it fetched them, and never chmod a missing file.
old_ref="$WORK/old-ref"; mkdir -p "$old_ref"
for f in zshrc fernandoataoldotcom-functions.zsh tmux.conf htoprc vimrc claude-settings.json; do cp "$REPO/$f" "$old_ref/"; done
mv "$HOME/.local/bin/claude-memory-sync" "$WORK/claude-memory-sync.saved"
REPO_RAW="file://$old_ref" zsh "$REPO/install" >"$WORK/old-ref.log" 2>&1 \
  && pass "install from a ref without the new files completes" || { tail -5 "$WORK/old-ref.log"; fail "install from an older ref aborted"; }
grep -q 'claude-memory-sync is not in this ref' "$WORK/old-ref.log" && grep -q 'claude-CLAUDE.md is not in this ref' "$WORK/old-ref.log" \
  && pass "warns about each missing file" || fail "missing-file warnings absent: $(grep -i warn "$WORK/old-ref.log")"
grep -qE 'fetched: .*(claude-memory-sync|CLAUDE\.md)' "$WORK/old-ref.log" \
  && fail "logged 'fetched' for a file that was not fetched" || pass "does not log 'fetched' for missing files"
grep -q 'chmod' "$WORK/old-ref.log" && fail "chmod ran against a missing file" || pass "no chmod against a missing file"
mv "$WORK/claude-memory-sync.saved" "$HOME/.local/bin/claude-memory-sync"
REPO_RAW="file://$REPO" zsh "$REPO/install" >/dev/null 2>&1 || fail "reinstall from the checkout failed"

note "A failed memory clone says why"
mv "$HOME/.claude-memory" "$WORK/memory.saved"
not_found="GraphQL: Could not resolve to a Repository with the name 'fernandoataoldotcom/claude-memory'. (repository)"
# memory_clone_fails <log> <env...>: run the installer with a failing clone.
memory_clone_fails() {
  local log="$WORK/$1"; shift
  env -u GH_TOKEN -u GITHUB_TOKEN "$@" REPO_RAW="file://$REPO" zsh "$REPO/install" >"$log" 2>&1 || fail "installer aborted on a failed memory clone ($log)"
}
hints='gh repo create|fine-grained token|GH_TOKEN|signed in as'
memory_clone_fails pat.log FAKE_CLONE_ERR="$not_found" FAKE_GH_TOKEN=github_pat_stub
grep -q 'Could not resolve' "$WORK/pat.log" && grep -q 'fine-grained token' "$WORK/pat.log" && grep -q '&& gh auth login' "$WORK/pat.log" \
  && ! grep -q 'gh repo create' "$WORK/pat.log" \
  && pass "fine-grained token: clone error shown, re-login hint (gh auth login without yolo)" || fail "fine-grained token hint wrong: $(grep WARN "$WORK/pat.log")"
memory_clone_fails pat-net.log FAKE_CLONE_ERR="fatal: unable to access: Connection reset" FAKE_GH_TOKEN=github_pat_stub
grep -q 'Connection reset' "$WORK/pat-net.log" && ! grep -qE "$hints" "$WORK/pat-net.log" \
  && pass "fine-grained token, network failure: error shown, no hint" || fail "network failure got a hint: $(grep WARN "$WORK/pat-net.log")"
memory_clone_fails env.log FAKE_CLONE_ERR="$not_found" GH_TOKEN=github_pat_stub
grep -q 'GH_TOKEN/GITHUB_TOKEN' "$WORK/env.log" && ! grep -qE 'gh repo create|fine-grained token' "$WORK/env.log" \
  && pass "token from GH_TOKEN: told to unset it" || fail "GH_TOKEN hint wrong: $(grep WARN "$WORK/env.log")"
memory_clone_fails account.log FAKE_CLONE_ERR="$not_found"
grep -q 'signed in as ci-user' "$WORK/account.log" && ! grep -q 'gh repo create' "$WORK/account.log" \
  && pass "other account: wrong-account hint, no 'create it'" || fail "other-account hint wrong: $(grep WARN "$WORK/account.log")"
memory_clone_fails missing.log FAKE_CLONE_ERR="$not_found" FAKE_GH_LOGIN=fernandoataoldotcom
grep -q 'gh repo create' "$WORK/missing.log" && ! grep -qE 'fine-grained token|GH_TOKEN|signed in as' "$WORK/missing.log" \
  && pass "missing repo: 'create it' hint shown" || fail "missing repo hint wrong: $(grep WARN "$WORK/missing.log")"
rm -rf "$HOME/.claude-memory"; mv "$WORK/memory.saved" "$HOME/.claude-memory"

note "claude-memory-sync: two VMs, one remote"
SYNC="$HOME/.local/bin/claude-memory-sync"
stub_docker   # push secret-scans first
A="$HOME/.claude-memory"; B="$WORK/vmB"
git clone -q "$FAKE_MEMORY_REMOTE" "$B" 2>/dev/null; mkdir -p "$B/memory"
cp "$A/.gitattributes" "$B/.gitattributes"
echo '- a' > "$A/memory/MEMORY.md"; echo a > "$A/memory/a.md"
CLAUDE_MEMORY_DIR="$A" "$SYNC" push
[ "$(git -C "$FAKE_MEMORY_REMOTE" rev-list --count main)" = 1 ] \
  && pass "first push to an empty remote" || fail "first push did not reach the remote"
echo '- b' > "$B/memory/MEMORY.md"; echo b > "$B/memory/b.md"
out="$(CLAUDE_MEMORY_DIR="$B" "$SYNC" pull)"; CLAUDE_MEMORY_DIR="$B" "$SYNC" push
[ -z "$out" ] && pass "pull prints nothing on stdout" || fail "pull printed: $out"
CLAUDE_MEMORY_DIR="$A" "$SYNC" pull
[ "$(sort "$A/memory/MEMORY.md" | tr '\n' ' ')" = '- a - b ' ] \
  && pass "concurrent MEMORY.md edits merge without conflict" || fail "MEMORY.md is: $(cat "$A/memory/MEMORY.md")"
check "the other VM's memory arrives" test -f "$A/memory/b.md"
echo c > "$A/memory/c.md"; CLAUDE_MEMORY_DIR="$A" "$SYNC" push-async
for _ in $(seq 20); do git -C "$FAKE_MEMORY_REMOTE" cat-file -e main:memory/c.md 2>/dev/null && break; sleep 0.5; done
git -C "$FAKE_MEMORY_REMOTE" cat-file -e main:memory/c.md 2>/dev/null \
  && pass "push-async pushes in the background" || fail "push-async did not push"
[ -z "$(CLAUDE_MEMORY_DIR="$WORK/absent" "$SYNC" start)" ] && pass "no clone: silent no-op" || fail "printed without a clone"

note "claude-memory-sync: commits name their surface"
cs() { git -C "$1" log -1 --format='%an|%cn|%s' -- "memory/$2"; }
me="$(git -C "$A" log -1 --format=%an -- memory/c.md)"   # the identity A committed with before
echo e > "$A/memory/e.md"; CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" "$SYNC" pull
[[ "$(cs "$A" e.md)" == "$me|Claude Code|Code: memory: "* ]] \
  && pass "Code: author unchanged, committer 'Claude Code', subject 'Code: memory: ...'" || fail "Code commit: $(cs "$A" e.md)"
echo f > "$B/memory/f.md"; CLAUDE_MEMORY_SURFACE=UI CLAUDE_MEMORY_DIR="$B" "$SYNC" push
[[ "$(cs "$B" f.md)" == "Claude UI|Claude UI|UI: memory: "* ]] \
  && pass "UI: authors its own commit as 'Claude UI', subject 'UI: memory: ...'" || fail "UI commit: $(cs "$B" f.md)"
CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" "$SYNC" push
[ "$(git -C "$A" rev-list --count '@{u}..HEAD')" = 0 ] && [[ "$(cs "$A" e.md)" == "$me|Claude Code|Code: "* ]] \
  && pass "rebased onto the other VM's push: the committer name survives" || fail "after rebase: $(cs "$A" e.md)"
hk="$(jq -r '.hooks[][].hooks[].command | select(test("claude-memory-sync"))' "$HOME/.claude/settings.json")"
[ -n "$hk" ] && ! grep -qv '^CLAUDE_MEMORY_SURFACE=Code ' <<<"$hk" \
  && pass "every claude-memory-sync hook sets CLAUDE_MEMORY_SURFACE=Code" || fail "a hook runs claude-memory-sync without the surface: $hk"
for v in "" Chat; do
  echo "g$v" > "$A/memory/g$v.md"
  err="$(CLAUDE_MEMORY_SURFACE="$v" CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>&1 >/dev/null)"
  [[ "$(cs "$A" "g$v.md")" == "$me|$me|memory: "* ]] && grep -q 'not Code, UI or Duet' <<<"$err" \
    && pass "surface '${v:-unset}': commits as before (memory kept) and warns" || fail "surface '${v:-unset}': $(cs "$A" "g$v.md") / $err"
done
err="$(CLAUDE_MEMORY_DIR="$A" "$SYNC" pull 2>&1 >/dev/null)"
grep -q 'not Code, UI or Duet' <<<"$err" \
  && pass "no surface, nothing to commit: still warns (a rebase re-commits local commits)" || fail "no warning without a commit: $err"
mkdir -p "$WORK/novcs"; out="$(cd "$WORK/novcs" && CLAUDE_MEMORY_DIR="$A" "$SYNC" start 2>/dev/null)"
grep -q 'not Code, UI or Duet.*Tell the user' <<<"$out" \
  && pass "start without a surface tells the session (push-async hides stderr)" || fail "start printed: $out"

note "claude-memory-sync: secret scan and failed syncs"
FA="$A/.git/claude-memory-sync-failed"; FB="$B/.git/claude-memory-sync-failed"
[ "$(grep -m1 '^GITLEAKS_IMAGE=' "$REPO/claude-gitleaks-guard")" = "$(grep -m1 '^GITLEAKS_IMAGE=' "$REPO/claude-memory-sync")" ] \
  && pass "sync and guard pin the same gitleaks image" || fail "the two gitleaks pins differ"
CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null; before="$(git -C "$FAKE_MEMORY_REMOTE" rev-parse main)"
# A NUL byte makes git treat the file as binary: the scan must still see its lines.
printf 'token=FAKE_SECRET\n\000\n' > "$A/memory/leak.md"; echo fine > "$A/memory/fine.md"
CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null
[ "$(git -C "$FAKE_MEMORY_REMOTE" rev-parse main)" = "$before" ] && grep -q 'gitleaks found a secret.*(in: memory/leak.md)' "$FA" \
  && pass "secret in memory (in a file git calls binary): push held, only that file named" || fail "secret push: $(cat "$FA" 2>/dev/null)"
url="$(git -C "$A" remote get-url origin)"; git -C "$A" remote set-url origin "$WORK/offline.git"
CLAUDE_MEMORY_DIR="$A" "$SYNC" pull 2>/dev/null
grep -q '^push held: gitleaks' "$FA" && pass "a failed pull does not overwrite a held secret" || fail "held secret overwritten: $(cat "$FA")"
git -C "$A" remote set-url origin "$url"
out="$(cd "$WORK/novcs" && CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" "$SYNC" start 2>/dev/null)"
grep -q 'WARNING: memory is not syncing.*Tell the user.*gitleaks found a secret' <<<"$out" \
  && pass "start reports the held push to the session" || fail "start printed: $out"
[ -s "$FA" ] && pass "a successful pull does not clear a held push" || fail "pull cleared the held push"
rm "$A/memory/leak.md"; git -C "$A" reset -q --soft '@{u}'   # the fix the message gives
CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null
if git -C "$FAKE_MEMORY_REMOTE" log -p --text main | grep -q FAKE_SECRET; then fail "the secret reached the remote"; fi
[ ! -e "$FA" ] && [ "$(git -C "$A" rev-list --count '@{u}..HEAD')" = 0 ] \
  && pass "after the documented fix: pushed without the secret, warning cleared" || fail "after the fix: $(cat "$FA" 2>/dev/null)"
echo h > "$A/memory/h.md"; before="$(git -C "$FAKE_MEMORY_REMOTE" rev-parse main)"
rm "$HOME/.local/bin/docker"; CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null
[ "$(git -C "$FAKE_MEMORY_REMOTE" rev-parse main)" = "$before" ] && grep -q 'needs docker, which is not installed' "$FA" \
  && pass "no docker: push held, not sent unscanned" || fail "no docker: $(cat "$FA" 2>/dev/null)"
stub_docker; DOCKER_DOWN=1 CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null
[ "$(git -C "$FAKE_MEMORY_REMOTE" rev-parse main)" = "$before" ] && grep -q 'daemon is not reachable' "$FA" \
  && pass "daemon down: push held as a scan that cannot run, not as a finding" || fail "daemon down: $(cat "$FA" 2>/dev/null)"
CLAUDE_MEMORY_DIR="$A" "$SYNC" push 2>/dev/null
git -C "$FAKE_MEMORY_REMOTE" cat-file -e main:memory/h.md && [ ! -e "$FA" ] \
  && pass "docker back: pushed, warning cleared" || fail "docker back: $(cat "$FA" 2>/dev/null)"
echo one > "$A/memory/conf.md"; CLAUDE_MEMORY_DIR="$A" "$SYNC" push; CLAUDE_MEMORY_DIR="$B" "$SYNC" pull
echo A2 > "$A/memory/conf.md"; CLAUDE_MEMORY_DIR="$A" "$SYNC" push
echo B2 > "$B/memory/conf.md"; CLAUDE_MEMORY_DIR="$B" "$SYNC" push 2>/dev/null
grep -q "rebase onto the remote failed.*CONFLICT.*pull --rebase', resolve the conflict" "$FB" \
  && pass "conflicting edits on two VMs: recorded with git's reason and how to fix it" || fail "conflict: $(cat "$FB" 2>/dev/null)"
git -C "$B" fetch -q; git -C "$B" reset -q --hard '@{u}'; CLAUDE_MEMORY_DIR="$B" "$SYNC" push 2>/dev/null
[ ! -e "$FB" ] && pass "nothing left to push: warning cleared" || fail "warning stayed: $(cat "$FB")"
url="$(git -C "$B" remote get-url origin)"; git -C "$B" remote set-url origin "$WORK/offline.git"
CLAUDE_MEMORY_DIR="$B" "$SYNC" pull 2>/dev/null; grep -q '^pull failed, using the local copy' "$FB" \
  && pass "offline pull: recorded" || fail "offline pull: $(cat "$FB" 2>/dev/null)"
git -C "$B" remote set-url origin "$url"; CLAUDE_MEMORY_DIR="$B" "$SYNC" pull 2>/dev/null
[ ! -e "$FB" ] && pass "the next successful pull clears a pull failure" || fail "stale pull warning: $(cat "$FB")"
git init -q --bare "$WORK/empty-remote.git"; git clone -q "$WORK/empty-remote.git" "$WORK/vmC" 2>/dev/null
CLAUDE_MEMORY_DIR="$WORK/vmC" "$SYNC" pull 2>/dev/null
[ ! -e "$WORK/vmC/.git/claude-memory-sync-failed" ] && pass "empty remote, no upstream yet: no warning" || fail "empty remote warned: $(cat "$WORK/vmC/.git/claude-memory-sync-failed")"

note "claude-memory-sync: Claude Code version check"
vbin="$WORK/vbin"; mkdir -p "$vbin" "$WORK/novcs"
printf '#!/bin/sh\necho "$FAKE_CLAUDE_VERSION (Claude Code)"\n' > "$vbin/claude"; chmod +x "$vbin/claude"
vstart() { (cd "$WORK/novcs" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION="$1" CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" "$SYNC" start); }
rm -f "$A/claude-code-version"
[ -z "$(vstart 2.1.300)" ] && [ "$(cat "$A/claude-code-version")" = 2.1.300 ] \
  && pass "first run records the version silently" || fail "first run: $(cat "$A/claude-code-version" 2>/dev/null)"
[ -z "$(vstart 2.1.300)" ] && pass "same version: silent" || fail "same version printed"
out="$(vstart 2.1.310)"
grep -q 'updated from 2.1.300 to 2.1.310' <<<"$out" && [ "$(cat "$A/claude-code-version")" = 2.1.310 ] \
  && pass "newer version: asks for a changelog check and records it" || fail "newer version: $out"
[ -z "$(vstart 2.1.305)" ] && [ "$(cat "$A/claude-code-version")" = 2.1.310 ] \
  && pass "older version (a VM not yet updated): silent, keeps the newest" || fail "older version changed the record"
[ -z "$(vstart 2.1.310)" ] && pass "after reporting, silent again" || fail "reported the same update twice"
out="$(cd "$WORK/novcs" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION=2.1.315 CLAUDE_CODE_SESSION_ATTENDED=0 CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" "$SYNC" start)"
[ -z "$out" ] && [ "$(cat "$A/claude-code-version")" = 2.1.310 ] \
  && pass "headless session (claude -p): no alert, version left for a person" || fail "headless run consumed the alert: $out"
CLAUDE_MEMORY_DIR="$A" "$SYNC" push; CLAUDE_MEMORY_DIR="$B" "$SYNC" pull
(cd "$WORK/novcs" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION=2.1.320 CLAUDE_MEMORY_DIR="$A" "$SYNC" start >/dev/null)
(cd "$WORK/novcs" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION=2.1.330 CLAUDE_MEMORY_DIR="$B" "$SYNC" start >/dev/null)
CLAUDE_MEMORY_DIR="$A" "$SYNC" push; CLAUDE_MEMORY_DIR="$B" "$SYNC" push
[ "$(git -C "$B" rev-list --count '@{u}..HEAD')" = 0 ] && ! git -C "$B" status --porcelain | grep -q . \
  && pass "two VMs recording different versions at once: no conflict, both pushed" || fail "version file conflict blocked the push"
[ -z "$(vstart 2.1.330)" ] && pass "after the merge, the newest version (2.1.330) counts" || fail "merged version file misread: $(cat "$A/claude-code-version")"

note "claude-memory-sync: project notes"
ws="$WORK/ws"
mk() { git init -q "$ws/$1"; git -C "$ws/$1" remote add origin "$2"; }
mk website                          https://github.com/GlueOps-marketing/website.git
mk lead-capture                     https://github.com/glueops-marketing/lead-capture.git
mk tenant/deployment-configurations git@github.com:tenant-glueops/deployment-configurations.git
mk a/b/too-deep                     https://github.com/x/too-deep.git
mkdir -p "$A/projects/glueops-marketing" "$A/projects/tenant-glueops"
printf '# website\n\nwebsite notes\nwebsite detail\n' > "$A/projects/glueops-marketing/website.md"
printf 'deploy notes\ndeploy detail\n' > "$A/projects/tenant-glueops/deployment-configurations.md"
n="$(cd "$ws" && "$SYNC" notes)"
grep -q -- '- glueops-marketing/website: website notes' <<<"$n" && pass "workspace folder: index entry for a top-level clone (mixed-case owner -> lowercase key)" || fail "website index entry missing: $n"
grep -q -- '- tenant-glueops/deployment-configurations: deploy notes' <<<"$n" && pass "workspace folder: index entry for a clone nested under an owner folder" || fail "nested index entry missing"
grep -q 'detail' <<<"$n" && fail "workspace folder printed full notes" || pass "workspace folder: index only, no full notes"
grep -q 'No notes yet for: .*glueops-marketing/lead-capture' <<<"$n" && pass "lists repos without notes" || fail "missing-notes line wrong"
grep -q 'too-deep' <<<"$n" && fail "looked three levels deep" || pass "ignores clones three levels down"
n="$(cd "$ws/tenant/deployment-configurations" && "$SYNC" notes)"
grep -q 'deploy notes' <<<"$n" && ! grep -q 'website notes' <<<"$n" \
  && pass "inside a clone: only that repo's notes" || fail "inside-clone notes wrong"
[ -z "$(cd "$WORK" && mkdir -p empty && cd empty && "$SYNC" notes)" ] && pass "folder without clones: prints nothing" || fail "printed for an empty folder"

note "claude-memory-sync: notes load on first touch"
jq -e '.hooks.PreToolUse[] | select(.matcher == "Read|Edit|Write|Bash") | .hooks[0].command | test("claude-memory-sync\" touch$")' \
  "$HOME/.claude/settings.json" >/dev/null && pass "settings: PreToolUse hook runs claude-memory-sync touch" || fail "touch hook missing"
export XDG_CACHE_HOME="$WORK/cache"
tch() { jq -cn --arg s "$1" --arg t "$2" --arg c "$3" --arg f "$4" --arg cmd "$5" \
  '{session_id:$s, tool_name:$t, cwd:$c, tool_input:{file_path:$f, command:$cmd}}' | (cd "$ws" && "$SYNC" touch); }
ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$1"; }
(cd "$ws" && echo '{"session_id":"t1","source":"startup"}' | "$SYNC" start >/dev/null)
out="$(tch t1 Read "$ws" "$ws/website/src/app.ts" "")"
[ "$(jq -r .hookSpecificOutput.hookEventName <<<"$out")" = PreToolUse ] && grep -q 'website detail' <<<"$(ctx "$out")" \
  && pass "first Read in a repo adds its full notes as PreToolUse context" || fail "first touch: $out"
[ -z "$(tch t1 Edit "$ws" "$ws/website/README.md" "")" ] && pass "second touch of the same repo: silent" || fail "notes loaded twice"
grep -q 'deploy detail' <<<"$(ctx "$(tch t1 Bash "$ws" "" "cd tenant/deployment-configurations && make test")")" \
  && pass "Bash: a cd into a repo loads its notes" || fail "Bash cd did not load notes"
[ -z "$(tch t1 Bash "$ws/website" "" "npm test")" ] && pass "Bash in an already loaded repo: silent" || fail "Bash reloaded notes"
[ -z "$(tch t1 Read "$ws" "$ws/lead-capture/x" "")" ] && pass "repo without notes: silent" || fail "printed for a repo without notes"
tch t1 Bash / "" "echo hi > out.txt" >/dev/null
tch t1 Bash / "" "ls > /dev/null; echo x >> /tmp/a; echo y | tee /tmp/b; echo 'a -> b'" >/dev/null
log="$(cat "$A"/logs/notes-loads/*.log)"
[ "$(grep -c $'\tt1\t' <<<"$log")" = 3 ] && grep -q $'\tglueops-marketing/website\tRead\t.*/website$' <<<"$log" \
  && grep -q $'\t-\tBash-unresolved\t/: .*> out.txt$' <<<"$log" && pass "log: one line per load and one for an unresolved Bash write" || fail "log: $log"
[ -z "$(tch '../escape' Read "$ws" "$ws/website/a" "")" ] && [ ! -e "$WORK/cache/claude-memory-sync/escape" ] \
  && pass "unsafe session id: ignored" || fail "unsafe session id accepted"
(cd "$ws" && echo '{"session_id":"t1","source":"resume"}' | "$SYNC" start >/dev/null)
[ -z "$(tch t1 Read "$ws" "$ws/website/a" "")" ] && pass "resume: notes already in context stay loaded" || fail "resume reloaded notes"
(cd "$ws" && echo '{"session_id":"t1","source":"compact"}' | "$SYNC" start >/dev/null)
grep -q 'website detail' <<<"$(ctx "$(tch t1 Read "$ws" "$ws/website/a" "")")" \
  && pass "after a compaction: notes load again" || fail "compaction kept stale markers"
(cd "$ws/website" && echo '{"session_id":"t2","source":"startup"}' | "$SYNC" start >/dev/null)
[ -z "$(tch t2 Read "$ws" "$ws/website/a" "")" ] && pass "started inside a repo: its notes are not added twice" || fail "in-repo start not marked"
{ echo '# big'; for i in $(seq 400); do echo "line $i of a long notes file, padded to pass the cap"; done; } > "$A/projects/glueops-marketing/website.md"
c="$(ctx "$(tch t3 Read "$ws" "$ws/website/a" "")")"
(( ${#c} < 10000 )) && grep -q "^\[Cut at 8000 characters. Read .*website.md for the rest" <<<"$c" \
  && pass "long notes: cut under Claude Code's 10,000-character cap, with a pointer to the file" || fail "long notes: ${#c} chars"
echo '# rules' > "$ws/lead-capture/CLAUDE.md"; echo '# agents' > "$ws/website/AGENTS.md"
c="$(ctx "$(tch t4 Read "$ws" "$ws/lead-capture/x" "")")"
grep -q 'lead-capture has its own CLAUDE.md =====' <<<"$c" && grep -q 'tell the user and ask which one wins' <<<"$c" \
  && pass "repo with a CLAUDE.md and no notes: points to it" || fail "CLAUDE.md pointer: $c"
c="$(ctx "$(tch t4 Read "$ws" "$ws/website/a" "")")"
grep -q 'website has its own AGENTS.md =====' <<<"$c" && grep -q 'line 1 of a long notes file' <<<"$c" && (( ${#c} < 10000 )) \
  && pass "repo with an AGENTS.md and notes: pointer and notes, under the cap" || fail "AGENTS.md pointer: ${#c} chars"
[ -z "$(tch t4 Read "$ws" "$ws/website/b" "")" ] && pass "pointer added once per session" || fail "pointer added twice"
grep -q 'has its own AGENTS.md' <<<"$(cd "$ws/website" && "$SYNC" notes)" \
  && pass "started inside a repo: points to its AGENTS.md" || fail "in-repo start: no pointer"
grep -q 'has its own' <<<"$(cd "$ws/tenant/deployment-configurations" && "$SYNC" notes)" \
  && fail "pointer for a repo without its own files" || pass "repo without its own files: no pointer"
rm "$ws/lead-capture/CLAUDE.md" "$ws/website/AGENTS.md"
unset XDG_CACHE_HOME

note "claude-memory-sync: daily priority check"
pfile="$A/context/topics/current-priority.md"; mkdir -p "${pfile%/*}"
# The file's "Today's priority" section says where the day's priority lives (a Google Sheet
# the hook cannot read), so the hook prints today's date in the file's zone plus a pointer.
# POSIX zone names (UTC-14 is 14 h ahead of UTC) because the container has no tzdata. A zone
# 14 h ahead and one 12 h behind never share a date, so the printed date tells them apart.
# The 1999 "Date:" lines are the old format: the hook must ignore them.
URL=https://docs.google.com/spreadsheets/d/TESTSHEET/edit
mkprio() { cat > "$pfile" <<EOF
## Standing priority
- Date: 1999-01-01
${3:+- Status: $3}
## Today's priority
${1:+- Time zone: $1}
${2:+See the [Time log]($2) for the daily priority.}
- Date: 1999-01-01
## Rules
- Date: 1999-01-01
EOF
}
pstart() { (cd "$WORK/novcs" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION=2.1.310 CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" env -u CLAUDE_CODE_SESSION_ATTENDED "$@" "$SYNC" start 2>/dev/null); }
ahead="$(TZ=UTC-14 date +%F)"; behind="$(TZ=UTC+12 date +%F)"
jq -e '.hooks.UserPromptSubmit[0].hooks[0].command | test("claude-memory-sync\" prompt$")' "$HOME/.claude/settings.json" >/dev/null \
  && pass "settings: UserPromptSubmit hook runs claude-memory-sync prompt" || fail "prompt hook missing"
rm -f "$pfile"
[ -z "$(pstart)" ] && pass "no priority file: silent" || fail "printed without a priority file"
mkprio UTC-14 "$URL"
out="$(pstart)"
grep -qF "Today is $(TZ=UTC-14 date '+%a %b %-d') ($ahead) in the user's time zone." <<<"$out" && grep -qF "it points to $URL" <<<"$out" \
  && grep -q 'Before starting any work' <<<"$out" && ! grep -q 'uncertain' <<<"$out" && ! grep -q 'Date line' <<<"$out" \
  && pass "start prints today's date in the file's zone and the pointer, and ignores old Date lines" || fail "pointer output: $out"
mkprio UTC+12 "$URL"
out="$(pstart)"
grep -qF "($behind)" <<<"$out" && ! grep -qF "($ahead)" <<<"$out" \
  && pass "the time zone in the file decides what today is" || fail "time zone ignored: $out"
mkprio "" "$URL"
out="$(pstart)"
grep -qF "($(date +%F))" <<<"$out" && grep -q 'names no time zone' <<<"$out" \
  && grep -q "by the VM's clock" <<<"$out" && ! grep -q "in the user's time zone" <<<"$out" \
  && pass "no time zone in the file: the VM's date is used, and not called the user's" || fail "no-zone output: $out"
mkprio Mars/Olympus "$URL"
out="$(pstart)"
grep -qF "($(date +%F))" <<<"$out" && grep -q "'Mars/Olympus' in that file is not available" <<<"$out" \
  && grep -q "by the VM's clock" <<<"$out" && ! grep -q "in the user's time zone" <<<"$out" \
  && pass "unknown time zone: the VM's date is used, and not called the user's" || fail "unknown zone output: $out"
printf '%s\r\n* Time zone:   UTC-14  \r\n* See the [Time log](%s) for it.\r\n' "## Today's priority" "$URL" > "$pfile"
out="$(pstart)"
grep -qF "($ahead)" <<<"$out" && grep -qF "it points to $URL" <<<"$out" \
  && pass "CRLF line endings, '*' bullets and stray spaces still parse" || fail "formatting variations: $out"
mkprio UTC-14 ""
out="$(pstart)"
grep -q 'Before starting any work' <<<"$out" && ! grep -q 'it points to' <<<"$out" \
  && pass "no link in the section: still prints the instruction, without a pointer" || fail "no-link output: $out"
printf '%s\n' "## Today's priority" '- Time zone: UTC-14' "- See **$URL**." > "$pfile"
grep -qF "it points to $URL)" <<<"$(pstart)" \
  && pass "a bare link in bold at the end of a sentence: no markup or period in the pointer" || fail "bold link pointer wrong"
printf '%s\n' "## Today's priority" '- Time zone: UTC-14' '- See https://drive.google.com/file/d/TESTFILE/view' > "$pfile"
grep -qF "it points to https://drive.google.com/file/d/TESTFILE/view)" <<<"$(pstart)" \
  && pass "a drive.google.com link counts as the pointer too" || fail "drive link not used"
mkprio UTC-14 "$URL"
[ -z "$(pstart CLAUDE_CODE_SESSION_ATTENDED=0)" ] \
  && pass "headless session: no blocker (nobody to ask)" || fail "headless run printed a blocker"
mkprio UTC-14 "$URL" "confirmed 2026-11-20"
! grep -q 'uncertain' <<<"$(pstart)" \
  && pass "standing priority confirmed: no extra blocker" || fail "confirmed status blocked"
mkprio UTC-14 "$URL" "Uncertain: the roadmap changed"
grep -q 'standing priority is also marked uncertain' <<<"$(pstart)" \
  && pass "standing priority marked uncertain: says so" || fail "uncertain status not reported"
mkprio UTC-14 "$URL"
out="$(cd "$ws/tenant/deployment-configurations" && PATH="$vbin:$PATH" FAKE_CLAUDE_VERSION=2.1.310 CLAUDE_MEMORY_SURFACE=Code CLAUDE_MEMORY_DIR="$A" env -u CLAUDE_CODE_SESSION_ATTENDED "$SYNC" start 2>/dev/null)"
p="$(grep -n "^Today is" <<<"$out" | head -1 | cut -d: -f1)"; n="$(grep -n '===== Notes for' <<<"$out" | head -1 | cut -d: -f1)"
[ -n "$p" ] && [ -n "$n" ] && [ "$p" -lt "$n" ] \
  && pass "the priority instruction comes before the notes (it must survive Claude Code's 2,000-character preview)" || fail "order: priority line ${p:-none}, notes line ${n:-none}"

# The prompt hook: a session left open past midnight asks again on its first prompt of the new day.
export XDG_CACHE_HOME="$WORK/cache2"; sess="$XDG_CACHE_HOME/claude-memory-sync/sessions"
pprompt() { jq -cn --arg s "$1" '{session_id:$s}' | (cd "$WORK/novcs" && CLAUDE_MEMORY_DIR="$A" env -u CLAUDE_CODE_SESSION_ATTENDED "${@:2}" "$SYNC" prompt 2>/dev/null); }
echo '{"session_id":"p1","source":"startup"}' | pstart >/dev/null
[ "$(cat "$sess/p1/priority-day")" = "$ahead" ] && [ -z "$(pprompt p1)" ] \
  && pass "session start records the day; a same-day prompt is silent" || fail "same-day prompt hook printed or no day recorded"
echo 2000-01-01 > "$sess/p1/priority-day"
out="$(pprompt p1)"
grep -qF "($ahead)" <<<"$out" && [ "$(cat "$sess/p1/priority-day")" = "$ahead" ] && [ -z "$(pprompt p1)" ] \
  && pass "first prompt of a new day: asks once, then silent" || fail "new-day prompt: $out"
echo 2000-01-01 > "$sess/p1/priority-day"
[ -z "$(pprompt p1 CLAUDE_CODE_SESSION_ATTENDED=0)" ] && [ -z "$(pprompt '../x')" ] && [ -z "$(pprompt '')" ] \
  && pass "prompt hook: silent when headless or the session id is missing or unsafe" || fail "prompt hook printed for headless or bad id"
[ -n "$(pprompt p2)" ] && pass "a session the start hook never saw is checked on its first prompt" || fail "unseen session not checked"
rm -f "$pfile"; [ -z "$(pprompt p3)" ] && pass "prompt hook without a priority file: silent" || fail "prompt hook printed without a file"
unset XDG_CACHE_HOME
rm -f "$pfile"

note "ALL CHECKS PASSED"
