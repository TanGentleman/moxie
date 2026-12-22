#!/usr/bin/env bash
# Unit tests for lib/config.sh. No container runtime required.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$root/lib/validate.sh"
. "$root/lib/paths.sh"
. "$root/lib/egress.sh"
. "$root/lib/config.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
eq "min flag" "$(pi_config_pick min zig full)" "flag beats env"
eq "min env" "$(pi_config_pick '' min full)" "env beats default"
eq "full default" "$(pi_config_pick '' '' full)" "default last"
eq "full standard openrouter" "$pi_config_default_image $pi_config_default_egress $pi_config_default_model_url" "built-in defaults"

printf 'A=1\nGITHUB_TOKEN=old\nGITHUB_TOKEN=new\r\nE=\n' > "$tmp/env"
eq new "$(pi_env_value "$tmp/env" GITHUB_TOKEN)" "env value: the last line, CR removed"
eq "" "$(pi_env_value "$tmp/env" E)" "env value: empty"
eq "" "$(pi_env_value "$tmp/env" MISSING)" "env value: missing line"
eq "" "$(pi_env_value "$tmp/nope" A)" "env value: missing file"
gh=github.com,api.github.com
full=enforcer,netlock,pi,gh min=netlock,pi
eq push "$(pi_clone_mode "$gh" true t "$full")" "push with a route, a token and gh"
eq nopush "$(pi_clone_mode "$gh" true '' "$full")" "no push without a token"
eq nopush "$(pi_clone_mode "$gh" false t "$full")" "no push when the profile gives no token"
eq nopush "$(pi_clone_mode "$gh" true t "$min")" "no push from a pack without gh"
eq mirror "$(pi_clone_mode "" true t "$full")" "mirror only without a GitHub route"
eq mirror "$(pi_clone_mode api.github.com true t "$full")" "api.github.com alone is no clone route"
eq "egress lab has no GitHub route" "$(pi_clone_nopush_why "" true t "$full" lab full /e)" "why: no route"
eq "egress lab gives Pi no GitHub token" "$(pi_clone_nopush_why "$gh" false t "$full" lab full /e)" "why: profile"
eq "there is no GITHUB_TOKEN in /e" "$(pi_clone_nopush_why "$gh" true '' "$full" lab full /e)" "why: env file"
eq "the min pack has no gh, so Pi gets no GitHub token" "$(pi_clone_nopush_why "$gh" true t "$min" lab min /e)" "why: pack"

rc 0 "standard with openrouter" pi_config_combo_check standard any openrouter
rc 0 "standard with anthropic" pi_config_combo_check standard any anthropic
rc 0 "standard with a public model_url" pi_config_combo_check standard any http://models.example:80
rc 0 "offline with gateway" pi_config_combo_check offline private http://gateway:8090
rc 0 "offline with a private IPv4" pi_config_combo_check offline private http://192.168.64.1:8090
for u in openrouter anthropic mine http://1.1.1.1:80 http://127.0.0.1:8090 http://models.lan:8090; do
  rc 1 "offline refuses [$u]" pi_config_combo_check offline private "$u"
done
contains "provider openrouter is refused offline" "$(pi_config_combo_check offline private openrouter)" "offline openrouter reason"
contains "provider anthropic is refused offline" "$(pi_config_combo_check offline private anthropic)" "offline provider reason"
contains "not 127.0.0.1" "$(pi_config_combo_check offline private http://127.0.0.1:8090)" "offline loopback reason"
contains "egress lab needs model_url" "$(pi_config_combo_check lab private openrouter)" "a user profile is named"

