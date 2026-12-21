#!/usr/bin/env bash
# pic serve: run this Mac as a fleet node whose built-in harness is pi-ctr.
#
#   run.sh serve [--check] [fleetd flags]
#
# Checks Tailscale (logged in as a user, not a tagged device, HTTPS
# certificates on), the node's config (run.sh config: PI_IMAGE, PI_EGRESS and
# PI_MODEL_URL from this shell, else $PIC_HOME/machine.env, else the defaults;
# fleetd reads it once at start and every turn uses it), the container
# system, that image (with Pi and the egress lock, as run.sh requires for a
# turn), the env file (mode 600 or 400 when it exists; needed, with the
# provider's real key, only when model_url names a provider), that this shell
# holds no provider key, the fleetd binary and the port.
# If any check fails it prints all of them and refuses to start.
# A missing GITHUB_TOKEN is not an error either: repo sessions then clone
# local mirrors and keep their commits in repo.bundle.
# --check stops after the checks.
#
# Then it runs fleetd and a foreground `tailscale serve --https=443` in front
# of it. Ctrl-C, or either one exiting, stops both, and the serve config goes
# with the tailscale process.
# -name, -url and -owner default to this Mac's Tailscale name, URL and login.
#
#   FLEETD      fleetd binary (default: fleet/bin/fleetd from build.sh fleet)
#   FLEET_PORT  loopback port (default 7433)
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
root=$(CDPATH= cd -- "$here/.." && pwd -P)
. "$here/names.sh"
. "$here/images.sh"
. "$here/lib/paths.sh"
. "$here/lib/inspect.sh"
. "$here/lib/validate.sh"
. "$here/lib/egress.sh"
. "$here/lib/provider.sh"
. "$here/lib/config.sh"
pi_overrides_load "$(pi_pic_home)/overrides.env" || { echo "pic serve: $pi_overrides_error" >&2; exit 2; }
legacy=$(pi_legacy_message "${PI_BACKUP_DIR:-}")
[ -z "$legacy" ] || { echo "pic serve: $legacy" >&2; exit 2; }
cfg="${PI_CONFIG_DIR:-$(pi_default_config_dir)}"
env_file="${PI_ENV_FILE:-$cfg/env}"
env_show=$(pi_show "$env_file")
machine_show=$(pi_show "$(pi_pic_home)/machine.env")
cli="${CONTAINER_CLI:-container}"
fleetd="${FLEETD:-$root/fleet/bin/fleetd}"
port="${FLEET_PORT:-7433}"

check=0
if [ "${1:-}" = --check ]; then check=1; shift; fi
has_name=0 has_url=0 has_owner=0
for a in "$@"; do
  case $a in
    -listen|-listen=*|--listen|--listen=*) echo "pic serve: set FLEET_PORT instead of -listen" >&2; exit 2 ;;
    -name|-name=*|--name|--name=*) has_name=1 ;;
    -url|-url=*|--url|--url=*) has_url=1 ;;
    -owner|-owner=*|--owner|--owner=*) has_owner=1 ;;
  esac
done

bad=0
ok() { printf 'ok    %s\n' "$*" >&2; }
no() { printf 'FAIL  %s\n' "$*" >&2; bad=1; }

dns="" login="" host=""
if ! ts=$(tailscale status --json 2>/dev/null) || ! jq -e . >/dev/null 2>&1 <<<"$ts"; then
  no "tailscale status failed; is the Tailscale app installed and running?"
