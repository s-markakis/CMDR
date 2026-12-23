#!/usr/bin/env bash
# ============================================================================
# CMDR test suite — exhaustive, self-contained, runs against an isolated
# CMDR_DATA_DIR. Safe to run anywhere (CI or local). Requires: bash, jq.
# Optional (feature paths degrade gracefully if absent): age/gpg, fzf, ssh.
# ============================================================================
set -u
exec </dev/null   # no test should ever block on an interactive prompt

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$ROOT/cmdr.sh"
PASS=0; FAIL=0; FAILED=()

td() { mktemp -d "${TMPDIR:-/tmp}/cmdrT.XXXXXX"; }
# Point CMDR at a fresh, isolated data dir for the next group of tests.
newdata() { CMDR_DATA_DIR="$(td)"; export CMDR_DATA_DIR; }
_strip() { sed $'s/\033\[[0-9;]*m//g'; }

# okc NAME EXPECTED_EXIT -- cmd...    (checks exit code)
okc() { local name="$1" exp="$2"; shift 2; "$@" >/dev/null 2>&1; local rc=$?
  if [ "$rc" = "$exp" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("$name (exit $rc != $exp)"); fi; }
# okg NAME REGEX -- cmd...            (ANSI-stripped output must match)
okg() { local name="$1" re="$2"; shift 2; local out; out=$("$@" 2>&1 | _strip)
  if printf '%s' "$out" | grep -qE -e "$re"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("$name (no match /$re/)"); fi; }
# okng NAME REGEX -- cmd...           (output must NOT match)
okng() { local name="$1" re="$2"; shift 2; local out; out=$("$@" 2>&1 | _strip)
  if printf '%s' "$out" | grep -qE -e "$re"; then FAIL=$((FAIL+1)); FAILED+=("$name (unexpected /$re/)"); else PASS=$((PASS+1)); fi; }

section() { echo "── $* ────────────────────────────────"; }

# Run with a wall-clock cap when a timeout tool exists, so a regression that
# reintroduces an unbounded loop fails the test instead of hanging the suite.
_timeout() {
  if command -v timeout >/dev/null 2>&1; then timeout "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"
  else shift; "$@"; fi
}

section "SYNTAX"
for f in cmdr.sh cmdr_functions.sh cmdr_completion.bash install.sh; do
  okc "syntax:$f" 0 bash -n "$ROOT/$f"
done
for f in "$ROOT"/lib/*.sh; do
  okc "syntax:lib/$(basename "$f")" 0 bash -n "$f"
done
okc "completion-sources" 0 bash -c "source '$ROOT/cmdr_completion.bash'"

section "CRUD + SEARCH + ALIASES"
newdata
okg  "add"            "added successfully"        "$C" -a serve 'echo serving {PORT}' dev --desc 'http' --alias s --alias srv
okc  "add-dup-fails"  1                           "$C" -a serve 'echo x' dev
okg  "show-has-tag"   "serve"                     "$C" -s
okg  "search-cmd"     "serve"                     "$C" -f serving
okg  "search-none"    "No commands matching"      "$C" -f zzzzz
okg  "alias-resolve"  "serving"                   "$C" -n -r srv
okg  "edit"           "updated successfully"      "$C" -e serve 'echo edited {PORT}'
okg  "edit-applied"   "edited"                    "$C" -n -r serve
okc  "edit-missing"   1                           "$C" -e ghost 'echo x'
okg  "delete-y"       "deleted successfully"      "$C" -d serve -y
okc  "delete-missing" 1                           "$C" -d ghost -y

section "SANITIZATION"
newdata
okc  "bad-tag"        1                           "$C" -a 'bad tag' 'echo x' dev
okc  "empty-tag"      1                           "$C" -a '' 'echo x' dev
okg  "param-exec-ok"  "added successfully"        "$C" -a tpl '{tool} -x {TARGET}' net

section "ENV + PLACEHOLDERS"
newdata
"$C" -a scan 'echo nmap {TARGET} -p {PORT:=80}' net >/dev/null 2>&1
"$C" -a req  'echo need {MUST:?}' net >/dev/null 2>&1
okg  "default-ph"     "nmap 1.1.1.1 -p 80"        "$C" -n -r scan 1.1.1.1
okg  "positional"     "nmap 1.1.1.1 -p 443"       "$C" -n -r scan 1.1.1.1 443
okg  "required-miss"  "Required value"            "$C" -n -r req
okg  "required-given" "need yes"                  "$C" -n -r req yes
okg  "env-set"        "Set:"                      "$C" --env TARGET=10.0.0.1
okg  "env-subst"      "nmap 10.0.0.1 -p 80"       "$C" -n -r scan
okg  "env-then-pos"   "nmap 10.0.0.1 -p 9000"     "$C" -n -r scan 9000
okg  "env-clear"      "Cleared:"                  "$C" --env-clear TARGET
okng "env-cleared"    "10.0.0.1"                  "$C" --env
# '&' in a value is inserted verbatim (bash 5.2 patsub_replacement would
# otherwise expand it to the matched text, corrupting URLs).
"$C" --env URL='http://h/?a=1&b=2' >/dev/null 2>&1
"$C" -a geturl 'echo curl {URL}' net >/dev/null 2>&1
okg  "patsub-amp"     "a=1&b=2"                   "$C" -n -r geturl
"$C" --env-clear URL >/dev/null 2>&1
# A self-referential value must terminate (bounded loop), never hang.
"$C" --env LOOP='{LOOP}x' >/dev/null 2>&1
"$C" -a loopy 'echo {LOOP}' net >/dev/null 2>&1
okg  "selfref-bounded" "did not terminate"        _timeout 10 bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -n -r loopy"
"$C" --env-clear LOOP >/dev/null 2>&1

section "HOSTS"
newdata
"$C" -a hs 'echo {TARGET} {OS} {RUSER} {RPORT}' net >/dev/null 2>&1
okg  "host-add"       "Host added"                "$C" --host add 10.10.10.5 --name dc01 --os windows --user admin --port 5985
"$C" --host add 10.10.10.6 --name web01 >/dev/null 2>&1
okg  "host-align"     "windows.*admin"            "$C" --host list
okg  "host-vars"      "10.10.10.5 windows admin 5985" "$C" -n -r hs @dc01
okg  "all-hosts-a"    "dc01"                      "$C" -n -r hs --all-hosts
okg  "all-hosts-b"    "web01"                     "$C" -n -r hs --all-hosts
okc  "unknown-host"   1                           "$C" -r hs @nope
okg  "host-rm"        "Host removed"              "$C" --host rm web01
okc  "host-bad-sub"   1                           "$C" --host frobnicate

section "ETC-HOSTS SYNC"
newdata
ETC="$CMDR_DATA_DIR/etc_hosts"
printf '127.0.0.1\tlocalhost\n' > "$ETC"
export CMDR_ETC_HOSTS="$ETC"
okc  "etc-bad-ip"      1                           "$C" --host add 999.1.1.1 --name bad --hostname bad.htb
okc  "etc-bad-name"    1                           "$C" --host add 10.0.0.1 --name bad --hostname 'bad name!'
"$C" --host add 10.129.51.189 --name snapped --hostname 'snapped.htb admin.snapped.htb' >/dev/null 2>&1
okg  "etc-sync"        "Synced 1 host"             "$C" --host sync-etc
okg  "etc-line"        "10.129.51.189[[:space:]]+snapped.htb admin.snapped.htb"  cat "$ETC"
okg  "etc-marker"      "cmdr:default"              cat "$ETC"
okg  "etc-preserved"   "127.0.0.1"                 cat "$ETC"
okg  "etc-idempotent"  "already current"          "$C" --host sync-etc
okg  "etc-one-block"   "^1$"                       bash -c "grep -c '>>> cmdr:default >>>' '$ETC'"
okg  "etc-list-mark"   "in /etc/hosts"            "$C" --host list
"$C" --host add 10.10.10.9 --name dc --hostname dc.htb --etc >/dev/null 2>&1
okg  "etc-add-etc"     "10.10.10.9[[:space:]]+dc.htb"  cat "$ETC"
okg  "etc-two-block"   "^1$"                       bash -c "grep -c '>>> cmdr:default >>>' '$ETC'"
printf '192.168.1.1\tmanual.htb\n' >> "$ETC"
"$C" --host add 192.168.1.2 --name manual --hostname manual.htb >/dev/null 2>&1
okg  "etc-collision"   "already in .* .kept as-is."  "$C" --host sync-etc
okg  "etc-manual-kept" "192.168.1.1"               cat "$ETC"
okg  "etc-clear"       "Removed the cmdr block"    "$C" --host sync-etc --clear
okng "etc-clear-gone"  "cmdr:default"              cat "$ETC"
okg  "etc-clear-keeps" "manual.htb"                cat "$ETC"
okg  "etc-clear-again" "No cmdr block"             "$C" --host sync-etc --clear
# removing the last hostnamed host and re-syncing tidies the block away
newdata
ETC2="$CMDR_DATA_DIR/etc_hosts2"; printf '127.0.0.1\tlocalhost\n' > "$ETC2"
export CMDR_ETC_HOSTS="$ETC2"
"$C" --host add 10.10.10.20 --name only --hostname only.htb --etc >/dev/null 2>&1
okg  "etc-empty-clears" "Removed the cmdr block"    bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' --host rm only >/dev/null; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' --host sync-etc"
okng "etc-empty-gone"   "cmdr:default"              cat "$ETC2"
unset CMDR_ETC_HOSTS

section "DOCTOR (tool health)"
newdata
# git is present on all runners and (unlike jq/curl) not in doctor's baseline-ignore set
"$C" -a d-ok 'git status' dev >/dev/null 2>&1
# force-store a command whose tool is missing (add-time validation would else block it)
bash -c "printf 'y\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -a d-miss 'ghosttool123 --scan {T}' net" >/dev/null 2>&1
bash -c "printf 'y\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -a d-pipe 'git log | ghosttool456 -x' net" >/dev/null 2>&1
okg  "doctor-present"   "git[[:space:]]+ok"         "$C" --doctor
okg  "doctor-missing"   "ghosttool123[[:space:]]+missing" "$C" --doctor
okc  "doctor-exit-miss" 1                           "$C" --doctor
okg  "doctor-suggests"  "cmdr-install-tool"         "$C" --doctor
okg  "doctor-tag"       "ghosttool123"              "$C" --doctor d-miss
okc  "doctor-tag-exit"  1                           "$C" --doctor d-miss
okg  "doctor-pipe-both" "ghosttool456"              "$C" --doctor d-pipe   # extracts tool after a pipe
okg  "doctor-unknown"   "not found"                 "$C" --doctor nope
okc  "doctor-unknown-x" 1                           "$C" --doctor nope
okg  "doctor-json"      '"present"'                 "$C" --doctor --json
# a store whose tools are all present/baseline exits 0
newdata
"$C" -a allok 'git status' dev >/dev/null 2>&1
okc  "doctor-allpresent" 0                          "$C" --doctor

section "INSTALL-TOOL (plan only, no installs)"
newdata
IT="$ROOT/contrib/cmdr-install-tool.sh"
REC="$CMDR_DATA_DIR/recipes.tsv"
# faketool has brew+apt recipes (installable on either CI runner); ghosttool has none
printf 'faketool\tfaketool\t-\t-\tfaketool\ttest tool\n' > "$REC"
bash -c "printf 'y\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -a probe 'jq . | faketool --run | ghosttool -x' net" >/dev/null 2>&1
okg  "it-list"         "faketool"                   bash "$IT" --list --recipes "$REC"
okg  "it-present"      "already installed"          bash "$IT" jq -n --recipes "$REC"
okg  "it-toinstall"    "to install"                 bash "$IT" faketool -n --recipes "$REC"
okg  "it-unresolved"   "no recipe"                  bash "$IT" ghosttool -n --recipes "$REC"
okc  "it-unres-exit"   1                            bash "$IT" ghosttool -n --recipes "$REC"
okg  "it-dryrun-noop"  "dry-run"                    bash "$IT" faketool -n --recipes "$REC"
# --for a tag buckets each of the pipeline's tools
okg  "it-for-present"  "already installed"          bash "$IT" --for probe -n --recipes "$REC" --cmdr "$C"
okg  "it-for-install"  "faketool"                   bash "$IT" --for probe -n --recipes "$REC" --cmdr "$C"
okg  "it-for-unres"    "ghosttool"                  bash "$IT" --for probe -n --recipes "$REC" --cmdr "$C"
okg  "it-all-missing"  "faketool"                   bash "$IT" --all-missing -n --recipes "$REC" --cmdr "$C"
okc  "it-noargs-usage" 2                            bash "$IT"

section "ADDHOST SHIM"
newdata
export CMDR_ETC_HOSTS="$CMDR_DATA_DIR/ah_hosts"; printf '127.0.0.1\tlocalhost\n' > "$CMDR_ETC_HOSTS"
export CMDR_BIN="$C"
okg  "shim-addhost"    "Added/Updated: 10.9.9.9 box.htb"  bash -c ". '$ROOT/contrib/addhost.sh'; CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_ETC_HOSTS='$CMDR_ETC_HOSTS' CMDR_BIN='$C' addhost 10.9.9.9 box.htb admin.box.htb"
okg  "shim-etc-write"  "10.9.9.9[[:space:]]+box.htb admin.box.htb"  cat "$CMDR_ETC_HOSTS"
okg  "shim-delhost"    "Host removed"               bash -c ". '$ROOT/contrib/addhost.sh'; CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_ETC_HOSTS='$CMDR_ETC_HOSTS' CMDR_BIN='$C' delhost box"
okng "shim-etc-gone"   "box.htb"                    cat "$CMDR_ETC_HOSTS"
okc  "shim-addhost-usage" 2                         bash -c ". '$ROOT/contrib/addhost.sh'; addhost 10.0.0.1"
unset CMDR_ETC_HOSTS CMDR_BIN

section "OUTPUT CAPTURE"
newdata
"$C" -a gt 'echo token=ABC123' net >/dev/null 2>&1
"$C" -a ut 'echo using {SECRET}' net >/dev/null 2>&1
okg  "capture-regex"  "Captured \{SECRET\} = ABC123" "$C" -r gt --capture 'SECRET:ABC[0-9]+'
okg  "capture-used"   "using ABC123"              "$C" -n -r ut

section "REMOTE (dry-run)"
newdata
"$C" --host add 10.0.0.9 --name r1 --user root --port 2222 >/dev/null 2>&1
"$C" --host add 10.0.0.8 --name r2 >/dev/null 2>&1
"$C" -a who 'whoami' enum >/dev/null 2>&1
okg  "ssh-port"       "ssh -p 2222 root@10.0.0.9" "$C" -n -r who --on r1
okg  "ssh-noport"     "ssh 10.0.0.8"              "$C" -n -r who --on r2

section "DANGER"
newdata
"$C" -a wipe 'echo WIPE {D}' ops --danger >/dev/null 2>&1
okg  "danger-mark"    "\[!\]"                     "$C" -s
okg  "danger-decline" "Skipped"                   bash -c "printf 'n\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r wipe /x"
okg  "danger-accept"  "WIPE /x"                   bash -c "printf 'y\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r wipe /x"

section "HISTORY + RERUN"
newdata
"$C" -a hh 'echo hi' demo >/dev/null 2>&1
"$C" -r hh >/dev/null 2>&1; "$C" -r hh >/dev/null 2>&1
okg  "history-show"   "hh"                        "$C" --history 5
okg  "rerun-last"     "Re-running:"               "$C" -r last
newdata
okg  "history-empty"  "No run history"            "$C" --history

section "FINDINGS + REPORT"
newdata
okg  "finding-add"    "Finding recorded"          "$C" --finding high dc01 'Unauth WinRM' --evidence /tmp/x.log
okg  "finding-nohost" "Finding recorded"          "$C" --finding low - 'Verbose banner'
okc  "finding-badsev" 1                           "$C" --finding bogus h 't'
RPT="$CMDR_DATA_DIR/r.md"
"$C" --report "$RPT" >/dev/null 2>&1
okg  "report-title"   "Engagement Report"         cat "$RPT"
okg  "report-finding" "Unauth WinRM"              cat "$RPT"

section "PACKS + IMPORT/EXPORT"
newdata
okg  "pack-list"      "ctf-network"               "$C" --pack list
okg  "pack-starter"   "starter"                   "$C" --pack list
okg  "pack-load"      "Imported"                  "$C" --pack load ctf-web
okc  "pack-missing"   1                           "$C" --pack load nope
EXP="$CMDR_DATA_DIR/exp.json"
okg  "export"         "extracted"                 "$C" -x "$EXP"
newdata
okg  "import"         "Imported"                  "$C" -i "$EXP"
okc  "import-missing" 1                           "$C" -i /no/such/file.json

section "PLAYBOOKS + CHAINS"
newdata
"$C" -a a 'echo A' p >/dev/null 2>&1; "$C" -a b 'echo B' p >/dev/null 2>&1
okg  "pb-create"      "created"                   "$C" --playbook recon a b
okg  "pb-run"         "A"                          "$C" -p recon
okc  "pb-missing"     1                           "$C" -p ghostpb
okg  "chain"          "Chain completed"           "$C" --chain a b

section "NOTES + OUTPUTS"
newdata
"$C" -a n1 'echo n' demo >/dev/null 2>&1
okg  "note-add"       "Note added"                "$C" --note n1 'finding here'
okg  "note-show"      "finding here"              "$C" --notes n1
"$C" -r n1 --save >/dev/null 2>&1
okg  "outputs"        "n1_"                       "$C" --outputs

section "WORKSPACES + ISOLATION"
newdata
"$C" -a g 'echo global' x >/dev/null 2>&1
okg  "ws-switch"      "Switched to workspace"     "$C" -w proj
"$C" -a w 'echo wsonly' x >/dev/null 2>&1
okng "ws-isolated"    "global"                    "$C" -s
okg  "ws-list"        "proj"                      "$C" -W
"$C" -w default >/dev/null 2>&1
okng "ws-default-iso" "wsonly"                    "$C" -s
okc  "ws-traversal"   1                           "$C" -w '../../evil'

section "TRUST / PROJECT-LOCAL"
newdata
PROJ="$(td)"
( cd "$PROJ" && echo '{"pwn":{"command":"echo PWNED","category":"x"}}' > .cmdr.json
  okg "local-untrusted" "Ignoring untrusted"  bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r pwn"
  okc "local-norun"     1                      bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r pwn"
  okg "local-trust"     "Trusted"              bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' --trust"
  okg "local-runs"      "PWNED"                bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r pwn"
  echo '{"pwn":{"command":"echo TAMPERED","category":"x"}}' > .cmdr.json
  okc "local-reblocks"  1                      bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -r pwn" )

section "UNDO"
newdata
"$C" -a u1 'echo u' x >/dev/null 2>&1
"$C" -d u1 -y >/dev/null 2>&1
okg  "undo"           "restored"                  "$C" -u
okg  "undo-applied"   "u1"                        "$C" -s
okc  "undo-none"      1                           "$C" -u

section "ENCRYPTED WORKSPACE GUARDS"
newdata
okc  "lock-default-rej" 1                          "$C" --lock-workspace
okc  "unlock-missing"   1                          "$C" --unlock-workspace ghost
# Full lock/unlock round-trip, hermetic via a batch passphrase (needs gpg;
# age has no non-interactive passphrase mode, so it is skipped in CI/local
# runs without gpg). Proves the plaintext is removed only after a good blob
# is written, and fully restored on unlock.
if command -v gpg >/dev/null 2>&1; then
  PW="test-pass-123"
  "$C" -w cx >/dev/null 2>&1; "$C" -a s1 'echo s' x >/dev/null 2>&1
  okg  "lock-ok"            "Workspace locked"  bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_PASSPHRASE='$PW' '$C' --lock-workspace cx"
  okc  "lock-blob-written"  0                   test -s "$CMDR_DATA_DIR/workspaces/cx.cmdrlock"
  okc  "lock-plaintext-gone" 1                  test -d "$CMDR_DATA_DIR/workspaces/cx"
  okg  "unlock-ok"          "unlocked"          bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_PASSPHRASE='$PW' '$C' --unlock-workspace cx"
  okg  "unlock-restores"    "s1"                bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -w cx >/dev/null; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -s"
  # Wrong passphrase: unlock fails and the blob is kept (no data loss).
  "$C" -w cy >/dev/null 2>&1; "$C" -a s2 'echo s' x >/dev/null 2>&1
  bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_PASSPHRASE='$PW' '$C' --lock-workspace cy" >/dev/null 2>&1
  okc  "unlock-wrongpass"   1                   bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' CMDR_PASSPHRASE='nope' '$C' --unlock-workspace cy"
  okc  "wrongpass-blob-kept" 0                  test -s "$CMDR_DATA_DIR/workspaces/cy.cmdrlock"
  okc  "wrongpass-no-plaintext" 1               test -d "$CMDR_DATA_DIR/workspaces/cy"
else
  echo "  (gpg not installed — crypto round-trip skipped)"
fi

section "GLOBAL FLAGS / EDGE CASES"
newdata
okg  "version"        "v[0-9]+\.[0-9]+\.[0-9]+"   "$C" -V
okg  "help"           "Command Manager"          "$C" -h
okc  "invalid-opt"    1                           "$C" --nonsense
"$C" -a litarg 'echo' default >/dev/null 2>&1
okg  "end-of-opts"    "DRY RUN"                   "$C" -n -r litarg -- -n hello

section "SECRETS"
newdata
"$C" -a usepw 'echo pw is {SECRETX} done' db >/dev/null 2>&1
okg  "secret-set"     "Secret set"                "$C" --secret SECRETX 'cmd:echo hunter2'
okg  "secret-list"    "SECRETX"                   "$C" --secrets
okg  "secret-exec"    "pw is hunter2 done"        "$C" -r usepw
okg  "secret-redact"  "pw is \{SECRETX\} done"    "$C" -r usepw   # display keeps the token
# the secret value must not be written to history
"$C" -r usepw >/dev/null 2>&1
okng "secret-nohist"  "hunter2"                   cat "$CMDR_DATA_DIR/.cmdr_history.json"
okg  "secret-clear"   "cleared"                   "$C" --secret-clear SECRETX

section "WORKFLOW ENGINE"
newdata
"$C" -a s_scan 'echo PORT 445 open' net >/dev/null 2>&1
"$C" -a s_smb  'echo smb-enum' net >/dev/null 2>&1
"$C" -a s_web  'echo web-fuzz' net >/dev/null 2>&1
WF="$CMDR_DATA_DIR/wf.json"
cat > "$WF" <<JSON
{ "name": "recon", "steps": [
  { "run": "s_scan", "register": "scan", "capture": { "PORTS": "[0-9]+" } },
  { "run": "s_smb", "when": "env:PORTS == 445" },
  { "run": "s_web", "when": "env:PORTS == 9999" },
  { "run": "s_smb", "when": "step:scan.exit == 0", "retry": 1 },
  { "parallel": [ { "run": "s_smb" }, { "run": "s_web" } ] }
] }
JSON
okg  "flow-import"    "imported"                  "$C" --flow import "$WF"
okg  "flow-list"      "recon"                     "$C" --flow list
okg  "flow-show"      "steps"                     "$C" --flow show recon
okg  "flow-capture"   "captured \{PORTS\} = 445"  "$C" --flow run recon
okg  "flow-when-true" "smb-enum"                  "$C" --flow run recon
okg  "flow-when-skip" "skip.*s_web"               "$C" --flow run recon
okg  "flow-parallel"  "parallel block"           "$C" --flow run recon
okg  "flow-dryrun"    "dry run"                   "$C" -n --flow run recon
okc  "flow-missing"   1                           "$C" --flow run no_such_flow
# condition operators
newdata
"$C" -a c_t 'echo hit' net >/dev/null 2>&1
"$C" --env Z=hello >/dev/null 2>&1
printf '{ "name":"c", "steps":[ {"run":"c_t","when":"env:Z contains ell"} ] }' > "$CMDR_DATA_DIR/c.json"
okg  "flow-contains"  "hit"                       "$C" --flow run "$CMDR_DATA_DIR/c.json"
printf '{ "name":"c2", "steps":[ {"run":"c_t","when":"env:Z == nope"} ] }' > "$CMDR_DATA_DIR/c2.json"
okng "flow-neg"       "hit"                       "$C" --flow run "$CMDR_DATA_DIR/c2.json"

section "LINT"
newdata
"$C" -a okcmd 'echo {A}' net >/dev/null 2>&1
okc  "lint-clean"     0                           "$C" --lint
cat > "$CMDR_DATA_DIR/my_commands.json" <<'JSON'
{ "ok": {"command":"echo ok","category":"x"},
  "bad name": {"command":"echo y","category":"x"},
  "empty": {"command":"","category":"x"} }
JSON
okc  "lint-detects"   1                           "$C" --lint
okg  "lint-msg"       "empty command"             "$C" --lint

section "REPORT FORMATS"
newdata
"$C" --finding high h1 'RCE' --evidence /tmp/e >/dev/null 2>&1
"$C" --finding low - 'Banner' >/dev/null 2>&1
"$C" --report "$CMDR_DATA_DIR/r.csv" >/dev/null 2>&1
okg  "report-csv-hdr" "severity,host,title"       cat "$CMDR_DATA_DIR/r.csv"
okg  "report-csv-row" "\"high\",\"h1\",\"RCE\""   cat "$CMDR_DATA_DIR/r.csv"
"$C" --report "$CMDR_DATA_DIR/r2.out" --format csv >/dev/null 2>&1
okg  "report-fmt-flag" "severity,host"            cat "$CMDR_DATA_DIR/r2.out"

section "SYNC"
newdata
okg  "sync-init"      "Committed|Nothing"         "$C" --sync "snap"
okg  "sync-source-guard" "install dir"            bash -c "CMDR_DATA_DIR='$ROOT' '$C' --sync"

section "CONCURRENCY (portable lock)"
newdata
for i in 1 2 3 4 5 6; do ( "$C" -a "c$i" "echo $i" x >/dev/null 2>&1 ) & done; wait
N=$(jq 'keys|length' "$CMDR_DATA_DIR/my_commands.json" 2>/dev/null)
if [ "$N" = "6" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("concurrency (only $N/6 landed)"); fi

section "INTERACTIVE MENU (optional, guarded)"
newdata
# Without a TTY the menu must exit cleanly (never hang) and say so.
okc  "menu-no-tty-exit-I"   0  "$C" -I
okc  "menu-no-tty-exit-alt" 0  "$C" --menu
okg  "menu-no-tty-message"  "needs a terminal"  "$C" --interactive
okg  "menu-help-listed"     "Interactive tick-menu"  "$C" -h

# okj NAME -- cmd...   (stdout must be a single valid JSON document)
okj() { local name="$1"; shift; if "$@" 2>/dev/null | jq -e . >/dev/null 2>&1; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("$name (invalid JSON)"); fi; }

section "JSON OUTPUT (--json)"
newdata
# Use echo-based commands so validate_command passes without the tool installed
# (CI runners have neither nmap nor gobuster). Keywords live in tag/desc/alias.
"$C" -a nmap-sv 'echo {TARGET} scan' net --desc 'svc scan' --alias scan >/dev/null 2>&1
"$C" -a serve   'echo hi' dev >/dev/null 2>&1
"$C" --host add 10.0.0.5 --name dc01 --os windows >/dev/null 2>&1
"$C" --finding high dc01 'RCE' >/dev/null 2>&1
"$C" -r serve >/dev/null 2>&1
okj  "json-show"        "$C" -s --json
okg  "json-show-key"    '"nmap-sv"'              "$C" -s --json
okj  "json-search"      "$C" -f scan --json
okg  "json-search-hit"  '"nmap-sv"'              "$C" -f scan --json
okng "json-search-miss" '"serve"'               "$C" -f scan --json
okj  "json-history"     "$C" --history --json
okg  "json-history-tag" '"serve"'               "$C" --history --json
okj  "json-findings"    "$C" --findings --json
okg  "json-findings-t"  '"RCE"'                  "$C" --findings --json
okj  "json-hosts"       "$C" --host list --json
okg  "json-hosts-name"  '"dc01"'                 "$C" --host list --json
okj  "json-workspaces"  "$C" -W --json
okg  "json-ws-default"  '"default"'              "$C" -W --json
okj  "json-packs"       "$C" --pack list --json

section "IMPORT (--import)"
newdata
IMPF="$CMDR_DATA_DIR/snips.txt"
printf '%s\n' '# comment' 'nmap -sV 10.0.0.1' 'python3 -m http.server' > "$IMPF"
okg  "import-file-preview" "Preview"             "$C" -n --import file "$IMPF"
okng "import-file-dryrun"  "nmap"                "$C" -s     # dry-run wrote nothing
"$C" --import file "$IMPF" -y >/dev/null 2>&1
okg  "import-file-tag1"   "nmap"                 "$C" -s
okg  "import-file-tag2"   "python3"              "$C" -s
"$C" -a serve 'echo x' dev >/dev/null 2>&1
printf '%s\n' 'serve --foo' > "$CMDR_DATA_DIR/dup.txt"
"$C" --import file "$CMDR_DATA_DIR/dup.txt" -y >/dev/null 2>&1
okg  "import-uniquify"    "serve-2"              "$C" -s --json
printf '%s' '{"gob":{"command":"gobuster","category":"web"}}' > "$CMDR_DATA_DIR/p.json"
"$C" --import file "$CMDR_DATA_DIR/p.json" -y >/dev/null 2>&1
okg  "import-json-cat"    '"category": *"web"'   "$C" -s --json
okc  "import-bad-source"  1                      "$C" --import bogus
HF="$CMDR_DATA_DIR/hist"; printf '%s\n' 'ls -la' 'git status' 'ls -la' > "$HF"
okg  "import-history"     "git"    bash -c "HISTFILE='$HF' '$C' -n --import history 10"

section "SEARCH INDEX PARITY (optional, sqlite3)"
newdata
"$C" -a a1 'echo {T} scan http' net --desc 'scan' --alias s1 >/dev/null 2>&1
"$C" -a b1 'echo web {U} brute' web --desc 'brute' >/dev/null 2>&1
"$C" -a c1 'echo serve' dev >/dev/null 2>&1
if command -v sqlite3 >/dev/null 2>&1; then
  IDX_OK=true
  for kw in nmap web http scan zzz s1; do
    A=$(CMDR_INDEX=0 "$C" -f "$kw" 2>&1 | _strip)
    B=$(CMDR_INDEX=1 "$C" -f "$kw" 2>&1 | _strip)
    [ "$A" = "$B" ] || IDX_OK=false
  done
  if [ "$IDX_OK" = true ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("index parity mismatch"); fi
else
  echo "  (sqlite3 absent — index parity skipped)"
fi

section "RUN-PATH LOCK (concurrent history writes)"
newdata
"$C" -a ping1 'true' x >/dev/null 2>&1
for i in 1 2 3 4 5 6; do ( "$C" -r ping1 >/dev/null 2>&1 ) & done; wait
HN=$(jq 'length' "$CMDR_DATA_DIR/.cmdr_history.json" 2>/dev/null)
if [ "$HN" = "6" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED+=("run-path lock (only $HN/6 history entries)"); fi

section "TARGET + PS1"
newdata
okg  "target-none"     "No target set"               "$C" t
okg  "target-set"      "TARGET. = 10.10.11.5"        "$C" t 10.10.11.5
okg  "target-show"     "10.10.11.5"                  "$C" t
okg  "target-alias"    "10.10.11.5"                  "$C" target
okg  "ps1-with-target" "cmdr:default.*10.10.11.5"   "$C" --ps1
"$C" -a hitgt 'echo pwn {TARGET}' x >/dev/null 2>&1
okg  "target-fills-ph" "pwn 10.10.11.5"              "$C" -n hitgt
newdata
okg  "ps1-no-target"   "\[cmdr:default\]"            "$C" --ps1

section "FUZZY / BARE-WORD RUN"
newdata
"$C" -a sqlmap 'echo sqlmap -u {TARGET}' web --alias sqli >/dev/null 2>&1
"$C" -a nmapscan 'echo nmap' net >/dev/null 2>&1
"$C" --env TARGET=1.1.1.1 >/dev/null 2>&1
okg  "fuzzy-prefix"      "sqlmap -u 1.1.1.1"   "$C" -n sqlm
okg  "fuzzy-prefix-r"    "sqlmap -u 1.1.1.1"   "$C" -n -r sqlm
okg  "bare-word-exact"   "sqlmap -u 1.1.1.1"   "$C" -n sqlmap
okg  "bare-word-args"    "echo hi bob"         bash -c "CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -a g 'echo hi {WHO}' x >/dev/null 2>&1; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -n g bob"
okg  "fuzzy-alias"       "sqlmap -u 1.1.1.1"   "$C" -n sqli
okg  "fuzzy-substring"   "echo nmap"           "$C" -n mapscan
okg  "fuzzy-caseless"    "sqlmap -u 1.1.1.1"   "$C" -n SQLM
okg  "fuzzy-hint-shown"  "sqlmap"              "$C" -n sqlm
okc  "fuzzy-notfound"    1                     "$C" -n zzznope
okg  "notfound-hint"     "cmdr --pick|cmdr -s" "$C" -n zzznope
# exact wins over a longer sibling (no false ambiguity)
"$C" -a run 'echo RUNEXACT' x >/dev/null 2>&1; "$C" -a running 'echo RUNLONG' x >/dev/null 2>&1
okg  "exact-beats-fuzzy" "RUNEXACT"            "$C" -n run
# ambiguous prefix must fail safe, running neither
"$C" -a scana 'echo AAA' x >/dev/null 2>&1; "$C" -a scanb 'echo BBB' x >/dev/null 2>&1
okc  "fuzzy-ambiguous"   1                     "$C" -n scan
okng "fuzzy-amb-no-run"  "AAA|BBB"             "$C" -n scan
okg  "ambiguous-suggests" "Did you mean.*scan" "$C" -n scan

section "REQUIRED PLACEHOLDER GUIDANCE"
newdata
"$C" -a reqcmd 'echo need {DOMAIN:?}' net >/dev/null 2>&1
# no terminal (suite stdin is /dev/null): fail closed, with an actionable hint
okc  "req-noninteractive" 1                    "$C" -r reqcmd
okg  "req-hint-arg"       "cmdr <tag>"          "$C" -r reqcmd
okg  "req-hint-env"       "cmdr --env DOMAIN"   "$C" -r reqcmd
okg  "req-dry-errors"     "Required value"      "$C" -n -r reqcmd
okg  "req-arg-ok"         "need foo.com"        "$C" -n -r reqcmd foo.com
# interactive terminal: prompt instead of erroring (pty; skipped without expect)
if command -v expect >/dev/null 2>&1; then
  EXP="$(td)/req.exp"
  cat > "$EXP" <<EOF
set timeout 8
spawn env CMDR_DATA_DIR=$CMDR_DATA_DIR $C -r reqcmd
expect { -re {value for DOMAIN.*required} {} timeout {exit 2} }
send "example.com\r"
expect { "need example.com" {exit 0} timeout {exit 3} }
EOF
  okc "req-interactive-prompt" 0 expect "$EXP"
else
  echo "  (expect not installed — interactive required-prompt test skipped)"
fi

section "AUTO {LHOST}/{LPORT}"
newdata
LOIF=lo; command -v ip >/dev/null 2>&1 || LOIF=lo0
"$C" -a lh 'echo {LHOST}' x >/dev/null 2>&1
"$C" -a rev 'echo nc {LHOST} {LPORT}' shells >/dev/null 2>&1
okg  "auto-lhost-iface"  "127.0.0.1"           env CMDR_IFACE=$LOIF "$C" -n lh
okg  "auto-lport-default" "nc .* 4444"         env CMDR_IFACE=$LOIF "$C" -n rev
okg  "auto-lport-envvar"  "nc .* 9001"         env CMDR_IFACE=$LOIF CMDR_LPORT=9001 "$C" -n rev
# arg beats auto (positional fills {LHOST} then {LPORT})
okg  "auto-arg-wins"      "nc 9.9.9.9 5555"    env CMDR_IFACE=$LOIF "$C" -n rev 9.9.9.9 5555
# explicit default modifier beats auto
"$C" -a revd 'echo p {LPORT:=8888}' shells >/dev/null 2>&1
okg  "auto-default-wins"  "p 8888"             env CMDR_IFACE=$LOIF "$C" -n revd
# workspace env beats auto
"$C" --env LHOST=8.8.8.8 >/dev/null 2>&1
okg  "auto-env-wins"      "8.8.8.8"            env CMDR_IFACE=$LOIF "$C" -n lh

section "PLACEHOLDER MEMORY"
newdata
"$C" -a echoit 'echo x={VAL}' x >/dev/null 2>&1
printf 'first\n'  | CMDR_DATA_DIR="$CMDR_DATA_DIR" "$C" echoit >/dev/null 2>&1
okg  "ph-stored"       "first"       bash -c "cat '$CMDR_DATA_DIR/.cmdr_placeholders.json' 2>/dev/null"
okg  "ph-reuse-empty"  "x=first"     bash -c "printf '\n'       | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' echoit"
okg  "ph-override"     "x=second"    bash -c "printf 'second\n' | CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' echoit"
okg  "ph-remembers-2nd" "second"     bash -c "cat '$CMDR_DATA_DIR/.cmdr_placeholders.json' 2>/dev/null"
# value from a positional arg is NOT recorded as memory
newdata
"$C" -a echoit 'echo x={VAL}' x >/dev/null 2>&1
"$C" echoit fromarg >/dev/null 2>&1
okng "ph-not-from-arg"  "VAL"        bash -c "cat '$CMDR_DATA_DIR/.cmdr_placeholders.json' 2>/dev/null"
# dry-run neither prompts nor stores
newdata
"$C" -a echoit 'echo x={VAL}' x >/dev/null 2>&1
okg  "ph-dry-gap"       "x=<VAL>"    "$C" -n echoit
okc  "ph-dry-nostore"   1            bash -c "test -f '$CMDR_DATA_DIR/.cmdr_placeholders.json'"

section "LAST OUTPUT (out)"
newdata
okg  "out-empty"        "No recorded output"  "$C" out
"$C" -a hola 'echo hola mundo' x >/dev/null 2>&1
"$C" hola >/dev/null 2>&1
okg  "out-plain"        "hola mundo"          "$C" out
okg  "out-grep-match"   "hola mundo"          "$C" out mundo
okg  "out-grep-caseless" "hola mundo"         "$C" out MUNDO
okc  "out-grep-nomatch" 1                     "$C" out zzznope
# capture path records too
"$C" -a tok 'echo TOKEN=abc123' x >/dev/null 2>&1
"$C" tok --capture T:'abc[0-9]+' >/dev/null 2>&1
okg  "out-after-capture" "TOKEN=abc123"       "$C" out
# CMDR_RECORD=0 disables recording
newdata
"$C" -a hola 'echo hola mundo' x >/dev/null 2>&1
CMDR_RECORD=0 CMDR_DATA_DIR="$CMDR_DATA_DIR" "$C" hola >/dev/null 2>&1
okg  "out-record-off"   "No recorded output"  "$C" out

section "PROJECT INIT"
# npm detected, trusted, runnable
PROJ="$(td)"; echo '{"name":"x"}' > "$PROJ/package.json"; newdata
okg  "init-npm"         "npm test"    bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' init"
okg  "init-trusted-run" "npm test"    bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -n test"
okc  "init-idempotent"  0             bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' init"
okg  "init-idem-msg"    "No new commands" bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' init"
# other toolchains
PROJ="$(td)"; printf 'module x\n' > "$PROJ/go.mod"
okg  "init-go"          "go test"     bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"
PROJ="$(td)"; printf '[package]\n' > "$PROJ/Cargo.toml"
okg  "init-cargo"       "cargo test"  bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"
PROJ="$(td)"; touch "$PROJ/requirements.txt"
okg  "init-python"      "pytest"      bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"
PROJ="$(td)"; printf 'all:\n\techo hi\n' > "$PROJ/Makefile"
okg  "init-make"        "make test"   bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"
# unknown project type
PROJ="$(td)"
okg  "init-unknown"     "No new commands" bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"
# non-destructive: a pre-existing tag is kept
PROJ="$(td)"; echo '{"name":"x"}' > "$PROJ/package.json"
echo '{"test":{"command":"echo MINE","category":"project"}}' > "$PROJ/.cmdr.json"
bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' init" >/dev/null 2>&1
okg  "init-keeps-mine"  "echo MINE"   bash -c "cd '$PROJ'; CMDR_DATA_DIR='$CMDR_DATA_DIR' '$C' -n test"
# invalid existing .cmdr.json is rejected
PROJ="$(td)"; printf 'not json' > "$PROJ/.cmdr.json"
okc  "init-bad-json"    1             bash -c "cd '$PROJ'; CMDR_DATA_DIR='$(td)' '$C' init"

section "INTERACTIVE (delegation guard)"
newdata
okc  "menu-m-no-tty"    0             "$C" -m
okg  "menu-m-message"   "needs a terminal"  "$C" -m

section "BATS (optional)"
if command -v bats >/dev/null 2>&1; then
  if bats "$ROOT/tests/cmdr.bats" >/dev/null 2>&1; then
    PASS=$((PASS+1))
  else
    FAIL=$((FAIL+1)); FAILED+=("bats suite (run 'bats tests/cmdr.bats' for detail)")
  fi
else
  echo "  (bats not installed — skipped; 'bats tests/cmdr.bats' to run it)"
fi

echo ""
echo "════════════════════════════════════════════"
echo " RESULTS: PASS=$PASS  FAIL=$FAIL"
echo "════════════════════════════════════════════"
if [ "$FAIL" -gt 0 ]; then printf '  ✗ %s\n' "${FAILED[@]}"; exit 1; fi
echo " ✓ all tests passed"
