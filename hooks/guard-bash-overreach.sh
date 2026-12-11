#!/usr/bin/env bash
# PreToolUse guard for the Bash tool — the "self-correct, don't prompt" hook.
#
# WHAT IT DOES. Two jobs, in one PreToolUse hook:
#   1. OVERREACH rules (exit 2): catch the command shapes that needlessly PROMPT
#      (or that a first-class tool does better), and feed a one-line correction
#      back to the model on stderr. The model rewrites and retries — the user
#      never sees a prompt. A block means "rewrite," not "ask the human."
#   2. WORKFLOW gates (permissionDecision:ask): FORCE a confirmation on the few git
#      subcommands Claude Code auto-approves but that YOU drive (they mutate the
#      index, working tree, history, or a branch). Here a block means "ask the human."
#
# ENVIRONMENT ASSUMPTIONS (read before adopting — some guidance flips otherwise):
#   - A NATIVE macOS/Linux Claude Code build (2.1.117+) with NO Grep/Glob tools:
#     `grep` is embedded ugrep and `rg` routes into the CLI, so shell search IS the
#     sanctioned fast path. The guard therefore does NOT treat a bare `grep`/`find`/
#     `rg` as overreach — only search wired into a pipe/$(...). On a build that HAS
#     Grep/Glob tools, you'd instead steer bare grep/find to those tools.
#   - An npm/`package.json` project for Rule 10 (raw-tool -> `npm run <script>`).
#     Harmless in non-npm repos (it only fires when a wrapping script exists).
#   - `jq` (used to parse the hook payload) — ships with Claude Code, nothing to install.
#
# THE ESCAPE HATCH. Put the marker  #override  anywhere in a command to skip the
# OVERREACH checks (NOT the workflow gates). It is deliberately NOT mentioned in any
# rule message — so a block nudges you to rewrite, and reaching for the escape is a
# conscious choice, not the reflexive way past. Every use is logged (see below) so
# "success is silent" doesn't hide overuse.
#
# The rules (exit 2 -> self-correct):
#   - grep/find wired into a pipe or $(...)  (chained search plumbing) -> split
#   - cat, or a leading head/tail, to read a file                      -> Read tool
#   - head/tail capping piped output ('cmd | tail')                    -> run bare
#   - python/node parsing JSON                                         -> jq
#   - shell for/while loops                                            -> separate calls
#   - self-added output instrumentation (echo $?, chained echo,        -> run bare
#     capture to a scratch/tmp file, a bare 2>&1) that turns an
#     allowlisted command into a prompting compound
#   - cd + git READ bundled in one command (trips CC's hook prompt)    -> git -C <read> (canonical,
#                                                                          main+subagent); non-read
#                                                                          fallback -> standalone cd (main)
#   - find with a glob-char PATH arg ([x]/(y); trips CC)               -> ls / cd + find .
#   - git -C MUTATE/relocate, or --git-dir=/GIT_DIR= env (shifts the   -> standalone cd / plain git
#     subcommand past CC's read detector; a git -C <READ> is ALLOWED, see below)
#   - a tool run raw/npx when a package.json script wraps it (jest…)   -> npm run <script>
#   - editing a file via a shell interpreter (sed -i, node -e write…)  -> Edit/Write tool
#
# The positive allows (permissionDecision:allow -> auto-approve a safe shape CC would prompt on):
#   - read-only git -C <path> <show/log/diff/status/grep, branch|tag listing>  (Rule 8f/8g/8h/8j)
#     — the one cwd-independent cross-dir READ form, main AND subagents
#   - read-only gh api GET, and gh api graphql with no `mutation`               (Rule 13/13b)
#   - curl read of localhost (no exfil/mutate)                                  (Rule 10d)
#
# The workflow gates (permissionDecision:ask -> force a confirmation):
#   - mutating `git branch` (force/delete/rename/copy)
#   - any index/worktree/history-mutating git subcommand
#     (add/reset/restore/rm/stash/checkout/switch/clean/commit/push)

input="$(cat)"
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // ""' 2>/dev/null || true)"
[ -n "$cmd" ] || exit 0

# Subagent detection: the PreToolUse payload carries `agent_id` ONLY inside a subagent
# call. Subagents do NOT persist cwd across separate Bash calls (documented) — each
# starts fresh in the primary dir — so the cd-based correctors (Rules 6, 9) that steer
# to a standalone `cd` are wrong there and are skipped when this is set. A subagent's
# cwd-independent form is `git -C <readsub>` (auto-approved by Rule 8f); Rule 6c redirects
# its `cd && git <read>` bundle to that form. The mutation gates (8/8b) are NOT gated on
# this — they still fire in subagents.
is_subagent="$(printf '%s' "$input" | jq -r '.agent_id // empty' 2>/dev/null || true)"

# Strip heredoc BODIES (`<<WORD … WORD`, incl. `<<'WORD'` / `<<"WORD"` / `<<-WORD`):
# the body is data for another program (python/sql/node), never shell syntax, so no
# structural rule should scan it — the same idea as the quoted-span stripping below.
# It once flagged a Python `for` inside `docker exec … python manage.py shell <<PY`
# as a shell loop. Only the `<<WORD` operator is removed from the opening line (a
# trailing redirect or `#override` on that line survives); the body lines up to the
# closing delimiter are dropped. $rawcmd keeps the original command for the escape log.
rawcmd="$cmd"
cmd="$(printf '%s' "$cmd" | awk '
  inbody {
    l = $0; sub(/^[[:space:]]*/, "", l); sub(/[[:space:]]*$/, "", l)
    if (l == delim) inbody = 0
    next
  }
  {
    if (match($0, /<<-?[[:space:]]*[^[:space:];|&<>]+/)) {
      tok = substr($0, RSTART, RLENGTH); sub(/^<<-?[[:space:]]*/, "", tok); gsub(/["'\'']/, "", tok)
      if (tok ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
        delim = tok; inbody = 1
        $0 = substr($0, 1, RSTART - 1) substr($0, RSTART + RLENGTH)
      }
    }
    print
  }
')"

# Quote-stripped view for structural checks: remove single- and double-quoted
# spans so a `|`, `$(`, `;`, or `for` INSIDE a quoted regex/arg (e.g.
# `grep -E 'a|b'`) is not mistaken for a shell operator. Only the pipe/subst/loop
# and segment-leader checks use $scan; the raw $cmd is kept for content checks.
scan="$(printf '%s' "$cmd" | sed "s/'[^']*'//g; s/\"[^\"]*\"//g")"

# Dequoted view for the git workflow gates: strip quote CHARACTERS but keep their
# contents, so `git "push"` / `git p"u"sh` can't hide a mutating subcommand from a
# gate the way $scan (which deletes whole quoted spans) would.
dequoted="$(printf '%s' "$cmd" | tr -d "\"'")"

# Rule 8 — WORKFLOW gate, checked BEFORE the #override escape so it can't be waived
# through. A mutating `git branch` (force/delete/rename/copy): Claude Code
# classifies ALL of `git branch …` as read-only, so `git branch -f/-d/-D/-m/-M/-c/-C`
# auto-approves and can force-move or delete a branch with NO prompt. Force a human
# confirmation via permissionDecision:ask (overrides the read-only auto-approve).
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git([[:space:]]+[^;|&[:space:]]+)*[[:space:]]+branch([[:space:]]|$)'; then
  # Check for a mutating flag only in the args AFTER 'branch', so a global
  # 'git -C <path>' / 'git -c k=v' BEFORE the subcommand is not misread as a
  # 'branch -C/-c' copy. That false match would send 'git -C … branch --list'
  # (read-only) into this ASK gate instead of on to the git -C corrector (Rule 9).
  # Also cut at the next segment separator (;/&/|) so a FOLLOWING command's flag is
  # not scanned as a branch flag — e.g. 'git branch --show-current && git diff -M …'
  # must not read git diff's -M as 'git branch -M' (rename).
  branchargs="$(printf '%s' "$dequoted" | sed 's/^.*[[:space:]]branch//; s/[;&|].*//')"
  if printf '%s' "$branchargs" | grep -Eq '(^|[[:space:]])(-[a-zA-Z]*[dDfmMcC][a-zA-Z]*|--force|--delete|--move|--copy|--force-with-lease)([[:space:]]|=|$)'; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"git branch with a mutating flag (-f/-d/-D/-m/-M/-c/-C or --force/--delete/--move) force-moves, deletes, renames, or copies a branch. Claude Code auto-approves it because git branch is read-only-classified, so this hook forces a confirmation."}}'
    exit 0
  fi
fi

