#!/usr/bin/env bash
# Run Pi inside Apple's container, on a host-only network. run.sh --help
# lists the commands; docs/configuration.md is the reference.
set -euo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/names.sh"
. "$here/images.sh"
. "$here/lib/paths.sh"
. "$here/lib/inspect.sh"
. "$here/lib/validate.sh"
. "$here/lib/config.sh"
. "$here/lib/egress.sh"
. "$here/lib/provider.sh"
. "$here/lib/lock.sh"
. "$here/lib/netlock.sh"
pi_overrides_load "$(pi_pic_home)/overrides.env" || { pi_show "run.sh: $pi_overrides_error" >&2; exit 2; }
pi_machine_load "$(pi_pic_home)/machine.env" || { pi_show "run.sh: $pi_machine_error" >&2; exit 2; }
cfg="${PI_CONFIG_DIR:-$(pi_default_config_dir)}"
env_file="${PI_ENV_FILE:-$cfg/env}"
settings_file="${PI_SETTINGS_FILE:-$cfg/settings.json}"
nvim_config="${PI_NVIM_CONFIG:-$cfg/nvim}"
nvim_data="${PI_NVIM_DATA:-$cfg/nvim-data}"
nvim_state="${PI_NVIM_STATE:-$cfg/nvim-state}"
nvim_cache="${PI_NVIM_CACHE:-$cfg/nvim-cache}"
ca_file="$cfg/certs/ca.pem"
proxy_env="$cfg/private/proxy.env"
egress_env="$cfg/private/egress.env"
port="${PI_PROXY_PORT:-8888}"
cli="${CONTAINER_CLI:-container}"
proxy_name="${PI_PROXY_NAME:-$(pi_proxy_name "$cfg")}"
network_name="${PI_NETWORK_NAME:-$(pi_network_name "$cfg")}"
locked_subnet="${PI_LOCKED_SUBNET:-$(pi_locked_subnet "$cfg")}"
proxy_image="${PI_PROXY_IMAGE:-$(pi_proxy_image "$cfg")}"
lock_dir="$(pi_lock_dir)"
# pi-proxy's model route and egress profile; set_model_upstream fills it.
upstream_env=()

usage() {
  cat <<'EOF'
Run Pi inside Apple's container, on a host-only network.
  run.sh [RUN OPTIONS]                    Pi on the current folder (trusted repos only)
  run.sh [RUN OPTIONS] --clone O/R        Pi on a clone kept in a volume
  run.sh [RUN OPTIONS] [COMMAND [ARG...]] Pi, or COMMAND, in the locked container
  run.sh [RUN OPTIONS] --manual [CMD]     shell without Pi or proxy (any pack)
  run.sh [RUN OPTIONS] --allow-egress [COMMAND [ARG...]]
                                             Pi or COMMAND with full network egress
  run.sh --fleet-state DIR [--fleet-name NAME] [--clone O/R] COMMAND [ARG...]
                                             one headless fleet turn: DIR, a session
                                             dir below ~/.pic/fleet/sessions, is mounted
                                             read-write at the same path; the clone
                                             and Pi's agent dir live on the
                                             container's own disk. NAME (fleet-...)
                                             names the container; a leftover
                                             container of that name is removed first
  run.sh [RUN OPTIONS] check [O/R]        config, keys, GitHub, the network lock, enforcer
  run.sh [--image P --egress E --model-url U] config [--json]
                                             effective image, egress and model_url,
                                             and where each came from
  run.sh images                           packs, their tags, which are built, capabilities
  run.sh serve [--check] [FLEETD FLAGS]   run fleetd (harness pi-ctr) behind tailscale serve
  run.sh migrate                          move v7 files into ~/.pic, once (migrate.sh --help)
  run.sh proxy                            follow the proxy container's logs
  run.sh proxy-stop                       stop the proxy container
  run.sh --help                           show this text

Run options:
  --instance NAME     separate sessions and agent state (default: $PI_INSTANCE or default)
  --image PACK        min, full or zig; tools or editor with --manual
  --egress PROFILE    standard (GitHub and the model route) or offline (model route only)
  --model-url URL     a provider: openrouter (OPENROUTER_API_KEY), anthropic
                      (ANTHROPIC_API_KEY), openai (OPENAI_API_KEY), google
                      (GEMINI_API_KEY), or NAME for $PI_CONFIG_DIR/providers/NAME.json;
                      or http://HOST:PORT (no key); HOST may be gateway (this Mac)
  --clone O/R         default: $PI_CLONE. When Pi cannot push (no GitHub token,
                      or a pack without gh), from $PI_CONFIG_DIR/mirrors/O/R.git
                      if it exists, else GitHub (public repos only); see config
  --scratch           no agent volume: Pi's sessions and installs end with the run;
                      the current folder is still mounted

An image built from other sources than this checkout (Dockerfile, enforcer,
zigpeek), or that records no source hash, is refused; rebuild with build.sh
stale, or run it once as it is with PI_ALLOW_STALE_IMAGE=1.

PI_EXTRA_TUNNEL=HOST[,HOST...] (or https://HOST), in the shell or the env file,
adds hosts to the profile's tunnel for runs behind pi-proxy.

PI_MODEL_CONTEXT=TOKENS (default LOCAL_MODEL_CONTEXT, else 65536): with an
http model_url, the context window Pi is told, so it compacts before the model
server refuses a prompt. spikes/local-model takes LOCAL_MODEL_CONTEXT too, so
set that alone for it.

Image, egress and model_url: a flag, then PI_IMAGE, PI_EGRESS, PI_MODEL_URL
in the shell, then $PIC_HOME/machine.env (default ~/.pic), then full,
standard, openrouter. machine.env, for this Mac, must be yours and not
writable by group or others (docs/configuration.md):
  # pic machine v1
  PI_IMAGE=min
  PI_EGRESS=offline
  PI_MODEL_URL=http://gateway:8090
A provider's key goes in the env file, never in machine.env; pi-proxy adds it
and Pi holds a placeholder.
EOF
}

instance=${PI_INSTANCE:-$pi_default_instance}
manual=0
egress=0
clone="${PI_CLONE:-}"
fleet_state=""
fleet_name=""
scratch=0
flag_image="" flag_egress="" flag_model_url=""
flag_value() { # option, remaining argument count
  [ "$2" -ge 2 ] || { pi_show "run.sh: $1 needs a value" >&2; exit 2; }
}
while [ $# -gt 0 ]; do
  case $1 in
    --image) flag_value "$1" $#; flag_image=$2; shift 2 ;;
    --image=*) flag_image=${1#*=}; shift ;;
    --egress) flag_value "$1" $#; flag_egress=$2; shift 2 ;;
    --egress=*) flag_egress=${1#*=}; shift ;;
    --model-url) flag_value "$1" $#; flag_model_url=$2; shift 2 ;;
    --model-url=*) flag_model_url=${1#*=}; shift ;;
    --fleet-state)
      [ $# -ge 2 ] || { pi_show "run.sh: --fleet-state needs a directory" >&2; exit 2; }
      fleet_state=$2
      shift 2
      ;;
    --fleet-state=*)
      fleet_state=${1#*=}
      shift
      ;;
    --fleet-name)
      [ $# -ge 2 ] || { pi_show "run.sh: --fleet-name needs a name" >&2; exit 2; }
      fleet_name=$2
      shift 2
      ;;
    --instance)
      [ $# -ge 2 ] || { pi_show "run.sh: --instance needs a name" >&2; exit 2; }
      instance=$2
      shift 2
      ;;
    --instance=*)
      instance=${1#*=}
      shift
      ;;
    --manual)
      manual=1
      shift
      ;;
    --scratch)
      scratch=1
      shift
      ;;
    --allow-egress)
      egress=1
      shift
      ;;
    --clone)
      [ $# -ge 2 ] || { pi_show "run.sh: --clone needs OWNER/REPO" >&2; exit 2; }
      clone=$2
      shift 2
      ;;
    --clone=*)
      clone=${1#*=}
      shift
      ;;
    *) break ;;
  esac
done
case "${1:-}" in
  --help|-h|help) usage; exit 0 ;;
  -*) pi_show "run.sh: unknown option '$1' (try --help)" >&2; exit 2 ;;
  serve)
    if [ "$manual$egress$scratch" != 000 ] || [ -n "$clone$fleet_state$flag_image$flag_egress$flag_model_url" ] || [ "$instance" != "${PI_INSTANCE:-$pi_default_instance}" ]; then
      pi_show "run.sh: serve takes no run options; set PI_IMAGE, PI_EGRESS and PI_MODEL_URL in this shell" >&2
      exit 2
    fi
    shift
    exec "$here/serve.sh" "$@"
    ;;
  migrate) shift; exec "$here/migrate.sh" "$@" ;;
esac

if [ -n "$flag_image" ] && ! pi_pack_tag "$flag_image" >/dev/null; then
  pi_show "run.sh: --image must be one of: $pi_pack_names" >&2
  exit 2
fi
if [ -n "$flag_egress" ] && ! pi_egress_valid "$flag_egress"; then
  pi_show "run.sh: --egress must be a profile name: standard, offline, or NAME for $cfg/egress/NAME.json" >&2
  exit 2
fi
model_url_forms="a provider ($pi_provider_builtin_names, or NAME for $cfg/providers/NAME.json) or http://HOST:PORT"
if [ -n "$flag_model_url" ] && ! pi_model_url_split "$flag_model_url" >/dev/null; then
  pi_show "run.sh: --model-url must be $model_url_forms" >&2
  exit 2
