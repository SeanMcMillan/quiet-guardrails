#!/usr/bin/env bash
# Test suite for the quiet-guardrails PreToolUse hook.
#
#   bash tests/run.sh [path-to-guard]
#
# Feeds fake tool payloads to the guard and checks each outcome:
#   block  — exit 2 (overreach self-correction); stderr must contain a substring
#   gate   — exit 0 with a permissionDecision:"ask" JSON on stdout (workflow gate)
#   allow  — exit 0, no stdout, no stderr (command passes, or an #override escape)
#
# Requires jq (ships with Claude Code). Runs under an isolated $HOME so the
# escape-log writes don't touch your real ~/.claude.

GUARD="${1:-$(cd "$(dirname "$0")/.." && pwd)/hooks/guard-bash-overreach.sh}"
WGUARD="$(cd "$(dirname "$0")/.." && pwd)/hooks/guard-write-overreach.sh"
export HOME="$(mktemp -d)"
FIXTURE="$(mktemp -d)"           # a fake repo for Rule 10 (package.json + a subdir)
trap 'rm -rf "$HOME" "$FIXTURE"' EXIT
mkdir -p "$HOME/.claude/hooks"   # let escape-log writes land where we can inspect them
mkdir -p "$FIXTURE/sub"
printf '%s\n' '{ "scripts": { "test": "jest --silent", "lint": "eslint --max-warnings=0 .", "format": "prettier --log-level warn --write \"**/*.ts\"", "format:check": "prettier --log-level warn --check \"**/*.ts\"" } }' > "$FIXTURE/package.json"
pass=0 fail=0

run() { # $1 = command, $2 = optional payload cwd; sets $out $err $code
  local payload err_file
  if [ -n "$2" ]; then
    payload="$(jq -nc --arg c "$1" --arg cwd "$2" '{tool_input:{command:$c},cwd:$cwd}')"
  else
    payload="$(jq -nc --arg c "$1" '{tool_input:{command:$c}}')"
  fi
  err_file="$(mktemp)"
  out="$(printf '%s' "$payload" | bash "$GUARD" 2>"$err_file")"
  code=$?
  err="$(cat "$err_file")"
  rm -f "$err_file"
}

ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf 'FAIL  %s\n        %s\n' "$1" "$2"; }

expect_block() { run "$1" "$3"
  if [ "$code" -eq 2 ] && printf '%s' "$err" | grep -qF "$2"; then ok
  else bad "block: $1" "want exit 2 + [$2]; got code=$code err=[$err]"; fi; }