# Rule 8i — mutating `git tag` (delete / force-overwrite). Like branch (Rule 8), Claude Code
# read-only-classifies all of `git tag …`, so `git tag -d <name>` (delete) and `git tag -f <name>`
# (force-overwrite an existing tag) auto-approve with NO prompt. Force a confirmation. Mirrors
# Rule 8: scan the mutating flag only in the args AFTER 'tag', cut at the next segment separator so
# a following command's flag isn't misread. Gates delete/force only (like branch gates
# delete/move/copy, not plain create); bare `git tag <name>` create is the same ungated gap branch
# has. EXPLICIT flag tokens (not a char class) so a sort value like `--sort -creatordate` — whose
# 'creatordate' contains d/f — is not misread as a flag.
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git([[:space:]]+[^;|&[:space:]]+)*[[:space:]]+tag([[:space:]]|$)'; then
  tagargs="$(printf '%s' "$dequoted" | sed 's/^.*[[:space:]]tag//; s/[;&|].*//')"
  if printf '%s' "$tagargs" | grep -Eq '(^|[[:space:]])(-d|-D|-f|--delete|--force)([[:space:]]|=|$)'; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"git tag with a mutating flag (-d/--delete deletes a tag; -f/--force overwrites an existing one). Claude Code auto-approves it because git tag is read-only-classified, so this hook forces a confirmation."}}'
    exit 0
  fi
fi

# Rule 8b — WORKFLOW gate (before the escape, so it can't be #override'd past): git
# subcommands that mutate the index, working tree, or history — which you manage
# yourself (the index and any uncommitted work are yours to stage/commit). Claude
# Code read-only-misclassifies some of these so they auto-approve. Force a
# confirmation. Flag-agnostic, token-bounded to the subcommand position so an arg
# that merely contains the word does not trip it.
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git([[:space:]]+[^;|&[:space:]]+)*[[:space:]]+(add|reset|restore|rm|stash|checkout|switch|clean|commit|push)([[:space:]]|$)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"This git subcommand mutates the index, working tree, or history (add/reset/restore/rm/stash/checkout/switch/clean/commit/push) — which you manage yourself. Claude Code auto-approves some of these as read-only, so this hook forces a confirmation."}}'
  exit 0
fi

# Escape hatch for the OVERREACH rules below: put  #override  anywhere to skip
# them (deliberate last resort — not advertised in the messages). Does NOT skip
# the git workflow gates above (branch + index/worktree/history). Each use is logged.
# Matched against $scan so a quoted "#override" in data (a filename, a grep pattern)
# can't disable the rules — only a real unquoted trailing marker counts.
case "$scan" in
  *'#override'*)
    # Sanitize tabs/newlines out of the logged command so a crafted argument
    # can't forge extra rows in the TSV log.
    logcmd="$(printf '%s' "$rawcmd" | tr '\t\n' '  ')"
    printf '%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$PWD" "$logcmd" \
      2>/dev/null >> "$HOME/.claude/hooks/override-escapes.log"
    exit 0
    ;;
esac

# Rule 1 — parsing JSON with an interpreter. Prefer jq. Keyed on an actual PARSE-CODE
# signal (`json.load`/`json.dump`/`import json` / `JSON.parse` / `fromjson`), NOT a bare
# `.json` mention: real inline parsing always carries one of those, while merely touching
# a json file — a committed script with a json arg (`python munge.py data.json`), a `.json`
# env-var path (`AUDIT_JSON=…/x.json python …`), a config flag — carries none, and is
# program execution the guard shouldn't police (jq can't replace running a script). EXCEPT
# a Django management invocation (`manage.py`): an inline `shell -c "…json.loads(…)…"` does
# carry the code signal but is building ORM/JSONField data, not extracting — jq can't write
# to the ORM — so `manage.py` is excluded. A genuine `python -c "import json;
# json.load(open('x.json'))"` with no manage.py still redirects to jq.
if printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_])python3?([^[:alnum:]_]|$)' \
   || printf '%s' "$cmd" | grep -Eq 'node[[:space:]]+(-e|-p|--eval|--input-type)'; then
  if printf '%s' "$cmd" | grep -Eiq 'json\.load|json\.dump|JSON\.parse|fromjson|import[[:space:]]+json' \
     && ! printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_])manage\.py([^[:alnum:]_]|$)'; then
    echo "Overreach: parsing JSON with an interpreter. Use jq (auto-approved) instead of python/node." >&2
    exit 2
  fi
fi

# Rule 1b — orchestrating SHELL commands inside node/python `-e`/`-c`/`-p` (child_process
# / spawnSync / subprocess / os.system). This is a normal "run a command and filter its
# output" goal rewritten as arbitrary JS/Python — which prompts (arbitrary code) and is
# a worse tool than the shell. Run the command directly and filter with a pipe
# (rg/grep/jq), which the allowlist + Rule 2 now pass. Uses $cmd so the quoted -e body
# is seen. Plain compute (`node -e "1+1"`) has no child-process call and isn't flagged.
if { printf '%s' "$cmd" | grep -Eq 'node[[:space:]]+(-e|-p|--eval)' \
     && printf '%s' "$cmd" | grep -Eq 'child_process|spawnSync|execSync|[^a-zA-Z](spawn|exec)\('; } \
   || { printf '%s' "$cmd" | grep -Eq 'python3?[[:space:]]+(-c|-)([[:space:]]|$)' \
        && printf '%s' "$cmd" | grep -Eq 'subprocess|os\.system|os\.popen|check_output|Popen'; }; then
  echo "Overreach: orchestrating shell commands inside node/python -e (child_process / spawnSync / subprocess) — a normal 'run a command and filter its output' goal rewritten as arbitrary code, which prompts. Run the command directly in the shell and filter with a pipe: e.g. npm run typecheck -- --pretty false 2>&1 | rg 'pattern' (allowlisted). Use jq for JSON, rg/grep for text — not an interpreter subprocess." >&2
  exit 2
fi

