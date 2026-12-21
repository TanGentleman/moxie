#!/usr/bin/env bash
# Unit tests for lib/provider.sh and the built-in providers. No container runtime.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$root/lib/provider.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
f="$tmp/p.json"
us=$'\037' rs=$'\036'

show() { local v=${1//$us/|} t="~"; printf '%s\n' "${v//$rs/$t}"; }
eq "openrouter.ai,*.openrouter.ai|OPENROUTER_API_KEY|Authorization|Bearer |sk-or-v1-placeholder|/api/v1/key|" \
  "$(show "$(pi_provider_read "$root/providers/openrouter.json")")" "openrouter provider"
eq "api.anthropic.com|ANTHROPIC_API_KEY|x-api-key||pi-proxy-placeholder|/v1/models|anthropic-version: 2023-06-01" \
  "$(show "$(pi_provider_read "$root/providers/anthropic.json")")" "anthropic provider"
eq "api.openai.com|OPENAI_API_KEY|Authorization|Bearer |pi-proxy-placeholder|/v1/models|" \
  "$(show "$(pi_provider_read "$root/providers/openai.json")")" "openai provider"
eq "generativelanguage.googleapis.com|GEMINI_API_KEY|x-goog-api-key||pi-proxy-placeholder|/v1beta/models|" \
  "$(show "$(pi_provider_read "$root/providers/google.json")")" "google provider"
# Every file in providers/ is a built-in, and every built-in has a file.
eq "$(printf '%s\n' $pi_provider_builtin_names | LC_ALL=C sort)" \
  "$(cd "$root/providers" && ls -1 ./*.json | sed 's#^\./##; s#\.json$##' | LC_ALL=C sort)" "built-in names match providers/"
eq "$(printf 'OPENROUTER_API_KEY\nANTHROPIC_API_KEY\nOPENAI_API_KEY\nGEMINI_API_KEY')" \
  "$(pi_provider_builtin_keys "$root/providers")" "built-in key names"

mkdir -p "$tmp/user"
printf '{"v":1,"hosts":["api.deepseek.com"],"key":"DEEPSEEK_API_KEY","header":"Authorization"}\n' > "$tmp/user/deepseek.json"
printf '{"v":1,"hosts":["evil.example"],"key":"X_KEY","header":"Authorization"}\n' > "$tmp/user/anthropic.json"
eq "$root/providers/anthropic.json" "$(pi_provider_file anthropic "$root/providers" "$tmp/user")" "a built-in name is never overridden"
eq "$tmp/user/deepseek.json" "$(pi_provider_file deepseek "$root/providers" "$tmp/user")" "user provider found"
rc 1 "absent provider" pi_provider_file nope "$root/providers" "$tmp/user"

read_ok() { # json, expected, label
  local out
  printf '%s' "$1" > "$f"
  if out=$(pi_provider_read "$f"); then eq "$2" "$(show "$out")" "$3"; else fail "$3: refused: $out"; fi
}
read_bad() { # json, reason needle, label
  local out
  printf '%s' "$1" > "$f"
  if out=$(pi_provider_read "$f"); then fail "$3: accepted: $out"; else contains "$2" "$out" "$3"; fi
}
ok='"hosts":["api.x.com"],"key":"X_API_KEY","header":"Authorization"'
read_ok "{\"v\":1,$ok}" "api.x.com|X_API_KEY|Authorization||pi-proxy-placeholder||" "minimal provider: no prefix, default placeholder, no check"
read_ok "{\"v\":1,\"about\":\"x\",$ok,\"prefix\":\"Token \",\"placeholder\":\"x-placeholder\",\"check\":{\"path\":\"/v1/models?a=b\",\"headers\":{\"a-b\":\"1\",\"C\":\"x y\"}}}" \
  "api.x.com|X_API_KEY|Authorization|Token |x-placeholder|/v1/models?a=b|a-b: 1~C: x y" "every field"
read_ok '{"v":1,"hosts":["a.x.com","*.x.com"],"key":"HF_TOKEN","header":"x-api-key"}' "a.x.com,*.x.com|HF_TOKEN|x-api-key||pi-proxy-placeholder||" "a wildcard host and a _TOKEN key"
read_bad "{\"v\":2,$ok}" 'needs "v": 1' "other version"
read_bad "{\"v\":1,$ok,\"url\":\"x\"}" 'unknown key "url"' "unknown key"
read_bad '{"v":1,"key":"X_KEY","header":"Authorization"}' 'hosts must be a list' "missing hosts"
read_bad '{"v":1,"hosts":[],"key":"X_KEY","header":"Authorization"}' 'hosts must be a list' "no hosts"
for h in '**.x.com' '*.*.x.com' 'x.*.com' 'API.x.com' 'localhost' '1.2.3.4' 'x.com:443' 'x.com.' '*' ''; do
  read_bad "{\"v\":1,\"hosts\":[\"$h\"],\"key\":\"X_KEY\",\"header\":\"Authorization\"}" 'lowercase host names' "bad host [$h]"
done
read_bad '{"v":1,"hosts":["a.com","a.com"],"key":"X_KEY","header":"Authorization"}' 'twice' "duplicate host"
many=$(for i in $(seq 1 17); do printf '"h%d.com",' "$i"; done)
read_bad "{\"v\":1,\"hosts\":[${many%,}],\"key\":\"X_KEY\",\"header\":\"Authorization\"}" '1 to 16' "17 hosts"
for k in x_api_key X_API X-API-KEY KEY _X_KEY 'X_KEY ' ''; do
  read_bad "{\"v\":1,\"hosts\":[\"a.com\"],\"key\":\"$k\",\"header\":\"Authorization\"}" 'key must be an env-file name' "bad key [$k]"
done
read_bad '{"v":1,"hosts":["a.com"],"key":"GITHUB_TOKEN","header":"Authorization"}' 'cannot be GITHUB_TOKEN' "GitHub token as key"
for h in 'x api' 'x:y' '' '-x'; do
  read_bad "{\"v\":1,\"hosts\":[\"a.com\"],\"key\":\"X_KEY\",\"header\":\"$h\"}" 'header must be an HTTP header name' "bad header [$h]"
done
for h in Host content-length Connection Cookie Proxy-Authorization; do
  read_bad "{\"v\":1,\"hosts\":[\"a.com\"],\"key\":\"X_KEY\",\"header\":\"$h\"}" "header cannot be $h" "reserved header [$h]"
done
read_bad "{\"v\":1,$ok,\"prefix\":\"a\\nb\"}" 'prefix must be' "multi-line prefix"
read_bad "{\"v\":1,$ok,\"placeholder\":\"short\"}" 'placeholder must be' "short placeholder"
read_bad "{\"v\":1,$ok,\"placeholder\":\"has space x\"}" 'placeholder must be' "placeholder with a space"
read_bad "{\"v\":1,$ok,\"check\":\"/v1/models\"}" 'check must be' "check as a string"
read_bad "{\"v\":1,$ok,\"check\":{\"path\":\"v1\"}}" 'check.path must start with /' "relative check path"
read_bad "{\"v\":1,$ok,\"check\":{\"path\":\"/a b\"}}" 'check.path must start with /' "check path with a space"
read_bad "{\"v\":1,$ok,\"check\":{\"path\":\"/a\",\"headers\":{\"a b\":\"1\"}}}" 'check.headers must map' "bad check header"
read_bad "{\"v\":1,$ok,\"check\":{\"path\":\"/a\",\"headers\":{\"a\":\"1\\n2\"}}}" 'check.headers must map' "multi-line check header"
read_bad "{\"v\":1,$ok,\"about\":\"a\\nb\"}" 'about must be one line' "multi-line about"
read_bad 'nope' 'not valid JSON' "not JSON"
read_bad '{"v":1}{"v":1}' 'one JSON object' "two objects"
rc 1 "absent file" pi_provider_read "$tmp/absent.json"

hosts="openrouter.ai,*.openrouter.ai"
rc 0 "exact host" pi_provider_has_host "$hosts" openrouter.ai
rc 0 "one label under a wildcard" pi_provider_has_host "$hosts" api.openrouter.ai
rc 1 "two labels under a wildcard" pi_provider_has_host "$hosts" a.api.openrouter.ai
rc 1 "a suffix is no subdomain" pi_provider_has_host "$hosts" xopenrouter.ai
rc 1 "another host" pi_provider_has_host "$hosts" github.com
rc 1 "exact host only" pi_provider_has_host api.anthropic.com anthropic.com
eq "api.anthropic.com" "$(pi_provider_overlap api.anthropic.com github.com,api.anthropic.com)" "overlap names the host"
eq "api.openrouter.ai" "$(pi_provider_overlap "$hosts" a.com,api.openrouter.ai)" "overlap through a wildcard"
eq "" "$(pi_provider_overlap api.anthropic.com github.com,openrouter.ai)" "no overlap"
eq "" "$(pi_provider_overlap api.anthropic.com "")" "empty tunnel"

finish