else
  state=$(jq -r '.BackendState // ""' <<<"$ts")
  if [ "$state" = Running ]; then ok "Tailscale is running"
  else no "Tailscale is not logged in (state ${state:-unknown}); log in from the menu bar app"; fi
  tags=$(jq -r '(.Self.Tags // []) | join(",")' <<<"$ts")
  login=$(jq -r '(.Self.UserID | tostring) as $u | .User[$u].LoginName // ""' <<<"$ts")
  if [ -n "$tags" ]; then
    no "this Mac is a tagged device ($tags); log it in as your own user, so fleet's owner is a person"
    login=""
  elif [ -z "$login" ]; then no "cannot tell which user Tailscale is logged in as"
  else ok "logged in as $login"; fi
  dns=$(jq -r '.Self.DNSName // "" | rtrimstr(".")' <<<"$ts")
  host=$(jq -r '.Self.HostName // ""' <<<"$ts" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-\n' '-')
  if [ -n "$dns" ] && jq -e --arg d "$dns" '(.CertDomains // []) | any(.[]; . == $d)' >/dev/null <<<"$ts"; then
    ok "HTTPS certificates are on for $dns"
  else
    no "HTTPS certificates are off for ${dns:-this Mac}; turn on HTTPS on the DNS page of the Tailscale admin console"
  fi
fi

image="" egress="" pack_name="" token=true model_url=openrouter tunnel="" key="" key_name="" placeholder=""
if conf=$("$here/run.sh" config --json 2>&1); then
  image=$(jq -r .tag <<<"$conf")
  pack_name=$(jq -r .image <<<"$conf")
  egress=$(jq -r .egress <<<"$conf")
  token=$(jq -r .egress_profile.github_token <<<"$conf")
  model_url=$(jq -r .model_url <<<"$conf")
  tunnel=$(jq -r '.egress_profile.tunnel | join(",")' <<<"$conf")
  key=$(jq -r '.provider.key // empty' <<<"$conf")
  key_name=$(jq -r '.provider.key_name // empty' <<<"$conf")
  placeholder=$(jq -r '.provider.placeholder // empty' <<<"$conf")
  ok "$(jq -r '"config: image \(.image), egress \(.egress), model_url \(.model_url)"' <<<"$conf")"
else
  no "config: ${conf#run.sh: }"
fi
if "$cli" system status >/dev/null 2>&1; then ok "container system is running"
else no "the container system is not running; run: container system start"; fi
if [ -z "$image" ]; then :
elif ! image_json=$("$cli" image inspect "$image" 2>/dev/null); then
  no "image $image is missing; run: $here/build.sh $pack_name (run.sh images lists the packs)"
else
  caps=$(printf '%s\n' "$image_json" | pi_image_capabilities_from_json)
  if [ -z "$caps" ]; then
    no "image $image has no capability metadata, so it predates the egress lock; run: $here/build.sh $pack_name"
  else
    image_ok=1
    for c in pi netlock; do
      case ",$caps," in
        *",$c,"*) ;;
        *) no "image $image lacks capability '$c' (has: $caps); run: $here/build.sh $pack_name"; image_ok=0 ;;
      esac
    done
    # Fleet turns never get PI_ALLOW_STALE_IMAGE, so a stale image fails here.
    case $(pi_image_freshness "$(printf '%s\n' "$image_json" | pi_image_source_hash_from_json)" \
          "$(pi_pack_source_hash "$pack_name" "$root" || true)") in
      fresh) ;;
      nohash) no "image $image records no source hash (built before build.sh recorded one, or not by build.sh), so every turn would refuse it; run: $here/build.sh stale"; image_ok=0 ;;
      *) no "image $image is built from other sources than this checkout, so every turn would refuse it; run: $here/build.sh stale"; image_ok=0 ;;
    esac
    [ "$image_ok" = 0 ] || ok "image $image is built from this checkout, with Pi and the egress lock"
  fi
fi

# The env file holds only secrets; without one, turns get no key and no token.
local_hint="or PI_MODEL_URL=http://gateway:8090 in $machine_show (line 1: # pic machine v1) for a model server on this Mac"
env_ok=1
if [ ! -e "$env_file" ] && [ ! -L "$env_file" ]; then
  if [ -n "$key" ]; then no "set $key in $env_show (mode 600), $local_hint"
  else ok "no env file at $env_show: model_url $model_url needs no cloud key"; fi
elif [ ! -r "$env_file" ]; then
  no "cannot read $env_show"; env_ok=0
else
  case $(pi_file_mode "$env_file") in
    600|400) ok "$env_show is mode $(pi_file_mode "$env_file")" ;;
    *) no "$env_show must be mode 600 (chmod 600 $env_show); run.sh refuses it otherwise" ;;
  esac
  if [ -z "$key" ]; then ok "model_url $model_url needs no cloud key"
  elif grep -q "^$key=." "$env_file" && ! grep -q "^$key=$placeholder[[:space:]]*\$" "$env_file"; then
    ok "$key is in $env_show, for the proxy"
  else no "set $key in $env_show, $local_hint"; fi