# Leading command of every segment (split on \n ; | && || $( () and backticks).
# `()` are split too so a subshell — `(cd x && git status)` — yields the bare
# leaders `cd`/`git` rather than `(cd`, and Rule 6 still catches the bundle.
leaders="$(printf '%s' "$scan" | awk '
  { s=$0; gsub(/\$\(/,"\n",s); gsub(/`/,"\n",s); gsub(/&&/,"\n",s); gsub(/\|\|/,"\n",s); gsub(/\|/,"\n",s); gsub(/;/,"\n",s); gsub(/[()]/,"\n",s); print s }
' | awk '
  { i=1; while ($i ~ /=/ || $i=="sudo" || $i=="command" || $i=="nohup") i++; if ($i=="timeout"){i++;i++} if ($i!="") print $i }
')"
firstleader="$(printf '%s\n' "$leaders" | sed -n '1p')"

# Rule 8d — sort's write vector (`-o` / `--output=FILE`). `sort` is allowlisted
# (Bash(sort *)) as a read tool so tallies run prompt-free; the write mode must not
# ride that broad allow silently. The output flag is checked ONLY in the `sort`
# segment — split on pipe/;/&&/subshell, and a segment gates only when its leader is
# `sort` and it carries -o/--output. This is essential: a `rg -o`/`grep -o` earlier
# in the SAME pipe (`rg -o … | sort | uniq -c | sort -n`) must NOT trip it — the -o
# there is the search's, not sort's. (uniq's write has no flag — see Rule 8l.)
if printf '%s' "$dequoted" | awk '
    { s=$0; gsub(/\|\||&&/,"\n",s); gsub(/[|;()]/,"\n",s); print s }
  ' | awk '
    { lead=""; for (i=1; i<=NF; i++) if ($i!="") { lead=$i; break }
      if (lead=="sort") for (i=2; i<=NF; i++) if ($i ~ /^--output/ || $i ~ /^-[a-zA-Z]*o/) found=1 }
    END { exit found?0:1 }
  '; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"sort -o / --output writes a file. sort is allowlisted as a read tool for prompt-free tallies, so this hook forces a confirmation on the write mode."}}'
  exit 0
fi

# Rule 8e — git grep's exec vector (`-O` / `--open-files-in-pager`). `git grep` is
# allowlisted (Bash(git grep *)) as a read-only search; -O opens each match in a pager,
# which runs an arbitrary command. Bound to a segment whose leader is `git` and which has
# a `grep` subcommand token (so a `curl -O` / `wget -O` in another pipe segment doesn't trip
# it) — matching `grep` as any token after `git`, NOT just the 2nd, so the `git -C <path>
# grep -O` form (where `-C` is the 2nd token) is caught too, not only plain `git grep -O`.
# Read-mode git grep stays silent.
if printf '%s' "$dequoted" | awk '
    { s=$0; gsub(/\|\||&&/,"\n",s); gsub(/[|;()]/,"\n",s); print s }
  ' | awk '
    { a=""; for (i=1; i<=NF; i++) if ($i!="") { a=$i; break }
      if (a=="git") { g=0; for (i=2; i<=NF; i++) if ($i=="grep") g=1
        if (g) for (i=2; i<=NF; i++) if ($i ~ /^-O/ || $i ~ /^--open-files-in-pager/) found=1 } }
    END { exit found?0:1 }
  '; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"git grep -O / --open-files-in-pager opens matches in a pager, which runs an arbitrary command. git grep is allowlisted as a read-only search, so this hook forces a confirmation on the pager/exec mode."}}'
  exit 0
fi

# Rule 8k — rg's exec vector (`--pre CMD` / `--pre=CMD`). `rg` is allowlisted (Bash(rg *))
# as a read-only search; --pre runs CMD on every searched file. Segment-bound like 8d, so
# a `--pre` belonging to another command in the pipe doesn't trip it. `--pre-glob` only
# narrows which files --pre applies to and `--no-pre` disables it — neither runs anything.
if printf '%s' "$dequoted" | awk '
    { s=$0; gsub(/\|\||&&/,"\n",s); gsub(/[|;()]/,"\n",s); print s }
  ' | awk '
    { lead=""; for (i=1; i<=NF; i++) if ($i!="") { lead=$i; break }
      if (lead=="rg") for (i=2; i<=NF; i++) if ($i=="--pre" || $i ~ /^--pre=/) found=1 }
    END { exit found?0:1 }
  '; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"rg --pre runs a command on every searched file. rg is allowlisted as a read-only search, so this hook forces a confirmation on the exec mode."}}'
  exit 0
fi

# Rule 8l — uniq's write vector: a second operand is the OUTPUT file (`uniq in out`).
# `uniq` is allowlisted (Bash(uniq *)) for tallies, which take zero or one operand. Counts
# operands in the uniq segment, skipping the value after -f/-s/-w and any redirection
# (`2>/dev/null`, `> f`) — a redirect is the shell's write, not uniq's, and CC gates it.
# An attached or unusual value flag over-counts, which only asks: fail-safe.
if printf '%s' "$dequoted" | awk '
    { s=$0; gsub(/\|\||&&/,"\n",s); gsub(/[|;()]/,"\n",s); print s }
  ' | awk '
    { lead=""; for (i=1; i<=NF; i++) if ($i!="") { lead=$i; break }
      if (lead=="uniq") { n=0; endopts=0
        for (i=2; i<=NF; i++) {
          if ($i ~ /^[0-9&]*>>?$/ || $i ~ /^[0-9]*<$/) { i++; continue }
          if ($i ~ /^[0-9&]*[<>]/) continue
          if (!endopts && $i=="--") { endopts=1; continue }
          if (!endopts && ($i=="-f" || $i=="-s" || $i=="-w")) { i++; continue }
          if (!endopts && $i ~ /^-./) continue
          n++ }
        if (n>=2) found=1 } }
    END { exit found?0:1 }
  '; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"uniq with two operands writes the second one as its output file. uniq is allowlisted as a read tool for prompt-free tallies, so this hook forces a confirmation on the write mode."}}'
  exit 0
fi

# Rule 2 — chained search plumbing: a grep/find/rg piped or command-substituted.
# A bare grep/find/rg (even after `cd … &&`) is fine — that's the native search path.
if printf '%s\n' "$leaders" | grep -qxE 'grep|egrep|fgrep|rg|find'; then
  if printf '%s' "$scan" | grep -Eq '[|]|[$][(]'; then
    # Exception: the search feeds only pure REDUCERS (wc / sort / uniq, any order or
    # count) or nothing further — e.g. `rg X | sort | uniq -c | sort -rn`, or an
    # upstream producer first like `npm run typecheck | rg X | sort | uniq -c`. What
    # matters is what consumes the SEARCH's output: reducers count/order/dedupe, they
    # don't act on the system, cap silently (head/tail), or feed another search — so
    # it's allowed, the same spirit as the original `| wc` carve-out. An upstream
    # producer (npm/git/…) is just the search's input and is governed by its own
    # rules. Anything downstream of the search that isn't a reducer (xargs, head/tail,
    # a second grep, a mutation) is plumbing and still blocks.
    srchnum="$(printf '%s\n' "$leaders" | grep -nxE 'grep|egrep|fgrep|rg|find' | sed -n '1p')"
    srchnum="${srchnum%%:*}"
    after="$(printf '%s\n' "$leaders" | sed -n "$((srchnum + 1)),\$p")"
    if [ -n "$srchnum" ] \
       && { [ -z "$after" ] || ! printf '%s\n' "$after" | grep -qvxE 'wc|sort|uniq'; } \
       && ! printf '%s' "$scan" | grep -Eq '[$][(]|;|&&|[|][|]'; then
      : # search output consumed only by reducers (or terminal) — allowed
    else
      echo "Overreach: a grep/find/rg wired into a pipe or \$(...). Run the search as its own Bash call and act on the result in a separate step. (Exception: a terminal count/tally into wc/sort/uniq — e.g. '… | sort | uniq -c | sort -rn' — is fine. Bare 'grep'/'rg'/'find' are fine — this native build's grep is ugrep.)" >&2
      exit 2
    fi
  fi
fi

# Rule 2c — prettier run through xargs/git-diff plumbing instead of directly. The
# project's prettier IS allowlisted as `npx prettier --log-level warn *`, so a direct
# `npx prettier --log-level warn --write <files>` is prompt-free; wrapping it in
# `git diff … | xargs … prettier` makes the segment leader `xargs` (not allowlisted),
# so a totally normal format prompts for no reason. The agent knows which files it
# changed — pass them. Redirect to the direct, allowlisted form. (Matches prettier
# bound as xargs's command, so `rg prettier … | xargs rm` doesn't trip it.)
if printf '%s' "$dequoted" | grep -Eq 'xargs[^|;&]*prettier'; then
  echo "Overreach: running prettier through xargs/git-diff plumbing — the segment leader becomes xargs, which isn't allowlisted, so a normal format prompts. Run it directly on the files you changed: npx prettier --log-level warn --write <files> (that form IS allowlisted and prompt-free). Don't reconstruct the changed-file set via 'git diff | xargs'." >&2
  exit 2
fi

# Rule 2d — a NUMERIC brace interval ({n,m} / {n,}) in a grep/rg/sed/find regex (e.g.
# `grep -nE "^#{1,3} " file`). It is a regex quantifier, but Claude Code's brace-expansion gate is
# QUOTE-BLIND (see Rule 10c) and fires on {n,m} even inside the quoted pattern, so a normal search
# prompts. Rewrite the quantifier brace-free. Scoped to search leaders AND a numeric interval, so
# filename brace expansion ({a,b}.txt — non-numeric) and coverage globs (Rule 10c) are not caught
# here; `{3}` (no comma) is not an expansion and does not trip the gate, so it is left alone.
if printf '%s\n' "$leaders" | grep -qxE 'grep|egrep|fgrep|rg|sed|find' \
   && printf '%s' "$cmd" | grep -Eq '\{[0-9]+,[0-9]*\}'; then
  echo "Overreach: a numeric brace interval {n,m} in a search regex (e.g. \"^#{1,3} \"). It is a regex quantifier, but Claude Code's brace gate is quote-blind and prompts on {n,m} even inside the quoted pattern. Rewrite it brace-free: + (one or more), * (zero or more), ? (optional), or repeat the atom for an exact bound (1-3 of # -> '##?#?', or just '^#+ ' to list all heading levels)." >&2
  exit 2
fi

# Rule 3 — reading a file: cat (anywhere), or a leading head/tail. Use the Read tool.
if printf '%s\n' "$leaders" | grep -qx 'cat'; then
  echo "Overreach: 'cat' in a Bash call. Read files with the Read tool (or feed the file straight to jq)." >&2
  exit 2
fi
case "$firstleader" in
  head|tail)
    echo "Overreach: '$firstleader' to read a file. Use the Read tool (offset/limit for ranges)." >&2
    exit 2 ;;
esac

# Rule 3b — head/tail capping PIPED output ('cmd | tail -N'). The harness already
# returns each command's full stdout/stderr AND exit status, so this just
# instruments an otherwise-bare (often allowlisted) command into a prompting
# compound. Run it bare and read the result.
if printf '%s\n' "$leaders" | grep -qxE 'head|tail' && printf '%s' "$scan" | grep -Eq '[|]'; then
  echo "Overreach: capping piped output with head/tail ('cmd | tail -N'). The harness already returns each command's full stdout/stderr AND exit status — run the command bare and read the result, don't pipe through head/tail. A genuinely huge run you've deliberately chosen to filter is the #override case." >&2
  exit 2
fi

# Rule 4 — shell loop. Iterate via separate/parallel tool calls instead.
if printf '%s' "$scan" | grep -Eq '(^|[;&|(])[[:space:]]*(for|while)[[:space:]]'; then
  echo "Overreach: shell loop in a Bash call. Iterate with separate (parallel) tool calls instead." >&2
  exit 2
fi

# Rule 5 — self-added output instrumentation. The harness already returns each
# command's stdout/stderr to you AND tracks its exit status, so echoing $?,
# chaining a label/status echo, or capturing to a scratch/tmp file just turns
# an already-allowlisted bare command into a prompting COMPOUND. Run it bare.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])echo([^[:alnum:]_]|$)' \
   && printf '%s' "$cmd" | grep -Eq '[$][?]'; then
  echo "Overreach: echoing the exit code (\$?). The harness already reports pass/fail — run the command bare and read the result; drop the  echo \"exit=\$?\" ." >&2
  exit 2
fi
if printf '%s' "$scan" | grep -Eq '(;|&&|[|])[[:space:]]*echo([^[:alnum:]_]|$)'; then
  echo "Overreach: a chained 'echo' after another command (status/label/separator). The harness returns each command's output directly — run commands bare as separate calls, no echo scaffolding." >&2
  exit 2
fi
if printf '%s' "$cmd" | grep -Eq '>[[:space:]]*[^[:space:]]*(scratchpad|/tmp/|/private/tmp/)'; then
  echo "Overreach: capturing output to a scratch/tmp file. The harness returns stdout/stderr to you — run the command bare and read the result, don't redirect-then-Read." >&2
  exit 2
fi
# Rule 5c — a bare '2>&1' stream-merge (no pipe). The harness already returns both
# stdout AND stderr plus exit status, so merging them adds nothing and just breaks
# the allowlist match. Drop it and run bare. (2>&1 feeding a pipe is the pipe
# rules' business, handled above.)
if printf '%s' "$cmd" | grep -Eq '2>&1' && ! printf '%s' "$scan" | grep -Eq '[|]'; then
  echo "Overreach: a bare '2>&1' stream-merge. The harness already returns both stdout and stderr (and exit status) — drop the '2>&1' and run the command bare." >&2
  exit 2
fi

# Rule 6b — a `cd <X>` where X is the directory the command is ALREADY in (the payload cwd),
# chained with another command (e.g. `cd /abs/project && git status; …`). The cd is a no-op, but
# `cd && git` is a Claude Code force-prompt special case (a cd into a repo can run that repo's
# hooks), so the redundant self-cd buys a prompt for nothing. Drop it and run the commands
# directly — git uses the current directory. Runs even in a SUBAGENT (unlike Rule 6): a redundant
# self-cd is never the cwd-independence workaround — the subagent's first Bash call already starts
# in the project dir, so plain git there is correct. Only fires with a chain AND a git leader
# (the cases that actually prompt); a lone `cd <cwd>` or a non-vcs chain is left alone.
cwd6b="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
cdtgt6b="$(printf '%s' "$cmd" | sed -nE 's/^[[:space:]]*cd[[:space:]]+([^[:space:];&|]+).*/\1/p')"
if [ -n "$cwd6b" ] && [ -n "$cdtgt6b" ] && [ "${cdtgt6b%/}" = "${cwd6b%/}" ] \
   && printf '%s\n' "$leaders" | grep -qx 'git' \
   && printf '%s' "$cmd" | grep -Eq '(&&|;|\|)'; then
  echo "Overreach: 'cd $cdtgt6b' targets the directory you are already in, then chains a git command — and 'cd && git' is a Claude Code force-prompt special case (a cd into a repo can run its hooks), so this redundant self-cd prompts for nothing. Drop the 'cd $cdtgt6b &&' and run the commands directly; git uses the current directory. (A subagent's first Bash call already starts in the project dir — no cd needed.)" >&2
  exit 2
fi

# Rule 6 — cd + git READ in one command -> `git -C`, the canonical cross-dir read form. Claude Code
# force-prompts on `cd <dir> && <vcs>` (git in a freshly cd'd dir can run that dir's hooks). The
# prompt-free, cwd-independent equivalent is `git -C <dir> <read> …`: no cd (no untrusted-hooks gate),
# allowlisted by Rule 8f, pathspecs stay relative to <dir> so the agent's bare filenames still resolve,
# and route-group chars ((shell)/[locale]) sit only in the quoted -C path — which CC does NOT flag
# (verified 2026-12-11: a quoted route-group path prompts nowhere, pathspec OR -C arg). CONTEXT-
# INDEPENDENT: the same form is right in the main session AND a subagent (where a standalone cd can't
# persist, so git -C is the only cwd-independent fix). Fires only for a READ subcommand right after
# git, and only when every leader is cd or git — a perl/sed/rm co-segment makes it skip, so it never
# masks a dangerous co-command; a cd+git MUTATION is caught earlier by the mutation gate (8/8b).
if printf '%s\n' "$leaders" | grep -qx 'cd' \
   && printf '%s\n' "$leaders" | grep -qx 'git' \
   && ! printf '%s\n' "$leaders" | grep -qvxE 'cd|git' \
   && printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+(show|log|diff|status|for-each-ref|ls-tree|ls-remote|rev-list|grep)([[:space:]]|$)'; then
  cdtgt6="$(printf '%s' "$cmd" | sed -nE 's/^[[:space:]]*cd[[:space:]]+([^[:space:];&|]+).*/\1/p')"
  echo "Overreach: 'cd $cdtgt6 && git …' trips Claude Code's 'cd then version-control' untrusted-hooks prompt. Use the cwd-independent form git -C: git -C $cdtgt6 <subcommand> … (drop the 'cd $cdtgt6 &&', put -C $cdtgt6 right after git; keep the path quoted — pathspecs stay relative to that dir, so bare filenames still work, and a quoted route-group path is fine in -C). A read-only 'git -C <path> show/log/diff/status/grep/…' is allowlisted and prompt-free, in the main session and subagents alike." >&2
  exit 2
fi

# Rule 6c — cd + git FALLBACK (MAIN only): whatever the canonical git -C rule above didn't take — a
# NON-read git subcommand, or a bundle with another leader (perl/sed/ls/npm) where git -C isn't the
# single fix — still trips the `cd && git` prompt. In the MAIN session the standalone-cd split is the
# fix (cwd persists): run `cd <dir>` as its own call (auto-approves into a working/additional dir),
# then each command separately. Skipped in a subagent (cwd doesn't persist, so a standalone cd would
# run git in the wrong dir — a non-read cross-dir git in a subagent is left to prompt). A cd+git
# MUTATION never reaches here: the mutation gates (8/8b) already ran.
if [ -z "$is_subagent" ] && printf '%s\n' "$leaders" | grep -qx 'cd' && printf '%s\n' "$leaders" | grep -qx 'git'; then
  echo "Overreach: 'cd' + 'git' bundled in one command — Claude Code prompts because git in a freshly cd'd directory can run that directory's hooks. For a READ, prefer 'git -C <dir> <subcommand>' (cwd-independent, allowlisted). Otherwise run the 'cd <dir>' as its OWN call (it auto-approves into a working/additional dir), then each command as a separate call." >&2
  exit 2
fi

# Rule 7 — find with a glob character in its PATH argument. Claude Code's
# find-glob safety prompts on [ ] ( ) * in the positional path (e.g. framework
# dirs like '[id]' / '(group)'). Checked on the FIRST path token in the raw
# command only, so globs in -name/-path VALUES (which are fine) don't false-fire.
if printf '%s\n' "$leaders" | grep -qx 'find' \
   && printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_])find[[:space:]]+(-[HLP][[:space:]]+)*[^[:space:]]*[][()*]'; then
  echo "Overreach: 'find' with a glob character ([ ] ( ) *) in its PATH argument — Claude Code's find-glob safety prompts on this. Use  ls \"<path>\"  (or ls -R), or a standalone  cd \"<path>\"  then  find . <filters>  — the '.' path is glob-free, and -name/-path value globs are fine." >&2
  exit 2