eq "" "$(pi_model_context openrouter 131072)" "openrouter has no model context"
eq "" "$(pi_model_context anthropic 131072 262144)" "a provider has no model context"
eq "65536 default" "$(pi_model_context http://gateway:8090 "")" "an http model_url defaults to 65536"
eq "131072 PI_MODEL_CONTEXT" "$(pi_model_context http://gateway:8090 131072 262144)" "PI_MODEL_CONTEXT wins"
eq "262144 LOCAL_MODEL_CONTEXT" "$(pi_model_context http://gateway:8090 "" 262144)" "LOCAL_MODEL_CONTEXT sizes Pi too"
eq "" "$(pi_model_context openrouter "" 262144)" "openrouter ignores LOCAL_MODEL_CONTEXT"
printf 'k/one\nopenrouter/auto\na/b\n' > "$tmp/list"
printf '{"defaultProvider":"openrouter","defaultModel":"a/b"}\n' > "$tmp/settings.json"
eq "$(printf 'k/one\nopenrouter/auto\na/b\nc/d\ne/f')" "$(pi_model_ids "$tmp/list" "$tmp/settings.json" pi --model openrouter/c/d:high --model=e/f -p "--model" --model a/b)" "ids: Pi's list, default, --model, once each"
eq "$(printf 'k/one\nopenrouter/auto\na/b\nx/y:free')" "$(pi_model_ids "$tmp/list" /nonexistent --model x/y:free)" "an OpenRouter variant suffix stays; no settings file is fine"
eq "$(printf 'k/one\nopenrouter/auto\na/b\nauto')" "$(pi_model_ids "$tmp/list" /nonexistent --model openrouter/auto)" "the list's ids keep their openrouter/; --model drops it"
printf '{"defaultProvider":"anthropic","defaultModel":"claude"}\n' > "$tmp/settings.json"
eq "$(printf 'k/one\nopenrouter/auto\na/b')" "$(pi_model_ids "$tmp/list" "$tmp/settings.json")" "another provider's default model is not an OpenRouter id"
eq anthropic "$(pi_settings_provider "$tmp/settings.json")" "settings provider"
printf '{"defaultModel":"a/b"}\n' > "$tmp/settings.json"
eq openrouter "$(pi_settings_provider "$tmp/settings.json")" "settings provider defaults to openrouter"
printf '{"defaultProvider":' > "$tmp/settings.json"
rc 1 "settings that are not JSON have no provider" pi_settings_provider "$tmp/settings.json"
rc 1 "settings that are not JSON give no ids" pi_model_ids "$tmp/list" "$tmp/settings.json"
printf '[]\n' > "$tmp/settings.json"
rc 1 "settings that are not an object have no provider" pi_settings_provider "$tmp/settings.json"
rc 1 "settings that are not an object give no ids" pi_model_ids "$tmp/list" "$tmp/settings.json"
rc 1 "no settings file, no provider" pi_settings_provider "$tmp/nowhere.json"
rc 1 "no model list, no ids" pi_model_ids "$tmp/nolist" /nonexistent
: > "$tmp/empty"
rc 1 "an empty model list, no ids" pi_model_ids "$tmp/empty" /nonexistent
ids=$(pi_model_ids "$root/pi-openrouter-models.txt" /nonexistent)
contains "deepseek/deepseek-v4.1-flash-1214" "$ids" "the shipped list has the default model"
eq "$(LC_ALL=C sort -u "$root/pi-openrouter-models.txt")" "$(cat "$root/pi-openrouter-models.txt")" "the shipped list is sorted and unique, as the image build writes it"
eq '{"providers":{"openrouter":{"modelOverrides":{"a/b":{"contextWindow":65536,"maxTokens":16384}}}}}' \
  "$(printf 'a/b\n' | pi_models_json 65536 | jq -c .)" "models.json"