fi
command -v jq >/dev/null 2>&1 || { pi_show "run.sh: jq not found; macOS 26 ships /usr/bin/jq, so check PATH (Linux: apt-get install jq)" >&2; exit 1; }
legacy=$(pi_legacy_message "${PI_BACKUP_DIR:-}")
if [ -n "$legacy" ]; then
  pi_show "run.sh: $legacy" >&2
  exit 2
fi
# Where a value came from, for messages: "" from the shell, else machine.env.
from_machine() { # name
  [ "$(pi_machine_source "$1")" = env ] || printf ' (in %s)' "$(pi_show "$(pi_pic_home)/machine.env")"
}
if [ -n "${PI_IMAGE:-}" ] && ! pi_pi_pack_valid "$PI_IMAGE"; then
  pi_show "run.sh: PI_IMAGE$(from_machine PI_IMAGE) must be min, full or zig" >&2; exit 2
fi
if [ -n "${PI_EGRESS:-}" ] && ! pi_egress_valid "$PI_EGRESS"; then
  pi_show "run.sh: PI_EGRESS$(from_machine PI_EGRESS) must be a profile name: standard, offline, or NAME for $cfg/egress/NAME.json" >&2; exit 2
fi
if [ -n "${PI_MODEL_URL:-}" ] && ! pi_model_url_split "$PI_MODEL_URL" >/dev/null; then
  pi_show "run.sh: PI_MODEL_URL$(from_machine PI_MODEL_URL) must be $model_url_forms" >&2; exit 2
fi
for ctx_var in PI_MODEL_CONTEXT LOCAL_MODEL_CONTEXT; do
  if [ -n "${!ctx_var:-}" ] && ! pi_model_context_valid "${!ctx_var}"; then
    pi_show "run.sh: $ctx_var$(from_machine "$ctx_var") must be a whole number of tokens from 32768 to 1048576" >&2; exit 2
  fi
done
read -r pack pack_source <<<"$(pi_config_pick "$flag_image" "${PI_IMAGE:-}" "$pi_config_default_image" "$(pi_machine_source PI_IMAGE)")"
read -r egress_mode egress_source <<<"$(pi_config_pick "$flag_egress" "${PI_EGRESS:-}" "$pi_config_default_egress" "$(pi_machine_source PI_EGRESS)")"
read -r model_url model_url_source <<<"$(pi_config_pick "$flag_model_url" "${PI_MODEL_URL:-}" "$pi_config_default_model_url" "$(pi_machine_source PI_MODEL_URL)")"
# The provider whose calls pi-proxy routes: model_url names it, and an http
# model server takes Pi's openrouter calls. Its key (model_key) is needed
# only for a provider; Pi holds the placeholder in its name either way.
provider=$model_url
pi_model_url_is_http "$model_url" && provider=openrouter
if ! provider_file=$(pi_provider_file "$provider" "$here/providers" "$cfg/providers"); then
  pi_show "run.sh: model_url \"$model_url\" is neither a built-in provider ($pi_provider_builtin_names), $cfg/providers/$model_url.json, nor http://HOST:PORT" >&2
  exit 2
fi
if ! provider_raw=$(pi_provider_read "$provider_file"); then
  pi_show "run.sh: $provider_file $provider_raw" >&2
  exit 2
fi
IFS=$'\037' read -r provider_hosts provider_key provider_header provider_prefix model_placeholder provider_check provider_check_headers <<<"$provider_raw"
model_key=$provider_key
! pi_model_url_is_http "$model_url" || model_key=""
model_context="" model_context_source=""
read -r model_context model_context_source <<<"$(pi_model_context "$model_url" "${PI_MODEL_CONTEXT:-}" "${LOCAL_MODEL_CONTEXT:-}")" || true
case $model_context_source in
  PI_MODEL_CONTEXT|LOCAL_MODEL_CONTEXT) model_context_source="$model_context_source, $(pi_machine_source "$model_context_source")" ;;
esac
image=$(pi_pack_tag "$pack")
if ! egress_file=$(pi_egress_file "$egress_mode" "$here/egress" "$cfg/egress"); then
  pi_show "run.sh: egress \"$egress_mode\" is neither built in ($pi_egress_builtin_names) nor $cfg/egress/$egress_mode.json" >&2
  exit 2
fi
if ! egress_raw=$(pi_egress_read "$egress_file"); then
  pi_show "run.sh: $egress_file $egress_raw" >&2
  exit 2
fi
IFS=$'\037' read -r egress_tunnel egress_model_rule egress_token <<<"$egress_raw"
# PI_EXTRA_TUNNEL from the shell, else from the host env file.
extra_tunnel=${PI_EXTRA_TUNNEL:-} extra_source=env
if [ -z "$extra_tunnel" ] && [ -f "$env_file" ] && [ -r "$env_file" ]; then
  extra_tunnel=$(grep '^PI_EXTRA_TUNNEL=' "$env_file" | tail -n 1 | tr -d '\r' || true)
  extra_tunnel=${extra_tunnel#PI_EXTRA_TUNNEL=} extra_source="env file"
fi
[ -n "$extra_tunnel" ] || extra_source=""
if [ -n "$extra_tunnel" ]; then
  if ! merged=$(pi_egress_extra "$egress_tunnel" "$extra_tunnel"); then
    pi_show "run.sh: PI_EXTRA_TUNNEL ($extra_source) $merged" >&2
    exit 2
  fi
  egress_tunnel=$merged
fi
if ! why=$(pi_config_combo_check "$egress_mode" "$egress_model_rule" "$model_url"); then
  pi_show "run.sh: $why" >&2
  exit 2
fi
# pi-proxy cannot both tunnel a host and intercept it to add the key.
overlap=$(pi_provider_overlap "$provider_hosts" "$egress_tunnel")
if [ -n "$overlap" ]; then
  pi_show "run.sh: egress $egress_mode${extra_source:+ with PI_EXTRA_TUNNEL} tunnels $overlap, which provider $provider intercepts to add its key; remove it from the tunnel" >&2
  exit 2
fi
gh_token_set=""
[ -z "$(pi_env_value "$env_file" GITHUB_TOKEN)" ] || gh_token_set=1
pack_caps=$(pi_pack_caps "$pack" || true)
# The token reaches the VM only where the profile allows it and the pack has
# gh, the only thing that gives git the token; without gh nothing needs it.
pi_gets_token=0
if [ "$egress_token" = true ] && pi_egress_tunnels "$pack_caps" gh; then pi_gets_token=1; fi
clone_mode=$(pi_clone_mode "$egress_tunnel" "$egress_token" "$gh_token_set" "$pack_caps")
clone_why=$(pi_clone_nopush_why "$egress_tunnel" "$egress_token" "$gh_token_set" "$pack_caps" "$egress_mode" "$pack" "$env_file")

config_summary() {
  printf 'image      %-26s %s\n' "$pack ($image)" "$pack_source"
  printf 'egress     %-26s %s\n' "$egress_mode" "$egress_source"
  printf 'model_url  %-26s %s\n' "$model_url" "$model_url_source"
  printf '  profile  %s\n' "$(pi_show "$egress_file")"
  printf '  tunnel   %s\n' "${egress_tunnel:-none}"
  if [ -n "$extra_tunnel" ]; then printf '  extra    %s (PI_EXTRA_TUNNEL, %s)\n' "$extra_tunnel" "$extra_source"; fi
  printf '  provider %s, %s\n' "$provider" "$(pi_show "$provider_file")"
  if [ "$egress_model_rule" = private ]; then printf '  models   model_url only, on gateway or a private IPv4 address\n'
  elif [ -n "$model_key" ]; then printf '  models   %s with %s from the env file; Pi holds a placeholder\n' "$(printf '%s' "$provider_hosts" | sed 's/,/, /g')" "$model_key"
  else printf '  models   model_url only (Pi'"'"'s openrouter calls); no cloud key\n'; fi
  if [ -n "$model_context" ]; then
    printf '  context  %s tokens, Pi compacts below it (%s); the model server must take as many\n' "$model_context" "$model_context_source"
  fi
  if [ "$egress_token" != true ]; then printf '  token    none\n'
  elif ! pi_egress_tunnels "$pack_caps" gh; then printf '  token    none: the %s pack has no gh\n' "$pack"
  elif [ -n "$gh_token_set" ]; then printf '  token    GITHUB_TOKEN from the env file\n'
  else printf '  token    none: no GITHUB_TOKEN in the env file\n'; fi
  case $clone_mode in
    push) printf '  clone    --clone O/R from GitHub; Pi can push\n' ;;
    nopush) printf '  clone    --clone O/R from %s if it exists, else GitHub (public repos only); nothing is pushed: %s\n' "$(pi_show "$cfg/mirrors/O/R.git")" "$(pi_show "$clone_why")" ;;
    *) printf '  clone    --clone O/R from %s; nothing is pushed\n' "$(pi_show "$cfg/mirrors/O/R.git")" ;;
  esac
}

case "${1:-}" in
  config|images)
    if [ "$manual$egress$scratch" != 000 ] || [ -n "$fleet_state" ]; then
      pi_show "run.sh: $1 takes only --image, --egress and --model-url" >&2
      exit 2
    fi
    ;;