fi

# Rule 8f — read-only `git -C <path> <sub>` auto-approve (positive allow). The
# sanctioned cross-repo read — show/log/diff/status/for-each-ref/ls-tree/fetch with the
# subcommand IMMEDIATELY after the single path token — is safe and common, so allow it
# outright: prompt-free for ANY path, in main AND subagents, with no broad `git -C *`
# allow rule (which would let an injected global -c/--exec-path through) and no per-repo
# allowlist upkeep. An injected flag (`git -C /p -c core.pager=… log`) puts a non-subcmd
# right after the path, so it does NOT match and falls through to Rule 9 / the mutation
# gates. NOTE this trusts the destination repo's config (fsmonitor/textconv/diff.external
# can run on a read) — fine for local checkouts you control, and git's default
# safe.directory refuses repos owned by another user. `fetch` is the one non-read
# (updates remote-tracking refs, non-destructive), included for the cross-repo PR-diff flow.
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+-C[[:space:]]+[^[:space:]]+[[:space:]]+(show|log|diff|status|for-each-ref|ls-tree|ls-remote|rev-list|fetch)([[:space:]]|$)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only git -C <path> <show/log/diff/status/for-each-ref/ls-tree/ls-remote/rev-list/fetch> — the sanctioned cross-repo read, auto-approved. An injected global -c/--exec-path between path and subcommand would not match this and still prompts."}}'
  exit 0
fi