eq '{"providers":{"openrouter":{"modelOverrides":{}}}}' "$(printf '' | pi_models_json 65536 | jq -c .)" "models.json without ids"
eq 32768 "$(printf 'a/b\n' | pi_models_json 1048576 | jq '.providers.openrouter.modelOverrides["a/b"].maxTokens')" "a reply stays at most 32768"
json=$(pi_config_json min env offline flag http://gateway:8090 default pi-min:local /p/offline.json "" private false "" "" 65536 "LOCAL_MODEL_CONTEXT, machine")
eq 65536 "$(jq .model_context <<<"$json")" "json model context"
eq "LOCAL_MODEL_CONTEXT, machine" "$(jq -r .source.model_context <<<"$json")" "json model context source"
json=$(pi_config_json min env offline flag http://gateway:8090 default pi-min:local /p/offline.json "" private false)
eq '{"file":"/p/offline.json","tunnel":[],"model_url":"private","github_token":false}' "$(jq -c .egress_profile <<<"$json")" "json egress profile"
json2=$(pi_config_json full default standard default openrouter default pi-full:local /p/standard.json "a.com,b.com" any true)
eq '["a.com","b.com"]' "$(jq -c .egress_profile.tunnel <<<"$json2")" "json tunnel list"
json3=$(pi_config_json full default standard default anthropic machine pi-full:local /p/standard.json "" any true "" "" "" "" \
  anthropic /p/anthropic.json "api.anthropic.com" ANTHROPIC_API_KEY ANTHROPIC_API_KEY pi-proxy-placeholder)
eq '{"name":"anthropic","file":"/p/anthropic.json","hosts":["api.anthropic.com"],"key":"ANTHROPIC_API_KEY","key_name":"ANTHROPIC_API_KEY","placeholder":"pi-proxy-placeholder"}' \
  "$(jq -c .provider <<<"$json3")" "json provider"
json3=$(pi_config_json full default standard default http://gateway:8090 env pi-full:local /p/standard.json "" any true "" "" 65536 default \
  openrouter /p/openrouter.json "openrouter.ai,*.openrouter.ai" "" OPENROUTER_API_KEY sk-or-v1-placeholder)
eq 'null ["openrouter.ai","*.openrouter.ai"]' "$(jq -c -r '"\(.provider.key) \(.provider.hosts | tojson)"' <<<"$json3")" "json provider of a model server: no key"
eq 1 "$(jq -r .v <<<"$json")" "json v"
eq "min offline http://gateway:8090 pi-min:local null" \
  "$(jq -r '"\(.image) \(.egress) \(.model_url) \(.tag) \(.config)"' <<<"$json")" "json values, no config file"
eq "env flag default" "$(jq -r '"\(.source.image) \(.source.egress) \(.source.model_url)"' <<<"$json")" "json sources"
eq false "$(jq '.source | has("model_context")' <<<"$json")" "no context source without a context"
eq "min machine" "$(pi_config_pick "" min full machine)" "pick names machine.env as the source"
eq "zig flag" "$(pi_config_pick zig min full machine)" "a flag beats machine.env"


o="$tmp/overrides.env"
load() { # content -> "status|PI_BACKUP_DIR|PI_ENV_FILE|error"
  printf '%b' "$1" > "$o"; chmod 600 "$o"
  (unset PI_BACKUP_DIR PI_ENV_FILE; ${2:+export PI_ENV_FILE=$2}
   pi_overrides_load "$o"; printf '%s|%s|%s|%s' "$?" "${PI_BACKUP_DIR:-}" "${PI_ENV_FILE:-}" "$pi_overrides_error")
}
eq "0|/b|/e|" "$(load '# pic overrides v1, written x\n# moved a -> b\n\nPI_BACKUP_DIR=/b\nPI_ENV_FILE=/e\n')" "overrides set path keys"
eq "0|/b|/mine|" "$(load '# pic overrides v1\nPI_BACKUP_DIR=/b\nPI_ENV_FILE=/e' /mine)" "an env var beats overrides.env"
eq "0|||" "$(pi_overrides_load "$tmp/absent"; printf '%s|||' "$?")" "no overrides.env is fine"
for bad in '# pic overrides v2\n' '' 'PI_BACKUP_DIR=/b\n' '# pic overrides v1\nPI_IMAGE=/min\n' \
           '# pic overrides v1\nPI_BACKUP_DIR=rel\n' '# pic overrides v1\nPI_BACKUP_DIR\n' '# pic overrides v10\n'; do
  case $(load "$bad") in 1*) pass ;; *) fail "overrides.env accepted [$bad]" ;; esac
