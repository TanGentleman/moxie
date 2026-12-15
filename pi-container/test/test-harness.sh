#!/usr/bin/env bash
# Unit tests for lib/harness.sh: each harness's adapter. No container runtime required.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$root/lib/validate.sh"
. "$root/lib/harness.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The catalog: every name in pi_harness_names is valid, and is a capability
# of every Pi pack.
. "$root/images.sh"
for h in $pi_harness_names; do
  rc 0 "harness [$h] is valid" pi_harness_valid "$h"
  for p in $pi_pi_pack_names; do
    contains ",$h," ",$(pi_pack_caps "$p")," "the $p pack has the $h harness"
  done
done

# Pi: models.json for an http model_url.
printf '{"defaultProvider":"openrouter","defaultModel":"a/b"}\n' > "$tmp/settings.json"
eq "$(printf 'a/b\nc/d\ne/f')" "$(pi_model_ids "$tmp/settings.json" pi --model openrouter/c/d:high --model=e/f -p "--model" --model a/b)" "ids: default, --model, once each"
eq "x/y:free" "$(pi_model_ids /nonexistent --model x/y:free)" "an OpenRouter variant suffix stays; no settings file is fine"
printf '{"defaultProvider":"anthropic","defaultModel":"claude"}\n' > "$tmp/settings.json"
eq "" "$(pi_model_ids "$tmp/settings.json")" "another provider's default model is not an OpenRouter id"
eq '{"providers":{"openrouter":{"modelOverrides":{"a/b":{"contextWindow":65536,"maxTokens":16384}}}}}' \
  "$(printf 'a/b\n' | pi_models_json 65536 | jq -c .)" "models.json"
eq '{"providers":{"openrouter":{"modelOverrides":{}}}}' "$(printf '' | pi_models_json 65536 | jq -c .)" "models.json without ids"
eq 32768 "$(printf 'a/b\n' | pi_models_json 1048576 | jq '.providers.openrouter.modelOverrides["a/b"].maxTokens')" "a reply stays at most 32768"

# Crush: the profile's crush.json with the run's needs on top.
cj=$(pi_crush_seed | pi_crush_config "" 1)
eq "openrouter thinkingmachines/inkling-2-small thinkingmachines/inkling-2-small" \
  "$(jq -r '"\(.models.large.provider) \(.models.large.model) \(.models.small.model)"' <<<"$cj")" "the seed picks Pi's default model"
eq '$OPENROUTER_API_KEY' "$(jq -r .providers.openrouter.api_key <<<"$cj")" "crush takes the key from the env"
eq 'true true ["sourcegraph","web_search"]' "$(jq -c '[.options.disable_provider_auto_update, .options.disable_metrics, .options.disabled_tools]' <<<"$cj" | jq -r '"\(.[0]) \(.[1]) \(.[2] | tojson)"')" "options behind the proxy"
eq null "$(jq -c .providers.openrouter.models <<<"$cj")" "openrouter keeps the catalog without a context"
eq null "$(printf '{}' | pi_crush_config "" 0 | jq -c .options.disabled_tools)" "unproxied keeps the web tools"
eq "a/b a/b" "$(printf '{"models":{"large":{"provider":"openrouter","model":"a/b"}}}' | pi_crush_config "" 0 | jq -r '"\(.models.large.model) \(.models.small.model)"')" "small follows large"
eq '$OPENROUTER_API_KEY' "$(printf '{"providers":{"openrouter":{"api_key":"sk-or-v1-real"},"x":{"base_url":"http://x"}}}' | pi_crush_config "" 1 | jq -r .providers.openrouter.api_key)" "a key in crush.json is replaced"
eq '["bash","sourcegraph","web_search"]' "$(printf '{"options":{"disabled_tools":["bash"]}}' | pi_crush_config "" 1 | jq -c .options.disabled_tools)" "your disabled tools stay"
cj=$(printf '{"models":{"large":{"provider":"openrouter","model":"a/b"},"small":{"provider":"other","model":"s"}}}' |
  pi_crush_config 65536 1 crush run -m openrouter/c/d --model=e/f --small-model g/h -q hi -m)
eq '[["a/b",65536,16384],["c/d",65536,16384],["e/f",65536,16384],["g/h",65536,16384]]' \
  "$(jq -c '[.providers.openrouter.models[] | [.id, .context_window, .default_max_tokens]]' <<<"$cj")" "each openrouter model the run may use gets the context; another provider's does not"
eq "false" "$(jq .providers.openrouter.discover_models <<<"$cj")" "no discovery with a context"
eq "true" "$(jq .options.disable_default_providers <<<"$cj")" "no catalog providers with a context"
eq "completions https://openrouter.ai/api/v1 OpenRouter" "$(jq -r '.providers.openrouter | "\(.type) \(.base_url) \(.name)"' <<<"$cj")" "openrouter is OpenAI-compatible on openrouter.ai with a context"
eq "https://openrouter.ai/api/v1" "$(printf '{"providers":{"openrouter":{"base_url":"http://elsewhere"}}}' | pi_crush_config 4096 1 | jq -r .providers.openrouter.base_url)" "a base_url in crush.json is replaced with a context"
eq "null null" "$(pi_crush_seed | pi_crush_config "" 1 | jq -r '"\(.options.disable_default_providers) \(.providers.openrouter.type)"')" "catalog providers stay without a context"
eq 32768 "$(pi_crush_seed | pi_crush_config 1048576 1 | jq '.providers.openrouter.models[0].default_max_tokens')" "a reply stays at most 32768"
printf '[1]' | pi_crush_config "" 1 >/dev/null 2>&1 && fail "an array crush.json was accepted" || pass
printf 'not json' | pi_crush_config "" 1 >/dev/null 2>&1 && fail "a broken crush.json was accepted" || pass

finish