# Rule 8j — read-only `git -C <path> grep` auto-approve. grep is NOT in Rule 8f's always-read set
# because git grep has an exec vector (-O / --open-files-in-pager opens matches in a pager = an
# arbitrary command), gated by Rule 8e ABOVE (now incl. the -C form). Allow the read-only search
# (of the working tree or a ref) here, but EXCLUDE -O as a self-contained second guard — so even if
# 8e ever missed it, this never auto-approves the pager/exec mode. Same path/injection safety as 8f:
# grep right after the single path token, so an injected global -c/--exec-path doesn't match. (A
# search PATTERN that literally contains ' -O ' will fail the exclusion and prompt — rare, safe.)
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+-C[[:space:]]+[^[:space:]]+[[:space:]]+grep([[:space:]]|$)' \
   && ! printf '%s' "$dequoted" | grep -Eq '(^|[[:space:]])(-O|--open-files-in-pager)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only git -C <path> grep — a cross-repo search of tracked content or a ref. The -O/--open-files-in-pager exec vector is gated by Rule 8e and excluded here, so only the read-only search auto-approves."}}'
  exit 0
fi

# Rule 8g — read-only `git -C <path> branch <listing>` auto-approve. `branch` is NOT in
# Rule 8f's always-read set because it is dual-use (it also creates/deletes/renames), so
# the listing form (`branch -a --list "*1403*"`, `branch -r`, bare `branch`) still prompts
# via git -C. It is safe to allow here because the mutating-flag forms were already
# intercepted by Rule 8 ABOVE (it scans every arg after `branch` for -d/-D/-f/-m/-M/-c/-C
# and forces an ask), so anything reaching this line has no mutating flag. The regex adds
# a second guard: the first token after `branch` must be a known read-only flag, so
# bare-name creation (`git branch foo`) and upstream edits (`-u`, `--set-upstream-to`),
# which Rule 8 does not list, do NOT match and keep prompting. Same path/injection safety
# as 8f: subcommand immediately after the single path token, so an injected -c won't match.
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+-C[[:space:]]+[^[:space:]]+[[:space:]]+branch([[:space:]]+(-a|-r|-l|-v|-vv|--all|--remotes|--list|--verbose|--show-current|--contains|--no-contains|--merged|--no-merged|--points-at|--format|--sort|--color|--no-color)([[:space:]=]|$)|[[:space:]]*$)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only git -C <path> branch listing (-a/-r/-l/--list/--show-current/etc.) — a cross-repo read. Mutating branch forms are gated by the ask above and never reach here; bare-name create and upstream edits are not read-only flags, so they still prompt."}}'
  exit 0
fi

# Rule 8h — read-only `git -C <path> tag <listing>` auto-approve. Like branch (Rule 8g), `tag` is
# dual-use (also creates/deletes/force-moves), so it is not in Rule 8f's always-read set and a
# blanket allow would admit the destructive forms. The regex is the gate: the first token after
# `tag` must be a read-only listing flag (or nothing — bare `tag` lists), so `git tag <name>`
# (create), `git tag -d/-D` (delete), `-f` (force), `-a/-s/-m` (annotated create) do NOT match and
# keep prompting. Same path/injection safety as 8f/8g: subcommand right after the single path
# token. (The destructive `git tag -d/-f` UNDER-prompt — CC read-classifies it like branch once it
# is NOT behind -C — is a separate pre-existing gap, not closed here.)
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+-C[[:space:]]+[^[:space:]]+[[:space:]]+tag([[:space:]]+(-l|--list|-n|--sort|--format|--contains|--no-contains|--merged|--no-merged|--points-at|--column|--omit-empty|-i|--ignore-case|--color|--no-color)([[:space:]=]|$)|[[:space:]]*$)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only git -C <path> tag listing (-l/--list/--sort/--format/--contains/etc.) — a cross-repo read. Create/delete/force (git tag <name>, -d/-D, -f, -a/-s/-m) are not read-only flags, so they still prompt."}}'
  exit 0
fi

# Rule 9 — git pointed at another repo, by flag OR environment variable: the flags
# `-C <path>` / `--git-dir=<path>` / `--work-tree=<path>`, and the env vars
# `GIT_DIR=` / `GIT_WORK_TREE=`. Each relocates git and shifts the subcommand token
# out of CC's read-only detector's reach, so even `git … status/log/diff` prompts.
# Steer to a standalone `cd` + plain git. The `-C` match is case-sensitive and only
# right after `git` (so `git log -C` copy-detection is untouched); the env-var match
# needs an assignment (`GIT_DIR=`), so a bare `$GIT_DIR` reference is left alone. Skipped
# in a subagent — there the relocation flags are the cwd-INDEPENDENT way to reach another
# repo (a standalone `cd` can't persist), so they're the fix, not the mistake. (Read
# `git -C <path> <readsub>` is auto-approved earlier by Rule 8f, so it never reaches here;
# what Rule 9 still catches is non-read -C forms, --git-dir/--work-tree, and the env vars.)
if [ -z "$is_subagent" ] \
   && { printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]+(-C|--git-dir|--work-tree)([[:space:]=]|$)' \
        || printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])(GIT_DIR|GIT_WORK_TREE)='; }; then
  echo "Overreach: git pointed at another repo — via a repo-location flag ('--git-dir=', '--work-tree=', or a NON-read '-C') or an env var ('GIT_DIR=', 'GIT_WORK_TREE='). Each shifts the subcommand token, so even a read-only git prompts. Same repo? drop it and run plain git (e.g. 'git status --short --branch'). A DIFFERENT repo, READ (show/log/diff/status/grep/…)? use 'git -C <path> <readsub>' — the canonical cross-dir read, allowlisted and prompt-free (rewrite '--git-dir=/p/.git … log' or 'GIT_DIR=/p/.git … log' as 'git -C /p log'). A non-read, or to work there for several commands? use a standalone 'cd <path>' then plain git (cd auto-approves). Not sure where you are? run 'pwd' first." >&2
  exit 2
fi

# Rule 9b — git with a cosmetic global flag that no-ops under capture: a pager
# disabler (--no-pager, -c core.pager=…) or a color disabler (--no-color,
# -c color.ui=…/-c color.<slot>=…). Claude Code's Bash tool captures git's output
# through a pipe (no TTY), so git already paginates nothing AND emits no color — the
# flag does nothing here. Worse, placed before the subcommand it shifts the token so a
# read-only `git show`/`log`/`diff` no longer matches the `git <subcmd> *` allowlist
# and prompts. Drop it and run plain git. Uses $scan, so quoted data
# (`-m "…core.pager=…"`) is already gone; `git config core.pager cat` (a config *set*,
# no `=`) does not match. Mutations keep their workflow gate — those run earlier
# (Rule 8/8b), so `git -c core.pager=cat commit` still asks, not this.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]].*(--no-pager|--no-color|core\.pager=|color\.[a-z.]+=)'; then
  echo "Overreach: a cosmetic git flag that no-ops under capture (--no-pager / -c core.pager=…, or --no-color / -c color.ui=…). Claude Code's Bash tool captures git's output (no TTY), so git already paginates nothing and emits no color — the flag does nothing here, and putting it before the subcommand shifts the token so a read-only 'git show/log/diff' no longer matches the allowlist and prompts. Drop it and run plain git." >&2
  exit 2
fi

# Rule 8c — `git branch` used for read-only LISTING (`--format`/`--sort`). git branch
# is dual-use (it also deletes/renames: -D/--delete/-m/--force), so Claude Code won't
# auto-approve it and a blanket `git branch *` allow would admit the destructive forms.
# The porcelain `--format`/`--sort` listing is exactly `git for-each-ref`, which has no
# mutating form (no --exec; --format is in-process string interpolation, not a per-ref
# subprocess) and so is safe to allowlist. Mutating `git branch` is gated earlier
# (Rule 8), before this. The space-before-`branch` match avoids a ref named `*-branch`.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])git[[:space:]]([^|&;]*[[:space:]])?branch([[:space:]]|$)' \
   && printf '%s' "$scan" | grep -Eq '(--format|--sort)'; then
  echo "Overreach: git branch with --format/--sort is read-only listing, but git branch is dual-use (it also deletes/renames: -D / --delete / -m), so Claude Code gates it and a blanket 'git branch *' allow would admit the destructive forms. Use git for-each-ref instead — no mutating form, safe to allowlist, same output: git for-each-ref --sort=-committerdate --format='%(refname:short) %(committerdate:short) %(subject)' refs/heads refs/remotes" >&2
  exit 2
fi

# Rule 10 — a tool run raw / via npx when a package.json script wraps it. The
# script carries the project's required flags/env (e.g. eslint's --max-warnings=0).
# DYNAMIC: looks the tool up in the NEAREST package.json at or above the command's
# working directory — so it fires whether the command runs from the repo root OR a
# subdirectory, and stays correct across repos (a tool with no wrapping script
# passes). The working directory comes from the hook payload's own `cwd` (the
# session's live cwd, which tracks `cd`), NOT a process-relative `./package.json` —
# that relative lookup silently no-op'd whenever the hook wasn't at the repo root.
# Detection uses segment leaders so a tool name appearing as an ARG (e.g. `rg jest
# src`) is not flagged. Extend the tool list to taste; jest/eslint/tsc are common.
t="$(printf '%s\n' "$leaders" | grep -m1 -oxE 'jest|eslint|tsc' || true)"
if [ -z "$t" ] && printf '%s\n' "$leaders" | grep -qx 'npx'; then
  t="$(printf '%s' "$scan" | grep -oE 'npx[[:space:]]+(jest|eslint|tsc)([[:space:]]|$)' | grep -m1 -oE 'jest|eslint|tsc' || true)"