done
printf '# pic overrides v1\n' > "$o"; chmod 644 "$o"
pi_overrides_load "$o" && fail "a mode-644 overrides.env was read" || pass
ln -s "$o" "$tmp/link.env"
pi_overrides_load "$tmp/link.env" && fail "a symlinked overrides.env was read" || pass
eq "0|$HOME/b|$HOME|" "$(load '# pic overrides v1\nPI_BACKUP_DIR=$HOME/b\nPI_ENV_FILE=$HOME\n')" "overrides.env expands a leading \$HOME"
case $(load '# pic overrides v1\nPI_BACKUP_DIR=$HOMEX/b\n') in 1*) pass ;; *) fail "overrides.env accepted \$HOMEX" ;; esac
contains "only PI_BACKUP_DIR PI_ENV_FILE may be set here" "$(load '# pic overrides v1\nPI_IMAGE=/min\n')" "overrides.env takes no machine.env name"

# machine.env: the same reader, its own names, no secrets.
m="$tmp/machine.env"
mload() { # content -> "status|PI_IMAGE|PI_MODEL_URL|LOCAL_MODEL_CONTEXT|names|error"
  printf '%b' "$1" > "$m"; chmod 644 "$m"
  (unset PI_IMAGE PI_MODEL_URL LOCAL_MODEL_CONTEXT; ${2:+export PI_IMAGE=$2}
   pi_machine_load "$m"; printf '%s|%s|%s|%s|%s|%s' "$?" "${PI_IMAGE:-}" "${PI_MODEL_URL:-}" "${LOCAL_MODEL_CONTEXT:-}" "$pi_machine_names" "$pi_machine_error")
}
eq "0|min|http://gateway:8090|262144| PI_IMAGE PI_MODEL_URL LOCAL_MODEL_CONTEXT |" \
  "$(mload '# pic machine v1, 128 GB Mac\n\n# sizes\nPI_IMAGE=min\r\nPI_MODEL_URL=http://gateway:8090\nLOCAL_MODEL_CONTEXT=262144')" "machine.env sets its names"
eq "0|full||| |" "$(mload '# pic machine v1\nPI_IMAGE=min\n' full)" "the shell beats machine.env"
eq "0|||| |" "$(mload '# pic machine v1\nPI_IMAGE=\n')" "an empty value sets nothing"
eq "0|||| |" "$(pi_machine_load "$tmp/absent"; printf '%s||||%s|%s' "$?" "$pi_machine_names" "$pi_machine_error")" "no machine.env is fine"
mbad() { # content, error part
  local r
  r=$(mload "$1")
  case $r in 1*) contains "$2" "$r" "machine.env refused [$1]" ;; *) fail "machine.env accepted [$1]: $r" ;; esac
}
mbad '' 'is empty; line 1 must start "# pic machine v1"'
mbad 'PI_IMAGE=min\n' 'line 1 must start "# pic machine v1"'
mbad '# pic machine v2\n' 'this pic reads only v1'
mbad '# pic overrides v1\n' 'line 1 must start "# pic machine v1"'
mbad '# pic machine v1\nPI_BACKUP_DIR=/b\n' 'machine.env:2: only PI_IMAGE PI_EGRESS PI_MODEL_URL PI_MODEL_CONTEXT LOCAL_MODEL LOCAL_MODEL_CONTEXT LOCAL_MODEL_REQUESTS LOCAL_MODEL_SERVER_ARGS may be set here'
mbad '# pic machine v1\nOPENROUTER_API_KEY=sk\n' 'machine.env:2: OPENROUTER_API_KEY looks like a secret; secrets go in the env file'
mbad '# pic machine v1\nGITHUB_TOKEN=x\n' 'GITHUB_TOKEN looks like a secret'
mbad '# pic machine v1\nPI_IMAGE\n' 'machine.env:2: only'
mbad '# pic machine v1\nexport PI_IMAGE=min\n' 'machine.env:2: only'
mbad '# pic machine v1\nPI_IMAGE=min\nPI_IMAGE=full\n' 'machine.env:3: PI_IMAGE is set twice'
mkdir "$tmp/machdir"
pi_machine_load "$tmp/machdir" && fail "a directory was read as machine.env" || contains "must be a readable file" "$pi_machine_error" "a directory is refused"
eq "0|--a 1 --b" "$(mload '# pic machine v1\nLOCAL_MODEL_SERVER_ARGS=--a 1 --b\n' >/dev/null; unset LOCAL_MODEL_SERVER_ARGS
  pi_machine_load "$m"; printf '%s|%s' "$?" "${LOCAL_MODEL_SERVER_ARGS:-}")" "machine.env takes LOCAL_MODEL_SERVER_ARGS as one value"