expect_gate()  { run "$1" "$2"
  if [ "$code" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision":"ask"'; then ok
  else bad "gate:  $1" "want ask JSON; got code=$code out=[$out]"; fi; }
expect_allow() { run "$1" "$2"
  if [ "$code" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "allow: $1" "want silent exit 0; got code=$code out=[$out] err=[$err]"; fi; }

runw() { # $1 = Write file_path; sets $out $err $code
  local payload err_file
  payload="$(jq -nc --arg fp "$1" '{tool_input:{file_path:$fp}}')"
  err_file="$(mktemp)"
  out="$(printf '%s' "$payload" | bash "$WGUARD" 2>"$err_file")"
  code=$?
  err="$(cat "$err_file")"
  rm -f "$err_file"
}
expect_block_w() { runw "$1"
  if [ "$code" -eq 2 ] && printf '%s' "$err" | grep -qF "$2"; then ok
  else bad "block(write): $1" "want exit 2 + [$2]; got code=$code err=[$err]"; fi; }
expect_allow_w() { runw "$1"
  if [ "$code" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "allow(write): $1" "want silent exit 0; got code=$code out=[$out] err=[$err]"; fi; }

runsub() { # $1 = command, delivered as if from a subagent (agent_id set); sets $out $err $code
  local payload err_file
  payload="$(jq -nc --arg c "$1" '{tool_input:{command:$c},agent_id:"sub-test"}')"
  err_file="$(mktemp)"
  out="$(printf '%s' "$payload" | bash "$GUARD" 2>"$err_file")"
  code=$?
  err="$(cat "$err_file")"
  rm -f "$err_file"
}
expect_allow_sub() { runsub "$1"
  if [ "$code" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "allow(subagent): $1" "want silent exit 0; got code=$code out=[$out] err=[$err]"; fi; }
expect_gate_sub()  { runsub "$1"
  if [ "$code" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision":"ask"'; then ok
  else bad "gate(subagent): $1" "want ask JSON; got code=$code out=[$out]"; fi; }
expect_block_sub() { runsub "$1"
  if [ "$code" -eq 2 ] && printf '%s' "$err" | grep -qF "$2"; then ok
  else bad "block(subagent): $1" "want exit 2 + [$2]; got code=$code err=[$err]"; fi; }
expect_allow_json()     { run "$1"
  if [ "$code" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision":"allow"'; then ok
  else bad "allow-json: $1" "want allow JSON; got code=$code out=[$out]"; fi; }
expect_allow_json_sub() { runsub "$1"
  if [ "$code" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision":"allow"'; then ok
  else bad "allow-json(subagent): $1" "want allow JSON; got code=$code out=[$out]"; fi; }

echo "== overreach rules (self-correct, exit 2) =="
expect_block 'grep -rn foo src | head -5'      'wired into a pipe'
expect_block 'grep foo src | xargs rm'         'wired into a pipe'   # search into plumbing/mutation
expect_block 'rg foo src | grep bar'           'wired into a pipe'   # search into a second search
expect_block 'cat notes.md'                    "'cat' in a Bash call"
expect_block 'head -20 file.txt'               'to read a file'
expect_block 'npm run test 2>&1 | tail -20'    'capping piped output'
expect_block 'npm run build 2>&1'              'stream-merge'
expect_block 'ls; echo done'                   "chained 'echo'"
expect_block 'cd myrepo && git status'         'git -C'   # cd + git READ -> canonical git -C (Rule 6), main and subagent alike
expect_block '(cd /x && git status)'           'git -C'   # subshell-wrapped cd+git read still caught -> git -C
expect_block 'cd /x && git remote -v'          'bundled in one command'   # cd + git NON-read: git -C rule skips -> main standalone-cd fallback (Rule 6c)
expect_allow_json 'git -C /tmp/x status'                      # read git -C auto-approved (Rule 8f)
expect_allow_json 'git -C /repo branch --list'               # read-only branch listing via git -C (Rule 8g)
expect_allow_json 'git -C /x branch -a --list "*1403*"'      # the real incident: -a + --list + glob pattern
expect_allow_json 'git -C /x branch'                         # bare branch (lists) too
expect_allow_json 'git -C /x branch -r'
expect_gate 'git -C /x branch -D oldfeature'                 # mutating branch gated by Rule 8 ask BEFORE 8g, even via -C
expect_block 'git -C /x branch newfeature'     'git pointed at another repo'   # bare-name CREATE is not a read flag -> still redirects
expect_block 'git -C /x branch --set-upstream-to=origin/x' 'git pointed at another repo'  # upstream edit not a read flag -> still redirects
expect_allow_json "git -C /Users/me/example-project tag --sort=-creatordate --format='%(refname:short) %(creatordate:short)'"  # the incident: read-only tag listing via git -C (Rule 8h)
expect_allow_json 'git -C /x tag -l "v2.*"'                  # tag --list with pattern
expect_allow_json 'git -C /x tag'                            # bare tag (lists) too
expect_block 'git -C /x tag v2.11.0'           'git pointed at another repo'   # bare-name CREATE is not a read flag -> still redirects
expect_gate  'git -C /x tag -d oldtag'                        # delete gated by Rule 8i ask (fires before 8h/Rule 9), even via -C
expect_block 'git --git-dir=/x/.git --work-tree=/x status --short --branch' 'git pointed at another repo'
expect_block 'git --work-tree=/x status'       'git pointed at another repo'
expect_block 'GIT_DIR=/x/.git GIT_WORK_TREE=/x git status --short --branch' 'git pointed at another repo'
expect_block 'GIT_WORK_TREE=/x git status'     'git pointed at another repo'
expect_allow_json 'git -C /x log --oneline -6' # read git -C auto-approved (Rule 8f), any path
expect_allow_json 'git -C /x show 9764edc'
expect_allow_json 'git -C /x status --short'
expect_allow_json 'git -C /x diff HEAD~1'
expect_allow_json 'git -C /x rev-list --left-right --count HEAD...origin/develop'  # rev-list (read-only commit listing) auto-approved
expect_allow_json 'git -C /x ls-remote --heads origin feature/x'  # ls-remote (read-only remote ref query) auto-approved
expect_allow_json 'git -C /x fetch origin pull/486/head'  # fetch (non-destructive) auto-approved
expect_allow_json 'git -C /x fetch'            # bare fetch too
expect_block 'git -C /x difftool HEAD'         'git pointed at another repo'   # difftool (exec) NOT matched by 8f -> redirects
expect_block 'git -C /x --exec-path=/evil log' 'git pointed at another repo'   # injected global flag between path and sub -> NOT auto-approved
expect_block 'find src/[locale] -name "*.tsx"' 'glob character'
expect_block 'for f in a b; do echo $f; done'  'shell loop'
expect_allow 'python3 munge.py data.json'      # committed script with a json ARG: a program run, no parse-code signal -> not Rule 1's business
expect_block "python3 -c \"import json; print(json.load(open('x.json')))\"" 'parsing JSON'  # inline json parse (import json + json.load), no manage.py -> redirects to jq
expect_block "node -e \"console.log(JSON.parse(fs.readFileSync('x.json')))\"" 'parsing JSON'  # node inline JSON.parse -> redirects to jq
expect_allow 'FIX=data.json python3 report.py'  # a .json env-var path on a program run: no parse-code signal -> not triggered
expect_allow 'docker exec -i -e AUDIT_JSON=/tmp/audit.json app python manage.py shell < /scratch/ingest.py'  # Django data-faking: .json is an env-var path, script ingests it into the ORM -> manage.py excludes Rule 1
expect_allow "docker exec app python manage.py shell -c \"from app.models import M; print(M.objects.create(payload=json.loads(raw)))\""  # inline Django ORM build from json.loads -> manage.py excludes Rule 1
expect_block "node -e \"const {spawnSync}=require('child_process'); spawnSync('tsc')\"" 'in the shell'  # Rule 1b orchestration
expect_block "python3 -c \"import subprocess; subprocess.run(['tsc'])\""               'in the shell'
expect_allow "node -e \"console.log(1 + 1)\""                                          # plain compute, no child process
expect_block 'sed -i "s/a/b/" f'               'shell interpreter'
expect_block 'sed -Ei "s/a/b/" f'              'shell interpreter'   # combined-flag fix (#6)
expect_block 'perl -pi -e "s/a/b/" f'          'shell interpreter'   # perl -pi fix (#6)
expect_block 'perl -0pi -e "s/a/b/g" f.test.tsx g.test.tsx'  'shell interpreter'  # -0pi: DIGIT in the flag bundle still means in-place
expect_block 'cd "/x/(shell)/__tests__" && perl -0pi -e "s/a/b/" *.test.tsx'  'shell interpreter'  # cd into a route-group dir + in-place perl still caught
expect_block_sub 'cd "/x/(shell)/__tests__" && perl -0pi -e "s/a/b/" *.test.tsx && git diff --stat'  'shell interpreter'  # subagent (Rule 6 carved out): perl still caught before the chained git
expect_block 'perl -0ni -e "..." f'            'shell interpreter'   # -0ni too
expect_block "sed 's/a/b/' f"                  'gates sed'           # read-only sed steered off (Rule 11b)
expect_block "ls | sed 's|.*/||'"              'gates sed'           # read-only sed in a pipe
expect_block $'python3 - <<PY\np.write_text("x")\nPY'   'shell interpreter'  # heredoc python that writes (Rule 11 stdin/heredoc)
expect_block $'node - <<JS\nfs.writeFileSync("f","x")\nJS' 'shell interpreter'  # stdin-dash node write
expect_allow $'python3 - <<PY\nprint(1+1)\nPY'                              # read-only heredoc python still passes
expect_block 'grep -n meter /Users/me/projects/example-frontend/../../../private/tmp/x/Main.html' 'traversal'  # Rule 11c
expect_allow 'grep -n meter /private/tmp/claude-501/x/scratchpad/Main.html'  # clean absolute, no ..
expect_allow 'grep -n meter ../example-api/foo.ts'                           # relative ../sibling not caught
expect_block 'agent-browser wait --text "$62.12/MWh"'  'inside double quotes'  # Rule 11d: $digit expands + mangles
expect_allow "agent-browser wait --text '\$62.12/MWh'"                         # single-quoted literal is fine
expect_allow 'echo "$HOME"'                                                    # letter var, not $<digit>
expect_allow 'echo "${10}"'                                                    # braced, digit not immediately after $

echo "== workflow gates (force a prompt, exit 0 + ask) =="
expect_gate 'git add .'
expect_gate 'git commit -m "wip"'
expect_gate 'git push origin main'
expect_gate 'git reset --hard HEAD'
expect_gate 'git branch -D old'
expect_gate 'git branch -M old new'            # rename still gates
expect_gate 'git tag -d oldtag'                # Rule 8i: tag delete
expect_gate 'git tag -f v1.0 HEAD'             # Rule 8i: tag force-overwrite
expect_gate 'git tag --delete v1.0'            # long form
expect_allow 'git tag --sort=-creatordate --format="%(refname:short)"'  # read-only tag listing (no -C) stays silent, not gated by 8i
expect_allow 'git tag --sort -creatordate'     # space-separated sort value: creatordate's d/f not misread as a flag
expect_gate 'git branch -D old && git diff -M x'  # mutating branch in the FIRST segment still gates after the cut
expect_gate 'git "push" --force'               # quoted-subcommand fix (#1)
expect_gate 'git p"u"sh'                        # split-quote fix (#1)

echo "== escape hatch (#override) =="
expect_allow 'cat notes.md #override'                    # real trailing marker bypasses overreach
expect_block 'cat "#override.md"' "'cat' in a Bash call" # quoted marker in DATA does not escape (fix #4)
expect_gate  'git add . #override'                       # #override never skips a workflow gate

echo "== passes (allow, silent) =="
expect_allow 'git status'
expect_allow 'git log --oneline -20'
expect_allow 'git branch --list'
expect_allow 'git branch --show-current && git diff -M --name-status --diff-filter=AMD origin/develop...HEAD'  # read branch + diff -M: the -M is git diff's, NOT a branch rename (Rule 8 segment-cut)
expect_allow 'grep -rn foo src'
expect_allow 'grep -c foo src | wc -l'         # grep|wc count exemption
expect_allow 'rg foo src | sort | uniq -c | sort -rn'        # rg aggregation tally (Rule 2 reducers)
expect_allow 'npm run typecheck | rg foo | sort | uniq -c'   # producer | search | reducers
expect_allow 'npm run build | grep -E error'                 # producer | terminal search
expect_gate  'sort -o out.txt data.txt'                      # sort -o write vector (Rule 8d ask)
expect_gate  'sort --output=out.txt data.txt'                # long form
expect_allow 'sort -rn data.txt'                             # read-mode sort stays silent
expect_allow 'rg -o foo src | sort | uniq -c | sort -n'      # rg -o must NOT trip the sort gate (segment-bound)
expect_allow 'grep -o foo src | sort | uniq -c'              # grep -o likewise
expect_gate  'git grep -O foo -- src'                        # git grep -O pager/exec (Rule 8e)
expect_gate  'git grep --open-files-in-pager foo'            # long form
expect_gate  'git -C /x grep -Oevil foo -- src'              # Rule 8e now catches the -C form (grep is the 3rd token, not 2nd)
expect_allow 'git grep -n foo origin/develop -- pkg/models.py'  # read-mode git grep stays silent
expect_gate  'rg --pre ./decode.sh foo src'                   # rg --pre exec vector (Rule 8k ask)
expect_gate  "rg --pre='sh -c evil' foo src"                  # = form, quoted value
expect_gate  'npm run build | rg --pre cat error'             # rg segment after a producer still caught
expect_allow "rg --pre-glob '*.gz' foo src"                   # --pre-glob alone runs nothing
expect_allow 'rg --no-pre foo src'                            # --no-pre disables it
expect_gate  'uniq data.txt out.txt'                          # uniq's 2nd operand is an output file (Rule 8l ask)
expect_gate  'sort data.txt | uniq - out.txt'                 # stdin '-' counts as the input operand
expect_gate  'uniq -c -- data.txt out.txt'                    # operands after -- still counted
expect_allow 'uniq -c data.txt'                               # one operand: read
expect_allow 'uniq -f 1 data.txt'                             # -f's value isn't an operand
expect_allow 'uniq data.txt 2>/dev/null'                      # a redirect isn't an operand
expect_allow_json 'git -C /x grep -n "DashboardFooterSettings\|LocaleSwitcher" develop -- src'  # read-only git -C grep auto-approved (Rule 8j)
expect_allow_json 'git -C /x grep -n foo develop -- src'     # plain read-only git -C grep too
expect_block 'git diff --name-only -z | xargs -0 npx prettier --log-level warn --write src/x.ts' 'directly'  # Rule 2c
expect_allow 'npx prettier --log-level warn --write src/x.ts'  # direct form passes
expect_block 'grep -nE "^#{1,3} " docs/notes/CLEANUP-NOTES.md' 'numeric brace interval'  # Rule 2d: the incident, {1,3} in ERE
expect_block 'rg "a{2,4}" src' 'numeric brace interval'                                   # rg interval
expect_block 'sed -nE "/x{1,}/p" file' 'numeric brace interval'                          # sed interval {1,}
expect_allow 'grep -nE "^#+ " docs/notes/CLEANUP-NOTES.md'                                # brace-free form passes
expect_allow 'grep -E "x{3}" file'                                                        # exact count, no comma -> not an expansion, not caught
expect_allow 'grep foo {a,b}.txt'                                                         # non-numeric filename brace -> not this rule (CC's own gate handles it)
expect_allow 'ls -la'

echo "== Rule 10 — raw/npx tool with a wrapping package.json (cwd-aware) =="
expect_block 'npx jest'              "running 'jest' raw/npx"   "$FIXTURE"
expect_block 'jest --watch'          "running 'jest' raw/npx"   "$FIXTURE"
expect_block 'npx eslint .'          "running 'eslint' raw/npx" "$FIXTURE"
expect_block 'npx jest --coverage x' "running 'jest' raw/npx"   "$FIXTURE"
expect_block 'npx jest'              "running 'jest' raw/npx"   "$FIXTURE/sub"  # nearest package.json is one dir up
expect_allow 'npx jest'              "$HOME"                                    # control: no wrapping script above -> passes

echo "== Rule 10b — prettier --check redirected to the wrapping npm script =="
expect_block 'npx prettier --check "src/app/[locale]/[product]" src/utils src/app/__tests__/auth.config.test.ts' 'npm run format:check' "$FIXTURE"  # the real incident
expect_block 'npx prettier --log-level warn --check src/x.ts' 'npm run format:check' "$FIXTURE"  # even the "proper" scoped --check redirects to whole-repo
expect_block 'prettier --check .'    'npm run format:check' "$FIXTURE"          # bare prettier --check too
expect_allow 'npx prettier --log-level warn --write src/x.ts' "$FIXTURE"       # --write (scoped format) is NOT redirected — stays allowlisted
expect_allow 'npx prettier --check src/x.ts' "$HOME"                           # control: no prettier --check script above -> doesn't fire

echo "== Rule 10c — brace expansion in a coverage glob redirected to brace-free form =="
expect_block 'npm run test:coverage -- --findRelatedTests "src/actions/auth.actions.ts" --collectCoverageFrom="src/{actions/auth.actions,proxy}.ts?(x)" --collectCoverageFrom="src/app/[locale]/[product]/**/*.{ts,tsx}"' 'brace expansion'  # the real incident
expect_block 'npx jest --collectCoverageFrom="src/**/*.{ts,tsx}" --findRelatedTests src/x.ts' 'brace expansion' "$HOME"  # jest + {ts,tsx}; $HOME so Rule 10 (raw jest) can't fire first
expect_allow 'npm run test:coverage -- --findRelatedTests "src/app/[locale]/page.tsx"'  # no braces, quoted bracket path is fine
expect_allow 'npm run test:coverage -- --collectCoverageFrom="src/{x}.ts"'              # single {x}, no comma -> not an expansion
expect_allow 'mkdir -p "src/foo/{a,b,c}"'                                                # braces outside a coverage/jest context -> not force-rewritten

echo "== Rule 10f — brace expansion in a prettier file list -> directory glob =="
expect_block 'npx prettier --log-level warn --write dashboard/_components/__tests__/{PanelA,PanelB,PanelC}.test.tsx transactions/_components/__tests__/{X,Y}.test.tsx' 'by DIRECTORY'  # the incident
expect_block 'prettier --write "src/foo/{A,B}.tsx"' 'by DIRECTORY'                # bare prettier too
expect_allow 'npx prettier --log-level warn --write "real-time-data/_components/__tests__/" "consumption/__tests__/"'  # directory args, no braces -> the correct form passes
expect_allow 'npx prettier --log-level warn --write "src/foo/__tests__/*.test.tsx"'      # glob, no braces -> passes

echo "== Rule 10d — curl read of the local app auto-approved (localhost, no exfil/mutate) =="
expect_allow_json 'curl -s -o /dev/null -w "%{http_code} %{redirect_url}\n" -H @/private/tmp/x/scratchpad/cookie-header.txt http://localhost:3000/foo/accounts'  # authed probe
expect_allow_json 'curl -s -o /dev/null -w "%{http_code}\n" "http://localhost:3000/%2Fevil.example/suppliers/xyz"'  # open-redirect probe: evil.example in PATH, host is localhost
expect_allow_json 'curl -s -o /tmp/x.html -w "%{http_code}\n" -H @/tmp/c http://127.0.0.1:3001/bar'  # 127.0.0.1, port 3001, html to /tmp
expect_allow_json "curl -s -o /dev/null -w '%{http_code}\n' http://localhost:3000/login"  # plain liveness
expect_allow 'curl -s https://evil.example/x'                                           # external host -> falls through to prompt
expect_allow 'curl -s -o /dev/null http://localhost:3000/a https://evil.example/b'      # mixed localhost + external -> prompt
expect_allow 'curl -s -L -o /dev/null http://localhost:3000/x'                          # -L could follow a redirect outward -> prompt
expect_allow 'curl -s -X POST -o /dev/null http://localhost:3000/x'                     # method override (mutation) -> prompt
expect_allow "curl -s -d 'a=b' http://localhost:3000/x"                                 # request body -> prompt
expect_allow 'curl -s -o /Users/me/x.html http://localhost:3000/x'                      # output outside scratch -> prompt
expect_allow 'curl -s -H @/Users/me/.ssh/id_rsa http://localhost:3000/x'                # header-file outside scratch -> prompt
expect_allow 'curl -s -O http://localhost:3000/x'                                       # remote-name write -> prompt

echo "== Rule 10e — jq reading the environment is gated (printenv-bypass closure) =="
expect_gate 'jq -n env'                                                                 # env builtin
expect_gate "jq -rn '\$ENV.HOME'"                                                       # \$ENV
expect_gate "jq -rn 'env.PATH'"                                                         # builtin quoted at program start
expect_allow "jq -r '.env' package.json"                                                # .env field access -> not gated (prompt-free jq)
expect_allow "jq -r '.scripts | keys[]' package.json"                                   # ordinary piped filter -> not gated

echo "== Rule 6b — redundant 'cd <cwd> && git' dropped =="
expect_block 'cd /x/proj && git status --short; git log --oneline -8; ls docs; ls' 'already in' '/x/proj'  # the incident: cd to the dir you're in
expect_block 'cd /x/proj && git status' 'already in' '/x/proj'                            # minimal redundant form
expect_block 'cd /x/proj/ && git status' 'already in' '/x/proj'                           # trailing slash normalized
expect_block 'cd /other/dir && git status' 'git -C' '/x/proj'                             # DIFFERENT dir -> not redundant; cd+git read -> git -C (Rule 6)
expect_allow 'cd /x/proj && npm run build' '/x/proj'                                      # redundant cd but no git -> not the prompting case, left alone
expect_allow 'git status --short' '/x/proj'                                               # control: no cd -> guard silent (CC read-classifies it)

echo "== Rule 11e — unquoted route-group path corrected to quote it =="
expect_block 'ls src/app/[locale]/(shell)/_components' 'route-group'                       # the incident: unquoted (shell)
expect_block 'ls /Users/me/app/[locale]/dashboard' 'route-group'                          # unquoted [locale] alone
expect_block 'git log --oneline -- src/app/(marketing)/page.tsx' 'route-group'            # general (any command)
expect_allow 'ls "src/app/[locale]/(shell)/_components"'                                   # QUOTED -> correct form, passes
expect_allow "ls 'src/app/[locale]/(shell)'"                                               # single-quoted -> passes
expect_allow 'ls src/app/dashboard/_components'                                            # no route-group segment -> passes

echo "== Rule 9b — cosmetic git flag (pager/color) that no-ops under capture, breaks the allowlist =="
expect_block 'git -c core.pager=cat show f491d6c --stat' 'no-ops under capture'
expect_block 'git --no-pager log --oneline -20'          'no-ops under capture'
expect_block 'git -c color.ui=never diff origin/develop...HEAD --stat -- f' 'no-ops under capture'  # color disabler
expect_block 'git --no-color log --oneline -5'           'no-ops under capture'
expect_gate  'git -c core.pager=cat commit -m wip'       # mutation still gates first (Rule 8b), not corrected

echo "== Rule 8c — git branch --format/--sort redirected to git for-each-ref =="
expect_block "git branch -a --sort=-committerdate --format='%(refname:short)'" 'for-each-ref'
expect_allow "git for-each-ref --sort=-committerdate --format='%(refname:short)' refs/heads"  # approved target not caught
expect_allow 'git branch'                                # plain listing not redirected
expect_gate  'git branch -D oldbranch'                   # mutating branch still gates (Rule 8), not redirected
expect_allow 'git show f491d6c --stat --date=short'      # control: plain git show, no pager flag

echo "== Rules 12/13/14 — gh reads (local-git redirect; gh api/graphql read-allow; flag-order) =="
expect_block 'gh pr diff 42'                            'reading a diff or commit'
expect_block 'gh api repos/o/r/commits/abc123'          'reading a diff or commit'
expect_block 'gh api "repos/o/r/commits/abc123"'        'reading a diff or commit'   # Rule 12 now matches the QUOTED form too ($dequoted)
expect_block 'gh api repos/o/r/compare/main...feature'  'reading a diff or commit'
expect_block "gh api repos/o/r/pulls/486/files --paginate --jq '.[]'" 'reading a diff or commit'  # Rule 12 PR files
# File CONTENTS reads are NOT redirected — a dependency's upstream repo may have no local copy, so
# the Read tool / local git can't reach the file. Flows to Rule 13's gh-api read-allow instead.
expect_allow_json 'gh api repos/o/r/contents/sections/x.yml?ref=main'                  # own-repo file read: allowed (Read tool is nicer but not forced)
expect_allow_json 'gh api repos/some-dep/lib/contents/CONTRIBUTING.md'                  # the incident: a dependency's AI-contribution policy, not checked out locally
expect_allow_json 'gh api repos/some-dep/lib/contents/.github/CONTRIBUTING.md --jq .content'  # same, decoding the base64 payload with --jq
# Rule 13 — read-only gh api REST GET is a positive ALLOW (was a redirect to gh pr view, which never
# carried the inline diff-line comments). Quoted URL is the real incident shape (dodged the old redirect).
expect_allow_json 'gh api repos/o/r/pulls/42/comments'                               # inline review comments (REST read)
expect_allow_json 'gh api --paginate "repos/{owner}/{repo}/pulls/585/comments"'      # the incident: quoted URL, {owner} placeholder
expect_allow_json "gh api \"repos/o/r/pulls/42/reviews\" --jq '.[].state'"           # reviews read, --jq built-in
expect_allow_json "gh api repos/o/r/pulls/42/reviews | jq '.[].state'"               # piped to jq (leaders gh+jq only)
expect_allow_json 'gh api repos/o/r/issues/42/comments'                              # issue comments read
expect_allow_json 'gh api user'                                                      # general GitHub read
expect_allow "gh api repos/o/r/pulls/584/comments/4514364623/replies -f body='Not changing this.'"  # reply WRITE (-f POST): excluded -> prompts
expect_allow 'gh api repos/o/r/pulls/42/comments -X POST -f body=hi'  # explicit POST -> write, excluded -> prompts
expect_allow 'gh api repos/o/r/issues/comments/123 -X DELETE'        # DELETE -> write, excluded -> prompts
expect_allow 'gh api "repos/o/r/pulls/$n/comments"'                  # shell var $n in the path: excluded (inline the number) -> prompts
expect_allow 'gh api repos/o/r/pulls/42/comments > out.json'         # output redirect: excluded -> prompts
expect_allow 'gh api repos/o/r/pulls/42/comments && rm -rf x'        # chained non-gh/jq leader: excluded -> no blanket allow
expect_block 'gh --repo o/r pr view 196 --json title'   'flag placed before the subcommand'
# Rule 13b — read-only gh api graphql (no `mutation` keyword) is a positive ALLOW; a mutation prompts.
expect_allow_json "gh api graphql -f query='{ reviewThreads }'"  # inline threads read: no gh pr view / REST equivalent
expect_allow_json "gh api graphql -f query='query{repository(owner:\"acme\",name:\"web-app\"){pullRequest(number:42){reviewThreads(first:50){nodes{isResolved path}}}}}'"  # the incident shape
expect_allow_json "gh api graphql -f query='query(\$owner:String!){repository(owner:\$owner,name:\"r\"){id}}' -F owner=acme"  # single-quoted GraphQL \$vars + -F input: still a read
expect_allow "gh api graphql -f query='mutation{resolveReviewThread(input:{threadId:\"x\"}){thread{id}}}'"  # mutation keyword -> excluded -> prompts
expect_block 'git diff $(git merge-base origin/develop HEAD) --stat -- src'  'range syntax'  # Rule 12b: $(merge-base) -> A...B
expect_allow 'git diff origin/develop...HEAD --stat -- src'   # the ... form passes (no command substitution)
expect_allow 'gh pr view 42 --comments'                 # correct form: read-only, whitelistable
expect_allow 'gh pr view 42 --json state,mergedAt'      # PR metadata via gh pr view is fine
expect_allow 'gh pr view 196 --repo o/r --json title'  # Rule 14's target: --repo after the subcommand
expect_block 'gh pr view 215 --repo $(cd /x/api-docs && gh repo view --json nameWithOwner -q .nameWithOwner) --json title,body'  'command substitution'  # Rule 14b: --repo $(...) -> literal
expect_block 'gh pr view 215 --repo=$(gh repo view --json nameWithOwner)'  'command substitution'  # Rule 14b: --repo=$(...) form too
expect_allow 'gh pr view 215 --repo acme/api-docs --json title,body'  # the literal form Rule 14b steers toward
expect_allow 'git show abc123 --stat'                   # the git form Rule 12 steers toward

echo "== heredoc bodies are data, not shell (no false overreach) =="
hd_py="$(printf '%s\n' \
  "docker exec -i app python manage.py shell <<'PY'" \
  "from consumer.models import Consumer" \
  "for c in Consumer.objects.all():" \
  "    print(c)" \
  "PY")"
expect_allow "$hd_py"                                   # a Python 'for' in the body is not a shell loop
hd_sql="$(printf '%s\n' "psql <<'SQL'" "SELECT * FROM t WHERE a | b;" "SQL")"
expect_allow "$hd_sql"                                  # SQL '|' in the body is not a shell pipe
hd_commit="$(printf '%s\n' "git commit -F - <<'MSG'" "wip | tidy" "MSG")"
expect_gate  "$hd_commit"                               # the shell command around the heredoc still gates

echo "== escape log sanitization =="
LOG="$HOME/.claude/hooks/override-escapes.log"
: > "$LOG"
run "$(printf 'grep x . #override\nEVIL-forged-row')"
rows="$(wc -l < "$LOG" | tr -d ' ')"
if [ "$rows" = "1" ]; then ok; else bad "log sanitize (no forged rows)" "want 1 log row, got $rows"; fi

echo "== Write guard — repo-destined test file authored into scratchpad/tmp =="
expect_block_w '/private/tmp/claude-501/x/scratchpad/probe.test.tsx' 'jest only discovers tests under the project'
expect_block_w '/tmp/zzprobe.spec.ts'                               'jest only discovers tests under the project'
expect_allow_w '/Users/me/project/src/app/[locale]/x/__tests__/probe.test.tsx'  # repo test path (brackets fine) -> allowed
expect_allow_w '/private/tmp/claude-501/x/scratchpad/notes.md'      # non-test scratch file -> allowed
expect_allow_w '/private/tmp/claude-501/x/scratchpad/analyze.ts'    # non-test source scratch -> out of scope, allowed

echo "== subagent — canonical git -C (Rule 6) + carve-out for cd/relocation =="
# Rule 6 (canonical, context-independent): a cd+git READ bundle redirects to the cwd-independent
# `git -C` (prompt-free via Rule 8f) in a subagent too — where it's the ONLY cwd-independent fix.
expect_block_sub 'cd /x && git status' 'git -C'                 # cd+git read in a subagent -> git -C redirect
expect_block_sub 'cd "/Users/me/proj/src/app/[locale]/(shell)/_screens/ncp-optimizer/_components" && git diff origin/develop -- CapacityUtilizationPanel.tsx CurrentNcpPanel.tsx' 'git -C'  # the incident: reviewer subagent, deep route-group dir, file list
expect_allow_json_sub 'git -C "/x/(shell)/_components" diff origin/develop -- A.tsx B.tsx'  # the redirected form: read-only git -C diff auto-approved (Rule 8f); quoted route-group path, bare pathspecs relative to the -C dir
expect_block_sub 'cd "/x/(shell)" && perl -0pi -e "s/a/b/" f.test.tsx && git diff' 'shell interpreter'  # a perl -i co-segment makes Rule 6 skip (not pure cd+git) -> the edit is still caught, not masked
expect_gate_sub 'cd /x && git add .'                            # cd + git MUTATION: Rule 6 is read-scoped, so the mutation gate (8b) fires, not the git -C redirect
expect_allow_json_sub 'git -C /x status'                        # read git -C auto-approved (Rule 8f), not just carve-out
expect_allow_sub 'git --git-dir=/x/.git --work-tree=/x status'  # Rule 9 skipped (git-dir relocation; still prompts at CC — not yet redirected to git -C)
expect_allow_sub 'GIT_DIR=/x/.git git status'                   # Rule 9 skipped (env-var form)
expect_gate_sub  'git -C /x add .'                              # mutation gate (8b) STILL fires in a subagent — carve-out opened no hole
expect_allow_json_sub 'git -C /x log --oneline -6'              # read git -C auto-approved in a subagent (Rule 8f)
expect_allow_json_sub 'git -C /x fetch origin main'
expect_allow_json_sub 'git -C /x branch -a --list "*1403*"'     # the real incident, in a subagent: read-only branch listing auto-approved (Rule 8g)
expect_gate_sub  'git -C /x branch -D oldfeature'               # mutating branch still gated by Rule 8 ask in a subagent
# (the same relocation/cd commands WITHOUT agent_id still block — see the Rule 6 / Rule 9 cases above)

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