fi
if [ -n "$t" ]; then
  # Nearest package.json walking up from the payload cwd ($PWD as a fallback).
  pkgdir="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
  [ -n "$pkgdir" ] || pkgdir="$PWD"
  pkgjson=""
  while :; do
    if [ -f "$pkgdir/package.json" ]; then pkgjson="$pkgdir/package.json"; break; fi
    parent="$(dirname "$pkgdir")"
    [ "$parent" = "$pkgdir" ] && break
    pkgdir="$parent"
  done
  if [ -n "$pkgjson" ]; then
    wrap="$(jq -r --arg t "$t" '.scripts // {} | to_entries[] | select(.value | test("\\b" + $t + "\\b")) | .key' "$pkgjson" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
    if [ -n "$wrap" ]; then
      echo "Overreach: running '$t' raw/npx, but package.json wraps it — use  npm run  (matching script: $wrap). The script carries the project's required flags/env (e.g. eslint's --max-warnings=0); raw/npx silently drops them. Pass extra args with  npm run <script> -- <args> ." >&2
      exit 2
    fi
  fi
fi

# Rule 10b — prettier run raw/npx as a `--check` when a package.json script wraps the
# check. `--check` is formatting VERIFICATION; the project's check script runs it across
# the whole tree (= what CI runs) and is allowlisted (`npm run <script>`), whereas a
# scoped raw `prettier --check <paths>` is not — and a quoted `[locale]`/`[product]` path
# in it also trips Claude Code's bracket-glob gate. Redirect to the npm script. DYNAMIC +
# de-personalized (own nearest package.json): fires ONLY if a script's body runs prettier
# with --check, so it stays correct across repos. Kept separate from Rule 10 (not folded
# into its tool list) on purpose: the scoped `--write` form is the project's allowlisted
# pre-commit formatter and must NOT be redirected — only `--check` (verification) is.
if { printf '%s\n' "$leaders" | grep -qx 'prettier' || printf '%s' "$scan" | grep -Eq 'npx[[:space:]]+prettier'; } \
   && printf '%s' "$scan" | grep -Eq '(^|[[:space:]])--check([[:space:]]|=|$)'; then
  pkgdir="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
  [ -n "$pkgdir" ] || pkgdir="$PWD"
  pkgjson=""
  while :; do
    if [ -f "$pkgdir/package.json" ]; then pkgjson="$pkgdir/package.json"; break; fi
    parent="$(dirname "$pkgdir")"
    [ "$parent" = "$pkgdir" ] && break
    pkgdir="$parent"
  done
  if [ -n "$pkgjson" ]; then
    checkscript="$(jq -r '[(.scripts // {} | to_entries[] | select((.value | test("prettier")) and (.value | test("--check"))) | .key)][0] // empty' "$pkgjson" 2>/dev/null)"
    if [ -n "$checkscript" ]; then
      echo "Overreach: verifying formatting with a raw/npx 'prettier --check <paths>'. The project wraps this as  npm run $checkscript  — the whole-repo check CI runs, allowlisted and prompt-free, where a scoped raw prettier --check is not (and a quoted [locale]/[product] path in it also trips Claude Code's bracket-glob gate). Use  npm run $checkscript . (To FIX formatting on specific files, scoped  npx prettier --log-level warn --write <files>  stays fine.)" >&2
      exit 2
    fi
  fi
fi

# Rule 10c — a jest/coverage run with BRACE EXPANSION in a glob (e.g.
# --collectCoverageFrom="src/{a,b}.ts" or "**/*.{ts,tsx}"). Claude Code gates brace
# expansion {a,b} as a fail-safe, and it is QUOTE-BLIND — so even a brace quoted for
# jest/micromatch (the shell never expands braces inside double quotes, so it is a literal
# glob for jest, not shell expansion) still trips the gate and prompts, despite
# `npm run test:coverage -- *` being allowlisted; the allowlist cannot suppress a fail-safe.
# The brace-free equivalent is identical in scope AND prompt-free: extglob `*.ts?(x)` for
# the .ts/.tsx pair, and one --collectCoverageFrom per comma-group instead of {a,b,c}.
# (Quoted [locale]/[product] bracket paths do NOT trip the gate — verified — so only the
# braces need rewriting.) Scoped to coverage/jest so ordinary brace uses elsewhere, which
# the user may just want to approve, are not force-rewritten. Comma inside the braces is
# required, so a single {x} (not an expansion) does not match.
if printf '%s' "$scan" | grep -Eq 'collectCoverageFrom|test:coverage|(^|[^[:alnum:]_])jest([[:space:]]|$)' \
   && printf '%s' "$cmd" | grep -Eq '\{[^{}]*,[^{}]*\}'; then
  echo "Overreach: brace expansion ({a,b}) in a coverage glob. Claude Code gates brace expansion as a fail-safe, quote-blind — so even braces quoted for jest trip it and prompt, and the allowlist can't suppress that. Rewrite brace-free (same scope, prompt-free): use extglob  *.ts?(x)  instead of  *.{ts,tsx} , and pass ONE --collectCoverageFrom per path instead of  {a,b,c} . Quoted [locale]/[product] bracket paths are fine as-is." >&2
  exit 2
fi

# Rule 10f — brace expansion in a PRETTIER file list (e.g. `prettier --write
# dir/__tests__/{A,B,C}.test.tsx`). Naming many files with `{a,b,c}` is the natural shell idiom, but
# Claude Code's brace gate is quote-blind (see Rule 10c) and prompts on it. Prettier is idempotent
# and deterministic, so the prompt-free fix is to format by DIRECTORY glob instead — the few
# already-clean siblings that sweeps in are a no-op. (`--check` with braces is handled by Rule 10b,
# which runs first and redirects to the npm check script.) Runs after 10b so only `--write`-style
# brace lists reach here.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])prettier([[:space:]]|$)' \
   && printf '%s' "$cmd" | grep -Eq '\{[^{}]*,[^{}]*\}'; then
  echo "Overreach: brace expansion ({a,b,c}) in a prettier file list. Claude Code's brace gate is quote-blind and prompts on it. Format by DIRECTORY instead — npx prettier --log-level warn --write \"<dir>/*.test.tsx\" (or just the dir path) per directory you touched; prettier is idempotent so formatting already-clean siblings is a harmless no-op. For edits scattered across many directories, 'npm run format' formats the whole repo (only safe when the working tree is otherwise clean — it rewrites every unformatted file)." >&2
  exit 2
fi