fi
if [ "$env_ok" = 1 ]; then
  gh_token=$(pi_env_value "$env_file" GITHUB_TOKEN)
  pack_caps=$(pi_pack_caps "$pack_name" || true)
  if [ "$token" = false ]; then ok "egress $egress: turns get no GitHub token"
  elif [ -n "$gh_token" ] && [ -n "$image" ] && ! pi_egress_tunnels "$pack_caps" gh; then
    ok "GITHUB_TOKEN is in $env_show; turns get none: the $pack_name pack has no gh"
  elif [ -n "$gh_token" ]; then ok "GITHUB_TOKEN is in $env_show"
  else ok "no GITHUB_TOKEN in $env_show: turns get none"; fi
  # Where repo sessions clone from (run.sh pi_clone_mode); needs the config.
  if [ -n "$image" ]; then
    mirrors=$(pi_show "$cfg/mirrors")
    case $(pi_clone_mode "$tunnel" "$token" "$gh_token" "$pack_caps") in
      push) ok "repo sessions clone from GitHub and push to fleet/<sid>" ;;
      nopush) ok "repo sessions push nothing ($(pi_show "$(pi_clone_nopush_why "$tunnel" "$token" "$gh_token" "$pack_caps" "$egress" "$pack_name" "$env_file")")): they clone $mirrors/O/R.git if it exists (git clone --mirror), else GitHub (public repos only), and keep commits in repo.bundle" ;;
      *) ok "repo sessions clone $mirrors/O/R.git (git clone --mirror) and keep commits in repo.bundle; nothing is pushed" ;;
    esac
  fi
fi
# Every provider key a turn could use stays out of fleetd: the built-ins' and
# this node's provider's.
provider_keys=$( { pi_provider_builtin_keys "$here/providers"; [ -z "$key_name" ] || printf '%s\n' "$key_name"; } | awk 'NF && !seen[$0]++')
held=""
for k in $provider_keys; do
  case ${!k:-} in
    ''|sk-or-v1-placeholder|"$pi_provider_default_placeholder"|"$placeholder") ;;
    *) held="$held $k" ;;
  esac
done
if [ -z "$held" ]; then ok "fleetd will hold no provider key"
else no "${held# } set in this shell; unset it. The proxy reads the key from $env_show, and fleetd must not have it"; fi

if [ -x "$fleetd" ]; then ok "fleetd is $fleetd"
else no "no fleetd at $fleetd; run: $here/build.sh fleet"; fi
if curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$port/"; then
  no "something already listens on 127.0.0.1:$port"
else ok "port $port is free"; fi

if [ "$bad" != 0 ]; then
  echo "pic serve: not starting; fix the FAIL lines above" >&2
  exit 1
fi
if [ "$check" = 1 ]; then
  echo "pic serve: ready" >&2
  exit 0
fi

defaults=()
[ "$has_name" = 1 ] || defaults+=(-name "${host:-mac}")
[ "$has_url" = 1 ] || defaults+=(-url "https://$dns")
[ "$has_owner" = 1 ] || defaults+=(-owner "$login")
echo "pic serve: https://$dns -> 127.0.0.1:$port" >&2
fpid="" spid=""
stop() {
  trap - INT TERM EXIT
  for p in $spid $fpid; do kill -TERM "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
}
trap 'stop; exit 130' INT
trap 'stop; exit 143' TERM
trap stop EXIT
unset_keys=()
for k in $provider_keys; do unset_keys+=(-u "$k"); done
env ${unset_keys[@]+"${unset_keys[@]}"} FLEET_PI_CTR_BIN="$here/pi-ctr" \
  "$fleetd" -listen "127.0.0.1:$port" ${defaults[@]+"${defaults[@]}"} "$@" &
fpid=$!
tailscale serve --https=443 "http://127.0.0.1:$port" &
spid=$!
while kill -0 "$fpid" 2>/dev/null && kill -0 "$spid" 2>/dev/null; do sleep 1; done
echo "pic serve: $(kill -0 "$fpid" 2>/dev/null && echo 'tailscale serve' || echo fleetd) exited; stopping" >&2
exit 1
