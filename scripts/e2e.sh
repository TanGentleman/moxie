#!/bin/bash
# Builds ./moxie and runs it, end to end, in about a minute (the first run also
# builds the image). It needs no keys, spends nothing, and leaves ~/.moxie alone.
#
#   scripts/e2e.sh          on a Mac, with Apple's container running
#                           on Linux, with Docker playing it (fake-container)
#   OFFLINE=1 scripts/e2e.sh   skips the checks that need the internet; building the image still does
set -uo pipefail
cd "$(dirname "$0")/.."
root=$PWD
export MOXIE_HOME=$HOME/.moxie-e2e
work=$HOME/moxie-e2e-project
[ ! -e "$MOXIE_HOME" ] && [ ! -e "$work" ] || { echo "remove $MOXIE_HOME and $work first; an earlier run left them"; exit 1; }
scripts/build.sh || exit 1 # always: an installed or older moxie is not what this tests

mkdir -p "$MOXIE_HOME/bin" "$work"
if ! command -v container >/dev/null; then
  ln -s "$root/scripts/fake-container" "$MOXIE_HOME/bin/container"
  export PATH=$MOXIE_HOME/bin:$PATH
fi
"$root/scripts/fake-model" >"$MOXIE_HOME/model.log" &
model=$!
disown # or bash reports its end as if something broke
trap 'kill $model; rm -rf "$MOXIE_HOME" "$work"' EXIT

bad=0
is() { # NAME, then a command that must succeed
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; bad=1; fi
}
not() { ! "$@"; }
has() { grep -aq -- "$1" "$2"; }
soon() { for _ in $(seq 60); do "$@" >/dev/null 2>&1 && return; sleep 0.5; done; } # wait for a command to succeed
moxie() { "$root/moxie" "$@" </dev/null; }
box() { moxie ls | awk '/^moxie-moxie-e2e-project-/ { print $1 }'; } # never yours
running() { [ -n "$(box)" ]; }

cp scripts/test-config.json "$MOXIE_HOME/config.json"
echo canary-in-the-coal-mine | "$root/moxie" secret CANARY
cd "$work"

echo "== the image"
"$root/moxie" build >"$MOXIE_HOME/build.log" 2>&1 || { tail -20 "$MOXIE_HOME/build.log"; echo "FAIL  the image does not build"; exit 1; }
echo "ok    built"

echo "== the seal"
moxie check || bad=1
container run --rm -v "$root/internal/core/files:/files:ro" moxie-pi:local bash /files/boot.sh echo ran >"$MOXIE_HOME/card" 2>&1
is "a box with a network card refuses to run" has "not sealed" "$MOXIE_HOME/card"

echo "== Pi"
moxie run -- -p "say hi" >"$MOXIE_HOME/answer" 2>&1
is "Pi answers, after a tool call" has "the tool said made-by-pi" "$MOXIE_HOME/answer"
is "its edit is in the shared folder" has made-by-pi "$work/pi.txt"
is "the model server got the key" has "Bearer canary" "$MOXIE_HOME/model.log"
moxie sh sh -c 'env; cat /moxie/run/* ~/.pi/agent/*.json; cat /proc/[0-9]*/environ' >"$MOXIE_HOME/seen" 2>&1
is "the box saw its settings" has held-by-moxie "$MOXIE_HOME/seen"
is "the box never saw the key" not has canary "$MOXIE_HOME/seen"
moxie run -- --continue -p "again" >/dev/null 2>&1
one_session() { set -- "$MOXIE_HOME"/sessions/*/*.jsonl; [ $# = 1 ] && [ "$(grep -c '"role":"user"' "$1")" = 2 ]; }
is "--continue resumes the session" one_session
mv "$MOXIE_HOME"/sessions/*/*.jsonl "$MOXIE_HOME/own.jsonl"
moxie import "$MOXIE_HOME/own.jsonl"
is "a transcript of Pi's can be imported" one_session
{ cat "$MOXIE_HOME/own.jsonl"; head -1 "$MOXIE_HOME/own.jsonl"; } >"$MOXIE_HOME/damaged.jsonl"
moxie import "$MOXIE_HOME/damaged.jsonl" 2>"$MOXIE_HOME/refused"
is "a damaged one is refused" has "is a second header" "$MOXIE_HOME/refused"

echo "== offline"
moxie check -p offline >"$MOXIE_HOME/offline" 2>&1
is "check passes" has "nothing else" "$MOXIE_HOME/offline"
is "it says what the box may reach" has "local at http://127.0.0.1:8090/v1" "$MOXIE_HOME/offline"
is "a public site is refused" has "ok    proxy refuses example.com" "$MOXIE_HOME/offline"
is "it cannot be opened" not moxie allow -p offline example.com
is "an overlooked -p is refused" not moxie run hi -p offline
moxie run -p offline -- -p "offline words" >"$MOXIE_HOME/answer" 2>&1
is "Pi answers without a key" has "the tool said made-by-pi" "$MOXIE_HOME/answer"
words() { moxie sh "$@" sh -c 'grep -rqs "offline words" /moxie/sessions && echo found || echo none'; }
is "an offline box can read that session" [ "$(words -p offline)" = found ]
is "a box that is not offline cannot" [ "$(words)" = none ]
sed -i.bak 's/"id": "local"/"id": "gone"/; s,local/local,local/gone,' "$MOXIE_HOME/config.json"
moxie check -p offline >"$MOXIE_HOME/offline" 2>&1
is "check fails for a model the server lacks" has "FAIL  local has no model gone" "$MOXIE_HOME/offline"
mv "$MOXIE_HOME/config.json.bak" "$MOXIE_HOME/config.json"

echo "== boxes"
moxie sh sh -c 'exit 7'; is "exit status comes through" [ $? = 7 ]
is "refuses to share the home folder" not moxie sh -C "$HOME" true
is "refuses to share moxie's own folder" not moxie sh -C "$MOXIE_HOME/runs" true
git init -q . && moxie sh git config core.fsmonitor "touch owned; false" 2>"$MOXIE_HOME/git"
is "a git setting that runs a command is named" has "core.fsmonitor = touch owned" "$MOXIE_HOME/git"
rm -rf .git # before git here acts on it
moxie sh sleep 60 &
soon running; is "ls shows a running box" running
moxie stop "$(box)" >/dev/null; wait $!; is "stop ends it" [ -z "$(box)" ]
"$root/moxie" sh sleep 60 </dev/null >/dev/null 2>&1 &
soon running
kill -9 $!; wait $! 2>/dev/null
is "a box outlives a killed moxie" running
moxie sh true; is "the next box ends it" [ -z "$(box)" ]

if [ -z "${OFFLINE:-}" ]; then
  echo "== egress" # not example.com, which every check has already asked for
  moxie sh sh -c 'curl -s https://example.org -o /dev/null && echo early
    for i in $(seq 40); do curl -s -m 5 https://example.org -o /dev/null && echo opened && exit; sleep 0.5; done' >"$MOXIE_HOME/egress" 2>&1 &
  asked() { grep -q example.org "$MOXIE_HOME"/runs/*/egress.jsonl; }
  soon asked
  moxie allow example.org
  wait $!
  is "a refused site stays refused until allowed" not has early "$MOXIE_HOME/egress"
  is "allowing it reaches the running box" has opened "$MOXIE_HOME/egress"
  moxie check -p github | tee "$MOXIE_HOME/github" # git and gh, with no token in the box
  is "gh works" has "gh reaches GitHub" "$MOXIE_HOME/github"
fi

[ $bad = 0 ] && echo "all good" || echo "something failed"
exit $bad