# Rule 10d — curl READ of the LOCAL app (positive allow). Checking status/redirects of local
# routes and fetching server-rendered HTML with the browser's saved cookies is a sanctioned
# same-machine probe. Allow it outright when it can neither exfil nor mutate: every http(s) URL
# is localhost/127.0.0.1 (the HOST pin is the exfil guard — any PORT is still the same machine),
# no -L/--location (so it can't FOLLOW an open-redirect outward — these probes test redirects),
# no request body / upload / method override (read-only GET), no -O, any -o target is /dev/null
# or scratch/tmp, and any -H @header-file is read from scratch/tmp. Anything else (external host,
# -L, a body, output or header-file outside scratch) FALLS THROUGH to a normal prompt — not blocked.
if printf '%s\n' "$leaders" | grep -qx 'curl' \
   && printf '%s' "$cmd" | grep -Eqi 'https?://(localhost|127\.0\.0\.1)([:/]|$)'; then
  curl_ok=yes
  # any http(s) URL that is NOT localhost/127.0.0.1 -> not allowed
  if printf '%s' "$cmd" | grep -Eoi 'https?://[^[:space:]"'"'"'`]+' | grep -Eqiv '^https?://(localhost|127\.0\.0\.1)([:/]|$)'; then curl_ok=no; fi
  # no redirect-follow
  if printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])(-L|--location)([[:space:]]|$)'; then curl_ok=no; fi
  # read-only GET: no body / form / upload / method override
  if printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])(-d|--data|--data-[a-z]+|-F|--form|-T|--upload-file|-X|--request)([[:space:]=]|$)'; then curl_ok=no; fi
  # no remote-name write
  if printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])-O([[:space:]]|$)'; then curl_ok=no; fi
  # every -o/--output target is /dev/null or scratch/tmp
  for o in $(printf '%s' "$cmd" | grep -oE '(-o|--output)[[:space:]]+[^[:space:]]+' | sed -E 's/^(-o|--output)[[:space:]]+//'); do
    case "$o" in /dev/null|*scratchpad*|*/tmp/*|*/private/tmp/*) : ;; *) curl_ok=no ;; esac
  done
  # every -H/--header @file is read from scratch/tmp
  for h in $(printf '%s' "$cmd" | grep -oE '(-H|--header)[[:space:]]+@[^[:space:]]+' | sed -E 's/^(-H|--header)[[:space:]]+@//'); do
    case "$h" in *scratchpad*|*/tmp/*|*/private/tmp/*) : ;; *) curl_ok=no ;; esac
  done
  if [ "$curl_ok" = yes ]; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"curl read of the local app — localhost/127.0.0.1 only, no -L, no body/upload, output discarded or to scratch, header-file from scratch: a same-machine probe with no exfil path. External host, -L, a request body, or output/header-file outside scratch all fall through to a prompt."}}'
    exit 0
  fi
fi

# Rule 10e — jq reading the ENVIRONMENT. jq ships with Claude Code and runs prompt-free (a
# built-in default-allow, in no settings file), and it can read env vars via the `env` builtin or
# `$ENV` — so `jq -n env` / `jq -rn '$ENV.SECRET'` would dump environment variables (possibly
# secrets) into the transcript with no prompt, a silent bypass of the deliberately-gated `printenv`.
# Force a prompt. Gate `$ENV` and an `env` token NOT preceded by `.` — so JSON field access like
# `.env` / `.config.env` is left alone, while the builtin (`env`, `env.KEY`, even quoted at the
# program start like `'env.PATH'`) is caught. A quoted `"env"` string, a `{env: …}` key, or an
# `--arg env` may ALSO ask — an acceptable rare false-prompt; the priority is never a silent dump.
if printf '%s\n' "$leaders" | grep -qx 'jq' \
   && printf '%s' "$cmd" | grep -Eq '[$]ENV([^a-zA-Z_]|$)|(^|[^.a-zA-Z0-9_])env([^a-zA-Z_]|$)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"jq is reading the environment (env builtin / $ENV), which would dump environment variables (possibly secrets) into the transcript prompt-free — the hazard printenv is gated for. Confirm it is intended. Reading a JSON field named .env is not this (it is left alone)."}}'
  exit 0
fi

# Rule 11 — editing a file THROUGH a shell interpreter instead of the Edit/Write
# tool: `sed -i` / `perl -i` (in-place), or a `node`/`python`/`perl` fed inline
# code that writes a file — via `-e`/`-c`, via stdin `-`, or via a heredoc
# (`python3 - <<'PY' … p.write_text(…) … PY`). A blind mutation that also prompts
# (arbitrary code / file write). Read-only inline forms — `node -e` that only
# computes/prints, a heredoc that only reads — have no write call and pass, as
# does running a committed script (`python3 script.py`: no -e/-/heredoc).
if { printf '%s\n' "$leaders" | grep -qxE 'sed|perl' && printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])(-[a-zA-Z0-9]*i|--in-place)([[:space:]=.'\'']|$)'; } \
   || { printf '%s\n' "$leaders" | grep -qxE 'node|python|python3|perl|ruby' \
        && printf '%s' "$rawcmd" | grep -Eq '(-e|-c|--eval|--exec)([[:space:]]|$)|(^|[[:space:]])-([[:space:]]|$)|<<' \
        && printf '%s' "$rawcmd" | grep -Eq 'writeFileSync|writeFile|appendFileSync|appendFile|fs\.write|\.write\(|writelines|write_text'; }; then
  echo "Overreach: editing a file through a shell interpreter (sed -i / perl -i, or node/python fed inline code via -e, stdin -, or a heredoc that writes a file) — a blind mutation that also prompts. Use the Edit or Write tool: reviewable, harness-tracked, and won't mangle the file on a slightly-off anchor. For a REPEATED edit, use Edit with replace_all (one call per distinct old->new)." >&2
  exit 2
fi

# Rule 11b — any remaining sed (read-only forms; `sed -i` is caught above). Claude
# Code's built-in classifier now gates sed even for a plain `s///` substitution
# (it can't rule out write `w` / execute `e` commands), so every sed prompts and
# the prompt teaches nothing. Steer off it: a read or transform the agent is about
# to consume rarely needs sed — run the plain command and read its output, or use
# the Read tool. Edits go through Edit/Write (Rule 11).
if printf '%s\n' "$leaders" | grep -qxE 'sed'; then
  echo "Overreach: Claude Code gates sed (even a read-only s/// substitution), so it always prompts and teaches nothing. Don't reach for sed. For a file edit use the Edit/Write tool. For a read or text transform, run the plain command and read its raw output (e.g. \`ls DIR\` rather than \`ls | sed 's|.*/||'\`), or use the Read tool — you're about to consume the output yourself and rarely need the transform." >&2
  exit 2
fi

# Rule 11c — an ABSOLUTE path with embedded `../` traversal (e.g.
# `/Users/…/example-frontend/../../../../private/tmp/…`). Starting from an absolute
# root and then climbing out with `..` is always reducible to a plain canonical
# path; Claude Code's own traversal gate prompts on it ("may follow a symlink
# outside the working directory"), teaching nothing. Redirect to the canonical
# absolute path. Uses $cmd so a quoted path is still seen; a relative `../sibling`
# (no leading `/`) is left alone — only an absolute path that re-climbs matches.
# (Verified 2026-10-14: CC's gate fires on INTERIOR relative `dir/..` too, e.g.
# `src/../foo`, but NOT on a LEADING `../foo` — no directory segment precedes the `..`.
# Leading `../` is thus correctly left alone; interior relative `dir/..` also prompts but
# agents rarely emit it, so the rule is deliberately not widened for it.)
if printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])/[^[:space:]]*/\.\.(/|$|[[:space:]])'; then
  echo "Overreach: an absolute path with embedded ../ traversal (…/example-frontend/../../../private/tmp/…). It climbs out of the project and trips Claude Code's traversal gate. Write the canonical absolute path directly — the scratchpad is already absolute (/private/tmp/claude-…/…/scratchpad/…), no ../ needed — or use the Read tool with that path." >&2
  exit 2
fi

# Rule 11d — a literal \$<digit> inside DOUBLE quotes (e.g. `--text "\$62.12/MWh"`).
# In double quotes the shell expands `\$6` (usually to empty), so the value is
# silently mangled ("\$62.12/MWh" -> "2.12/MWh"); the `\$` also trips Claude Code's
# expansion prompt. Single-quote it so the `\$` stays literal. Uses $cmd (raw) so the
# double-quoted span survives; a single-quoted '\$62…', a braced "\${10}", or a
# letter var "\$HOME" do not match (digit must follow `\$` immediately).
if printf '%s' "$cmd" | grep -Eq '"[^"]*\$[0-9]'; then
  echo "Overreach: a literal \$<digit> inside double quotes (e.g. --text \"\$62.12/MWh\"). In double quotes the shell expands \$6 (usually to empty) and silently mangles the value to \"2.12/MWh\"; the \$ also trips Claude Code's variable-expansion prompt. Single-quote the value so the \$ stays literal (e.g. '\$62.12/MWh') — which also stops the prompt." >&2
  exit 2
fi

# Rule 11e — an UNQUOTED Next.js route-group path segment: `(group)` or `[dynamic]` glued to a
# path (e.g. `ls src/app/[locale]/(shell)/_components`). Those dirs have literal parens/brackets;
# unquoted, bash rejects the `(` (syntax error) and Claude Code's subshell/glob gate prompts.
# Double-quoting the path makes it literal and prompt-free (verified: quoted `[locale]` and
# `(shell)` both list fine). Detection strips quoted spans FIRST, so an already-quoted path does
# NOT match — only a route-group paren/bracket that survives stripping (i.e. was unquoted) fires.
# `/(` targets a paren glued after a path separator (a real subshell `(cd …)` / `$(…)` has a
# space or `$` before `(`, not `/`, so neither matches).
rgstripped="$(printf '%s' "$cmd" | sed -E 's/"[^"]*"//g; s/'\''[^'\'']*'\''//g')"
if printf '%s' "$rgstripped" | grep -Eq '/\([a-zA-Z0-9_.-]+\)|/\[[a-zA-Z0-9_.]+\]'; then
  echo "Overreach: an unquoted route-group path segment — a Next.js (group) or [dynamic] dir glued into a path, e.g. src/app/[locale]/(shell)/_components. The parens/brackets are literal, but unquoted, bash rejects the '(' and Claude Code's subshell/glob gate prompts. Double-quote the whole path and it is literal and prompt-free: ls \"src/app/[locale]/(shell)/_components\" (quote each such path arg)." >&2
  exit 2
fi

# Rule 12 — reading a DIFF or COMMIT through `gh api` / `gh pr diff` instead of the local
# checkout. `gh pr diff`, `gh api …/commits/<sha>`, `…/compare/a...b`, `…/pulls/<n>/files`
# all fetch over the API; the same thing is in your local checkout, faster and offline, via
# plain git — redirect those. The redirect ASSUMES the repo is one you have locally, which
# holds for your own branches/PRs (the common case); one `git fetch` covers a missing ref.
# File CONTENTS reads (`…/contents/<path>`) are deliberately NOT caught: a dependency's
# upstream repo often isn't checked out, so the Read tool / local git can't reach its
# CONTRIBUTING / LICENSE / source file — reading it over the API is legitimate and has no
# local equivalent, so it flows to Rule 13's gh-api read-allow instead. (A commit/compare of
# a repo you don't have locally still mis-redirects here — rarer than reading a file; fix on
# recurrence.) The `gh api` branch matches $dequoted (NOT $scan) so a QUOTED URL —
# `gh api "repos/.../commits/<sha>"` — is caught too; $scan would delete the quoted span and
# let the quoted form reach Rule 13's allow and be auto-approved over the API.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])gh[[:space:]]+pr[[:space:]]+diff([[:space:]]|$)' \
   || printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])gh[[:space:]]+api[[:space:]][^;|&]*(commits/|compare/|pulls/[^;|&]*files)'; then
  echo "Overreach: reading a diff or commit through gh (gh pr diff, or gh api …/commits|compare|pulls/<n>/files) for a repo you have checked out locally. Those hit the API; it's all in your local checkout, faster. For a diff or commit, use plain git — 'git show <sha>', 'git log <a>..<b>', 'git diff <a>...<b>' (read-only, whitelist-passing; 'git fetch' first if the ref is missing). For a PR's changed files, fetch and diff locally — 'git fetch origin pull/<n>/head' then 'git diff <base>...FETCH_HEAD -- <paths>' (a sibling repo: 'git -C <path> …', now allowlisted). Reading a FILE's contents from a repo you don't have — e.g. a dependency's policy file — is fine over gh api and not redirected here." >&2
  exit 2