esac
case "${1:-}" in
  config)
    case "${2:-}" in
      '') [ $# -eq 1 ] || { pi_show "run.sh: config takes only --json" >&2; exit 2; }
          config_summary ;;
      --json) [ $# -eq 2 ] || { pi_show "run.sh: config takes only --json" >&2; exit 2; }
          pi_config_json "$pack" "$pack_source" "$egress_mode" "$egress_source" \
            "$model_url" "$model_url_source" "$image" "$egress_file" "$egress_tunnel" "$egress_model_rule" "$egress_token" \
            "$extra_tunnel" "$extra_source" "$model_context" "$model_context_source" \
            "$provider" "$provider_file" "$provider_hosts" "$model_key" "$provider_key" "$model_placeholder" ;;
      *) pi_show "run.sh: config takes only --json" >&2; exit 2 ;;
    esac
    exit 0
    ;;
  images)
    [ $# -eq 1 ] || { pi_show "run.sh: images takes no arguments" >&2; exit 2; }
    runtime=1 stale=0 nohash=0
    command -v "$cli" >/dev/null 2>&1 && "$cli" system status >/dev/null 2>&1 || runtime=0
    printf '  %-7s %-16s %-6s %s\n' PACK TAG BUILT CAPABILITIES
    for p in $pi_pack_names; do
      tag=$(pi_pack_tag "$p")
      caps=$(pi_pack_caps "$p")
      built=no
      if [ "$runtime" = 0 ]; then
        built='?'
      elif json=$("$cli" image inspect "$tag" 2>/dev/null); then
        case $(pi_image_freshness "$(printf '%s\n' "$json" | pi_image_source_hash_from_json)" \
                 "$(pi_pack_source_hash "$p" "$here/.." || true)") in
          fresh) built=yes ;;
          nohash) built=nohash; nohash=1 ;;
          *) built=stale; stale=1 ;;
        esac
        c=$(printf '%s\n' "$json" | pi_image_capabilities_from_json)
        [ -z "$c" ] || caps=$c
      fi
      mark=' '
      [ "$p" != "$pack" ] || mark='*'
      printf '%s %-7s %-16s %-6s %s\n' "$mark" "$p" "$tag" "$built" "$caps"
    done
    printf '* the effective image (%s); build one with: %s/build.sh PACK\n' "$pack_source" "$here"
    [ "$stale" = 0 ] || printf 'stale: built from other sources than this checkout; run.sh refuses it. Rebuild: %s/build.sh stale\n' "$here"
    [ "$nohash" = 0 ] || printf 'nohash: records no source hash (built before build.sh recorded one, or not by build.sh); run.sh refuses it. Rebuild: %s/build.sh stale\n' "$here"
    [ "$runtime" = 1 ] || pi_show "run.sh: '$cli' is not answering, so BUILT is unknown; run 'container system start'" >&2
    exit 0
    ;;
esac
if [ "$egress" = 1 ]; then
  if [ "$manual" = 1 ]; then
    pi_show "run.sh: --allow-egress runs Pi; use --manual alone for an editor shell" >&2
    exit 2
  fi
  case "${1:-}" in
    check|proxy|proxy-stop)
      pi_show "run.sh: --allow-egress has no proxy or locked network to $1" >&2
      exit 2
      ;;
  esac
fi
if [ -n "$fleet_name" ]; then
  [ -n "$fleet_state" ] || { pi_show "run.sh: --fleet-name needs --fleet-state" >&2; exit 2; }
  [[ $fleet_name =~ ^fleet-[a-z0-9-]{1,64}$ ]] || { pi_show "run.sh: invalid --fleet-name '$fleet_name'; use fleet- then lowercase letters, digits, and hyphens" >&2; exit 2; }
fi
if [ "$scratch" = 1 ]; then
  if [ "$manual" = 1 ] || [ "$egress" = 1 ] || [ -n "$fleet_state" ]; then
    pi_show "run.sh: --scratch runs in normal mode only (no --manual, --allow-egress or --fleet-state)" >&2
    exit 2
  fi
  case "${1:-}" in
    check|proxy|proxy-stop)
      pi_show "run.sh: --scratch is for running Pi or a command, not $1" >&2
      exit 2
      ;;
  esac
fi
if [ -n "$fleet_state" ]; then
  if [ "$manual" = 1 ] || [ "$egress" = 1 ]; then
    pi_show "run.sh: --fleet-state runs in normal mode only (no --manual or --allow-egress)" >&2
    exit 2
  fi
  case "${1:-}" in
    ''|check|proxy|proxy-stop)
      pi_show "run.sh: --fleet-state needs the command to run" >&2
      exit 2
      ;;
  esac
fi
if ! pi_instance_valid "$instance"; then
  pi_show "run.sh: invalid instance '$instance'; use lowercase letters, digits, and hyphens (max 24; not 'home')" >&2
  exit 2
fi
agent_volume="${PI_AGENT_VOLUME:-$(pi_agent_volume "$instance" "$cfg")}"
if [ -n "$clone" ]; then
  clone=$(pi_repo_normalize "$clone")
  if ! pi_repo_valid "$clone"; then
    pi_show "run.sh: bad repo '$clone'" >&2
    exit 2
  fi
fi

if ! pi_port_valid "$port"; then
  case $port in
    ''|*[!0-9]*) pi_show "run.sh: PI_PROXY_PORT must be a number" >&2 ;;
    *) pi_show "run.sh: PI_PROXY_PORT must be between 1 and 65535" >&2 ;;
  esac
  exit 2
fi

# A profile other than standard is enforced by pi-proxy, which --manual and
# --allow-egress do not use.
if [ "$egress_mode" != standard ] && { [ "$manual" = 1 ] || [ "$egress" = 1 ]; }; then
  pi_show "run.sh: egress $egress_mode needs pi-proxy; --manual and --allow-egress have none (pass --egress standard)" >&2
  exit 2
fi
# Behind pi-proxy, when Pi cannot push (pi_clone_mode), --clone takes the
# local mirror, mounted read-only, if there is one, else GitHub (public repos
# only), and the run pushes nothing: PI_CLONE_PUSH=0 makes pi-ctr keep fleet
# turns' commits in repo.bundle. Without a GitHub route the mirror is
# required. The mirror is made on the Mac, with its own git credentials.
# check and the proxy commands clone nothing.
clone_source="" clone_push=1
mirror_cmd() { pi_show "git clone --mirror https://github.com/$1.git \"$cfg/mirrors/$1.git\""; }
case ${1:-} in
  check|proxy|proxy-stop) ;;
  *)
    if [ -n "$clone" ] && [ "$manual" = 0 ] && [ "$egress" = 0 ] && [ "$clone_mode" != push ]; then
      clone_push=0
      if pi_mirror_ready "$cfg/mirrors/$clone.git"; then
        clone_source="$cfg/mirrors/$clone.git"
      elif [ "$clone_mode" = mirror ]; then
        pi_show "run.sh: $clone_why, so --clone needs a local mirror; nothing is pushed. Make it with: $(mirror_cmd "$clone")" >&2
        exit 2
      else
        pi_show "run.sh: $clone_why, so nothing is pushed; cloning github.com/$clone, which works for public repos only. For a private repo make a local mirror: $(mirror_cmd "$clone")" >&2
      fi
    fi
    ;;
esac
if [ "$egress" = 1 ] && pi_model_url_is_http "$model_url"; then
  pi_show "run.sh: --allow-egress calls a provider directly; model_url $model_url needs pi-proxy (pass --model-url with a provider, such as openrouter)" >&2
  exit 2
fi

# Path and permission helpers live in lib/paths.sh so the mount guard can be
# tested without a container runtime.

require_cli() {
  command -v "$cli" >/dev/null 2>&1 && return 0
  pi_show "run.sh: '$cli' not found; install Apple container and run 'container system start' (see README)" >&2
  exit 1
}

require_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  pi_show "run.sh: jq not found; macOS 26 ships /usr/bin/jq, so check PATH (Linux: apt-get install jq)" >&2
  exit 1
}

require_agent_image() {
  "$cli" image inspect "$image" >/dev/null 2>&1 && return 0
  # Image inspect fails both when the image is missing and when the container
  # system is not running. Mention both instead of claiming the image is absent.
  pi_show "run.sh: cannot inspect image $image" >&2
  pi_show "run.sh: if 'container system start' has not run yet, start it first" >&2
  pi_show "run.sh: otherwise build it: $(pi_pack_build_hint "$pack" "$here")" >&2
  exit 1
}

# An image built from other sources than this checkout is refused: after a
# pull moves a pin, the Dockerfile or the enforcer, it would run what the
# checkout no longer describes. No run builds an image (a fleet turn must not
# start a build); the refusal names the command. An image that records no
# hash is refused too, with its own reason: it is not known to be current.
# PI_ALLOW_STALE_IMAGE=1 runs either as it is.
require_fresh_image() {
  local json have want
  [ "${PI_ALLOW_STALE_IMAGE:-}" != 1 ] || return 0
  json=$("$cli" image inspect "$image" 2>/dev/null) || return 0  # require_agent_image refused already
  have=$(printf '%s\n' "$json" | pi_image_source_hash_from_json)
  want=$(pi_pack_source_hash "$pack" "$here/..") || { pi_show "run.sh: cannot hash the sources of the $pack pack below $here/.." >&2; exit 2; }
  case $(pi_image_freshness "$have" "$want") in
    fresh) return 0 ;;
    nohash) pi_show "run.sh: image $image records no source hash (built before build.sh recorded one, or not by build.sh); rebuild: $here/build.sh stale" >&2 ;;
    *) pi_show "run.sh: image $image is stale: built from other sources than this checkout ($(pi_pack_sources "$pack" | tr '\n' ' ' | sed 's/ $//')); rebuild: $here/build.sh stale" >&2 ;;
  esac
  pi_show "run.sh: or run it as it is, once: PI_ALLOW_STALE_IMAGE=1" >&2
  exit 2
}

volume_exists() { "$cli" volume list -q 2>/dev/null | grep -qx "$1"; }

