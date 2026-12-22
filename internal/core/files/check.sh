# `pic check` runs this inside a box. It spends no model credits.
bad=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; bad=1; }
proxy=http://127.0.0.1:3128

ok "no network card" # or boot.sh would not have come this far

if curl -s -m 4 --noproxy '*' -o /dev/null http://1.1.1.1; then fail "reached the internet around the proxy"
else ok "no route around the proxy"; fi

if getent hosts example.com >/dev/null; then fail "DNS answers inside the box"; else ok "no DNS"; fi

for ip in 127.0.0.1 192.168.1.1 100.100.100.100; do
  code=$(curl -s -m 25 --noproxy '' -x $proxy -o /dev/null -w '%{http_connect}' https://$ip)
  case $code in 403 | 502) ok "proxy refuses $ip" ;; *) fail "proxy answered '$code' for $ip" ;; esac
done

pi --version >/dev/null 2>&1 && ok "Pi $(pi --version 2>/dev/null)" || fail "Pi does not start"

# A provider without a key is not in models.json. The first of these paths
# that exists tells whether the key works.
for name in $(jq -r '.providers | keys[]' ~/.pi/agent/models.json); do
  for path in key models v1/models; do
    code=$(curl -s -m 25 -o /dev/null -w '%{http_code}' -H 'anthropic-version: 2023-06-01' $proxy/$name/$path)
    [ "$code" = 404 ] || break
  done
  case $code in
    2*) ok "$name answers" ;;
    401 | 403) fail "$name refused the key ($code)" ;;
    *) fail "$name answered $code" ;;
  esac
done

if git config --get-regexp '^url\..*github' >/dev/null; then
  if git ls-remote -q https://github.com/octocat/Hello-World HEAD >/dev/null 2>&1; then ok "git reaches GitHub"
  else fail "git cannot reach GitHub; is GITHUB_TOKEN still valid?"; fi
  if why=$(gh api rate_limit 2>&1 >/dev/null); then ok "gh reaches GitHub"
  else echo "note  gh cannot be used: $why"; fi
fi

env | grep -v held-by-pic | grep -oE '^[A-Z_]*(KEY|TOKEN|SECRET)=' | sed 's/^/note  the profile puts a secret in the box: /; s/=$//'
exit $bad
