# `moxie check` runs this inside a box. $1 says whether the profile lets boxes
# reach example.com: refused or allowed. It asks a model for one token only when
# its server does not list it.
bad=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; bad=1; }
proxy=http://127.0.0.1:3128

ok "no network card" # boot.sh checked

if curl -s -m 4 --noproxy '*' -o /dev/null http://1.1.1.1; then fail "reached the internet around the proxy"
else ok "no route around the proxy"; fi

if getent hosts example.com >/dev/null; then fail "DNS answers inside the box"; else ok "no DNS"; fi

ask() { curl -s -m 25 --noproxy '' -x $proxy -o /dev/null -w "$1" "$2"; } # FORMAT URL
for ip in 127.0.0.1 192.168.1.1 100.100.100.100; do
  code=$(ask '%{http_connect}' https://$ip)
  case $code in 403 | 502) ok "proxy refuses $ip" ;; *) fail "proxy answered '$code' for $ip" ;; esac
done

code=$(ask '%{http_connect}' https://example.com)
case $1$code in
  refused403) ok "proxy refuses example.com" ;;
  refused*) fail "proxy answered '$code' for example.com, which the profile does not allow" ;;
  *) echo "note  the profile lets this box reach any site, or example.com" ;;
esac
code=$(ask '%{http_code}' http://example.com)
[ "$code" = 403 ] && ok "proxy refuses plain http" || fail "proxy answered '$code' for http://example.com"

if version=$(pi --version 2>/dev/null); then ok "Pi $version"; else fail "Pi does not start"; fi

# A provider without a key is not in models.json. A server whose models the
# config names must have each of them. For one that Pi knows, the first of these
# paths that exists tells whether the key works.
providers=~/.pi/agent/models.json
for name in $(jq -r '.providers | keys[]' $providers); do
  models=$(jq -r --arg n "$name" '.providers[$n].models[]? | [.id, .contextWindow // 0] | @tsv' $providers)
  if [ -n "$models" ]; then paths=models; else paths="key models v1/models"; fi
  for path in $paths; do
    code=$(curl -s -m 180 -o /tmp/answer -w '%{http_code}' -H 'anthropic-version: 2023-06-01' $proxy/$name/$path)
    [ "$code" = 404 ] || break
  done
  case $code in
    2*) ;;
    401 | 403) fail "$name refused the key ($code)"; continue ;;
    502) fail "$name does not answer; is the server running, at that address?"; continue ;;
    *) fail "$name answered $code${models:+ for its models; does the address end in /v1?}"; continue ;;
  esac
  if [ -z "$models" ]; then ok "$name answers"; continue; fi
  while IFS=$'\t' read -r id want; do
    if jq -e --arg id "$id" 'any(.data[]; .id == $id)' /tmp/answer >/dev/null; then ok "$name has the model $id"
    elif jq -n --arg id "$id" '{model: $id, max_tokens: 1, messages: [{role: "user", content: "hi"}]}' |
      curl -sf -m 180 -o /dev/null --json @- $proxy/$name/chat/completions; then ok "$name answers to the model $id"
    else fail "$name has no model $id; it has: $(jq -r '[.data[].id] | join(", ")' /tmp/answer | cut -c1-300)"; fi
    # Some servers tell their context; Pi must not be told of a larger one.
    has=$(jq -r --arg id "$id" '(first(.data[] | select(.id == $id)) // .data[0]) | .context_length // .max_model_len // 0' /tmp/answer)
    if [ "$has" -gt 0 ] && [ "$want" -gt "$has" ]; then fail "$name takes $has tokens, but the config says $want"; fi
  done <<<"$models"
done

if git config --get-regexp '^url\..*github' >/dev/null; then
  if git ls-remote -q https://github.com/octocat/Hello-World HEAD >/dev/null 2>&1; then ok "git reaches GitHub"
  else fail "git cannot reach GitHub; is GITHUB_TOKEN still valid?"; fi
  if why=$(gh api rate_limit 2>&1 >/dev/null); then ok "gh reaches GitHub"
  else echo "note  gh cannot be used: $why"; fi
fi

env | grep -v held-by-moxie | grep -oE '^[A-Z_]*(KEY|TOKEN|SECRET)=' | sed 's/^/note  the profile puts a secret in the box: /; s/=$//'
exit $bad