# Who can write machine.env decides where Pi sends prompts (PI_MODEL_URL): it
# must be yours and not writable by group or others; readable is fine.
mmode() { # mode -> status|error
  printf '# pic machine v1\nPI_IMAGE=min\n' > "$m"; chmod "$1" "$m"
  (unset PI_IMAGE; pi_machine_load "$m"; printf '%s|%s|%s' "$?" "${PI_IMAGE:-}" "$pi_machine_error")
}
eq "0|min|" "$(mmode 644)" "a mode-644 machine.env is read (it holds no secrets)"
eq "0|min|" "$(mmode 600)" "a mode-600 machine.env is read"
eq "0|min|" "$(mmode 444)" "a read-only machine.env is read"
eq "1||$m is mode 664, so group or others can change where Pi sends prompts; run: chmod go-w $m" "$(mmode 664)" "a group-writable machine.env is refused"
contains "is mode 646, so group or others can change" "$(mmode 646)" "a world-writable machine.env is refused"
contains "is mode 620, so group or others can change" "$(mmode 620)" "group-writable without world access is refused"
contains "run: chmod go-w \$HOME/" "$(HOME=$tmp; mmode 666)" "the fix shows the path as \$HOME/..."
eq "1||$m belongs to uid 4242, not you (uid $(id -u)), and it sets where Pi sends prompts; use a file of your own" \
  "$(pi_file_uid() { printf '4242\n'; }; mmode 644)" "a machine.env owned by another uid is refused"
contains "cannot read the owner and mode of $m" "$(pi_file_uid() { return 1; }; mmode 644)" "an unreadable owner is refused"
contains "cannot read the owner and mode of $m" "$(pi_file_mode() { printf 'rw-r--r--\n'; }; mmode 644)" "an unparsable mode is refused"
contains "cannot read the owner and mode of $m" "$(unset -f pi_file_mode; mmode 644)" "an unreadable mode fails closed"
# A symlink is judged by its target: the target is what decides the values.
printf '# pic machine v1\nPI_IMAGE=min\n' > "$m"; chmod 644 "$m"; ln -s "$m" "$tmp/machine-link.env"
eq "0|min" "$(unset PI_IMAGE; pi_machine_load "$tmp/machine-link.env"; printf '%s|%s' "$?" "${PI_IMAGE:-}")" "a symlink to an owner-only-writable machine.env is read"
chmod 664 "$m"
contains "machine-link.env is mode 664" "$(pi_machine_load "$tmp/machine-link.env"; printf '%s' "$pi_machine_error")" "a symlink to a group-writable file is refused"
chmod 644 "$m"
ln -s "$tmp/gone.env" "$tmp/dangling.env"
contains "dangling.env must be a readable file" "$(pi_machine_load "$tmp/dangling.env"; printf '%s|%s' "$?" "$pi_machine_error")" "a dangling symlink is refused"
eq "1|\$HOME/dangling.env must be a readable file" "$(HOME=$tmp; pi_machine_load "$tmp/dangling.env"; printf '%s|%s' "$?" "$pi_machine_error")" "the unreadable path is shown as \$HOME/..."
eq "$(id -u)" "$(pi_file_uid "$m")" "pi_file_uid reads the owner"
eq "$(id -u)" "$(pi_file_uid "$tmp/machine-link.env")" "pi_file_uid follows a symlink"
eq machine "$(pi_machine_names=" PI_IMAGE "; pi_machine_source PI_IMAGE)" "source machine"
eq env "$(pi_machine_names=" PI_IMAGE "; pi_machine_source PI_EGRESS)" "source env"
finish
