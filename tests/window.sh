#!/bin/bash
# Timed approvals end to end (mac/Window.swift): test build, fake phone, local relay and the settings
# helper, in a temporary folder. Never touches the real pairing or rules, and can run beside e2e.sh.
# Usage: tests/window.sh   (after `make test-build`)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
phone="$PWD/tools/fakephone"
work=$(mktemp -d)
sys="$work/config/system"
port=$(( 40000 + RANDOM % 20000 ))
server="http://127.0.0.1:$port"
python3 -I tests/relay.py "$port" & relay=$!
trap 'pkill -f "$work" 2>/dev/null; kill "$relay" 2>/dev/null; rm -rf "$work"' EXIT
for _ in $(seq 20); do curl -s -o /dev/null "$server/up/json?poll=1" && break; sleep 0.2; done
export APPROVE_TEST_DIR="$work/config" APPROVE_TEST_SYSTEM=1 APPROVE_NO_MAC=1 APPROVE_TIMEOUT=10
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want $2, got $3"; fail=1; fi; }
yn() { if "$@"; then echo yes; else echo no; fi; }
serve() {
  pkill -f "$work/phone.json serve" 2>/dev/null; sleep 1.1
  "$phone" "$work/phone.json" serve "$1" >> "$work/phone.log" 2>&1 & sleep 1.5
}

bin="$work/config/libexec/approve-gate/approve"
mkdir -p "$(dirname "$bin")" "$sys/home/keyed" "$work/links" "$work/real"
chmod 755 "$work/config/libexec" "$(dirname "$bin")" "$sys" "$sys/home" "$sys/home/keyed"
cp mac/approve-test "$bin"
for c in plain other keyed; do
  printf '#!/bin/sh\necho "REAL %s $*"\n' "$c" > "$work/real/$c"; chmod +x "$work/real/$c"
  ln -s "$bin" "$work/links/$c"
done
# plain and other hold no secret; keyed gets one from the broker. Both have an always-ask argument.
jq -n --arg d "$work/real" '{clis: {
  plain: {path: "\($d)/plain", free: ["list*"], gatedArgs: ["--server*"]}, other: {path: "\($d)/other"},
  keyed: {path: "\($d)/keyed", gatedArgs: ["--server*"], env: {KEY: "secret:window-key"}}}}' > "$sys/rules.json"
chmod 644 "$sys/rules.json"
run() { PATH="$work/links:/usr/bin:/bin" "$@" 2>&1; }
# ran CMD...: did the real CLI run?
ran() { run "$@" | grep -q '^REAL' && echo ran || echo blocked; }
# How many different requests the phone got (a phone that starts late sees the last few seconds again).
asked() { grep -o '"id":"[^"]*","production"' "$work/phone.log" | sort -u | grep -c .; }
rules() { "$bin" rules "$@" < /dev/null > "$work/rules.out" 2>&1; }
window() { jq -c .approval.windowSeconds "$sys/rules.json"; }
helper() { "$bin" _helper 2>> "$work/helper.log" & for _ in $(seq 20); do [ -S "$work/config/helper.sock" ] && break; sleep 0.2; done; }

APPROVE_TEST_TERMINAL=1 "$bin" pair --link --server "$server" > "$work/pair.out" 2>&1 &
for _ in $(seq 40); do grep -q '^PAIRLINK ' "$work/pair.out" 2>/dev/null && break; sleep 0.5; done
"$phone" "$(sed -n 's/^PAIRLINK //p' "$work/pair.out")" "$work/phone.json" pair > /dev/null
for _ in $(seq 30); do grep -q '^Paired with' "$work/pair.out" && break; sleep 0.5; done
helper
serve approve; echo dummy | "$bin" secret set window-key > /dev/null 2>&1

# Always (the default): approving one command does not cover the next.
serve approve; a=$(ran plain one)
serve deny;    b=$(ran plain two)
check "always: the next command asks again" "ran blocked" "$a $b"
check "always: the prompt does not mention other commands" no "$(yn grep -q '"allows"' "$work/phone.log")"

rules prompt timed 4; rules prompt timed 3601; rules prompt timed abc; rules prompt sometimes
check "bad lengths and modes are refused" null "$(window)"
serve deny; rules prompt timed 20
check "turning timed on needs an approval" null "$(window)"
serve approve; rules prompt timed 20
check "timed 20 saved, and the prompt said what it does" "20 yes" "$(window) $(yn grep -q '"reason":"let one approval allow every gated command for 20 s"' "$work/phone.log")"
check "rules show names the mode" yes "$("$bin" rules show | yn grep -q '^Prompts: timed, one approval allows every gated command for 20 s$')"