# Create volumes explicitly so they carry the labels clear.sh uses for scoping.
# `container run -v name:/path` would create them without labels.
ensure_volume() { # name, kind, [repo]
  local name=$1 kind=$2 repo=${3:-} profile
  volume_exists "$name" && return 0
  profile=$(pi_profile_label "$cfg")
  local labels=(--label pi.managed=true --label "pi.profile=$profile"
    --label "pi.config=$cfg" --label "pi.settings=$settings_file"
    --label "pi.instance=$instance" --label "pi.kind=$kind")
  [ -z "$repo" ] || labels+=(--label "pi.repo=$repo")
  if ! "$cli" volume create "${labels[@]}" "$name" >/dev/null 2>&1; then
    volume_exists "$name" && return 0
    pi_show "run.sh: cannot create volume $name" >&2
    exit 1
  fi
}

clone_boot_script() {
  cat <<'EOF'
d="/work/${PI_CLONE#*/}"
if [ -e "$d" ] && [ ! -d "$d/.git" ]; then
  pi_show "run.sh: $d exists but is not a git clone; delete the clone volume and retry" >&2
  exit 1
fi
src="https://github.com/$PI_CLONE.git"
if [ -n "${PI_CLONE_SOURCE:-}" ]; then
  git config --global --add safe.directory "$PI_CLONE_SOURCE"
  src=$PI_CLONE_SOURCE
fi
# A kept clone volume follows this run's source (GitHub or the mirror).
if [ -d "$d/.git" ]; then
  git -C "$d" remote set-url origin "$src" 2>/dev/null || git -C "$d" remote add origin "$src" || exit 1
elif [ -n "${PI_CLONE_SOURCE:-}" ]; then
  git clone -q "$src" "$d" || exit 1
else
  GIT_TERMINAL_PROMPT=0 git clone "$src" "$d" || exit 1
fi
cd "$d" && exec "$@"
EOF
}

# check's enforcer probe. Only packs that list enforcer carry it (min does
# not).
enforcer_check_script() {
  cat <<'EOF'
echo "== enforcer"
case ",${PI_CONTAINER_CAPABILITIES:-}," in
  *,enforcer,*)
    if ! command -v enforcer >/dev/null 2>&1; then
      echo "FAIL: enforcer is missing from the image"; s=1
    elif printf '{"prompt":"hello"}' | enforcer hook >/dev/null 2>&1; then
      code=0
      printf '{"prompt":"ghp_abc"}' | enforcer hook >/dev/null 2>&1 || code=$?
      if [ "$code" = 2 ]; then
        echo "enforcer is installed and blocks ghp_"
      else
        echo "FAIL: enforcer did not block a GitHub token (exit $code)"; s=1
      fi
    else
      echo "FAIL: enforcer did not allow a clean prompt"; s=1
    fi ;;
  *) echo "not in this pack (build.sh full has it)" ;;
esac
EOF
}

acquire_host_lock() { pi_acquire_lock "$lock_dir" run.sh; }
release_host_lock() { pi_release_lock "$lock_dir"; }

require_env_file() {
  [ -f "$env_file" ] || { pi_show "run.sh: missing $env_file (see README)" >&2; exit 1; }
  [ -r "$env_file" ] || { pi_show "run.sh: cannot read $env_file" >&2; exit 1; }
  case $(pi_file_mode "$env_file") in
    600|400) ;;
    *) pi_show "run.sh: $env_file must be mode 600 (chmod 600)" >&2; exit 1 ;;
  esac
}

# The key model_url needs, if any (pi_model_key_name), from the env file. The
# file holds only secrets, so a run that needs no key works without one; a
# file that exists must still be private.
require_env() {
  local hint=""
  # --allow-egress has no model server route.
  [ "$egress" = 1 ] || hint=", or send model calls to a model server on this Mac with --model-url http://gateway:8090 (or PI_MODEL_URL)"
  if [ ! -e "$env_file" ] && [ ! -L "$env_file" ]; then
    [ -n "$model_key" ] || return 0
    pi_show "run.sh: set $model_key in $env_file (mode 600)$hint" >&2
    exit 1
  fi
  require_env_file
  [ -n "$model_key" ] || return 0
  if ! grep -q "^$model_key=." "$env_file"; then
    pi_show "run.sh: set $model_key in $env_file$hint" >&2
    exit 1
  fi
  if grep -q "^$model_key=$model_placeholder[[:space:]]*\$" "$env_file"; then
    pi_show "run.sh: $model_key is still the placeholder" >&2
    exit 1
  fi
}

# Write the model key's last env-file line to $1, or remove $1 and exit.
write_model_key() { # file
  grep "^$model_key=" "$env_file" | tail -n 1 | tr -d '\r' > "$1" || true
  if ! grep -q "^$model_key=." "$1"; then
    rm -f "$1"
    pi_show "run.sh: $model_key is empty" >&2
    exit 1
  fi
  if grep -q "^$model_key=$model_placeholder[[:space:]]*\$" "$1"; then
    rm -f "$1"
    pi_show "run.sh: $model_key is still the placeholder" >&2
    exit 1
  fi
}

# Refuse a directory that contains the current config, the default config,
# the env file, or either config's parent.
refuse_config_overlap() { # $1 project dir, physical
  local cfg_phys env_phys default_phys settings_phys
  cfg_phys=$(pi_physical_path "$cfg")
  env_phys=$(pi_physical_path "$env_file")
  default_phys=$(pi_physical_path "$(pi_default_config_dir)")
  settings_phys=$(pi_physical_path "$settings_file")
  if pi_path_within "$1" "$cfg_phys" || pi_path_within "$cfg_phys" "$1" || \
     pi_path_within "$1" "$default_phys" || pi_path_within "$default_phys" "$1" || \
     pi_path_within "$1" "$env_phys" || pi_path_within "$1" "$settings_phys" || \
     pi_path_within "$settings_phys" "$1"; then
    pi_show "run.sh: $1 must not overlap $cfg, $(pi_default_config_dir), $env_file, or $settings_file" >&2
    exit 1
  fi
}

ensure_network() {
  local names inspect
  names=$("$cli" network list -q) || { pi_show "run.sh: container network list failed" >&2; exit 1; }
  if printf '%s\n' "$names" | grep -qx "$network_name"; then
    if ! inspect=$("$cli" network inspect "$network_name" 2>/dev/null); then
      pi_show "run.sh: cannot inspect $network_name; refusing to assume it is host-only" >&2
      exit 1
    fi
    # The JSON details (subnet fields, hostOnly mode, old slash escaping) live
    # in lib/inspect.sh and are pinned by fixtures; keep only the messages here.
    case $(printf '%s\n' "$inspect" | pi_network_host_only_verdict) in
      ok) ;;
      not-host-only)
        pi_show "run.sh: $network_name is not in host-only mode; delete it first" >&2
        exit 1
        ;;
      *)
        pi_show "run.sh: cannot verify that $network_name is host-only; delete it and retry" >&2
        exit 1
        ;;
    esac
    if ! printf '%s\n' "$inspect" | pi_network_has_subnet "$locked_subnet"; then
      pi_show "run.sh: $network_name does not use $locked_subnet; delete it or set PI_LOCKED_SUBNET to match" >&2
      exit 1
    fi
    return
  fi
  "$cli" network create --internal "$network_name" --subnet "$locked_subnet"
}

# A file keeps the key out of `container inspect pi-proxy`. With a model_url
# that needs no key the file is empty, so no key lingers in pi-proxy.
write_proxy_env() {
  local old_umask tmp
  mkdir -p "$cfg/private"
  chmod 700 "$cfg/private"
  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "${proxy_env}.XXXXXX")
  umask "$old_umask"
  if [ -n "$model_key" ]; then write_model_key "$tmp"; fi
  if [ -f "$proxy_env" ] && cmp -s "$tmp" "$proxy_env"; then
    rm -f "$tmp"
  else
    mv "$tmp" "$proxy_env"
  fi
  chmod 600 "$proxy_env"
  rm -f "$cfg/proxy.env" # old location
}

# Egress mode has no proxy to add the key, so the container gets a private file
# with the real key plus the filtered pi.env values. It lives in private/ and is
# mounted only in egress mode; normal and manual mode still never see the key.
write_egress_env() {
  local old_umask tmp
  mkdir -p "$cfg/private"
  chmod 700 "$cfg/private"
  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "${egress_env}.XXXXXX")
  umask "$old_umask"
  write_model_key "$tmp"
  if [ -s "$cfg/pi.env" ]; then cat "$cfg/pi.env" >> "$tmp"; fi
  if [ -f "$egress_env" ] && cmp -s "$tmp" "$egress_env"; then
    rm -f "$tmp"
  else
    mv "$tmp" "$egress_env"
  fi
  chmod 600 "$egress_env"
}

