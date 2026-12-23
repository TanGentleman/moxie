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
disown # or bash reports its end as if something broke
trap 'kill $model; rm -rf "$PIC_HOME" "$work"' EXIT

bad=0
is() { # NAME, then a command that must succeed
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; bad=1; fi
}
not() { ! "$@"; }
has() { grep -aq -- "$1" "$2"; }
soon() { for _ in $(seq 60); do "$@" >/dev/null 2>&1 && return; sleep 0.5; done; } # wait for a command to succeed
pic() { "$root/pic" "$@" </dev/null; }
box() { pic ls | awk '/^pic-pic-e2e-project-/ { print $1 }'; } # never yours
running() { [ -n "$(box)" ]; }

cp scripts/test-config.json "$PIC_HOME/config.json"
echo canary-in-the-coal-mine | "$root/pic" secret CANARY
cd "$work"

echo "== the image"
"$root/pic" build >"$PIC_HOME/build.log" 2>&1 || { tail -20 "$PIC_HOME/build.log"; echo "FAIL  the image does not build"; exit 1; }
echo "ok    built"

echo "== the seal"
pic check || bad=1
container run --rm -v "$root/internal/core/files:/files:ro" pic-pi:local bash /files/boot.sh echo ran >"$PIC_HOME/card" 2>&1
is "a box with a network card refuses to run" has "not sealed" "$PIC_HOME/card"

echo "== Pi"
pic run -- -p "say hi" >"$PIC_HOME/answer" 2>&1
is "Pi answers, after a tool call" has "the tool said made-by-pi" "$PIC_HOME/answer"
is "its edit is in the shared folder" has made-by-pi "$work/pi.txt"
is "the model server got the key" has "Bearer canary" "$PIC_HOME/model.log"
pic sh sh -c 'env; cat /pic/run/* ~/.pi/agent/*.json; cat /proc/[0-9]*/environ' >"$PIC_HOME/seen" 2>&1
is "the box saw its settings" has held-by-pic "$PIC_HOME/seen"
is "the box never saw the key" not has canary "$PIC_HOME/seen"
pic run -- --continue -p "again" >/dev/null 2>&1
one_session() { set -- "$PIC_HOME"/sessions/*/*.jsonl; [ $# = 1 ] && [ "$(grep -c '"role":"user"' "$1")" = 2 ]; }
is "--continue resumes the session" one_session

echo "== offline"
pic check -p offline >"$PIC_HOME/offline" 2>&1
is "check passes" has "nothing else" "$PIC_HOME/offline"
is "it says what the box may reach" has "local at http://127.0.0.1:8090/v1" "$PIC_HOME/offline"
is "a public site is refused" has "ok    proxy refuses example.com" "$PIC_HOME/offline"
is "it cannot be opened" not pic allow -p offline example.com
is "an overlooked -p is refused" not pic run hi -p offline
pic run -p offline -- -p "offline words" >"$PIC_HOME/answer" 2>&1
is "Pi answers without a key" has "the tool said made-by-pi" "$PIC_HOME/answer"
words() { pic sh "$@" sh -c 'grep -rqs "offline words" /pic/sessions && echo found || echo none'; }
is "an offline box can read that session" [ "$(words -p offline)" = found ]
is "a box that is not offline cannot" [ "$(words)" = none ]
sed -i.bak 's/"id": "local"/"id": "gone"/; s,local/local,local/gone,' "$PIC_HOME/config.json"
pic check -p offline >"$PIC_HOME/offline" 2>&1
is "check fails for a model the server lacks" has "FAIL  local has no model gone" "$PIC_HOME/offline"
mv "$PIC_HOME/config.json.bak" "$PIC_HOME/config.json"

echo "== boxes"
pic sh sh -c 'exit 7'; is "exit status comes through" [ $? = 7 ]
is "refuses to share the home folder" not pic sh -C "$HOME" true
is "refuses to share pic's own folder" not pic sh -C "$PIC_HOME/runs" true
pic sh sleep 60 &
soon running; is "ls shows a running box" running
pic stop "$(box)" >/dev/null; wait $!; is "stop ends it" [ -z "$(box)" ]
"$root/pic" sh sleep 60 </dev/null >/dev/null 2>&1 &
soon running
kill -9 $!; wait $! 2>/dev/null
is "a box outlives a killed pic" running
pic sh true; is "the next box ends it" [ -z "$(box)" ]

if [ -z "${OFFLINE:-}" ]; then
  echo "== egress" # not example.com, which every check has already asked for
  pic sh sh -c 'curl -s https://example.org -o /dev/null && echo early
    for i in $(seq 40); do curl -s -m 5 https://example.org -o /dev/null && echo opened && exit; sleep 0.5; done' >"$PIC_HOME/egress" 2>&1 &
  asked() { grep -q example.org "$PIC_HOME"/runs/*/egress.jsonl; }
  soon asked
  pic allow example.org
  wait $!
  is "a refused site stays refused until allowed" not has early "$PIC_HOME/egress"
  is "allowing it reaches the running box" has opened "$PIC_HOME/egress"
  pic check -p github | tee "$PIC_HOME/github" # git and gh, with no token in the box
  is "gh works" has "gh reaches GitHub" "$PIC_HOME/github"
fi

[ $bad = 0 ] && echo "all good" || echo "something failed"
exit $bad
