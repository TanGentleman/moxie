#!/usr/bin/env bash
# Unit tests for lib/validate.sh. No container runtime required.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$here/../lib/validate.sh"

# Ports: decimal, in range. bash `[ ]` treats leading zeros as decimal.
for p in 1 80 080 8888 65535; do
  rc 0 "port $p should be valid" pi_port_valid "$p"
done
for p in '' 0 65536 -1 abc 80x ' 80' 1.5; do
  rc 1 "port [$p] should be invalid" pi_port_valid "$p"
done

# Repo normalisation strips exactly one .git suffix.
eq "owner/repo" "$(pi_repo_normalize owner/repo.git)" "normalise .git"
eq "owner/repo" "$(pi_repo_normalize owner/repo)" "normalise plain"
eq "owner/repo.git" "$(pi_repo_normalize owner/repo.git.git)" "normalise one suffix"
eq "" "$(pi_repo_normalize '')" "normalise empty"

# Repo validation: one slash, safe owner and repo.
for r in owner/repo Owner-1/repo.name_1-2 a/b.c_d-e; do
  rc 0 "repo [$r] should be valid" pi_repo_valid "$r"
done
for r in '' owner owner/ /repo 'owner//repo' owner/repo/extra owner/. owner/.. owner/-repo 'owner/re po' 'own_er/repo' 'owner/re+po'; do
  rc 1 "repo [$r] should be invalid" pi_repo_valid "$r"
done

# Egress profiles.
for m in standard offline lab pypi-only a1; do
  rc 0 "egress [$m] should be valid" pi_egress_valid "$m"
done
for m in '' Offline 'offline ' 1lab a/b ../x a_b "$(printf 'a%.0s' $(seq 33))"; do
  rc 1 "egress [$m] should be invalid" pi_egress_valid "$m"
done

# Pi packs: the config file and run.sh --image.
for p in min full zig; do
  rc 0 "pack [$p] should be valid" pi_pi_pack_valid "$p"
done
for p in '' agent agent-min tools editor Full; do
  rc 1 "pack [$p] should be invalid" pi_pi_pack_valid "$p"
done

# model_url: openrouter or http://HOST:PORT.
eq "" "$(pi_model_url_split openrouter)" "openrouter has no host"
rc 0 "openrouter is a model_url" pi_model_url_split openrouter
for u in anthropic openai google deepseek my-gateway2 "$(printf 'a%.0s' $(seq 1 32))"; do
  rc 0 "provider [$u] is a model_url" pi_model_url_split "$u"
  rc 1 "provider [$u] is not http" pi_model_url_is_http "$u"
done
for u in Anthropic 2fa -x a_b a.b 'a b' "$(printf 'a%.0s' $(seq 1 33))"; do
  rc 1 "provider name [$u] should be invalid" pi_provider_name_valid "$u"
done
rc 0 "http model_url" pi_model_url_is_http http://gateway:8090
eq "gateway 8090" "$(pi_model_url_split http://gateway:8090)" "gateway split"
eq "192.168.64.1 1" "$(pi_model_url_split http://192.168.64.1:1)" "IPv4 split"
eq "models.lan 65535" "$(pi_model_url_split http://models.lan:65535)" "name split"
for u in '' OpenRouter Anthropic a.b https://gateway:8090 http://gateway http://gateway: http://:8090 http://gateway:8090/          http://gateway:8090/v1 http://gateway:0 http://gateway:65536 http://gateway:080 'http://gate way:1'          http://-x:1 http://x-:1 'http://user@x:1' 'http://[::1]:8090' gateway:8090; do
  rc 1 "model_url [$u] should be invalid" pi_model_url_split "$u"
done

# Offline upstream: a private IPv4 literal only, never a name.
for h in 192.168.64.1 10.0.0.1 172.16.0.1 172.31.255.254 169.254.1.1; do
  rc 0 "offline upstream [$h] should be valid" pi_offline_upstream_valid "$h"
done
for h in '' openrouter.ai github.com localhost 127.0.0.1 1.1.1.1 100.100.100.100 172.15.0.1 \
         172.32.0.1 192.169.0.1 192.168.64.256 192.168.64 192.168.64.1.5 ' 192.168.64.1' '::1' fd00::1; do
  rc 1 "offline upstream [$h] should be invalid" pi_offline_upstream_valid "$h"
done

for n in 32768 65536 1048576; do rc 0 "context $n" pi_model_context_valid "$n"; done
for n in '' 0 32767 1048577 065536 64k 1e5 -65536 99999999999; do rc 1 "context [$n] refused" pi_model_context_valid "$n"; done

finish