# Pi gets only the GitHub token and commit identity; a profile with
# github_token false (offline) drops the token. A token is optional: an empty result removes the generated file so a
# removed host token cannot linger.
write_pi_env() {
  local old_umask tmp found=0 line value
  mkdir -p "$cfg"
  if [ ! -e "$env_file" ]; then rm -f "$cfg/pi.env"; return 0; fi
  old_umask=$(umask)
  umask 077
  tmp=$(mktemp "${cfg}/pi.env.XXXXXX")
  umask "$old_umask"
  : > "$tmp"
  for name in GITHUB_TOKEN GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL; do
    if [ "$name" = GITHUB_TOKEN ] && [ "$pi_gets_token" != 1 ]; then continue; fi
    line=$(grep "^${name}=" "$env_file" | tail -n 1 | tr -d '\r' || true)
    value=${line#*=}
    if [ -n "$value" ]; then
      printf '%s\n' "$line" >> "$tmp"
      found=1
    fi
  done
  if [ "$found" = 0 ]; then
    rm -f "$tmp" "$cfg/pi.env"
    return 0
  fi
  if [ -f "$cfg/pi.env" ] && cmp -s "$tmp" "$cfg/pi.env"; then
    rm -f "$tmp"
  else
    mv "$tmp" "$cfg/pi.env"
  fi
  chmod 600 "$cfg/pi.env"
}

ensure_nvim_mounts() {
  mkdir -p "$nvim_config" "$nvim_data" "$nvim_state" "$nvim_cache"
  if [ ! -e "$nvim_config/init.lua" ] && [ ! -L "$nvim_config/init.lua" ] \
     && [ ! -e "$nvim_config/init.vim" ] && [ ! -L "$nvim_config/init.vim" ]; then
    cp "$here/nvim/init.lua" "$nvim_config/init.lua"
  fi
}

# Read the Pi version recorded at image build time. The sources and precedence
# live in lib/inspect.sh and are pinned by fixtures.
image_pi_version() {
  local json
  json=$("$cli" image inspect "$image" 2>/dev/null) || return 1
  printf '%s\n' "$json" | pi_image_version_from_json
}

# Capabilities let a pack fail clearly when it lacks the command a mode needs.
image_capabilities() {
  local json
  json=$("$cli" image inspect "$image" 2>/dev/null) || return 1
  printf '%s\n' "$json" | pi_image_capabilities_from_json
}

require_image_capability() { # capabilities, name
  local caps=$1 name=$2
  if [ -z "$caps" ]; then
    pi_show "run.sh: image $image has no capability metadata, so it predates the egress lock; run: $here/build.sh $pack" >&2
    exit 1
  fi
  case ",$caps," in
    *",$name,"*) return 0 ;;
  esac
  pi_show "run.sh: image $image lacks capability '$name' (has: $caps)" >&2
  exit 1
}

# Instances are not bound to images: the image is a per-run choice and
# nothing records it afterwards. Print the pairing before Pi takes the
# terminal, so it is visible in the scrollback.
announce_run() { # capabilities [route]
  local route=""
  [ -z "${2:-}" ] || route=" $2"
  printf 'run.sh: instance=%s image=%s pack=%s capabilities=%s%s\n' \
    "$instance" "$image" "$pack" "${1:--}" "$route" >&2
}

# Pi reads this file directly; edits on the Mac apply on the next launch.
# The file is mounted read-only, so Pi cannot change settings, packages, or
# resource paths. Seed lastChangelogVersion so Pi does not try to write it.
# A new file starts on this run's provider; openrouter also gets a default
# model, any other provider Pi's own default for it.
ensure_settings() {
  local pi_version
  mkdir -p "$(dirname "$settings_file")"
  [ -f "$settings_file" ] && return
  pi_version=$(image_pi_version || true)
  if [ -z "$pi_version" ]; then
    pi_version=$(sed -n 's/^ARG PI_VERSION=\(.*\)$/\1/p' "$here/Dockerfile" | head -n 1)
  fi
  [ -n "$pi_version" ] || { pi_show "run.sh: cannot determine the Pi version for $settings_file" >&2; exit 1; }
  (
    umask 077
    jq -n --arg v "$pi_version" --arg p "$provider" '{"$schema": "https://pi.dev/schemas/settings.schema.json",
      lastChangelogVersion: $v, defaultProvider: $p}
      + (if $p == "openrouter" then {defaultModel: "deepseek/deepseek-v4.1-flash-1214"} else {} end)' > "$settings_file"
  )
}

# With an http model_url, Pi's models.json gives every openrouter model Pi
# may name (pi_model_ids: its catalog, the default and each --model) the
# context window of the model server (pi_model_context), so Pi compacts in
# time whichever model /model picks. pi-proxy sends only openrouter calls
# to the model server, so a settings file that starts Pi on another provider
# is refused, as is one that is not JSON. Each content gets its own file,
# never rewritten, so a run starting with another PI_MODEL_CONTEXT cannot
# change the file under a running one.
write_models_json() { # command args
  local json file provider
  provider=$(pi_settings_provider "$settings_file") ||
    { pi_show "run.sh: $settings_file is not a JSON object; fix it, or delete it and run.sh writes a new one" >&2; exit 1; }
  [ "$provider" = openrouter ] ||
    { pi_show "run.sh: model_url $model_url serves Pi's openrouter provider, but $settings_file sets defaultProvider $provider; set it to openrouter" >&2; exit 1; }
  json=$(pi_model_ids "$here/pi-openrouter-models.txt" "$settings_file" "$@" | pi_models_json "$model_context") ||
    { pi_show "run.sh: cannot write Pi's models.json from $here/pi-openrouter-models.txt and $settings_file" >&2; exit 1; }
  mkdir -p "$cfg/pi-models"
  file="$cfg/pi-models/models-$(printf '%s\n' "$json" | cksum | cut -d' ' -f1).json"
  if [ ! -f "$file" ]; then
    printf '%s\n' "$json" > "$file.$$" && mv -f "$file.$$" "$file" ||
      { pi_show "run.sh: cannot write $file" >&2; exit 1; }
  fi
  printf '%s\n' "$file"
}

# Refuse project mounts that expose secrets.
guard_mount() {
  local pwd_phys home_phys secret
  pwd_phys=$(pi_physical_dir "$PWD") || { pi_show "run.sh: cannot resolve $PWD" >&2; exit 1; }
  refuse_config_overlap "$pwd_phys"
  pic_phys=$(pi_physical_path "$(pi_pic_home)")
  if pi_path_within "$pic_phys" "$pwd_phys" || pi_path_within "$pwd_phys" "$pic_phys"; then
    pi_show "run.sh: refusing to mount $pwd_phys; it overlaps $(pi_pic_home), which holds every profile's keys" >&2
    exit 1
  fi
  home_phys=$(pi_physical_dir "$HOME") || home_phys=$HOME
  if [ "$pwd_phys" = / ] || pi_path_within "$pwd_phys" "$home_phys"; then
    pi_show "run.sh: refusing to mount $pwd_phys; choose a project below $home_phys" >&2
    exit 1
  fi
  for secret in .ssh .aws .gnupg .kube Library/Keychains; do
    if pi_path_within "$home_phys/$secret" "$pwd_phys" || pi_path_within "$pwd_phys" "$home_phys/$secret"; then
      pi_show "run.sh: refusing to mount $pwd_phys; it overlaps secrets at $home_phys/$secret" >&2
      exit 1
    fi
  done
}

