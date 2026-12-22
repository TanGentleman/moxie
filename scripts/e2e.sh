#!/bin/bash
# Runs the real pic, end to end, in about a minute (the first run also builds
# the image). It needs no keys, spends nothing, and leaves ~/.pic alone.
#
#   scripts/e2e.sh          on a Mac, with Apple's container running
#                           on Linux, with Docker playing it (fake-container)
#   OFFLINE=1 scripts/e2e.sh   skips the checks that need the internet
set -uo pipefail
cd "$(dirname "$0")/.."
root=$PWD
export PIC_HOME=$HOME/.pic-e2e
work=$HOME/pic-e2e-project
[ ! -e "$PIC_HOME" ] && [ ! -e "$work" ] || { echo "remove $PIC_HOME and $work first; an earlier run left them"; exit 1; }

mkdir -p "$PIC_HOME/bin" "$work"
if ! command -v container >/dev/null; then
  ln -s "$root/scripts/fake-container" "$PIC_HOME/bin/container"
  export PATH=$PIC_HOME/bin:$PATH
fi
"$root/scripts/fake-model" >"$PIC_HOME/model.log" &
model=$!
trap 'kill $model; rm -rf "$PIC_HOME" "$work"' EXIT

bad=0
is() { # NAME, then a command that must succeed
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; bad=1; fi
}
has() { grep -q -- "$1" "$2"; }
soon() { for _ in $(seq 60); do "$@" >/dev/null 2>&1 && return; sleep 0.5; done; } # wait for a command to succeed
pic() { "$root/pic" "$@" </dev/null; }

cat >"$PIC_HOME/config.json" <<'JSON'
{"profiles": {"default": {"image": "pi", "model": "keyed/local", "services": ["keyed"], "allow": [], "cpus": 2, "memory": "2G"}},
 "services": {"keyed": {"upstream": "http://127.0.0.1:8090/v1", "auth": "Authorization: Bearer $CANARY",
   "pi": {"api": "openai-completions", "models": [{"id": "local", "contextWindow": 65536, "maxTokens": 8192}]}}}}
JSON
echo canary-in-the-coal-mine | "$root/pic" secret CANARY
cd "$work"

echo "== the image"
"$root/pic" build >"$PIC_HOME/build.log" 2>&1 || { tail -20 "$PIC_HOME/build.log"; echo "FAIL  the image does not build"; exit 1; }
echo "ok    built"

echo "== the seal"
pic check || bad=1

echo "== Pi"
pic run -- -p "say hi" >"$PIC_HOME/answer" 2>&1
is "Pi answers, after a tool call" has "the tool said made-by-pi" "$PIC_HOME/answer"
is "its edit is in the shared folder" has made-by-pi "$work/pi.txt"
is "the model server got the key" has "Bearer canary" "$PIC_HOME/model.log"
pic sh sh -c 'env; cat /pic/run/* ~/.pi/agent/*.json; cat /proc/[0-9]*/environ' >"$PIC_HOME/seen" 2>&1
is "the box saw its settings" has held-by-pic "$PIC_HOME/seen"
is "the box never saw the key" sh -c "! grep -aq canary '$PIC_HOME/seen'"
pic run -- --continue -p "again" >/dev/null 2>&1
is "--continue resumes the session" sh -c "[ \$(cat '$PIC_HOME'/sessions/*/*.jsonl | grep -c '\"role\":\"user\"') = 2 ] && [ \$(ls '$PIC_HOME'/sessions/*/*.jsonl | wc -l) = 1 ]"

echo "== boxes"
pic sh sh -c 'exit 7'; is "exit status comes through" [ $? = 7 ]
is "refuses to share the home folder" sh -c "! '$root/pic' sh -C '$HOME' true </dev/null"
is "refuses to share pic's own folder" sh -c "! '$root/pic' sh -C '$PIC_HOME/runs' true </dev/null"
pic sh sleep 60 &
soon sh -c "'$root/pic' ls | grep running"
box=$(pic ls | awk 'NR == 1 { print $1 }')
is "ls shows a running box" [ -n "$box" ]
pic stop "$box" >/dev/null; wait $!; is "stop ends it" [ -z "$(pic ls)" ]

if [ -z "${OFFLINE:-}" ]; then
  echo "== egress"
  pic sh sh -c 'curl -s https://example.com -o /dev/null && echo early
    for i in $(seq 40); do curl -s -m 5 https://example.com -o /dev/null && echo opened && exit; sleep 0.5; done' >"$PIC_HOME/egress" 2>&1 &
  soon sh -c "grep -q example.com '$PIC_HOME'/runs/*/egress.jsonl"
  sed -i.bak 's/"allow": \[\]/"allow": ["example.com"]/' "$PIC_HOME/config.json"
  wait $!
  is "a refused site stays refused until allowed" sh -c "! grep -q early '$PIC_HOME/egress'"
  is "allowing it reaches the running box" has opened "$PIC_HOME/egress"
fi

[ $bad = 0 ] && echo "all good" || echo "something failed"
exit $bad