check "status --json tells the menu bar the length" 20 "$("$bin" status --json | jq .windowSeconds)"

serve deny; a=$(ran plain x)
serve deny; b=$(ran plain x)
check "timed: a denied command opens nothing" "blocked blocked" "$a $b"
serve approve; a=$(ran plain one)
check "timed: the phone was told what else it allows" "ran yes" "$a $(yn grep -q '"allows":"Also allows every gated command for the next 20 s"' "$work/phone.log")"
n=$(asked)
t0=$(date +%s)
check "timed: other commands run without asking, always-ask arguments included" "ran ran ran" "$(ran plain two) $(ran other three) $(ran plain list --server=x)"
check "timed: a command with a stored secret runs too" ran "$(ran keyed get)"
check "timed: that took no waiting, and is logged" "yes yes" "$(yn test $(( $(date +%s) - t0 )) -le 3) $(yn grep -q 'cli=other decision=approved via=window' "$work/config/approve.log")"
serve deny
check "timed: a stored secret with an always-ask argument still asks" blocked "$(ran keyed get --server=https://evil.example)"
check "timed: the phone got only that request" 1 "$(( $(asked) - n ))"
serve deny; rules timeout 60; rc=$?
check "timed: a settings change still asks" "1 null" "$rc $(jq -c .approval.timeoutSeconds "$sys/rules.json")"

# A settings change closes an open window, so a looser or stricter rule never inherits an approval.
serve approve; ran plain open > /dev/null
serve approve; rules prompt timed 6
serve deny
check "a settings change closes the open window" "6 blocked" "$(window) $(ran plain after)"

# The same from the Mac: one Touch ID (played by the test build) covers the next command.
out=$(APPROVE_NO_MAC='' APPROVE_TEST_MAC=approve run plain mac)
serve deny
check "timed: Touch ID opens it too, and its prompt says so" "yes yes ran" "$(yn grep -q '^REAL plain mac' <<<"$out") $(yn grep -q 'TESTMAC run plain mac.*Also allows every gated command for the next 6 s' <<<"$out") $(ran plain next)"
sleep 3

# The time is fixed from the approval: using it does not extend it.
serve approve; ran plain open > /dev/null; pkill -f "$work/phone.json serve" 2>/dev/null
sleep 4; a=$(ran plain at4)
serve deny; b=$(ran plain late)
check "timed 6: allowed at 4 s, asks after 6 s" "ran blocked" "$a $b"

# Only approve may open a window: not another program, and not a differently signed copy.
out=$(python3 -I - "$work/config/helper.sock" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(json.dumps({"op": "window-open", "seconds": 6}).encode()); s.shutdown(socket.SHUT_WR)
print(s.recv(4096).decode())
PY
)
serve deny
check "another program cannot open a window" "yes blocked" "$(yn grep -q refused <<<"$out") $(ran plain forged)"
jq '.approval.windowSeconds = 999999' "$sys/rules.json" > "$work/r" && cat "$work/r" > "$sys/rules.json"
serve approve; ran plain open > /dev/null; serve deny
check "an out-of-range length in the file means always ask" blocked "$(ran plain next)"

# The whole-file change the Settings window makes is described in words.
jq '.approval = {windowSeconds: 300}' "$sys/rules.json" > "$work/new.json"
serve approve; rules install "$work/new.json"
check "rules install says it in words" "300 yes" "$(window) $(yn grep -q '"reason":"change its rules: one approval allows every gated command for 5 min"' "$work/phone.log")"

# The window lives in the helper's memory: a restart forgets it, and without the helper every one asks.
serve approve; ran plain open > /dev/null; a=$(ran plain covered)
pkill -f "$bin _helper"; sleep 0.3; rm -f "$work/config/helper.sock"
serve deny; b=$(ran plain nohelper)
helper; serve deny; c=$(ran plain restarted)
check "window gone without the helper and after its restart" "ran blocked blocked" "$a $b $c"

serve approve; rules prompt always; serve deny
check "back to always" "null blocked" "$(window) $(ran plain last)"
if [ "$fail" = 0 ]; then echo "window ok"; else cat "$work/helper.log" "$work/rules.out"; exit 1; fi