# A fleet session's state dir is mounted read-write. Allow only a real
# directory strictly below $PIC_HOME/fleet/sessions, with no symlink on the way.
guard_fleet_state() {
  local root_phys dir_phys sessions
  sessions="$(pi_fleet_dir)/sessions"
  root_phys=$(pi_physical_dir "$sessions") || {
    pi_show "run.sh: --fleet-state: $sessions does not exist" >&2; exit 1; }
  case $fleet_state in
    /*) ;;
    *) pi_show "run.sh: --fleet-state needs an absolute path" >&2; exit 1 ;;
  esac
  if [ -L "$fleet_state" ] || [ ! -d "$fleet_state" ]; then
    pi_show "run.sh: --fleet-state $fleet_state is not a directory" >&2
    exit 1
  fi
  dir_phys=$(pi_physical_dir "$fleet_state") || { pi_show "run.sh: cannot resolve $fleet_state" >&2; exit 1; }
  if [ "$dir_phys" != "${fleet_state%/}" ] || [ "$dir_phys" = "$root_phys" ] || ! pi_path_within "$root_phys" "$dir_phys"; then
    pi_show "run.sh: --fleet-state $fleet_state must be a real directory below $root_phys" >&2
    exit 1
  fi
  refuse_config_overlap "$dir_phys"
  fleet_state=$dir_phys
}

addr_file() { printf '%s\n' "$cfg/private/proxy.addr"; }

# Read the proxy container's state. The shape handling lives in lib/inspect.sh.
# Return "absent" only when inspect itself failed; an existing container whose
# state we cannot parse is "unknown" and must be recreated, not reused.
proxy_state() {
  local json state
  if ! json=$("$cli" inspect "$proxy_name" 2>/dev/null); then
    printf 'absent\n'
    return 0
  fi
  state=$(printf '%s\n' "$json" | pi_proxy_state_from_json)
  printf '%s\n' "${state:-unknown}"
}

valid_ip() {
  local ip=$1 o
  [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  [ "$ip" != 0.0.0.0 ] || return 1
  [ "$ip" != 255.255.255.255 ] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    ((10#$o <= 255)) || return 1
  done
}

hash_files() {
  pi_sha256 "$@" | pi_sha256 | awk '{print $1}'
}

add_zig_cache_args() { # project path
  local source=$1 key
  key=$(printf '%s' "$source" | pi_sha256 | cut -c1-16)
  args+=(-e "ZIG_GLOBAL_CACHE_DIR=/root/.cache/zig"
    -e "ZIG_LOCAL_CACHE_DIR=/root/.cache/zig-local/$key")
}

# pi-proxy's egress profile and model route: the provider's hosts, which it
# intercepts, and how it adds the key; with an http model_url, the model
# server those calls go to instead, with no key. gateway is the default
# network's gateway: the Mac side of the container bridge.
set_model_upstream() {
  local hostport host port gw
  upstream_env=(-e "PI_PROXY_EGRESS=$egress_mode" -e "PI_PROXY_TUNNEL=$egress_tunnel" -e "PI_PROXY_MODEL_RULE=$egress_model_rule"
    -e "PI_PROXY_ROUTE=$provider" -e "PI_PROXY_ROUTE_HOSTS=$provider_hosts" -e "PI_PROXY_KEY_NAME=$provider_key"
    -e "PI_PROXY_AUTH_HEADER=$provider_header" -e "PI_PROXY_AUTH_PREFIX=$provider_prefix" -e "PI_PROXY_PLACEHOLDER=$model_placeholder")
  if pi_model_url_is_http "$model_url"; then
    hostport=$(pi_model_url_split "$model_url")
    host=${hostport% *}
    port=${hostport#* }
    if [ "$host" = gateway ]; then
      gw=$("$cli" network inspect default 2>/dev/null | pi_network_gateway_from_json || true)
      if ! valid_ip "$gw"; then
        pi_show "run.sh: cannot resolve gateway in $model_url: the default container network reports no IPv4 gateway; run 'container system start'" >&2
        exit 1
      fi
      host=$gw
      if [ "$egress_model_rule" = private ] && ! pi_offline_upstream_valid "$host"; then
        pi_show "run.sh: gateway is $host, not a private IPv4 address; egress $egress_mode refuses it" >&2
        exit 1
      fi
    fi
    upstream_env+=(-e "PI_PROXY_MODEL_HOST=$host" -e "PI_PROXY_MODEL_PORT=$port")
  fi
}

ensure_proxy() {
  local stamp image_hash config_hash old_image old_config image_stale config_stale state
  mkdir -p "$cfg/certs" "$cfg/private"
  chmod 700 "$cfg/private"
  write_proxy_env
  stamp="$cfg/proxy.stamp"
  image_hash=$(hash_files "$here/proxy.py" "$here/Dockerfile.proxy")
  config_hash=$( { cat "$proxy_env" 2>/dev/null || true; printf '%s\n' "$port" "$locked_subnet" "$network_name" "$proxy_image" ${upstream_env[@]+"${upstream_env[@]}"}; } | pi_sha256 | awk '{print $1}' )
  old_image=""
  old_config=""
  if [ -f "$stamp" ]; then read -r old_image old_config < "$stamp" || true; fi
  image_stale=0
  config_stale=0
  [ "$old_image" = "$image_hash" ] || image_stale=1
  [ "$old_config" = "$config_hash" ] || config_stale=1
  if ! "$cli" image inspect "$proxy_image" >/dev/null 2>&1; then
    image_stale=1
  fi
  if [ "$image_stale" = 1 ] || [ "$config_stale" = 1 ]; then
    "$cli" delete --force "$proxy_name" >/dev/null 2>&1 || true
    if [ "$image_stale" = 1 ]; then
      "$cli" build -t "$proxy_image" -f "$here/Dockerfile.proxy" "$here"
    fi
    printf '%s %s\n' "$image_hash" "$config_hash" > "$stamp"
  fi
  state=$(proxy_state || true)
  case "$state" in
    running)
      # proxy.py publishes its address once, when it starts. A running proxy
      # without the file would leave proxy_ip waiting for nothing.
      [ -f "$(addr_file)" ] && return
      pi_show "run.sh: $proxy_name is running but published no address; restarting it" >&2
      "$cli" stop "$proxy_name" >/dev/null 2>&1 || true
      "$cli" start "$proxy_name"
      return ;;
    stopped|stopping)
      rm -f "$(addr_file)"
      "$cli" start "$proxy_name"
      return ;;
    absent)
      ;;
    *)
      # Unknown/unparseable state: recreate to avoid a name collision.
      "$cli" delete --force "$proxy_name" >/dev/null 2>&1 || true
      ;;
  esac
  # Drop a stale address; proxy.py publishes only after binding.
  rm -f "$(addr_file)"
  "$cli" run -d --name "$proxy_name" --init \
    --cpus 1 --memory 1G \
    --network default --network "$network_name" \
    -e "PI_PROXY_PORT=$port" \
    -e "PI_PROXY_LOCKED_CIDR=$locked_subnet" \
    -e PI_ENV_FILE=/private/proxy.env \
    ${upstream_env[@]+"${upstream_env[@]}"} \
    -v "$cfg/private:/private" -v "$cfg/certs:/certs" \
    "$proxy_image" >/dev/null
}

# Ask from inside pi-proxy, the same path Pi uses.
proxy_answers() {
  "$cli" exec "$proxy_name" /usr/local/bin/python3 -c \
    'import sys,urllib.request
ip, port = sys.argv[1], sys.argv[2]
body = urllib.request.urlopen("http://%s:%s/health" % (ip, port), timeout=2).read()
raise SystemExit(0 if body == b"pi-container-proxy\n" else 1)' \
    "$1" "$port"
}

proxy_ip() {
  local file ip i tries
  file=$(addr_file)
  ip=""
  i=0
  tries="${PI_PROXY_WAIT:-90}"
  case $tries in ''|*[!0-9]*) tries=90 ;; esac
  while [ "$i" -lt "$tries" ]; do
    if [ -f "$file" ]; then
      ip=$(tr -d '[:space:]' < "$file" || true)
      if valid_ip "$ip" && proxy_answers "$ip" >/dev/null 2>&1; then
        printf '%s\n' "$ip"
        return
      fi
    fi
    i=$((i + 1))
    sleep 1
  done
  if valid_ip "${ip:-}"; then
    pi_show "run.sh: $proxy_name is listening on ${ip}:${port} but did not answer from inside the container. Run: $cli logs $proxy_name" >&2
  else
    pi_show "run.sh: $proxy_name did not report an address. Run: $cli logs $proxy_name" >&2
  fi
  exit 1
}

# Tests source this file without starting containers.
if [ "${PI_SOURCE_ONLY:-}" = 1 ]; then
  return 0 2>/dev/null || exit 0
fi

require_cli
trap release_host_lock EXIT

if [ "${1:-}" = proxy-stop ]; then
  acquire_host_lock
  "$cli" stop "$proxy_name" >/dev/null 2>&1 || true
  release_host_lock
  exit 0
fi

# Runs before the clone boot script in normal mode and, when pi.env is
# available, in manual clone mode. Keep GIT_AUTHOR_* sufficient for both
# identities so the documented env file works for commits.
read -r -d '' prep <<'EOF' || true
if [ -n "${HTTPS_PROXY:-}" ]; then
  git config --global http.proxy "$HTTPS_PROXY"
  git config --global https.proxy "$HTTPS_PROXY"
fi
name="${GIT_AUTHOR_NAME:-${GIT_COMMITTER_NAME:-}}"
email="${GIT_AUTHOR_EMAIL:-${GIT_COMMITTER_EMAIL:-}}"
[ -z "$name" ] || git config --global user.name "$name"
[ -z "$email" ] || git config --global user.email "$email"
exec "$@"
EOF

if [ "$manual" = 1 ]; then
  [ -n "$clone" ] || guard_mount
  acquire_host_lock
  require_agent_image
  require_fresh_image
  ensure_nvim_mounts
  [ $# -gt 0 ] || set -- bash
  args=(run --rm -i --init --network default
    --cpus "${PI_CPUS:-4}" --memory "${PI_MEMORY:-4G}"
    -e "TERM=${TERM:-xterm-256color}"
    -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8
    -v "$nvim_config:/root/.config/nvim"
    -v "$nvim_data:/root/.local/share/nvim"
    -v "$nvim_state:/root/.local/state/nvim"
    -v "$nvim_cache:/root/.cache/nvim")
  if [ -n "$clone" ]; then
    clone_vol=$(pi_clone_volume "$instance" "$clone" "$cfg")
    ensure_volume "$clone_vol" clone "$clone"
    pi_show "run.sh: clone volume: $clone_vol" >&2
    boot=$(clone_boot_script)
    args+=(-v "$clone_vol:/work" -w /work -e "PI_CLONE=$clone")
    # Refresh the filtered env from the host file so a removed token cannot
    # linger in a generated pi.env from an earlier run.
    if [ -f "$env_file" ]; then
      require_env_file
      write_pi_env
    else
      rm -f "$cfg/pi.env"
    fi
    manual_pi_env=0
    if [ -s "$cfg/pi.env" ]; then
      manual_pi_env=1
      args+=(--env-file "$cfg/pi.env")
    fi
    set -- bash -c "$boot" boot "$@"
    if [ "$manual_pi_env" = 1 ]; then
      set -- bash -c "$prep" prep "$@"
    fi
  else
    args+=(-v "$PWD:$PWD" -w "$PWD")
  fi
  # Project mounts can be slow; keep Zig's local cache in the container and use
  # the image's prewarmed global cache.
  if [ -n "$clone" ]; then
    add_zig_cache_args "/work/${clone#*/}"
  else
    add_zig_cache_args "$PWD"
  fi
  if [ -n "${TZ:-}" ]; then args+=(-e "TZ=$TZ"); fi
  if [ -n "${COLORTERM:-}" ]; then args+=(-e "COLORTERM=$COLORTERM"); fi
  if [ -t 0 ] && [ -t 1 ]; then args+=(-t); fi
  announce_run "$(image_capabilities || true)"
  release_host_lock
  exec "$cli" "${args[@]}" "$image" "$@"
fi

require_jq

case "${1:-}" in
  check|proxy) ;;
  *) if [ -n "$fleet_state" ]; then guard_fleet_state
     elif [ -n "$clone" ]; then :; else guard_mount; fi ;;
esac
require_env
image_caps=""
if [ "${1:-}" != proxy ]; then
  require_agent_image
  require_fresh_image
  image_caps=$(image_capabilities || true)
  require_image_capability "$image_caps" pi
  # The egress lock needs iptables in the image; egress mode has no lock.
  [ "$egress" = 1 ] || require_image_capability "$image_caps" netlock