fi

# Rule 12b — computing a merge-base via command substitution ($(git merge-base …)) to
# feed a diff/log range. CC can't check $(...) output in advance, so it prompts. Git's
# range syntax takes the merge-base natively with no substitution: `A...B` (three dots)
# diffs/logs from the merge-base of A and B. Redirect to that. Uses $cmd so the raw
# $( ) is seen (it isn't a quoted span, so $scan keeps it, but $cmd is unambiguous).
if printf '%s' "$cmd" | grep -Eq '\$\(git[[:space:]]+merge-base'; then
  echo "Overreach: computing a merge-base with command substitution (\$(git merge-base …)) — CC can't check \$(...) output in advance, so it prompts. Use git's range syntax, which takes the merge-base natively with no \$(): 'git diff <base>...HEAD --stat' or 'git log <base>...HEAD' (three dots = since the merge-base). Note 'git diff A...B' is COMMITTED changes since the branch point; for uncommitted too, add a plain 'git diff'." >&2
  exit 2
fi

# Rule 13 — read-only `gh api` REST GET (positive allow). Reading GitHub over the API —
# PR review comments (`pulls/<n>/comments`, the inline diff-line threads `gh pr view` can't
# return), reviews, issue comments, PR/issue metadata — is normal activity, no different from
# the already-allowlisted `gh pr view`/`list`/`checks`. But `gh api <path>` has no safe blanket
# allowlist entry: any path takes a write flag (`-f`/`-F`/`--field`/`--raw-field`/`--input` make
# it a POST; `-X/--method POST|PUT|PATCH|DELETE` forces a write), so a settings `Bash(gh api *)`
# would auto-approve a comment POST or a label DELETE. Allow the READ shape here instead, failing
# to a prompt on anything that could write. gh api always talks to the authenticated GitHub host
# (no arbitrary-host exfil) and a GET carries no body, so a literal-path read with no write flag
# and no mutating method is exfil- and mutation-safe. Conditions (ALL): the call is `gh api` and
# NOT graphql (that is Rule 13b); every segment leader is gh or jq, so a chained mutation can't
# ride the allow; no command substitution; no output redirection; no shell variable (a `$n` PR
# number must be inlined — CC gates `$` anyway); no write flag; no mutating method. The
# diff-shaped commits/compare/<n>/files reads are redirected to local git by Rule 12 (which runs
# first, quoted form included), so they never reach here; a `…/contents/<path>` file read is NOT
# redirected (a dependency's file may have no local copy) and is allowed here.
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])gh[[:space:]]+api([[:space:]]|$)' \
   && ! printf '%s' "$dequoted" | grep -Eq '(^|[[:space:]])graphql([[:space:]]|$)' \
   && ! printf '%s\n' "$leaders" | grep -qvxE 'gh|jq' \
   && ! printf '%s' "$cmd" | grep -Eq '\$\(|`' \
   && ! printf '%s' "$scan" | grep -q '>' \
   && ! printf '%s' "$dequoted" | grep -q '[$]' \
   && ! printf '%s' "$cmd" | grep -Eq '(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=]|$)|(-X|--method)[[:space:]]+(POST|PUT|PATCH|DELETE)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only gh api REST GET (no write flag, no mutating method, literal path, gh/jq only) — reading GitHub, same as the allowlisted gh pr view. A field flag (-f/-F/--field/--raw-field/--input) or -X POST|PUT|PATCH|DELETE makes it a write and falls through to a prompt."}}'
  exit 0
fi

# Rule 13b — read-only `gh api graphql` query (positive allow). Inline review-thread resolution
# state (`reviewThreads{ isResolved … }`) has no REST or `gh pr view` equivalent and is exactly
# what a PR-comment sweep needs. graphql ALWAYS passes the document via `-f query=` (a field flag),
# so Rule 13's "no field flag" test can't clear it; the read/write discriminator is instead the
# GraphQL operation type. A mutation MUST carry the top-level `mutation` keyword (an anonymous
# `{ … }` or `query { … }` is a read; there is no other way to mutate), so allow when the command
# carries no `mutation` keyword — a mutation (resolveReviewThread, addComment, mergePullRequest…)
# keeps the keyword and falls through to a prompt. Same chaining / substitution / redirect guards
# as Rule 13. The query is single-quoted, so its GraphQL `$owner`/`$number` variables are literal,
# not shell expansion (hence no `$` exclusion here, unlike Rule 13's REST path).
if printf '%s' "$dequoted" | grep -Eq '(^|[^[:alnum:]_])gh[[:space:]]+api[[:space:]]+graphql([[:space:]]|$)' \
   && ! printf '%s\n' "$leaders" | grep -qvxE 'gh|jq' \
   && ! printf '%s' "$cmd" | grep -Eq '\$\(|`' \
   && ! printf '%s' "$scan" | grep -q '>' \
   && ! printf '%s' "$cmd" | grep -Eiq '(^|[^a-zA-Z])mutation([^a-zA-Z]|$)' \
   && ! printf '%s' "$cmd" | grep -Eq '(-X|--method)[[:space:]]+(POST|PUT|PATCH|DELETE)'; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"read-only gh api graphql query (no mutation keyword, gh/jq only) — e.g. reviewThreads{isResolved …}, which has no gh pr view / REST equivalent. A GraphQL mutation carries the top-level mutation keyword and falls through to a prompt."}}'
  exit 0
fi

# Rule 14 — gh's global `--repo`/`-R` placed BEFORE the subcommand
# (`gh --repo <owner/repo> pr view …`). It shifts the subcommand past the start, so
# the command no longer begins `gh pr view` and misses the `gh pr view *` allowlist
# prefix — it prompts. gh accepts the flag AFTER the subcommand too, so move it there.
if printf '%s' "$scan" | grep -Eq '(^|[^[:alnum:]_])gh[[:space:]]+(-R|--repo)([[:space:]=]|$)'; then
  echo "Overreach: gh's '--repo'/'-R' flag placed before the subcommand ('gh --repo <owner/repo> pr view …') no longer starts with 'gh pr view', so it misses the 'gh pr view *' allowlist and prompts. gh takes the flag after the subcommand — write 'gh pr view <n> --repo <owner/repo> …' and it auto-approves." >&2
  exit 2
fi

# Rule 14b — gh's `--repo`/`-R` value computed by a command SUBSTITUTION
# (`gh pr view <n> --repo $(cd <dir> && gh repo view --json nameWithOwner -q .nameWithOwner)`).
# Resolving the repo slug dynamically is needless: CC can't check $(...) output before it runs,
# so the whole command prompts (the same fail-safe as $(git merge-base …), Rule 12b). A gh repo
# slug is always known literally. Redirect to the literal form, which matches the `gh pr view *`
# allowlist and runs prompt-free. Uses $cmd so the raw `$(` is seen.
if printf '%s' "$cmd" | grep -Eq '(-R|--repo)([[:space:]]+|=)\$\('; then
  echo "Overreach: gh's '--repo'/'-R' value is a command substitution (\$(…)) — CC can't check \$(...) output before it runs, so it prompts (same fail-safe as \$(git merge-base …)). You already know the repo: pass it literally, 'gh pr view <n> --repo <owner>/<name> …' (the name is the target dir's basename; the owner is your org / the package scope). That matches the 'gh pr view *' allowlist and auto-approves. (Main agent only: alternatively run gh from inside that repo after a standalone 'cd <dir>', with no --repo.)" >&2
  exit 2
fi

exit 0
