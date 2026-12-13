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

eq OPENROUTER_API_KEY "$(pi_model_key_name openrouter)" "openrouter needs its key"
for u in http://gateway:8090 http://192.168.64.1:8090 http://models.example:80; do
  eq "" "$(pi_model_key_name "$u")" "model_url $u needs no key"
done

rc 0 "standard with openrouter" pi_config_combo_check standard any openrouter
rc 0 "standard with a public model_url" pi_config_combo_check standard any http://models.example:80
rc 0 "offline with gateway" pi_config_combo_check offline private http://gateway:8090
rc 0 "offline with a private IPv4" pi_config_combo_check offline private http://192.168.64.1:8090
for u in openrouter http://1.1.1.1:80 http://127.0.0.1:8090 http://models.lan:8090; do
  rc 1 "offline refuses [$u]" pi_config_combo_check offline private "$u"
done
contains "openrouter is refused offline" "$(pi_config_combo_check offline private openrouter)" "offline openrouter reason"
contains "not 127.0.0.1" "$(pi_config_combo_check offline private http://127.0.0.1:8090)" "offline loopback reason"
contains "egress lab needs model_url" "$(pi_config_combo_check lab private openrouter)" "a user profile is named"

eq "" "$(pi_model_context openrouter 131072)" "openrouter has no model context"
eq 65536 "$(pi_model_context http://gateway:8090 "")" "an http model_url defaults to 65536"
eq 131072 "$(pi_model_context http://gateway:8090 131072)" "PI_MODEL_CONTEXT wins"
printf '{"defaultProvider":"openrouter","defaultModel":"a/b"}\n' > "$tmp/settings.json"
eq "$(printf 'a/b\nc/d\ne/f')" "$(pi_model_ids "$tmp/settings.json" pi --model openrouter/c/d:high --model=e/f -p "--model" --model a/b)" "ids: default, --model, once each"
eq "x/y:free" "$(pi_model_ids /nonexistent --model x/y:free)" "an OpenRouter variant suffix stays; no settings file is fine"
printf '{"defaultProvider":"anthropic","defaultModel":"claude"}\n' > "$tmp/settings.json"
eq "" "$(pi_model_ids "$tmp/settings.json")" "another provider's default model is not an OpenRouter id"
eq '{"providers":{"openrouter":{"modelOverrides":{"a/b":{"contextWindow":65536,"maxTokens":16384}}}}}' \
  "$(printf 'a/b\n' | pi_models_json 65536 | jq -c .)" "models.json"
eq '{"providers":{"openrouter":{"modelOverrides":{}}}}' "$(printf '' | pi_models_json 65536 | jq -c .)" "models.json without ids"
eq 32768 "$(printf 'a/b\n' | pi_models_json 1048576 | jq '.providers.openrouter.modelOverrides["a/b"].maxTokens')" "a reply stays at most 32768"
json=$(pi_config_json min env offline flag http://gateway:8090 default pi-min:local /p/offline.json "" private false "" "" 65536)
eq 65536 "$(jq .model_context <<<"$json")" "json model context"
json=$(pi_config_json min env offline flag http://gateway:8090 default pi-min:local /p/offline.json "" private false)
eq '{"file":"/p/offline.json","tunnel":[],"model_url":"private","github_token":false}' "$(jq -c .egress_profile <<<"$json")" "json egress profile"
json2=$(pi_config_json full default standard default openrouter default pi-full:local /p/standard.json "a.com,b.com" any true)
eq '["a.com","b.com"]' "$(jq -c .egress_profile.tunnel <<<"$json2")" "json tunnel list"
eq 1 "$(jq -r .v <<<"$json")" "json v"
eq "min offline http://gateway:8090 pi-min:local null" \
  "$(jq -r '"\(.image) \(.egress) \(.model_url) \(.tag) \(.config)"' <<<"$json")" "json values, no config file"
eq "env flag default" "$(jq -r '"\(.source.image) \(.source.egress) \(.source.model_url)"' <<<"$json")" "json sources"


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
finish