fi
acquire_host_lock
write_pi_env
ensure_settings
run_network=$network_name
if [ "$egress" = 1 ]; then
  # No proxy, CA, or locked network: this mode is deliberately unsandboxed.
  run_network=default
  write_egress_env
  ensure_volume "$agent_volume" agent
  release_host_lock
else
  if [ "${PI_SKIP_HOST_SETUP:-}" = 1 ]; then
    proxy_ip_value="${PI_SKIP_PROXY_IP:-${locked_subnet%/*}}"
    proxy_ip_value="${proxy_ip_value%.*}.2"
  else
    ensure_network
    set_model_upstream
    ensure_proxy
    if [ "${1:-}" = proxy ]; then
      release_host_lock
      exec "$cli" logs -f "$proxy_name"
    fi
    proxy_ip_value=$(proxy_ip)
  fi
  release_host_lock
  proxy_url="http://${proxy_ip_value}:${port}"
  if [ "${1:-}" != proxy ] && [ -z "$fleet_state" ] && [ "$scratch" = 0 ]; then ensure_volume "$agent_volume" agent; fi
  [ -f "$ca_file" ] || { pi_show "run.sh: missing $ca_file; start the proxy or unset PI_SKIP_HOST_SETUP" >&2; exit 1; }
fi

args=(run --rm -i --init --network "$run_network"
  --cpus "${PI_CPUS:-4}" --memory "${PI_MEMORY:-4G}"
  -e "TERM=${TERM:-xterm-256color}"
  -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8
  -e GH_TELEMETRY=0
  -e PI_CODING_AGENT_DIR=/root/.pi/agent)
if [ "$egress" = 1 ]; then
  args+=(--env-file "$egress_env")
  pi_show "run.sh: egress mode: default network; the container gets the real $model_key" >&2
else
  args+=(-e "$provider_key=$model_placeholder"
    -e "HTTP_PROXY=${proxy_url}" -e "HTTPS_PROXY=${proxy_url}"
    -e "http_proxy=${proxy_url}" -e "https_proxy=${proxy_url}"
    -e NO_PROXY=localhost,127.0.0.1,::1 -e no_proxy=localhost,127.0.0.1,::1
    -e NODE_EXTRA_CA_CERTS=/etc/pi-proxy-ca/ca.pem
    -e SSL_CERT_FILE=/etc/pi-proxy-ca/ca.pem
    -e CURL_CA_BUNDLE=/etc/pi-proxy-ca/ca.pem
    -e REQUESTS_CA_BUNDLE=/etc/pi-proxy-ca/ca.pem
    -v "$ca_file:/etc/pi-proxy-ca/ca.pem:ro"
    --cap-add NET_ADMIN)
fi
if [ -n "$fleet_name" ]; then
  # A leftover from a turn whose fleetd died must not run beside this one.
  "$cli" delete --force "$fleet_name" >/dev/null 2>&1 || true
  args+=(--name "$fleet_name")
fi
# A fleet turn's or --scratch run's agent dir is the container's own disk, so
# no session or install outlives the run.
[ -n "$fleet_state" ] || [ "$scratch" = 1 ] || args+=(-v "$agent_volume:/root/.pi/agent")
args+=(-v "$settings_file:/root/.pi/agent/settings.json:ro")
if [ -n "$model_context" ]; then args+=(-v "$(write_models_json "$@"):/root/.pi/agent/models.json:ro"); fi
if [ "$egress" != 1 ] && [ -s "$cfg/pi.env" ]; then args+=(--env-file "$cfg/pi.env"); fi
if [ -n "$clone" ]; then
  add_zig_cache_args "/work/${clone#*/}"
else
  add_zig_cache_args "$PWD"
fi
if [ -n "${TZ:-}" ]; then args+=(-e "TZ=$TZ"); fi
if [ -n "${COLORTERM:-}" ]; then args+=(-e "COLORTERM=$COLORTERM"); fi
if [ -z "$fleet_state" ] && [ -t 0 ] && [ -t 1 ]; then args+=(-t); fi

[ $# -gt 0 ] || set -- pi

if [ "$1" = check ]; then
  config_summary
  check_repo=${2:-$clone}
  case $check_repo in
    *.git) check_repo=${check_repo%.git} ;;
  esac
  # When Pi cannot push, --clone O/R uses the Mac's mirror if there is one.
  if [ "$clone_mode" != push ] && [ -n "$check_repo" ]; then
    if ! pi_repo_valid "$check_repo"; then echo "WARN: $check_repo is not OWNER/REPO; no mirror checked"
    elif pi_mirror_ready "$cfg/mirrors/$check_repo.git"; then pi_show "mirror     $cfg/mirrors/$check_repo.git"
    elif [ "$clone_mode" = mirror ]; then echo "WARN: no mirror for $check_repo, so --clone $check_repo is refused. Make it with: $(mirror_cmd "$check_repo")"
    else echo "mirror     none for $check_repo: --clone $check_repo clones github.com (public repos only). For a private repo: $(mirror_cmd "$check_repo")"; fi
  fi
  read -r -d '' script <<'EOF' || true
s=0
mode=${2:-standard} token=${3:-true} tunnel=${4:-} rule=${5:-any} url=${6:-openrouter} gets=${7:-1} ctx=${8:-}
prov=${9:-openrouter} keyname=${10:-OPENROUTER_API_KEY} ph=${11:-sk-or-v1-placeholder} chost=${12:-} cpath=${13:-} chead=${14:-}
echo "== egress"
echo "profile $mode: tunnel ${tunnel:-none}, model_url $rule, token $token"
# Ask pi-proxy itself, so check reports the profile it enforces.
have=$(curl -fsS -m 5 --noproxy '*' "${HTTPS_PROXY%/}/egress" 2>/dev/null || true)
if [ "$have" = "$mode" ]; then echo "pi-proxy enforces $mode"
else echo "FAIL: pi-proxy reports egress '${have:-nothing}', not $mode. See: run.sh proxy"; s=1; fi
echo "== model key"
if [ "$(printenv "$keyname" || true)" = "$ph" ]; then echo "Pi has the placeholder in $keyname"
else echo "FAIL: $keyname in the Pi container is not the placeholder; pi-proxy holds the real key"; s=1; fi
echo "== settings"
if [ -f /root/.pi/agent/settings.json ]; then
  want=$(sed -n 's/.*"lastChangelogVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' /root/.pi/agent/settings.json | head -n 1)
  have=$(pi --version 2>/dev/null || true)
  if [ -z "$want" ]; then
    echo "WARN: settings.json has no lastChangelogVersion"
  elif [ "$want" != "$have" ]; then
    echo "WARN: settings lastChangelogVersion=$want but pi is ${have:-unknown}; update the host settings file"
  else
    echo "settings lastChangelogVersion is current"
  fi
  # Pi holds only this provider's key, so it starts on another provider's
  # default model only if it can; else it takes its default for this one.
  dp=$(jq -r '.defaultProvider // "openrouter"' /root/.pi/agent/settings.json 2>/dev/null || true)
  if [ "$dp" != "$prov" ]; then
    echo "WARN: settings.json sets defaultProvider ${dp:-?}, but Pi holds only $prov's key, so it starts on Pi's default $prov model; set defaultProvider $prov (and defaultModel) in the host settings file, or pass --model"
  fi
else
  echo "WARN: settings.json is not mounted"
fi
echo "== provider $prov"
[ "$url" = "$prov" ] || echo "pi-proxy sends Pi's $prov calls to model_url $url"
have=$(curl -fsS -m 5 --noproxy '*' "${HTTPS_PROXY%/}/route" 2>/dev/null || true)
if [ "$have" = "$prov" ]; then echo "pi-proxy routes $prov"
else echo "FAIL: pi-proxy reports route '${have:-nothing}', not $prov. See: run.sh proxy"; s=1; fi
if command -v pi >/dev/null 2>&1; then
  if PI_OFFLINE=1 pi --list-models "$prov" 2>/dev/null | awk -v p="$prov" 'NR > 1 && $1 == p { found = 1 } END { exit !found }'; then
    echo "Pi has $prov models"
  else echo "FAIL: Pi lists no $prov models; a provider file's name must be Pi's provider id (pi --list-models)"; s=1; fi
fi
if [ "$prov" = openrouter ]; then
  if r=$(curl -fsS -m 20 --cacert /etc/pi-proxy-ca/ca.pem https://openrouter.ai/api/v1/key); then
    printf '%s\n' "$r" | jq '.data | {label: .label, limit: .limit, remaining: .limit_remaining, usage: .usage}' || s=1
    limit=$(printf '%s\n' "$r" | jq -r '.data.limit // "null"' 2>/dev/null || echo null)
    if [ "$limit" = null ] && [ "$url" = openrouter ]; then echo "WARN: the OpenRouter key has no credit limit"; fi
  else
    echo "FAIL: OpenRouter. See: run.sh proxy"
    s=1
  fi
elif [ -z "$chost" ] || [ -z "$cpath" ]; then
  echo "WARN: the provider file names no check; ask Pi something to test the key"
else
  hargs=()
  IFS=$'\036' read -r -a hs <<<"$chead"
  for h in ${hs[@]+"${hs[@]}"}; do [ -z "$h" ] || hargs+=(-H "$h"); done
  code=$(curl -sS -m 20 --cacert /etc/pi-proxy-ca/ca.pem -o /dev/null -w '%{http_code}' ${hargs[@]+"${hargs[@]}"} "https://$chost$cpath" 2>/dev/null || true)
  case $code in
    2??) echo "$chost answers $cpath (HTTP $code) with the key pi-proxy adds" ;;
    401|403) echo "FAIL: $chost refused the key pi-proxy adds (HTTP $code); check $keyname in the env file"; s=1 ;;
    *) echo "FAIL: $chost answered $cpath with HTTP ${code:-nothing}. See: run.sh proxy"; s=1 ;;
  esac
