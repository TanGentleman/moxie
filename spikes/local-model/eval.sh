#!/usr/bin/env bash
# eval.sh [--instance NAME] [TASK.json ...]   Pi does each task (default:
# evals/*.json) in a fresh folder, one at a time, in pi-container's min image
# with offline egress; the files it leaves are checked on the host. Needs
# `model serve --containers`. --instance is run.sh's (default eval): give each
# eval that runs at the same time its own.
# Runs: $LOCAL_MODEL_HOME/evals/<time>-<id>/
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$spike_dir/../../pi-container/names.sh"

usage() { sed -n '2,7s/^# \{0,1\}//p' "$0" >&2; exit 2; }
instance=eval tasks=()
while [ $# -gt 0 ]; do
  case $1 in
    --instance) [ $# -ge 2 ] || usage; instance=$2; shift 2 ;;
    --instance=*) instance=${1#*=}; shift ;;
    --) shift; tasks+=("$@"); break ;;
    -*) usage ;;
    *) tasks+=("$1"); shift ;;
  esac
done
# run.sh refuses a bad name too, but only once per task, inside each pi.log.
if ! pi_instance_valid "$instance"; then
  echo "${0##*/}: invalid instance '$instance'; use lowercase letters, digits, and hyphens (max 24; not 'home')" >&2
  exit 2
fi
command -v jq >/dev/null || die "needs jq"
[ -x "$venv/bin/python" ] || die "run install first: $spike_dir/model install"
status=$("$spike_dir/model" status --json)
model_url=$(jq -r '.model_url // empty' <<<"$status")
[ "$(jq -r .state <<<"$status")" = up ] && [ -n "$model_url" ] ||
  die "needs the model server on the container network; run in another terminal: $spike_dir/model serve --containers"
info=$(model_info)
mkdir -p "$home/evals"
# Same Pi flags as fleet's turns: JSON events on stdout, prompt on stdin, no
# repo extensions or skills.
exec "$venv/bin/python" "$spike_dir/eval.py" ${tasks[@]+"${tasks[@]}"} \
  --out "$home/evals" --requests-log "$home/logs/requests.jsonl" \
  --model "$(jq -r '.weights.repo + "@" + .weights.revision' <<<"$info")" \
  -- "$spike_dir/../../pi-container/run.sh" --egress offline --model-url "$model_url" --image min \
  --instance "$instance" pi --mode json -p --no-approve --no-skills