fi
if [ -n "$ctx" ]; then
  # Pi compacts below PI_MODEL_CONTEXT; a server that takes fewer tokens
  # refuses the prompt first. The gateway names its limit as context_length.
  echo "== context"
  have=$(curl -fsS -m 20 --cacert /etc/pi-proxy-ca/ca.pem https://openrouter.ai/api/v1/models 2>/dev/null |
    jq -r '.data[0].context_length // empty' 2>/dev/null || true)
  case $have in
    '') echo "WARN: the model server names no context limit; make sure it takes $ctx tokens (PI_MODEL_CONTEXT)" ;;
    *[!0-9]*) echo "FAIL: the model server's context_length is not a number: $have"; s=1 ;;
    *)
      if [ "$have" -lt "$ctx" ]; then
        echo "FAIL: the model server takes $have tokens, fewer than PI_MODEL_CONTEXT=$ctx; Pi would compact too late. Set PI_MODEL_CONTEXT=$have"; s=1
      elif [ "$have" -gt "$ctx" ]; then echo "the model server takes $have tokens; Pi compacts below PI_MODEL_CONTEXT=$ctx"
      else echo "the model server and Pi both use $ctx tokens"; fi ;;
  esac
  # Each openrouter model Pi offers (/model) must have the window, one only a
  # pi.dev catalog refresh cached in the agent volume included. Pi's list
  # shows the window as its formatTokenCount does: 65536 is 65.5K, 1000000
  # 1M; toFixed rounds an exact tie (n/1000 ending in .x25 or .x75) up.
  if command -v pi >/dev/null 2>&1; then
    miss=$(PI_OFFLINE=1 pi --list-models openrouter 2>/dev/null | awk -v n="$ctx" '
      function fmt(c,  q, u) {
        if (c >= 1000000) { q = 1000000; u = "M" } else if (c >= 1000) { q = 1000; u = "K" } else return c ""
        if (c % q == 0) return sprintf("%d%s", c / q, u)
        if ((c % q) * 4 == q || (c % q) * 4 == 3 * q) return sprintf("%.1f%s", c / q + 0.05, u)
        return sprintf("%.1f%s", c / q, u)
      }
      NR > 1 && $1 == "openrouter" { seen++; if ($3 != fmt(n)) print $2 " (" $3 ")" }
      END { if (!seen) print "none listed" }' || true)
    if [ -n "$miss" ]; then
      echo "FAIL: Pi offers openrouter models without the $ctx-token window: $(printf '%s\n' "$miss" | head -n 3 | tr '\n' ' ')"; s=1
    else echo "Pi compacts each openrouter model it offers below $ctx tokens"; fi
  fi
fi
echo "== GitHub"
if [ "$gets" != 1 ]; then
  if [ -n "${GITHUB_TOKEN:-}" ]; then echo "FAIL: GITHUB_TOKEN is in the VM, but egress $mode or this pack gives none"; s=1
  else echo "no GitHub token in the VM"; fi
fi
case ",$tunnel," in
  *,github.com,*) gh_route=1 ;;
  *) gh_route=0 ;;
esac
if [ "$gh_route" = 0 ]; then
  for h in github.com api.github.com; do
    code=$(curl -sS -m 10 -o /dev/null -w '%{http_connect}' "https://$h/" 2>/dev/null || true)
    if [ "$code" = 403 ]; then echo "$h refused by pi-proxy"
    else echo "FAIL: pi-proxy did not refuse $h (CONNECT ${code:-no reply})"; s=1; fi
  done
elif [ -z "${GITHUB_TOKEN:-}" ]; then
  # Pi cannot push; check only that pi-proxy opens the tunnel (CONNECT 200).
  code=$(curl -sS -m 10 -o /dev/null -w '%{http_connect}' https://api.github.com/ 2>/dev/null || true)
  if [ "$code" = 200 ]; then
    echo "no GitHub token: pi-proxy tunnels GitHub; --clone takes a local mirror or a public repo, and nothing is pushed"
  else echo "FAIL: pi-proxy did not tunnel api.github.com (CONNECT ${code:-no reply}). See: run.sh proxy"; s=1; fi
else
  gh auth status || s=1
  [ -z "$1" ] || git ls-remote "https://github.com/$1.git" HEAD || s=1
fi
if ! git var GIT_AUTHOR_IDENT >/dev/null 2>&1; then
  echo "WARN: git author identity is unset; add GIT_AUTHOR_NAME and GIT_AUTHOR_EMAIL to the env file"
fi
echo "== Zig toolchain"
# Only packs that list zig carry it.
case ",${PI_CONTAINER_CAPABILITIES:-}," in
  *,zig,*)
    command -v zig >/dev/null 2>&1 || { echo "FAIL: zig is missing from the image"; s=1; }
    echo "zig $(zig version 2>/dev/null || echo missing); $(zigpeek --version 2>/dev/null || echo 'zigpeek missing')"
    info=$(zigpeek info 2>&1 || true)
    case $info in
      *'(missing)'*) echo "FAIL: zigpeek cannot find the Zig docs it needs"; s=1 ;;
      *) if zigpeek builtins get @intCast >/dev/null 2>&1; then
           echo "zigpeek reads the local langref and stdlib"
         else
           echo "FAIL: zigpeek could not read the langref"; s=1
         fi ;;
    esac ;;
  *) echo "not in this pack (build.sh zig adds it)" ;;
esac
echo "== other sites"
if curl -fsS -m 15 -o /dev/null https://example.com; then
  echo "FAIL: example.com was reachable"; s=1
else echo "example.com blocked"; fi
echo "== no route around the proxy"
# Check an IP, not a name: a name only proves DNS is absent.
code=$(env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
    -u ALL_PROXY -u all_proxy \
    curl -sS --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' http://1.1.1.1/ || true)
if [ "$code" != 000 ]; then
  echo "FAIL: the container reached the internet directly (HTTP $code)"; s=1
else echo "direct connection failed"; fi
code6=$(env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
    -u ALL_PROXY -u all_proxy \
    curl -sS --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' 'http://[2606:4700:4700::1111]/' || true)
if [ "$code6" != 000 ]; then
  echo "FAIL: the container reached the internet directly over IPv6 (HTTP $code6)"; s=1
else echo "direct IPv6 connection failed"; fi
code443=$(env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
    -u ALL_PROXY -u all_proxy \
    curl -sSk --noproxy '*' -m 5 -o /dev/null -w '%{http_code}' https://1.1.1.1/ || true)
if [ "$code443" != 000 ]; then
  echo "FAIL: the container reached the internet directly (HTTPS $code443)"; s=1
else echo "direct TLS connection failed"; fi
EOF
  script="$script"$'\n'"$(enforcer_check_script)"
  # The lock's own checks (capabilities, DNS) end the script with exit $s.
  script="$script"$'\n'"$(pi_lock_check_script)"
  # The first exact host the provider names is the one check asks.
  check_host=$(printf '%s\n' "$provider_hosts" | tr ',' '\n' | grep -v '^\*' | head -n 1 || true)
  set -- bash -c "$script" check "$check_repo" "$egress_mode" "$egress_token" "$egress_tunnel" "$egress_model_rule" "$model_url" "$pi_gets_token" "$model_context" \
    "$provider" "$provider_key" "$model_placeholder" "$check_host" "$provider_check" "$provider_check_headers"
  args+=(-w /tmp)
elif [ -n "$fleet_state" ]; then
  args+=(-v "$fleet_state:$fleet_state" -e "FLEET_STATE=$fleet_state" -w /work)
  if [ -n "$clone" ]; then
    args+=(-e "PI_CLONE=$clone")
    [ -z "$clone_source" ] || args+=(-v "$clone_source:$clone_source:ro" -e "PI_CLONE_SOURCE=$clone_source")
    [ "$clone_push" = 1 ] || args+=(-e PI_CLONE_PUSH=0)
    set -- bash -c "$(clone_boot_script)" boot "$@"
  else
    set -- bash -c 'mkdir -p /work && cd /work && exec "$@"' boot "$@"
  fi
elif [ -n "$clone" ]; then
  boot=$(clone_boot_script)
  vol=$(pi_clone_volume "$instance" "$clone" "$cfg")
  ensure_volume "$vol" clone "$clone"
  pi_show "run.sh: clone volume: $vol" >&2
  args+=(-v "$vol:/work" -w /work -e "PI_CLONE=$clone")
  [ -z "$clone_source" ] || args+=(-v "$clone_source:$clone_source:ro" -e "PI_CLONE_SOURCE=$clone_source")
  [ "$clone_push" = 1 ] || args+=(-e PI_CLONE_PUSH=0)
  set -- bash -c "$boot" boot "$@"
else
  args+=(-v "$PWD:$PWD" -w "$PWD")
fi

set -- bash -c "$prep" prep "$@"
# Outermost: lock egress to the proxy, then drop NET_ADMIN (lib/netlock.sh).
if [ "$egress" != 1 ]; then
  set -- bash -c "$(pi_netlock_script)" netlock "$proxy_ip_value" "$port" "$@"
fi
if [ "$egress" = 1 ]; then route="mode=allow-egress"
else route="egress=$egress_mode model_url=$model_url"; fi
announce_run "$image_caps" "$route"
exec "$cli" "${args[@]}" "$image" "$@"
