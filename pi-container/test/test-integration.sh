#!/usr/bin/env bash
# Integration tests for run.sh and clear.sh against a fake container CLI.
#
# Nothing here needs Apple `container`. run.sh and clear.sh end by exec'ing the
# CLI, so a fake CLI captures the argv they build and the tests assert on it.
# This covers orchestration decisions: when a network is reused or refused,
# when a proxy is rebuilt, which volume is deleted, and which flags reach the
# final `container run`.
#
# Results are captured in files rather than shell variables so assertions still
# work when the script under test runs in a subshell.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$root/lib/paths.sh"

run_sh="$root/run.sh"
clear_sh="$root/clear.sh"
fake="$here/fake-container.sh"
chmod +x "$fake" "$run_sh" "$clear_sh"

# The test runner may itself be running inside pi (PI_CLONE, PI_INSTANCE, ...),
# so clear every variable run.sh and clear.sh read before any case runs. Cases
# set what they need explicitly.
unset PI_INSTANCE PI_CLONE PI_PROXY_PORT PI_PROXY_NAME PI_NETWORK_NAME \
  PI_PROXY_IMAGE PI_LOCKED_SUBNET PI_AGENT_VOLUME PI_SETTINGS_FILE \
  PI_SKIP_HOST_SETUP PI_SKIP_PROXY_IP PI_BACKUP_DIR PI_CONFIG_DIR PI_ENV_FILE \
  PI_NVIM_CONFIG PI_NVIM_DATA PI_NVIM_STATE PI_NVIM_CACHE \
  PI_CPUS PI_MEMORY PI_PROXY_WAIT PI_LOCK_WAIT PI_SOURCE_ONLY TZ COLORTERM PIC_HOME \
  PI_EXTRA_TUNNEL PI_EGRESS PI_IMAGE PI_MODEL_URL

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

run_it() { # command...
  "$@" >"$tmp/out" 2>"$tmp/err"
  printf '%s\n' "$?" >"$tmp/status"
}

o() { cat "$tmp/out" 2>/dev/null || true; }
e() { cat "$tmp/err" 2>/dev/null || true; }
s() { cat "$tmp/status" 2>/dev/null || true; }

expect_status() { # want, label
  local got
  got=$(s)
  if [ "$got" = "$1" ]; then
    pass
  else
    fail "$2: expected status $1, got ${got:-none}; stderr: $(e)"
  fi
}

log_has() { # needle, label
  if [ -f "$logfile" ] && grep -qF -- "$1" "$logfile"; then
    pass
  else
    fail "${2:-log}: missing [$1]"
  fi
}

log_lacks() { # needle, label
  if [ -f "$logfile" ] && grep -qF -- "$1" "$logfile"; then
    fail "${2:-log}: unexpected [$1]"
  else
    pass
  fi
}

# Unlike log_lacks, this one does not match a longer name that contains the
# needle: 'pi-proxy' is a prefix of 'pi-proxy-<id>'. The fake logs one CALL line
# per invocation, so the whole line is the exact argv.
log_lacks_line() { # exact call, label
  if [ -f "$logfile" ] && grep -qxF -- "$1" "$logfile"; then
    fail "${2:-log}: unexpected [$1]"
  else
    pass
  fi
}

# Create an isolated world and config. Sets: t, home, cfg, world, logfile.
new_case() { # name
  t="$tmp/$1"
  home="$t/home"
  # Use the default profile so names stay pi-locked/pi-proxy/pi-agent-home.
  cfg="$home/.pic/config"
  # How messages show cfg: below the home folder as $HOME/... (pi_show).
  scfg='$HOME/.pic/config'
  world="$t/world"
  logfile="$t/log"
  case_env=""
  mkdir -p "$home" "$cfg/certs" "$cfg/private" \
    "$world/images" "$world/networks" "$world/containers" "$world/volumes" \
    "$t/project"
  : > "$cfg/certs/ca.pem"
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\nGITHUB_TOKEN=ghp_test\nGIT_AUTHOR_NAME=Test\nGIT_AUTHOR_EMAIL=test@example.com\n' > "$cfg/env"
  chmod 600 "$cfg/env"
}

# Emit a volume inspect payload with slashes escaped the way Apple's CLI does.
vol_json() { # name kind instance config settings [repo] [profile] [managed]
  local name=$1 kind=$2 instance=$3 config=$4 settings=$5 repo=${6:-} profile=${7:-default} managed=${8:-true}
  local c s r repo_field
  c=${config//\//\\/}
  s=${settings//\//\\/}
  if [ -n "$repo" ]; then
    r=${repo//\//\\/}
    repo_field=",\"pi.repo\":\"$r\""
  else
    repo_field=""
  fi
  printf '[{"id":"%s","configuration":{"name":"%s","labels":{"pi.managed":"%s","pi.profile":"%s","pi.config":"%s","pi.settings":"%s","pi.instance":"%s","pi.kind":"%s"%s}}}]' \
    "$name" "$name" "$managed" "$profile" "$c" "$s" "$instance" "$kind" "$repo_field"
}

# Emit image/network/proxy inspect payloads inline. Integration tests must not
# depend on a recorded fixture's version or subnet: re-recording fixtures must
# not rewrite expectations.
# A built image as run.sh wants it: the pinned Pi version, and the source
# hash of the pack its capabilities name (zig: the Zig packs; enforcer: full;
# else min). A third argument replaces the hash; "-" records none.
pi_now=$(test_pi_version)
hash_min=$(test_source_hash min) hash_full=$(test_source_hash full) hash_zig=$(test_source_hash zig)
image_json() { # version [capabilities, default full's; "" records none] [source hash]
  local env caps=${2-enforcer,netlock,pi,gh} hash labels
  if [ -n "$caps" ]; then
    env="[\"PI_CONTAINER_PI_VERSION=$1\",\"PI_CONTAINER_CAPABILITIES=$caps\"]"
  else
    env="[\"PI_CONTAINER_PI_VERSION=$1\"]"
  fi
  case ",$caps," in
    *,zig,*) hash=$hash_zig ;;
    *,netlock,pi,|,netlock,pi,gh,) hash=$hash_min ;;
    *) hash=$hash_full ;;
  esac
  hash=${3:-$hash}
  labels='{}'
  [ "$hash" = - ] || labels="{\"pi-container.source-hash\":\"$hash\"}"
  printf '[{"id":"sha256:test","configuration":{"descriptor":{"digest":"sha256:test"},"name":"pi-full:local"},"variants":[{"config":{"config":{"Env":%s,"Labels":%s},"history":[]}}]}]' "$env" "$labels"
}

network_json() { # subnet [mode]
  local subnet=$1 mode=${2:-hostOnly}
  printf '[{"configuration":{"name":"pi-locked","mode":"%s","ipv4Subnet":"%s"},"id":"pi-locked","status":{"ipv4Gateway":"172.30.240.1","ipv4Subnet":"%s"}}]' \
    "$mode" "$subnet" "$subnet"
}

proxy_running_json() {
  printf '[{"id":"pi-proxy","configuration":{"name":"pi-proxy"},"status":{"state":"running"}}]'
}

# Run a pi-container script in the isolated world. The default profile is used,
# so PI_CONFIG_DIR stays unset and cfg resolves to $HOME/.pic/config.
# $case_env is the case's PI_IMAGE/PI_EGRESS/PI_MODEL_URL, e.g. as an alias sets them.
pi() { # script, args...
  local script=$1
  shift
  # shellcheck disable=SC2086
  run_it env HOME="$home" PI_ENV_FILE="$cfg/env" $case_env \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$script" "$@"
}

# ---------------------------------------------------------------- normal run
case_normal_run() {
  new_case normal
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  expect_status 0 "normal run succeeds"
  log_has "run --rm -i --init --network pi-locked" "final run uses the locked network"
  log_has "pi-full:local" "agent image named"
  log_has "volume create" "agent volume created"
  log_has "build -t pi-proxy:local" "proxy image built on first run"
  log_has "delete --force pi-proxy" "stale proxy deleted before rebuild"
  log_has "exec pi-proxy" "proxy health checked from inside"
  log_has "/root/.pi/agent/settings.json:ro" "settings mounted read-only"
  log_lacks "network create" "existing host-only network reused"
  log_lacks "CALL start pi-proxy" "a running proxy with an address is not restarted"
  [ -f "$cfg/settings.json" ] && pass || fail "settings.json was not created"
  local settings
  settings=$(cat "$cfg/settings.json" 2>/dev/null || true)
  contains 'lastChangelogVersion' "$settings" "settings seeds lastChangelogVersion"
  contains "\"$pi_now\"" "$settings" "settings version comes from image env"
  contains 'deepseek/deepseek-v4.1-flash-1214' "$settings" "default model seeded"
  [ -f "$cfg/private/proxy.env" ] && pass || fail "proxy.env was not written"
  [ -f "$cfg/pi.env" ] && pass || fail "pi.env was not written"
  eq 600 "$(stat -Lc %a "$cfg/pi.env" 2>/dev/null || stat -Lf %Lp "$cfg/pi.env")" "pi.env is mode 600"
  eq 600 "$(stat -Lc %a "$cfg/private/proxy.env" 2>/dev/null || stat -Lf %Lp "$cfg/private/proxy.env")" "proxy.env is mode 600"
  contains "OPENROUTER_API_KEY=sk-or-v1-real" "$(cat "$cfg/private/proxy.env")" "proxy.env has the real OpenRouter key"
  not_contains OPENROUTER_API_KEY "$(cat "$cfg/pi.env")" "pi.env omits the OpenRouter key"
  contains "GITHUB_TOKEN=ghp_test" "$(cat "$cfg/pi.env")" "pi.env has the GitHub token"
  log_has "pi.kind=agent" "agent volume carries the kind label"
  log_has "pi.instance=default" "agent volume carries the instance label"
  log_lacks "OPENROUTER_API_KEY=sk-or-v1-real" "real key never appears in argv"
}

case_no_capabilities() {
  new_case nocaps
  image_json "$pi_now" "" > "$world/images/pi-full_local.json"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  expect_status 1 "an image without capability metadata is refused"
  contains "has no capability metadata, so it predates the egress lock" "$(e)" "the refusal says to rebuild"
  log_lacks "run --" "nothing starts"
}

case_scratch() {
  new_case scratch
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --scratch pi -p hi
  )
  expect_status 0 "scratch run succeeds"
  log_has "run --rm -i --init --network pi-locked" "scratch run uses the locked network"
  log_has "-v $t/project:$t/project " "current folder still mounted"
  log_has "/root/.pi/agent/settings.json:ro" "settings mounted read-only"
  log_lacks "volume create" "no agent volume created"
  log_lacks ":/root/.pi/agent " "no agent volume mounted"
  log_has "pi -p hi" "command passed through"
  local bad
  for bad in "--scratch --manual bash" "--scratch --allow-egress pi" "--scratch check" "--scratch proxy" \
             "--scratch config" "--scratch images" "--scratch serve"; do
    : > "$logfile"
    (
      cd "$t/project" || exit 1
      # shellcheck disable=SC2086
      pi "$run_sh" $bad
    )
    expect_status 2 "refuses $bad"
    log_lacks "run --" "$bad starts nothing"
  done
}

# --------------------------------------------------- check includes enforcer
case_check_enforcer() {
  new_case checkenforcer
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" check owner/repo
  )
  expect_status 0 "check succeeds against the fake runtime"
  log_has 'enforcer' "check probes enforcer"
  log_has 'ghp_' "check probes the blocking rule"
  log_has 'NET_ADMIN and NET_RAW dropped' "check verifies the lock dropped NET_ADMIN"
  log_has 'no DNS answer from' "check queries the resolvers"
  log_has '100.100.100.100' "check includes Tailscale's resolver"
}

# ------------------------------------------------------- tokenless agent pack
case_tokenless_run() {
  new_case tokenless
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$cfg/env"
  chmod 600 "$cfg/env"
  printf 'GITHUB_TOKEN=stale\n' > "$cfg/pi.env"
  chmod 600 "$cfg/pi.env"
  (
    cd "$t/project" || exit 1
    run_it env HOME="$home" PI_ENV_FILE="$cfg/env" \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$run_sh" --image min pi
  )
  expect_status 0 "tokenless agent pack runs"
  contains 'instance=default image=pi-min:local pack=min' "$(e)" "normal run names the instance and pack"
  contains 'capabilities=netlock,pi egress=standard model_url=openrouter' "$(e)" "normal run names the capabilities and route"
  log_lacks "--env-file" "tokenless run does not mount pi.env"
  [ -e "$cfg/pi.env" ] && fail "stale pi.env was not removed" || pass
}

case_tokenless_check() {
  new_case tokenlesscheck
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$cfg/env"
  chmod 600 "$cfg/env"
  (
    cd "$t/project" || exit 1
    run_it env HOME="$home" PI_ENV_FILE="$cfg/env" \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$run_sh" --image min check owner/repo
  )
  expect_status 0 "tokenless check succeeds without gh or zig"
  contains 'image=pi-min:local pack=min' "$(e)" "check names the image it verifies"
  log_lacks "--env-file" "tokenless check does not mount pi.env"
  contains 'image      min (pi-min:local)' "$(o)" "check starts with the config summary"
  contains 'flag' "$(o)" "check names the image's source"
}

case_pack_missing_pi() {
  new_case packmissing
  image_json "$pi_now" "zig,zigpeek,enforcer,nvim,zls" > "$world/images/pi-editor_local.json"
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$cfg/env"
  chmod 600 "$cfg/env"
  (
    cd "$t/project" || exit 1
    run_it env HOME="$home" PI_ENV_FILE="$cfg/env" \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$run_sh" --image editor pi
  )
  expect_status 1 "normal mode refuses an image without Pi"
  contains "lacks capability 'pi'" "$(e)" "missing capability is named"
  log_lacks "run --" "missing capability never starts a container"
}

# ---------------------------------------------------------------- egress mode
# --allow-egress swaps the locked network and proxy for the container's default
# network, and passes the real OpenRouter key in a private env file. It must not
# create a network, build a proxy, or leak the key into argv.
case_egress_run() {
  new_case egress
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --allow-egress pi
  )
  expect_status 0 "egress run succeeds without a proxy or locked network"
  log_has "run --rm -i --init --network default" "egress uses the default network"
  log_lacks "pi-locked" "egress never names the locked network"
  log_lacks "network create" "egress creates no host-only network"
  log_lacks "build -t pi-proxy:local" "egress builds no proxy image"
  log_lacks "exec pi-proxy" "egress does not ask the proxy for an address"
  log_lacks "HTTP_PROXY=" "egress sets no proxy variables"
  log_lacks "/etc/pi-proxy-ca" "egress mounts no CA"
  log_has "private/egress.env" "egress passes its private env file"
  contains 'mode=allow-egress' "$(e)" "egress announces the mode"
  contains 'the container gets the real OPENROUTER_API_KEY' "$(e)" "egress warns about the key"
  [ -f "$cfg/private/egress.env" ] && pass || fail "egress.env was not written"
  local mode
  mode=$(stat -Lc %a "$cfg/private/egress.env" 2>/dev/null || stat -Lf %Lp "$cfg/private/egress.env")
  eq 600 "$mode" "egress.env is mode 600"
  contains 'OPENROUTER_API_KEY=sk-or-v1-real' "$(cat "$cfg/private/egress.env")" "egress.env has the real key"
  contains 'GITHUB_TOKEN=ghp_test' "$(cat "$cfg/private/egress.env")" "egress.env has the filtered token"
  not_contains OPENROUTER_API_KEY "$(cat "$cfg/pi.env")" "pi.env still omits the key"
  log_lacks "OPENROUTER_API_KEY=sk-or-v1-real" "real key never appears in argv"
}

case_egress_clone() {
  new_case egressclone
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --allow-egress --clone owner/repo true
  )
  expect_status 0 "egress clone succeeds"
  log_has "run --rm -i --init --network default" "egress clone keeps the default network"
  log_has "pi-clone_default_owner-repo-" "egress clone volume named"
  log_has "PI_CLONE=owner/repo" "egress clone target passed"
  log_has "-w /work" "egress clone workdir set"
}

case_egress_refusals() {
  new_case egressrefuse
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  for cmd in check proxy proxy-stop; do
    (
      cd "$t/project" || exit 1
      pi "$run_sh" --allow-egress "$cmd"
    )
    expect_status 2 "egress refuses $cmd"
    contains "has no proxy or locked network to $cmd" "$(e)" "$cmd refusal names the reason"
  done
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --allow-egress --manual
  )
  expect_status 2 "egress refuses --manual"
  contains 'use --manual alone' "$(e)" "--manual conflict is explained"
  log_lacks "run --" "egress refusals start no container"
  log_lacks "volume create" "egress refusals create no volume"
}

case_egress_requires_key() {
  new_case egresskey
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  printf 'GITHUB_TOKEN=ghp_test\n' > "$cfg/env"
  chmod 600 "$cfg/env"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --allow-egress pi
  )
  expect_status 1 "egress requires the OpenRouter key"
  contains 'set OPENROUTER_API_KEY' "$(e)" "egress names the missing key"
  log_lacks "run --" "missing key starts no container"
  [ -e "$cfg/private/egress.env" ] && fail "egress.env was written without a key" || pass
}

# ------------------------------------------------------ network shape guards
case_network_nat_refused() {
  new_case nat
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  network_json "192.168.64.0/24" nat > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  expect_status 1 "NAT network is refused"
  contains 'not in host-only mode' "$(e)" "refusal names the reason"
  log_lacks "run --rm" "no container run after refusal"
}

case_network_escaped_subnet() {
  new_case escaped
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0\/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  expect_status 0 "escaped subnet still matches after normalisation"
  log_has "run --rm -i --init --network pi-locked" "run reached after escaped subnet check"
  not_contains 'does not use' "$(e)" "no subnet mismatch reported"
}

# ------------------------------------------------------------- manual + clone
case_manual_clone() {
  new_case manual
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  rm -f "$cfg/env"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --manual --clone owner/repo true
  )
  expect_status 0 "manual clone succeeds"
  contains 'image=pi-full:local pack=full capabilities=enforcer,netlock,pi,gh' "$(e)" "manual run announces the capabilities"
  log_has "pi-clone_default_owner-repo-" "clone volume named"
  log_has "PI_CLONE=owner/repo" "clone target passed"
  log_has "-w /work" "clone workdir set"
  log_has "ZIG_LOCAL_CACHE_DIR=/root/.cache/zig-local/" "zig local cache redirected"
  log_has "/root/.config/nvim" "nvim config mounted"
  log_lacks "--env-file" "no pi.env mounted when absent"
  [ -f "$cfg/nvim/init.lua" ] && pass || fail "nvim init.lua was not seeded"
}

case_manual_clone_env() {
  new_case manualenv
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --manual --clone owner/repo true
  )
  expect_status 0 "manual clone with env succeeds"
  log_has "--env-file" "manual clone mounts filtered env when present"
  [ -f "$cfg/pi.env" ] && pass || fail "manual clone did not write pi.env"
}

case_manual_clone_env_mode() {
  new_case manualenvmode
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  chmod 644 "$cfg/env"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --manual --clone owner/repo true
  )
  expect_status 1 "manual clone refuses an insecure env file"
  contains 'must be mode 600' "$(e)" "manual clone names the mode problem"
  log_lacks 'run --' "insecure env file never starts a container"
}

# ------------------------------------------------------------ clear.sh list
case_clear_list() {
  new_case list
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  printf 'pi-agent-home\npi-agent-work\npi-clone_work_owner-repo-abcdef12\n' > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  vol_json pi-agent-work agent work "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-work.json"
  vol_json pi-clone_work_owner-repo-abcdef12 clone work "$cfg" "$cfg/settings.json" owner/repo \
    > "$world/volumes/pi-clone_work_owner-repo-abcdef12.json"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" list
  expect_status 0 "clear.sh list succeeds"
  contains "current profile: default ($scfg)" "$(o)" "profile header"
  contains 'pi-agent-home' "$(o)" "default agent volume listed"
  contains 'pi-agent-work' "$(o)" "named agent volume listed"
  contains 'pi-clone_work_owner-repo-abcdef12' "$(o)" "clone volume listed"
  contains 'owner/repo' "$(o)" "clone repo label shown"
  contains "$scfg/settings.json" "$(o)" "settings path shown"
  not_contains "$home/" "$(o)" "list shows no path below the home folder in full"
}

# `container` can be on PATH while the runtime is stopped. Volume listing then
# fails, and an empty list would read as "no instances".
case_clear_list_runtime_down() {
  new_case listdown
  mkdir -p "$world/fail"
  : > "$world/fail/volume.list"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" list
  expect_status 1 "clear.sh list fails when the runtime does not answer"
  contains 'start the container system' "$(e)" "runtime failure names the fix"
  not_contains 'current profile' "$(o)" "no headers for an unanswered runtime"
}

# An agent volume with no pi.profile/pi.config/pi.settings labels. Listing it
# from another profile must not claim that profile's settings file.
case_clear_list_unlabelled_profile() {
  new_case unlabelledlist
  printf 'pi-agent-home\n' > "$world/volumes.list"
  printf '[{"id":"pi-agent-home","configuration":{"name":"pi-agent-home","labels":{"pi.managed":"true","pi.instance":"default","pi.kind":"agent"}}}]' \
    > "$world/volumes/pi-agent-home.json"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$t/other" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" list
  expect_status 0 "clear.sh list tolerates a volume without profile labels"
  row=$(printf '%s\n' "$(o)" | grep 'pi-agent-home' | head -n 1)
  contains 'pi-agent-home' "$row" "volume without profile labels listed"
  eq "-" "$(printf '%s\n' "$row" | awk '{print $NF}')" "volume without profile labels shows no settings file"
  not_contains "$t/other/settings.json" "$row" "volume does not borrow the listing profile"
}

# ---------------------------------------------------- clear.sh save + nuke agent
case_nuke_agent() {
  new_case nukeagent
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  printf 'pi-agent-home\n' > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  mkdir -p "$t/stream/sessions"
  printf '{"session":1}\n' > "$t/stream/sessions/a.jsonl"
  tar -C "$t/stream" -cf "$t/stream.tar" sessions
  cp "$t/stream.tar" "$world/run.stdout"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" nuke agent --yes
  expect_status 0 "nuke agent succeeds"
  log_has "volume delete pi-agent-home" "agent volume deleted"
  if find "$t/backups" -name a.jsonl -type f 2>/dev/null | grep -q .; then
    pass
  else
    fail "session backup was not extracted"
  fi
}

# The shared agent image can be gone -- `nuke all` deletes it -- and cleanup must
# still work. The volume goes without a backup, and the run says so.
case_nuke_agent_without_image() {
  new_case nukeagentnoimage
  printf 'pi-agent-home\n' > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" nuke agent --yes
  expect_status 0 "nuke agent succeeds without the agent image"
  log_has "volume delete pi-agent-home" "agent volume deleted without the image"
  contains 'without a session backup' "$(o)" "skipped backup is reported"
  log_lacks 'run --rm' "no backup container runs without the image"
}

# ------------------------------------------------ clear.sh export + import
case_export_import() {
  new_case exportimport
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  printf 'pi-agent-home\npi-clone_default_owner-repo-abcdef12\nother\n' > "$world/volumes.list"
  vol_json pi-agent-home agent default "$home/.config/pi-container" "$home/.config/pi-container/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  vol_json pi-clone_default_owner-repo-abcdef12 clone default "$cfg" "$cfg/settings.json" owner/repo \
    > "$world/volumes/pi-clone_default_owner-repo-abcdef12.json"
  printf '[{"id":"other","configuration":{"name":"other","labels":{}}}]' > "$world/volumes/other.json"
  mkdir -p "$t/stream/sessions"
  printf '{"session":1}\n' > "$t/stream/sessions/a.jsonl"
  tar -C "$t/stream" -cf "$world/run.stdout" sessions
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" export "$t/exp"
  expect_status 0 "export succeeds"
  log_has "run --rm --user 0 -v pi-agent-home:/v:ro pi-full:local tar -C /v --numeric-owner --exclude=./auth.json -cf - ." "export tars the agent volume as root without auth.json"
  log_lacks "other:/v" "unmanaged volume is not exported"
  eq agent "$(jq -r '."pi.kind"' "$t/exp/pi-agent-home.labels.json" 2>/dev/null)" "agent labels saved"
  eq owner/repo "$(jq -r '."pi.repo"' "$t/exp/pi-clone_default_owner-repo-abcdef12.labels.json" 2>/dev/null)" "clone repo label saved"
  contains 'sessions/a.jsonl' "$(tar -tf "$t/exp/pi-agent-home.tar" 2>/dev/null)" "volume contents saved"
  contains 'left out: ./auth.json' "$(o)" "export names what it left out"

  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" import "$t/exp" --yes
  expect_status 1 "import refuses volumes that exist"
  contains 'already exists' "$(e)" "import names the existing volume"
  log_lacks "volume create" "refused import creates nothing"

  printf 'other\n' > "$world/volumes.list"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" import "$t/exp" --yes
  expect_status 0 "import succeeds"
  log_has "--label pi.kind=agent" "agent kind label restored"
  log_has "--label pi.repo=owner/repo" "clone repo label restored"
  log_has "--label pi.config=$home/.pic/config --label" "v7 config label points at ~/.pic/config"
  log_has "--label pi.settings=$home/.pic/config/settings.json" "v7 settings label points at ~/.pic/config"
  log_lacks "pi.config=$home/.config/pi-container" "no v7 path survives the import"
  log_has "--label pi.config=$cfg" "config label restored"
  log_has "pi-clone_default_owner-repo-abcdef12" "clone volume created"
  log_has "run --rm -i --user 0 -v pi-agent-home:/v pi-full:local tar -C /v --numeric-owner -xf -" "agent volume restored as root"
}

# ------------------------------------------------ clear.sh nuke clones scoped
case_nuke_clones_scoped() {
  new_case nukeclones
  printf 'pi-clone_work_owner-repo-abcdef12\npi-clone_other_owner-repo-12345678\npi-clone_unmanaged_owner-repo-abcdef12\n' > "$world/volumes.list"
  vol_json pi-clone_work_owner-repo-abcdef12 clone work "$cfg" "$cfg/settings.json" owner/repo \
    > "$world/volumes/pi-clone_work_owner-repo-abcdef12.json"
  vol_json pi-clone_other_owner-repo-12345678 clone other "$cfg" "$cfg/settings.json" owner/repo \
    > "$world/volumes/pi-clone_other_owner-repo-12345678.json"
  vol_json pi-clone_unmanaged_owner-repo-abcdef12 clone work "$cfg" "$cfg/settings.json" owner/repo default false \
    > "$world/volumes/pi-clone_unmanaged_owner-repo-abcdef12.json"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" nuke clones --instance work --yes
  expect_status 0 "nuke clones succeeds"
  log_has "volume delete pi-clone_work" "work clone deleted"
  log_lacks "volume delete pi-clone_other" "other clone kept"
  log_lacks "volume delete pi-clone_unmanaged" "unmanaged clone kept"
  not_contains 'pi-clone_other' "$(o)" "other clone not listed for deletion"
  not_contains 'pi-clone_unmanaged' "$(o)" "unmanaged clone not listed for deletion"
}

# ---------------------------------------------- clear.sh list marks a dead profile
# A profile whose config dir is gone still owns a proxy, a network, an image, and
# volumes. list flags it so `nuke profile` has a visible target.
case_clear_list_dead_profile() {
  new_case listdead
  deadcfg="$t/deadcfg"
  id=$(. "$root/names.sh"; pi_profile_id "$deadcfg")
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  printf 'pi-agent-home\npi-agent-%s-work\n' "$id" > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  vol_json "pi-agent-$id-work" agent work "$deadcfg" "$deadcfg/settings.json" "" "$id" \
    > "$world/volumes/pi-agent-$id-work.json"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" list
  expect_status 0 "list succeeds with a dead profile present"
  dead_row=$(printf '%s\n' "$(o)" | grep "pi-agent-$id-work" | head -n 1)
  live_row=$(printf '%s\n' "$(o)" | grep 'pi-agent-home' | head -n 1)
  contains '(missing)' "$dead_row" "dead profile settings are marked missing"
  not_contains '(missing)' "$live_row" "live profile is not marked missing"
}

# ---------------------------------------------------- clear.sh nuke profile
# One command retires a profile: every instance's agent volume, its clone
# volumes, its proxy, network, and proxy image. The shared agent image, the
# builder cache, and other profiles stay; the config dir stays.
case_nuke_profile() {
  new_case nukeprofile
  deadcfg="$t/deadcfg"
  id=$(. "$root/names.sh"; pi_profile_id "$deadcfg")
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy-${id}_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked-$id.json"
  printf 'pi-locked-%s\n' "$id" > "$world/networks.list"
  proxy_running_json | sed "s/pi-proxy/pi-proxy-$id/g" > "$world/containers/pi-proxy-$id.json"
  printf 'pi-agent-home\npi-agent-%s-work\npi-agent-%s-other\npi-clone_%s_work_owner-repo-abcdef12\n' \
    "$id" "$id" "$id" > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  vol_json "pi-agent-$id-work" agent work "$deadcfg" "$deadcfg/settings.json" "" "$id" \
    > "$world/volumes/pi-agent-$id-work.json"
  vol_json "pi-agent-$id-other" agent other "$deadcfg" "$deadcfg/settings.json" "" "$id" \
    > "$world/volumes/pi-agent-$id-other.json"
  vol_json "pi-clone_${id}_work_owner-repo-abcdef12" clone work "$deadcfg" "$deadcfg/settings.json" \
    owner/repo "$id" > "$world/volumes/pi-clone_${id}_work_owner-repo-abcdef12.json"
  mkdir -p "$t/stream/sessions"
  printf '{"session":1}\n' > "$t/stream/sessions/a.jsonl"
  tar -C "$t/stream" -cf "$t/stream.tar" sessions
  cp "$t/stream.tar" "$world/run.stdout"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$deadcfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" nuke profile --yes
  expect_status 0 "nuke profile succeeds"
  log_has "volume delete pi-agent-$id-work" "work agent volume deleted"
  log_has "volume delete pi-agent-$id-other" "other agent volume deleted"
  log_has "volume delete pi-clone_${id}_work_owner-repo-abcdef12" "clone volume deleted"
  log_has "delete --force pi-proxy-$id" "profile proxy deleted"
  log_has "network delete pi-locked-$id" "profile network deleted"
  log_has "image delete pi-proxy-${id}:local" "profile proxy image deleted"
  log_lacks "volume delete pi-agent-home" "another profile's agent volume kept"
  log_lacks_line "CALL delete --force pi-proxy" "the default profile's proxy kept"
  log_lacks_line "CALL network delete pi-locked" "the default profile's network kept"
  log_lacks "image delete pi-full:local" "the shared agent image kept"
  log_lacks "builder delete" "the builder cache kept"
  contains "kept: $deadcfg" "$(o)" "config dir reported as kept"
  [ -d "$deadcfg" ] && fail "nuke profile must not create the config dir" || pass
  find "$t/backups" -name a.jsonl -type f 2>/dev/null | grep -q . && pass || fail "sessions were not backed up"
}

# --instance is parsed before dispatch, so `nuke profile` and `nuke all` must refuse it rather
# than silently deleting every instance in the profile.
case_nuke_profile_rejects_instance() {
  local target
  for target in profile all; do
    new_case "nuke${target}inst"
    printf 'pi-agent-home\n' > "$world/volumes.list"
    vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
      > "$world/volumes/pi-agent-home.json"
    run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$clear_sh" nuke "$target" --instance work --yes
    expect_status 1 "nuke $target rejects --instance"
    contains 'drop --instance' "$(e)" "nuke $target: the refusal explains the flag"
    log_lacks 'volume delete' "nuke $target: nothing is deleted"
    log_lacks 'delete --force' "nuke $target: the proxy stays"
  done
}

# --------------------------------------------------------------- mount guards
case_mount_guards() {
  new_case guards
  mkdir -p "$home/.ssh" "$t/cfg2"

  (
    cd "$home" || exit 1
    run_it env HOME="$home" PI_CONFIG_DIR="$cfg" CONTAINER_CLI="$fake" \
      FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" pi
  )
  expect_status 1 "refuses to mount home"
  contains 'must not overlap' "$(e)" "home overlaps the default config"

  (
    cd "$t" || exit 1
    run_it env HOME="$home" PI_CONFIG_DIR="$cfg" CONTAINER_CLI="$fake" \
      FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" pi
  )
  expect_status 1 "refuses to mount an ancestor of home"
  contains 'must not overlap' "$(e)" "ancestor overlaps the default config"

  (
    cd "$home/.ssh" || exit 1
    run_it env HOME="$home" PI_CONFIG_DIR="$cfg" CONTAINER_CLI="$fake" \
      FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" pi
  )
  expect_status 1 "refuses to mount a secrets directory"
  contains 'overlaps secrets' "$(e)" "secrets refusal message"

  (
    cd "$t/cfg2" || exit 1
    run_it env HOME="$home" PI_CONFIG_DIR="$t/cfg2" CONTAINER_CLI="$fake" \
      FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" pi
  )
  expect_status 1 "refuses to mount the config directory"
  contains 'must not overlap' "$(e)" "config overlap message"

  mkdir -p "$t/ok"
  (
    cd "$t/ok" || exit 1
    run_it env HOME="$home" PI_CONFIG_DIR="$cfg" PI_ENV_FILE="$t/missing" \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$run_sh" pi
  )
  expect_status 1 "valid project stops at the env file"
  contains "set OPENROUTER_API_KEY in $t/missing (mode 600)" "$(e)" "env file error proves the guard passed"
}

# proxy.py publishes proxy.addr once, at start. A running proxy without it
# (deleted by hand, or by a test that leaked into a real profile) must be
# restarted, not waited on for the full PI_PROXY_WAIT.
case_proxy_running_no_addr() {
  new_case noaddr
  fleet_world
  rm -f "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    run_it env HOME="$home" PI_ENV_FILE="$cfg/env" PI_PROXY_WAIT=1 \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
      bash "$run_sh" true
  )
  contains "pi-proxy is running but published no address; restarting it" "$(e)" "missing address explained"
  log_has "CALL stop pi-proxy" "proxy stopped"
  log_has "CALL start pi-proxy" "proxy started again"
  local stop_line start_line
  stop_line=$(grep -n '^CALL stop pi-proxy$' "$logfile" | head -n 1 | cut -d: -f1)
  start_line=$(grep -n '^CALL start pi-proxy$' "$logfile" | head -n 1 | cut -d: -f1)
  [ "${stop_line:-0}" -gt 0 ] && [ "$stop_line" -lt "${start_line:-0}" ] && pass || fail "stop comes before start"
  # The fake never publishes an address, so the run then fails, saying so.
  expect_status 1 "fake proxy publishes nothing"
  contains "did not report an address" "$(e)" "a proxy that still publishes nothing is reported"
}

# ------------------------------------------------------------- egress lock
# Normal mode, check, and fleet turns start with NET_ADMIN and run
# lib/netlock.sh as the outermost command, so the lock is in place before
# prep, the clone, or the command runs. --manual and --allow-egress are
# unsandboxed and get neither.
run_line() { grep '^CALL run ' "$logfile" | tail -n 1; }
expect_locked() { # label
  local line lock_at prep_at
  line=$(run_line)
  contains "--cap-add NET_ADMIN" "$line" "$1: NET_ADMIN added"
  contains " netlock 172.30.240.2 8888 bash -c " "$line" "$1: lock gets the proxy address and port"
  contains "setpriv --bounding-set=-net_admin,-net_raw" "$line" "$1: lock drops NET_ADMIN and NET_RAW"
  lock_at=${line%%netlock 172.30.240.2*}
  prep_at=${line%% prep *}
  [ "${#lock_at}" -lt "${#prep_at}" ] && pass || fail "$1: lock is outside prep"
  contains "pi-full:local bash -c " "$line" "$1: the image's command is the lock script"
}
expect_unlocked() { # label
  local line
  line=$(run_line)
  [ -n "$line" ] && pass || fail "$1: no run"
  not_contains "NET_ADMIN" "$line" "$1: no NET_ADMIN"
  not_contains " netlock " "$line" "$1: no lock"
}

case_netlock_modes() {
  new_case netlock
  fleet_world
  local st
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "locked normal run"
  expect_locked "normal"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" check owner/repo)
  expect_status 0 "locked check"
  expect_locked "check"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --fleet-state "$st" --clone owner/repo pi --mode json)
  expect_status 0 "locked fleet turn"
  expect_locked "fleet turn"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --clone owner/repo true)
  expect_status 0 "locked clone run"
  expect_locked "clone"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --manual true)
  expect_status 0 "manual run"
  expect_unlocked "manual"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --allow-egress true)
  expect_status 0 "egress run"
  expect_unlocked "egress"
}

# An image that declares capabilities but not netlock has no iptables, so
# the locked modes refuse it before any container starts. Egress and manual
# modes have no lock and still run it.
case_netlock_capability() {
  new_case netlockcap
  fleet_world
  image_json "$pi_now" "zig,zigpeek,enforcer,pi,gh" "$hash_full" > "$world/images/pi-full_local.json"
  local st cmd
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  for cmd in "pi" "check owner/repo" "--fleet-state $st pi"; do
    : > "$logfile"
    # shellcheck disable=SC2086
    (cd "$t/project" && pi "$run_sh" $cmd)
    expect_status 1 "no netlock: $cmd refused"
    contains "lacks capability 'netlock'" "$(e)" "no netlock: $cmd names the capability"
    log_lacks "CALL run " "no netlock: $cmd starts no container"
  done
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --allow-egress true)
  expect_status 0 "no netlock: egress still runs"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --manual true)
  expect_status 0 "no netlock: manual still runs"
}

# -------------------------------------------------------------- fleet state
fleet_world() {
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
}

case_fleet_state() {
  new_case fleet
  fleet_world
  local st
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --fleet-state "$st" --clone owner/repo pi --mode json
  )
  expect_status 0 "fleet turn starts"
  log_has "run --rm -i --init --network pi-locked" "fleet turn uses the locked network"
  log_has "OPENROUTER_API_KEY=sk-or-v1-placeholder" "fleet turn gets the placeholder key"
  log_has "HTTPS_PROXY=http://172.30.240.2:" "fleet turn goes through the proxy"
  log_has "-v $st:$st " "state dir mounted read-write at the same path"
  log_has "FLEET_STATE=$st" "state dir named inside"
  log_has "PI_CODING_AGENT_DIR=/root/.pi/agent " "agent dir stays at the default path"
  log_has "$cfg/settings.json:/root/.pi/agent/settings.json:ro" "settings still read-only"
  log_has "PI_CLONE=owner/repo" "clone target passed"
  log_has "-w /work" "clone lands on the container's disk"
  log_has "pi --mode json" "command passed through"
  log_lacks "volume create" "no volume created for a fleet turn"
  log_lacks ":/root/.pi/agent " "no agent volume mounted"
  log_lacks ":/work " "no clone volume mounted"
  not_contains " -t " "$(grep '^CALL run ' "$logfile")" "no terminal for a headless turn"
  log_lacks "sk-or-v1-real" "real key never appears in argv"
  log_lacks "-v $t/project:" "current folder is not mounted"
  log_lacks "--name" "an unnamed fleet turn gets no container name"

  : > "$logfile"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --fleet-state "$st" --fleet-name fleet-s1 pi --mode json
  )
  expect_status 0 "named fleet turn starts"
  log_has "CALL delete --force fleet-s1" "a leftover container of the name is removed first"
  log_has "--name fleet-s1 " "the turn's container is named"
  local del_line run_line
  del_line=$(grep -n 'CALL delete --force fleet-s1' "$logfile" | head -n 1 | cut -d: -f1)
  run_line=$(grep -n '^CALL run ' "$logfile" | head -n 1 | cut -d: -f1)
  [ "${del_line:-0}" -gt 0 ] && [ "$del_line" -lt "${run_line:-0}" ] && pass || fail "delete comes before run"

  : > "$logfile"
  mkdir -p "$t/outside" "$home/.pic/fleet/sessions/s2"
  ln -s "$t/outside" "$home/.pic/fleet/sessions/s2/state"
  ln -s "$t/outside" "$t/link"
  local bad
  for bad in "$t/outside" "$home/.pic/fleet/sessions" "$home/.pic/fleet/sessions/s2/state" "$home/.pic/fleet/sessions/../../outside" \
             "$home/.pic/fleet/sessions/missing" "relative/path"; do
    (
      cd "$t/project" || exit 1
      pi "$run_sh" --fleet-state "$bad" pi
    )
    expect_status 1 "refuses --fleet-state $bad"
  done
  for bad in "--allow-egress --fleet-state $st pi" "--manual --fleet-state $st bash" "--fleet-state $st check" "--fleet-state $st" \
             "--fleet-name fleet-s1 pi" "--fleet-state $st --fleet-name Bad pi" "--fleet-state $st --fleet-name s1 pi"; do
    (
      cd "$t/project" || exit 1
      # shellcheck disable=SC2086
      pi "$run_sh" $bad
    )
    expect_status 2 "refuses run.sh $bad"
  done
  log_lacks "run --" "refused fleet turns start no container"
}

# ------------------------------------------------------------- pi-ctr --stop
# fleetd runs `pi-ctr --stop` for a turn whose fleetd died. It must succeed
# only when the container is confirmed gone.
case_pi_ctr_stop() {
  new_case pictrstop
  stop() { run_it env FLEET_SID="$1" CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" FAKE_CONTAINER_DELETE_REMOVES=1 \
    bash "$root/pi-ctr" --stop; }
  printf '[{"id":"fleet-s1","status":{"state":"running"}}]' > "$world/containers/fleet-s1.json"
  stop s1
  expect_status 0 "stops a leftover turn container"
  [ ! -e "$world/containers/fleet-s1.json" ] && pass || fail "the container is gone"
  log_has "CALL delete --force fleet-s1" "deleted by name"
  stop s1
  expect_status 0 "nothing to stop is success"
  printf '[{"id":"fleet-s2","status":{"state":"running"}}]' > "$world/containers/fleet-s2.json"
  mkdir -p "$world/fail" && touch "$world/fail/delete"
  stop s2
  expect_status 1 "a delete that leaves the container fails"
  rm "$world/fail/delete"
  touch "$world/fail/system"
  rm -f "$world/containers/fleet-s2.json"
  stop s2
  expect_status 1 "a container system that does not answer fails, not success"
  rm "$world/fail/system"
  stop ''
  expect_status 2 "needs FLEET_SID"
  stop 'BAD;x'
  expect_status 2 "refuses a bad FLEET_SID"
  # A turn never holds a provider's key; the placeholders are fine.
  local k
  for k in OPENROUTER_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY; do
    run_it env "$k=real" FLEET_STATE="$t" PI_CTR_HOME="$home" CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" \
      FAKE_CONTAINER_LOG="$logfile" bash "$root/pi-ctr" pi -p
    expect_status 2 "pi-ctr refuses a real $k"
    contains "refusing to run with a real $k" "$(e)" "pi-ctr names $k"
  done
  : > "$logfile"
  run_it env OPENROUTER_API_KEY=sk-or-v1-placeholder ANTHROPIC_API_KEY=pi-proxy-placeholder FLEET_STATE="$t/none" PI_CTR_HOME="$home" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$root/pi-ctr" pi -p
  not_contains "refusing to run with a real" "$(e)" "pi-ctr takes the placeholders"
}

# --------------------------------------------- proxy container unknown state
case_proxy_unknown_state() {
  new_case proxyunknown
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  expect_status 0 "first run establishes the proxy stamp"

  # The container still exists, but inspect no longer exposes a state. That is
  # "unknown", not "absent": run.sh must delete it before creating a new one.
  printf '[{"id":"pi-proxy","configuration":{"name":"pi-proxy"}}]' \
    > "$world/containers/pi-proxy.json"
  : > "$logfile"
  export PI_PROXY_WAIT=0
  (
    cd "$t/project" || exit 1
    pi "$run_sh" pi
  )
  unset PI_PROXY_WAIT
  expect_status 1 "unknown proxy state does not reuse the container"
  log_has "delete --force pi-proxy" "unknown proxy state is recreated"
  contains 'did not report an address' "$(e)" "failure is the address wait, not a name collision"
}

# ------------------------------------------------ option and help guards
case_option_guards() {
  new_case optionguards
  (
    cd "$t/project" || exit 1
    pi "$run_sh" --bogus
  )
  expect_status 2 "unknown option rejected"
  contains 'unknown option' "$(e)" "unknown option message"
  log_lacks "network create" "unknown option has no side effects"
  log_lacks "run --" "unknown option does not start a container"

  (
    cd "$t/project" || exit 1
    pi "$run_sh" --manual --bogus
  )
  expect_status 2 "manual unknown option rejected"
  log_lacks "run --" "manual unknown option does not start a container"

  run_it env HOME="$home" PI_ENV_FILE="$cfg/env" PI_PROXY_PORT=abc PI_INSTANCE='Bad Name' \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$run_sh" --help
  expect_status 0 "help works before validation"
  contains 'Run Pi inside' "$(o)" "help text shown"
  contains '[COMMAND [ARG...]]' "$(o)" "help documents normal-mode commands"
  contains '--image PACK' "$(o)" "help documents the image flag"
  contains 'PI_IMAGE, PI_EGRESS, PI_MODEL_URL' "$(o)" "help documents the config env vars"
  contains 'zigpeek), or that records no source hash, is refused' "$(o)" "help names both stale-image refusals"
  contains 'machine.env, for this Mac, must be yours and not
writable by group or others' "$(o)" "help documents who may write machine.env"
  log_lacks "network create" "help has no side effects"
}

# ------------------------------------------------------- clear.sh nuke all
# nuke all is nuke profile plus the shared agent image and the builder cache;
# a failed builder delete is reported and does not stop it.
case_nuke_all() {
  new_case nukeall
  local work clone
  work=$(. "$root/names.sh"; pi_agent_volume work "$cfg")
  clone=$(. "$root/names.sh"; pi_clone_volume work owner/repo "$cfg")
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf 'pi-agent-home\n%s\n%s\npi-agent-x1-home\n' "$work" "$clone" > "$world/volumes.list"
  vol_json pi-agent-home agent default "$cfg" "$cfg/settings.json" \
    > "$world/volumes/pi-agent-home.json"
  vol_json "$work" agent work "$cfg" "$cfg/settings.json" > "$world/volumes/$work.json"
  vol_json "$clone" clone work "$cfg" "$cfg/settings.json" owner/repo > "$world/volumes/$clone.json"
  vol_json pi-agent-x1-home agent default "$t/othercfg" "$t/othercfg/settings.json" "" x1 \
    > "$world/volumes/pi-agent-x1-home.json"
  mkdir -p "$world/fail"; : > "$world/fail/builder"
  mkdir -p "$t/stream/sessions"
  printf '{"session":1}\n' > "$t/stream/sessions/a.jsonl"
  tar -C "$t/stream" -cf "$t/stream.tar" sessions
  cp "$t/stream.tar" "$world/run.stdout"
  run_it env -u PI_CONFIG_DIR HOME="$home" PI_CONFIG_DIR="$cfg" PI_BACKUP_DIR="$t/backups" \
    CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" \
    bash "$clear_sh" nuke all --yes
  expect_status 0 "nuke all continues when builder delete fails"
  contains 'builder cache: delete failed' "$(o)" "builder failure reported"
  not_contains 'deleted: builder cache' "$(o)" "builder failure is not reported as deleted"
  log_has "volume delete pi-agent-home" "default agent volume deleted"
  log_has "volume delete $work" "every instance's agent volume deleted"
  log_has "volume delete $clone" "the profile's clone volumes deleted"
  log_lacks "volume delete pi-agent-x1-home" "another profile's agent volume kept"
  log_has "delete --force pi-proxy" "profile proxy deleted"
  log_has "network delete pi-locked" "profile network deleted"
  log_has "image delete pi-proxy:local" "profile proxy image deleted"
  log_has "image delete pi-full:local" "the agent image deleted"
  contains "rebuild the agent image" "$(o)" "rebuild hint printed"
  find "$t/backups" -name a.jsonl -type f 2>/dev/null | grep -q . && pass || fail "sessions were not backed up"
}

# ------------------------------------------------ model_url (local model)
# Host side of the default container network, which model_url's gateway names.
default_network_json() {
  printf '[{"configuration":{"name":"default","mode":"nat"},"id":"default","status":{"ipv4Gateway":"192.168.64.1","ipv4Subnet":"192.168.64.0/24"}}]'
}

case_model_url() {
  new_case modelurl
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  default_network_json > "$world/networks/default.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "run with the default model_url"
  contains 'egress=standard model_url=openrouter' "$(e)" "default route announced"
  : > "$logfile"
  case_env="PI_MODEL_URL=http://gateway:8090"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "run with model_url from PI_MODEL_URL"
  contains 'egress=standard model_url=http://gateway:8090' "$(e)" "env model_url announced"
  log_has "network inspect default" "gateway is read from the default network"
  log_has "delete --force pi-proxy" "changing model_url recreates the proxy"
  log_lacks "build -t pi-proxy" "changing model_url does not rebuild the image"
  log_has "run --rm -i --init --network pi-locked" "Pi still runs on the locked network"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  log_lacks "delete --force pi-proxy" "same model_url keeps the proxy"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --model-url openrouter pi)
  expect_status 0 "flag overrides PI_MODEL_URL"
  contains 'model_url=openrouter' "$(e)" "flag model_url announced"
  log_has "delete --force pi-proxy" "flag model_url recreates the proxy"
  # Absent proxy: the new one gets the route. The fake publishes no
  # address, so the run then fails on the address wait.
  rm -f "$world/containers/pi-proxy.json"
  : > "$logfile"
  (cd "$t/project" && export PI_PROXY_WAIT=0 && pi "$run_sh" --model-url http://10.0.0.5:8000 pi)
  log_has "-e PI_PROXY_MODEL_HOST=10.0.0.5 -e PI_PROXY_MODEL_PORT=8000 -v" "an IPv4 model_url reaches the proxy"
  log_has '-e PI_PROXY_EGRESS=standard -e PI_PROXY_TUNNEL=github.com\,api.github.com\,' "standard egress passes its profile"
  log_has "-e PI_PROXY_MODEL_RULE=any -e PI_PROXY_ROUTE=openrouter -e PI_PROXY_ROUTE_HOSTS=openrouter.ai\\,\\*.openrouter.ai -e PI_PROXY_KEY_NAME=OPENROUTER_API_KEY -e PI_PROXY_AUTH_HEADER=Authorization -e PI_PROXY_AUTH_PREFIX=Bearer\\  -e PI_PROXY_PLACEHOLDER=sk-or-v1-placeholder -e PI_PROXY_MODEL_HOST=10.0.0.5" "standard egress allows any model_url"
  : > "$logfile"
  (cd "$t/project" && export PI_PROXY_WAIT=0 && pi "$run_sh" pi)
  log_has "-e PI_PROXY_MODEL_HOST=192.168.64.1 -e PI_PROXY_MODEL_PORT=8090 -v" "gateway resolves to the default network's gateway"
  rm -f "$world/networks/default.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "gateway without a default network refused"
  contains "cannot resolve gateway in http://gateway:8090" "$(e)" "unresolved gateway named"
  log_lacks "CALL run" "unresolved gateway starts nothing"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --allow-egress pi)
  expect_status 2 "--allow-egress refuses an http model_url"
  contains "needs pi-proxy (pass --model-url with a provider, such as openrouter)" "$(e)" "--allow-egress model_url message"
  log_lacks "CALL run" "--allow-egress with model_url starts nothing"
}

# ------------------------------------------------- config file and commands
case_config_command() {
  new_case configcmd
  local json
  run_it env HOME="$home" CONTAINER_CLI=/nonexistent bash "$run_sh" config
  expect_status 0 "config needs no container runtime"
  not_contains "config.json" "$(o)" "config names no file"
  contains "image      full (pi-full:local)" "$(o)" "default image"
  contains "egress     standard" "$(o)" "default egress"
  contains "model_url  openrouter" "$(o)" "default model_url"
  contains "default" "$(o)" "default source"
  run_it env HOME="$home" CONTAINER_CLI=/nonexistent PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 \
    bash "$run_sh" --image zig config --json
  expect_status 0 "config --json"
  json=$(o)
  eq 1 "$(jq -r .v <<<"$json")" "json v"
  eq "zig pi-zig:local flag" "$(jq -r '"\(.image) \(.tag) \(.source.image)"' <<<"$json")" "flag image in json"
  eq "offline env http://gateway:8090 env" "$(jq -r '"\(.egress) \(.source.egress) \(.model_url) \(.source.model_url)"' <<<"$json")" "env egress and model_url in json"
  eq "false" "$(jq 'has("config")' <<<"$json")" "json names no file"
  run_it env HOME="$home" bash "$run_sh" config --yaml
  expect_status 2 "config refuses other arguments"
  run_it env HOME="$home" bash "$run_sh" --manual config
  expect_status 2 "config refuses run modes"
  local bad
  for bad in PI_IMAGE=agent PI_EGRESS=normal PI_MODEL_URL=https://gateway:8090 PI_EGRESS=offline; do
    run_it env HOME="$home" "$bad" CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" config
    expect_status 2 "config refuses [$bad]"
    contains "run.sh: " "$(e)" "config refusal is named [$bad]"
    : > "$logfile"
    case_env=$bad
    (cd "$t/project" && pi "$run_sh" pi)
    expect_status 2 "a run refuses [$bad]"
    log_lacks "CALL" "a bad config [$bad] touches no container"
  done
  case_env=""
  contains "openrouter is refused offline" "$(e)" "offline with the default model_url names why"
  for bad in "--image agent" "--image agent-min" "--egress normal" "--model-url https://gateway:8090" "--model-url http://gateway"; do
    # shellcheck disable=SC2086
    run_it env HOME="$home" bash "$run_sh" $bad config
    expect_status 2 "flag refused [$bad]"
  done
  run_it env HOME="$home" bash "$run_sh" --image
  expect_status 2 "--image needs a value"
}

case_images_command() {
  new_case imagescmd
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  PI_IMAGE=min pi "$run_sh" images
  expect_status 0 "images"
  local out
  out=$(o)
  contains "* min     pi-min:local     yes    netlock,pi" "$out" "min is built and effective"
  contains "  full    pi-full:local    no     enforcer,netlock,pi,gh" "$out" "full is not built"
  contains "  zig     pi-zig:local     no     zig,zigpeek,enforcer,netlock,pi,gh,nvim,zls" "$out" "zig listed"
  contains "  tools   pi-tools:local" "$out" "tools listed"
  contains "  editor  pi-editor:local" "$out" "editor listed"
  not_contains "agent" "$out" "no agent pack"
  contains "the effective image (env)" "$out" "the effective image's source"
  mkdir -p "$world/fail"
  : > "$world/fail/system"
  pi "$run_sh" images
  expect_status 0 "images with the runtime down"
  contains "pi-min:local     ?" "$(o)" "built is unknown when the runtime is down"
  contains "not answering" "$(e)" "runtime down is named"
}

# ------------------------------------------------------- min: no enforcer
# min records netlock and pi but not enforcer. Every locked mode still
# runs it; check gates its enforcer probe on the capability instead of
# refusing the image.
case_min() {
  new_case min
  fleet_world
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  local st cmd
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  for cmd in "pi" "check owner/repo" "--fleet-state $st --clone owner/repo pi --mode json"; do
    : > "$logfile"
    # shellcheck disable=SC2086
    (cd "$t/project" && run_it env HOME="$home" PI_ENV_FILE="$cfg/env" PI_IMAGE=min \
      CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" $cmd)
    expect_status 0 "min: $cmd runs"
    contains 'image=pi-min:local pack=min capabilities=netlock,pi' "$(e)" "min: $cmd announces the pack"
    not_contains "lacks capability" "$(e)" "min: $cmd refuses nothing"
    log_has "--cap-add NET_ADMIN" "min: $cmd runs behind the egress lock"
  done
}

# check's enforcer probe, run here: it trusts the image's capabilities.
case_enforcer_check_script() {
  new_case enforcercheck
  local script bin code out
  script=$(HOME="$home" PI_SOURCE_ONLY=1 bash -c '. "$1" && enforcer_check_script' _ "$run_sh")
  bash -n <(printf 's=0\n%s\n' "$script") && pass || fail "enforcer check script parses"
  bin="$t/bin"
  mkdir -p "$bin"
  printf '#!/bin/sh\n[ "$1" = hook ] || exit 1\ngrep -q ghp_ && exit 2\nexit 0\n' > "$bin/enforcer"
  chmod +x "$bin/enforcer"
  probe() { # PATH, [capabilities]
    code=0
    if [ $# -gt 1 ]; then
      out=$(env -i PATH="$1" PI_CONTAINER_CAPABILITIES="$2" bash -c "s=0
$script
exit \$s" 2>&1) || code=$?
    else
      out=$(env -i PATH="$1" bash -c "s=0
$script
exit \$s" 2>&1) || code=$?
    fi
  }
  probe "/usr/bin:/bin" "netlock,pi"
  eq 0 "$code" "no enforcer capability: no failure"
  contains "not in this pack" "$out" "no enforcer capability: reported as not in this pack"
  probe "$bin:/usr/bin:/bin" "enforcer,netlock,pi"
  eq 0 "$code" "enforcer capability: probe passes"
  contains "blocks ghp_" "$out" "enforcer capability: blocking rule checked"
  probe "/usr/bin:/bin" "enforcer,netlock,pi"
  eq 1 "$code" "enforcer listed but missing fails"
  contains "FAIL: enforcer is missing" "$out" "listed but missing is named"
  probe "/usr/bin:/bin"
  eq 0 "$code" "no capabilities: enforcer not probed"
}

# ----------------------------------------------------------- offline egress
offline_world() { # name
  new_case "$1"
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  default_network_json > "$world/networks/default.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  printf 'GH_TOKEN=ghp_other\nGITHUB_PAT=ghp_pat\n' >> "$cfg/env"
  case_env="PI_MODEL_URL=http://gateway:8090"
}

offline_pi() { # args...
  (cd "$t/project" && pi "$run_sh" --egress offline "$@")
}

case_offline_run() {
  offline_world offline
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "local model_url run without offline"
  contains "GITHUB_TOKEN=ghp_test" "$(cat "$cfg/pi.env")" "standard pi.env has the GitHub token"
  : > "$logfile"
  offline_pi pi
  expect_status 0 "offline run succeeds"
  contains 'egress=offline model_url=http://gateway:8090' "$(e)" "offline run announces the route"
  log_has "delete --force pi-proxy" "turning offline on recreates the proxy"
  log_lacks "build -t pi-proxy" "turning offline on does not rebuild the proxy image"
  log_lacks "build -t pi-full" "turning offline on does not build the agent image"
  log_has "run --rm -i --init --network pi-locked" "offline Pi runs on the locked network"
  log_has "--cap-add NET_ADMIN" "offline Pi still sets up the egress lock"
  log_has "OPENROUTER_API_KEY=sk-or-v1-placeholder" "offline Pi gets the placeholder key"
  log_lacks "sk-or-v1-real" "real key never appears in argv offline"
  log_lacks "ghp_" "no GitHub token in argv offline"
  [ -f "$cfg/pi.env" ] && pass || fail "offline pi.env was not written"
  eq 600 "$(stat -Lc %a "$cfg/pi.env" 2>/dev/null || stat -Lf %Lp "$cfg/pi.env")" "offline pi.env is mode 600"
  not_contains "ghp_" "$(cat "$cfg/pi.env")" "offline pi.env has no GitHub credential"
  not_contains "TOKEN" "$(cat "$cfg/pi.env")" "offline pi.env has no token variable"
  contains "GIT_AUTHOR_NAME=Test" "$(cat "$cfg/pi.env")" "offline pi.env keeps the commit identity"
  : > "$logfile"
  case_env="PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "offline from PI_EGRESS"
  contains 'egress=offline' "$(e)" "env egress announced"
  log_lacks "delete --force pi-proxy" "same offline settings keep the proxy"
  # Absent proxy: the new one gets the profile and the route. The fake
  # publishes no address, so the run then fails on the address wait.
  rm -f "$world/containers/pi-proxy.json"
  : > "$logfile"
  (cd "$t/project" && export PI_PROXY_WAIT=0 && pi "$run_sh" pi)
  log_has "-e PI_PROXY_EGRESS=offline -e PI_PROXY_TUNNEL= -e PI_PROXY_MODEL_RULE=private -e PI_PROXY_ROUTE=openrouter -e PI_PROXY_ROUTE_HOSTS=openrouter.ai\\,\\*.openrouter.ai -e PI_PROXY_KEY_NAME=OPENROUTER_API_KEY -e PI_PROXY_AUTH_HEADER=Authorization -e PI_PROXY_AUTH_PREFIX=Bearer\\  -e PI_PROXY_PLACEHOLDER=sk-or-v1-placeholder -e PI_PROXY_MODEL_HOST=192.168.64.1 -e PI_PROXY_MODEL_PORT=8090" "offline reaches the proxy"
  log_lacks "build -t pi-proxy" "a new offline proxy reuses the image"
  # Back to standard: the proxy is recreated without the profile, the token returns.
  proxy_running_json > "$world/containers/pi-proxy.json"
  : > "$logfile"
  (cd "$t/project" && export PI_PROXY_WAIT=0 && pi "$run_sh" --egress standard pi)
  log_has "delete --force pi-proxy" "turning offline off recreates the proxy"
  log_lacks "PI_PROXY_EGRESS=offline" "standard proxy gets no offline profile"
  log_lacks "build -t pi-proxy" "turning offline off does not rebuild the proxy image"
  contains "GITHUB_TOKEN=ghp_test" "$(cat "$cfg/pi.env")" "standard pi.env has the GitHub token again"
}

case_offline_refusals() {
  offline_world offlinerefuse
  local u flag
  for u in openrouter http://1.1.1.1:8090 http://127.0.0.1:8090 http://models.lan:8090; do
    : > "$logfile"
    offline_pi --model-url "$u" pi
    expect_status 2 "offline refuses model_url [$u]"
    contains 'egress offline needs model_url' "$(e)" "offline names the model_url [$u]"
    log_lacks "CALL" "offline [$u] starts nothing"
  done
  for flag in --allow-egress --manual; do
    : > "$logfile"
    offline_pi "$flag"
    expect_status 2 "offline refuses $flag"
    contains 'egress offline needs pi-proxy' "$(e)" "offline $flag message"
    log_lacks "CALL run" "offline $flag starts nothing"
  done
  : > "$logfile"
  offline_pi --clone owner/repo
  expect_status 2 "offline --clone without a mirror is refused"
  contains 'egress offline has no GitHub route, so --clone needs a local mirror; nothing is pushed. Make it with: git clone --mirror https://github.com/owner/repo.git "$HOME/.pic/config/mirrors/owner/repo.git"' "$(e)" "offline --clone names the mirror command"
  log_lacks "CALL run" "offline --clone without a mirror starts nothing"
  git init -q --bare "$cfg/mirrors/owner/repo.git"
  : > "$logfile"
  offline_pi --clone owner/repo
  expect_status 0 "offline --clone with a mirror runs"
  log_has "-v $cfg/mirrors/owner/repo.git:$cfg/mirrors/owner/repo.git:ro -e PI_CLONE_SOURCE=$cfg/mirrors/owner/repo.git" "the mirror is mounted read-only"
  rm -rf "$cfg/mirrors"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress Offline pi)
  expect_status 2 "unknown egress refused"
  contains '--egress must be a profile name' "$(e)" "bad egress name named"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress lab pi)
  expect_status 2 "absent profile refused"
  contains "egress \"lab\" is neither built in" "$(e)" "absent profile named"
  log_lacks "CALL run" "absent profile starts nothing"
  mkdir -p "$cfg/egress"
  printf '{"v":1,"tunnel":["openrouter.ai"],"model_url":"any","github_token":false}\n' > "$cfg/egress/lab.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress lab pi)
  expect_status 2 "bad profile refused"
  contains "egress lab tunnels openrouter.ai, which provider openrouter intercepts to add its key" "$(e)" "bad profile names why"
  printf '{"v":1,"tunnel":["pypi.org"],"model_url":"any","github_token":false}\n' > "$cfg/egress/lab.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress lab config --json)
  expect_status 0 "user profile config"
  eq 'lab ["pypi.org"] false' "$(o | jq -r '"\(.egress) \(.egress_profile.tunnel | tojson) \(.egress_profile.github_token)"')" "user profile in config --json"
  rm -rf "$cfg/egress"
  # The pre-config variables are gone: setting them changes nothing.
  : > "$logfile"
  (cd "$t/project" && export PI_PROXY_OPENROUTER_HOST=10.0.0.9 && pi "$run_sh" pi)
  expect_status 0 "a removed variable is ignored"
  log_lacks "10.0.0.9" "PI_PROXY_OPENROUTER_HOST is ignored"
  : > "$logfile"
  (cd "$t/project" && export PI_IMAGE=pi-min:local && pi "$run_sh" pi)
  expect_status 2 "PI_IMAGE takes a pack name, not a tag"
  contains "PI_IMAGE must be min, full or zig" "$(e)" "bad PI_IMAGE named"
  : > "$logfile"
  (cd "$t/project" && export PI_IMAGE=min PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 && pi "$run_sh" config --json > "$tmp/out")
  eq "min env offline env http://gateway:8090 env" "$(jq -r '"\(.image) \(.source.image) \(.egress) \(.source.egress) \(.model_url) \(.source.model_url)"' "$tmp/out")" "env vars set the config"
  (cd "$t/project" && export PI_IMAGE=min && pi "$run_sh" --image zig config --json > "$tmp/out")
  eq "zig flag" "$(jq -r '"\(.image) \(.source.image)"' "$tmp/out")" "a flag beats the env var"
}

# A fake VM curl for check. The VM environment is only what run.sh passes, so
# the answers live next to the stub: pi-proxy reports DIR/egress (offline) and
# DIR/route (openrouter), answers GitHub's CONNECT with DIR/connect (403), and
# Anthropic's /v1/models with the HTTP code in DIR/provider (200); -H values
# go to DIR/headers; nothing else answers.
fake_vm_curl() { # dir
  mkdir -p "$1"
  cat > "$1/curl" <<'CURL'
#!/usr/bin/env bash
url="" w=""
while [ $# -gt 0 ]; do
  case $1 in
    -w) w=$2; shift 2 ;;
    -m|-o|--cacert|--noproxy) shift 2 ;;
    -H) printf '%s\n' "$2" >> "$(dirname "$0")/headers"; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
case $url in
  */egress) cat "$(dirname "$0")/egress" 2>/dev/null || echo offline ;;
  */route) cat "$(dirname "$0")/route" 2>/dev/null || echo openrouter ;;
  https://api.anthropic.com/v1/models) cat "$(dirname "$0")/provider" 2>/dev/null || printf 200 ;;
  https://openrouter.ai/api/v1/key) printf '{"data":{"label":"local","limit":null}}\n' ;;
  https://openrouter.ai/api/v1/models) cat "$(dirname "$0")/models" 2>/dev/null || exit 22 ;;
  https://github.com/|https://api.github.com/)
    [ "$w" != '%{http_connect}' ] || cat "$(dirname "$0")/connect" 2>/dev/null || printf 403; exit 56 ;;
  *) [ -z "$w" ] || printf '000'; exit 7 ;;
esac
CURL
  # The VM's pi, so check never runs a pi installed on this machine.
  cat > "$1/pi" <<'PI'
#!/usr/bin/env bash
case $1 in
  --list-models) cat "$(dirname "$0")/pi-models" 2>/dev/null || printf 'provider model\n%s fake-model\n' "$2" ;;
  *) echo "fake pi: unhandled $*" >&2; exit 64 ;;
esac
PI
  chmod +x "$1/curl" "$1/pi"
}

case_offline_check() {
  offline_world offlinecheck
  fake_vm_curl "$t/vmbin"
  mkdir -p "$t/disk"
  offline_pi check
  log_has "check '' offline" "check passes the mode to the VM"
  contains 'egress     offline' "$(o)" "offline check starts with the config summary"
  log_lacks "ghp_test" "offline check mounts no token"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" --egress offline check
  )
  local out
  out=$(o)
  contains 'profile offline: tunnel none, model_url private, token false' "$out" "check reports the profile"
  contains 'pi-proxy enforces offline' "$out" "check confirms the proxy's mode"
  contains 'no GitHub token in the VM' "$out" "check asserts the token is absent"
  contains 'github.com refused by pi-proxy' "$out" "check asserts github.com is refused"
  contains 'api.github.com refused by pi-proxy' "$out" "check asserts api.github.com is refused"
  contains '"label": "local"' "$out" "check reaches the local upstream"
  not_contains 'skipping GitHub checks' "$out" "offline check does not skip GitHub"
  not_contains 'no credit limit' "$out" "offline check does not warn about OpenRouter credit"
  not_contains 'FAIL: pi-proxy' "$out" "offline check has no proxy failures"
  not_contains 'FAIL: GITHUB_TOKEN' "$out" "offline check sees no token"
  : > "$logfile"
  printf 'normal\n' > "$t/vmbin/egress"
  printf 200 > "$t/vmbin/connect"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" --egress offline check
  )
  out=$(o)
  contains "FAIL: pi-proxy reports egress 'normal', not offline" "$out" "check fails when the proxy is not offline"
  contains 'FAIL: pi-proxy did not refuse github.com (CONNECT 200)' "$out" "check fails when GitHub is reachable"
  [ "$(s)" != 0 ] && pass || fail "offline check exits nonzero on failures"
}

# When Pi cannot push (no token, a profile that gives none, a pack without
# gh), --clone takes the local mirror if there is one, else GitHub (public
# repos only), and sets PI_CLONE_PUSH=0; without a GitHub route the mirror
# is required. With a usable token it clones GitHub and pushes.
case_tokenless_clone() {
  offline_world tokenlessclone
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\nGIT_AUTHOR_NAME=Test\nGITHUB_TOKEN=\n' > "$cfg/env"
  case_env=""
  (cd "$t/project" && pi "$run_sh" --clone owner/repo pi)
  expect_status 0 "tokenless --clone without a mirror clones GitHub"
  contains 'run.sh: there is no GITHUB_TOKEN in $HOME/.pic/config/env, so nothing is pushed; cloning github.com/owner/repo, which works for public repos only. For a private repo make a local mirror: git clone --mirror https://github.com/owner/repo.git "$HOME/.pic/config/mirrors/owner/repo.git"' "$(e)" "tokenless --clone says what it does"
  log_has "-e PI_CLONE_PUSH=0" "tokenless --clone pushes nothing"
  log_lacks "-e PI_CLONE_SOURCE=" "tokenless --clone without a mirror mounts none"
  contains 'egress=standard' "$(e)" "tokenless --clone keeps standard egress"
  git init -q --bare "$cfg/mirrors/owner/repo.git"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --clone owner/repo pi)
  expect_status 0 "tokenless --clone with a mirror runs"
  log_has "-v $cfg/mirrors/owner/repo.git:$cfg/mirrors/owner/repo.git:ro -e PI_CLONE_SOURCE=$cfg/mirrors/owner/repo.git -e PI_CLONE_PUSH=0" "tokenless --clone mounts the mirror read-only"
  : > "$logfile"
  local st
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  (cd "$t/project" && pi "$run_sh" --fleet-state "$st" --clone owner/repo pi)
  expect_status 0 "tokenless fleet turn with a mirror runs"
  log_has "PI_CLONE_SOURCE=$cfg/mirrors/owner/repo.git -e PI_CLONE_PUSH=0" "tokenless fleet turn clones the mirror and bundles"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'token    none: no GITHUB_TOKEN in the env file' "$(o)" "config says the env file has no token"
  contains 'clone    --clone O/R from $HOME/.pic/config/mirrors/O/R.git if it exists, else GitHub (public repos only); nothing is pushed: there is no GITHUB_TOKEN in $HOME/.pic/config/env' "$(o)" "config says where --clone clones from"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq '["egress","egress_profile","image","model_context","model_url","provider","source","tag","v"]' "$(o | jq -c 'keys')" "config --json keeps its keys"
  # check and the proxy commands clone nothing, whatever PI_CLONE says.
  rm -rf "$cfg/mirrors"
  fake_vm_curl "$t/vmbin"
  printf 'standard\n' > "$t/vmbin/egress"
  printf 200 > "$t/vmbin/connect"
  mkdir -p "$t/disk"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin" PI_CLONE=owner/repo PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090
    pi "$run_sh" check
  )
  log_has "check owner/repo offline" "check with PI_CLONE and no mirror still runs"
  contains 'WARN: no mirror for owner/repo, so --clone owner/repo is refused. Make it with: git clone --mirror https://github.com/owner/repo.git "$HOME/.pic/config/mirrors/owner/repo.git"' "$(o)" "check names a required missing mirror"
  : > "$logfile"
  (cd "$t/project" && PI_CLONE=owner/repo PI_EGRESS=offline PI_MODEL_URL=http://gateway:8090 PI_PROXY_WAIT=0 pi "$run_sh" proxy-stop)
  not_contains 'needs a local mirror' "$(e)" "proxy-stop ignores PI_CLONE"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check owner/repo
  )
  contains 'mirror     none for owner/repo: --clone owner/repo clones github.com (public repos only). For a private repo: git clone --mirror' "$(o)" "check: no mirror is fine with a GitHub route"
  contains 'no GitHub token: pi-proxy tunnels GitHub; --clone takes a local mirror or a public repo, and nothing is pushed' "$(o)" "tokenless check proves the tunnel"
  git init -q --bare "$cfg/mirrors/owner/repo.git"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check owner/repo
  )
  contains 'mirror     $HOME/.pic/config/mirrors/owner/repo.git' "$(o)" "check names the mirror"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check https://github.com/owner/repo
  )
  contains 'WARN: https://github.com/owner/repo is not OWNER/REPO; no mirror checked' "$(o)" "check names a bad repo"
  printf 403 > "$t/vmbin/connect"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check
  )
  contains 'FAIL: pi-proxy did not tunnel api.github.com (CONNECT 403)' "$(o)" "tokenless check fails when pi-proxy refuses GitHub"
  not_contains 'mirror     ' "$(o)" "check without a repo names no mirror"
  # A token, but the min pack has no gh: no push.
  printf 'GITHUB_TOKEN=ghp_test\n' >> "$cfg/env"
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --image min --clone owner/repo pi)
  expect_status 0 "min --clone with a token runs"
  log_has "PI_CLONE_SOURCE=$cfg/mirrors/owner/repo.git -e PI_CLONE_PUSH=0" "min clones the mirror and pushes nothing"
  not_contains GITHUB_TOKEN "$(cat "$cfg/pi.env" 2>/dev/null)" "min gets no GitHub token"
  (cd "$t/project" && pi "$run_sh" --image min config)
  contains 'nothing is pushed: the min pack has no gh, so Pi gets no GitHub token' "$(o)" "config says min cannot push"
  contains 'token    none: the min pack has no gh' "$(o)" "config says min gets no token"
  printf 200 > "$t/vmbin/connect"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" --image min check
  )
  contains 'no GitHub token in the VM' "$(o)" "min check asserts the VM has no token"
  contains 'no GitHub token: pi-proxy tunnels GitHub' "$(o)" "min check with a token proves the tunnel"
  not_contains 'FAIL: GITHUB_TOKEN' "$(o)" "min check finds no token"
  # A usable token: GitHub and push, even when a mirror exists; a kept volume follows.
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --clone owner/repo pi)
  expect_status 0 "--clone with a token runs"
  log_lacks "-e PI_CLONE_SOURCE=" "with a token, --clone clones from GitHub"
  log_lacks "PI_CLONE_PUSH" "with a token, the run may push"
  contains GITHUB_TOKEN=ghp_test "$(cat "$cfg/pi.env")" "full gets the GitHub token"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'clone    --clone O/R from GitHub; Pi can push' "$(o)" "config says --clone uses GitHub"
  # A profile that gives no token uses the mirror even with one in the env file.
  mkdir -p "$cfg/egress"
  printf '{"v":1,"tunnel":["github.com"],"model_url":"any","github_token":false}\n' > "$cfg/egress/notoken.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress notoken --clone owner/repo pi)
  expect_status 0 "a no-token profile with a mirror runs"
  log_has "PI_CLONE_SOURCE=$cfg/mirrors/owner/repo.git -e PI_CLONE_PUSH=0" "a no-token profile clones the mirror"
  # Offline with github.com added by PI_EXTRA_TUNNEL still gives no token.
  rm -rf "$cfg/mirrors"
  : > "$logfile"
  (cd "$t/project" && PI_EXTRA_TUNNEL=github.com pi "$run_sh" --egress offline --model-url http://gateway:8090 --clone owner/repo pi)
  expect_status 0 "offline plus a github.com tunnel clones GitHub"
  contains 'egress offline gives Pi no GitHub token, so nothing is pushed' "$(e)" "offline plus a tunnel names the profile"
  log_has "-e PI_CLONE_PUSH=0" "offline plus a tunnel pushes nothing"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress offline --model-url http://gateway:8090 --clone owner/repo pi)
  expect_status 2 "offline without a mirror is refused"
  contains 'egress offline has no GitHub route, so --clone needs a local mirror; nothing is pushed. Make it with: git clone --mirror https://github.com/owner/repo.git "$HOME/.pic/config/mirrors/owner/repo.git"' "$(e)" "offline names the quoted mirror command"
  log_lacks "CALL run" "a refused clone starts nothing"
  # --manual and --allow-egress have no proxy: they clone from GitHub.
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$cfg/env"
  for flag in --manual --allow-egress; do
    : > "$logfile"
    (cd "$t/project" && pi "$run_sh" $flag --clone owner/repo true)
    expect_status 0 "tokenless $flag --clone runs"
    log_lacks "PI_CLONE_SOURCE=" "$flag clones from GitHub"
    log_lacks "PI_CLONE_PUSH" "$flag sets no push mode"
  done
}

# The clone boot script: a kept volume follows the run's source.
case_clone_boot_origin() {
  new_case cloneboot
  local boot d
  boot=$(sed -n '/^clone_boot_script() {/,/^}/p' "$run_sh")
  eval "$boot"
  git init -q --bare "$t/mirror.git"
  mkdir -p "$t/work"
  git clone -q "$t/mirror.git" "$t/work/repo" 2>/dev/null
  git -C "$t/work/repo" remote set-url origin https://github.com/owner/repo.git
  d=$(cd "$t" && sed "s#/work/#$t/work/#" <<<"$(clone_boot_script)")
  (cd "$t" && HOME="$t/home" PI_CLONE=owner/repo PI_CLONE_SOURCE="$t/mirror.git" bash -c "$d" boot true)
  eq "$t/mirror.git" "$(git -C "$t/work/repo" remote get-url origin)" "a kept volume's origin moves to the mirror"
  (cd "$t" && HOME="$t/home" PI_CLONE=owner/repo bash -c "$d" boot true)
  eq https://github.com/owner/repo.git "$(git -C "$t/work/repo" remote get-url origin)" "and back to GitHub"
  git -C "$t/work/repo" remote remove origin
  (cd "$t" && HOME="$t/home" PI_CLONE=owner/repo bash -c "$d" boot true)
  eq https://github.com/owner/repo.git "$(git -C "$t/work/repo" remote get-url origin 2>/dev/null)" "a kept volume with no origin gets one"
}

# With an http model_url, Pi's models.json gives the models it may name the
# model server's context window, so Pi compacts before the server refuses.
case_model_context() {
  offline_world modelcontext
  local models_mount f
  case_env="PI_MODEL_URL=http://gateway:8090"
  (cd "$t/project" && pi "$run_sh" pi --model openrouter/acme/other:high -p hi)
  expect_status 0 "a local run with the default context"
  models_mount=$(grep -o -- "-v [^ ]*/pi-models/models-[0-9]*\.json:/root/\.pi/agent/models\.json:ro" "$logfile" | head -n 1)
  [ -n "$models_mount" ] && pass || fail "no read-only models.json mount: $(cat "$logfile")"
  f=${models_mount#-v } f=${f%%:*}
  # Every model in Pi's list (so /model picks are covered), the default,
  # and --model; the list's ids as Pi lists them.
  eq '{"contextWindow":65536,"maxTokens":16384}' "$(jq -c '.providers.openrouter.modelOverrides["deepseek/deepseek-v4.1-flash-1214"]' "$f")" "the default model gets the default window"
  eq '{"contextWindow":65536,"maxTokens":16384}' "$(jq -c '.providers.openrouter.modelOverrides["acme/other"]' "$f")" "--model gets the default window"
  eq '{"contextWindow":65536,"maxTokens":16384}' "$(jq -c '.providers.openrouter.modelOverrides["openrouter/auto"]' "$f")" "a model from Pi's list keeps its id and gets the window"
  eq "$(( $(grep -c . "$root/pi-openrouter-models.txt") + 1 ))" "$(jq '.providers.openrouter.modelOverrides | length' "$f")" "each model in Pi's list, and --model"
  eq '[{"contextWindow":65536,"maxTokens":16384}]' "$(jq -c '[.providers.openrouter.modelOverrides[]] | unique' "$f")" "all with the same window"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'context  65536 tokens, Pi compacts below it (default); the model server must take as many' "$(o)" "config shows the context"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq 65536 "$(o | jq .model_context)" "config --json has the context"
  : > "$logfile"
  case_env="PI_MODEL_URL=http://gateway:8090 PI_MODEL_CONTEXT=262144"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "a local run with a bigger context"
  f=$(grep -o -- "-v [^ ]*/pi-models/models-[0-9]*\.json:" "$logfile" | head -n 1) f=${f#-v } f=${f%:}
  eq '[{"contextWindow":262144,"maxTokens":32768}]' \
    "$(jq -c '[.providers.openrouter.modelOverrides[]] | unique' "$f")" "PI_MODEL_CONTEXT sets the window; a reply stays at most 32768"
  # pi-proxy sends only openrouter calls to the model server, so settings
  # Pi cannot use with it are refused rather than run without the window.
  cp "$cfg/settings.json" "$t/settings.keep"
  printf '{"defaultProvider":"anthropic","defaultModel":"claude"}\n' > "$cfg/settings.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "another provider with a local model_url is refused"
  contains "run.sh: model_url http://gateway:8090 serves Pi's openrouter provider, but \$HOME/.pic/config/settings.json sets defaultProvider anthropic; set it to openrouter" "$(e)" "another provider reason"
  log_lacks "CALL run " "another provider starts nothing"
  printf '{"defaultProvider":' > "$cfg/settings.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "settings that are not JSON are refused with a local model_url"
  contains "run.sh: \$HOME/.pic/config/settings.json is not a JSON object; fix it, or delete it and run.sh writes a new one" "$(e)" "settings not JSON reason"
  log_lacks "CALL run " "settings that are not JSON start nothing"
  mv "$t/settings.keep" "$cfg/settings.json"
  (cd "$t/project" && pi "$run_sh" config)
  contains '(PI_MODEL_CONTEXT, env)' "$(o)" "config names the env source"
  for bad in 1000 0131072 64k 2000000; do
    : > "$logfile"
    case_env="PI_MODEL_URL=http://gateway:8090 PI_MODEL_CONTEXT=$bad"
    (cd "$t/project" && pi "$run_sh" pi)
    expect_status 2 "PI_MODEL_CONTEXT=$bad is refused"
    contains "PI_MODEL_CONTEXT must be a whole number of tokens from 32768 to 1048576" "$(e)" "PI_MODEL_CONTEXT=$bad reason"
    log_lacks "CALL run" "a refused context starts nothing"
  done
  # OpenRouter: Pi's catalog has the model's own window.
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$cfg/env"
  : > "$logfile"
  case_env=""
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "an openrouter run"
  log_lacks "models.json" "openrouter mounts no models.json"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq null "$(o | jq .model_context)" "openrouter has no model context"
  (cd "$t/project" && pi "$run_sh" config)
  not_contains '  context  ' "$(o)" "config shows no context for openrouter"
  # check compares Pi's window with the gateway's context_length.
  : > "$cfg/env"
  fake_vm_curl "$t/vmbin"
  printf 'standard\n' > "$t/vmbin/egress"
  mkdir -p "$t/disk"
  local have want
  for have in 65536 131072 32768 none; do
    case $have in
      65536) want='the model server and Pi both use 65536 tokens' ;;
      131072) want='the model server takes 131072 tokens; Pi compacts below PI_MODEL_CONTEXT=65536' ;;
      32768) want='FAIL: the model server takes 32768 tokens, fewer than PI_MODEL_CONTEXT=65536; Pi would compact too late. Set PI_MODEL_CONTEXT=32768' ;;
      none) want='WARN: the model server names no context limit; make sure it takes 65536 tokens (PI_MODEL_CONTEXT)' ;;
    esac
    if [ "$have" = none ]; then printf '{"data":[{"id":"x"}]}\n' > "$t/vmbin/models"
    else printf '{"data":[{"id":"x","context_length":%s}]}\n' "$have" > "$t/vmbin/models"; fi
    : > "$logfile"
    (
      cd "$t/project" || exit 1
      export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin" PI_MODEL_URL=http://gateway:8090
      pi "$run_sh" check
    )
    contains "$want" "$(o)" "check with a server context of $have"
    [ "$have" = 32768 ] || not_contains 'FAIL: the model server' "$(o)" "check with a server context of $have fails nothing"
  done
  # check reads each openrouter model's window from Pi's own list.
  printf 'openrouter\n' > "$t/vmbin/models"
  printf '%s\n' '#!/bin/sh' '[ "$PI_OFFLINE" = 1 ] && [ "$1 $2" = "--list-models openrouter" ] || exit 9' \
    'printf "provider    model  context  max-out  thinking  images\n"' 'cat "$(dirname "$0")/pi-list"' > "$t/vmbin/pi"
  chmod +x "$t/vmbin/pi"
  for have in ok big none; do
    case $have in
      ok) printf 'openrouter  a/b  65.5K  16.4K  yes  no\nopenrouter  openrouter/auto  65.5K  16.4K  yes  no\n' > "$t/vmbin/pi-list"
          want='Pi compacts each openrouter model it offers below 65536 tokens' ;;
      big) printf 'openrouter  a/b  65.5K  16.4K  yes  no\nopenrouter  c/d  1M  128K  yes  no\nopenrouter  e/f  200K  32K  no  no\n' > "$t/vmbin/pi-list"
           want='FAIL: Pi offers openrouter models without the 65536-token window: c/d (1M) e/f (200K)' ;;
      none) : > "$t/vmbin/pi-list"
            want='FAIL: Pi offers openrouter models without the 65536-token window: none listed' ;;
    esac
    : > "$logfile"
    (
      cd "$t/project" || exit 1
      export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin" PI_MODEL_URL=http://gateway:8090
      pi "$run_sh" check
    )
    contains "$want" "$(o)" "check with Pi's list $have"
  done
  rm -f "$t/vmbin/pi" "$t/vmbin/pi-list"
}

# A local model_url needs no OpenRouter key, under standard egress too.
case_local_model_no_key() {
  offline_world localnokey
  printf 'GITHUB_TOKEN=ghp_test\nGIT_AUTHOR_NAME=Test\nGIT_AUTHOR_EMAIL=test@example.com\n' > "$cfg/env"
  case_env=""
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "openrouter without a key is refused"
  contains "set OPENROUTER_API_KEY in $scfg/env, or send model calls to a model server on this Mac with --model-url http://gateway:8090" "$(e)" "missing key names the local route"
  log_lacks "CALL run" "missing key starts nothing"
  : > "$logfile"
  case_env="PI_MODEL_URL=http://gateway:8090"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "local model_url runs with no OpenRouter key"
  contains 'egress=standard model_url=http://gateway:8090' "$(e)" "keyless run announces the local route"
  [ -f "$cfg/private/proxy.env" ] && [ ! -s "$cfg/private/proxy.env" ] && pass || fail "keyless proxy.env is not an empty file"
  eq 600 "$(stat -Lc %a "$cfg/private/proxy.env" 2>/dev/null || stat -Lf %Lp "$cfg/private/proxy.env")" "keyless proxy.env is mode 600"
  log_has "OPENROUTER_API_KEY=sk-or-v1-placeholder" "keyless Pi gets the placeholder key"
  contains "GITHUB_TOKEN=ghp_test" "$(cat "$cfg/pi.env")" "keyless standard run keeps the GitHub token"
  (cd "$t/project" && pi "$run_sh" config)
  contains "models   model_url only (Pi's openrouter calls); no cloud key" "$(o)" "config says the route needs no key"
  # A key left in the env file does not reach pi-proxy on the local route.
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' >> "$cfg/env"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --model-url openrouter pi)
  expect_status 0 "openrouter run with the key"
  contains "OPENROUTER_API_KEY=sk-or-v1-real" "$(cat "$cfg/private/proxy.env")" "openrouter proxy.env has the key"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "back to the local route"
  [ ! -s "$cfg/private/proxy.env" ] && pass || fail "the key lingered in proxy.env on the local route"
  log_has "delete --force pi-proxy" "dropping the key recreates the proxy"
  # check on the local route: no credit warning, header names model_url.
  sed -i.bak '/^OPENROUTER_API_KEY=/d' "$cfg/env" && rm -f "$cfg/env.bak"
  fake_vm_curl "$t/vmbin"
  printf 'standard\n' > "$t/vmbin/egress"
  mkdir -p "$t/disk"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check
  )
  log_has "check '' standard true" "check passes the standard profile"
  contains "pi-proxy sends Pi's openrouter calls to model_url http://gateway:8090" "$(o)" "check names the local route"
  contains '"label": "local"' "$(o)" "check reaches the local upstream"
  not_contains 'no credit limit' "$(o)" "local check does not warn about OpenRouter credit"
  contains 'Pi has the placeholder' "$(o)" "local check sees the placeholder"
}

# An image built from other sources than this checkout is refused, with the
# command to rebuild; an image that records no hash too. PI_ALLOW_STALE_IMAGE=1
# runs it once as it is.
case_stale_image() {
  offline_world stale
  case_env=""
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' >> "$cfg/env"
  local cmd st
  # run.sh wants the real path: on macOS $TMPDIR is below the /var symlink.
  mkdir -p "$home/.pic/fleet/sessions/s1/state"
  st=$(cd "$home/.pic/fleet/sessions/s1/state" && pwd -P)
  for cmd in "pi" "check" "--manual true" "--fleet-state $st pi"; do
    image_json "$pi_now" "enforcer,netlock,pi,gh" 0000 > "$world/images/pi-full_local.json"
    : > "$logfile"
    # shellcheck disable=SC2086
    (cd "$t/project" && pi "$run_sh" $cmd)
    expect_status 2 "stale: $cmd refused"
    contains "image pi-full:local is stale: built from other sources than this checkout (pi-container/Dockerfile pi-container/pi-openrouter-models.txt enforcer); rebuild: $root/build.sh stale" "$(e)" "stale: $cmd names the rebuild"
    contains "or run it as it is, once: PI_ALLOW_STALE_IMAGE=1" "$(e)" "stale: $cmd names the escape"
    log_lacks "CALL run " "stale: $cmd starts no container"
    log_lacks "CALL build" "stale: $cmd builds nothing"
  done
  image_json "$pi_now" "enforcer,netlock,pi,gh" - > "$world/images/pi-full_local.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 2 "an image with no source hash is refused"
  contains "image pi-full:local records no source hash (built before build.sh recorded one, or not by build.sh); rebuild: $root/build.sh stale" "$(e)" "no hash names build.sh stale"
  not_contains "is stale" "$(e)" "an image with no hash is not called stale"
  contains "or run it as it is, once: PI_ALLOW_STALE_IMAGE=1" "$(e)" "no hash names the escape"
  log_lacks "CALL run " "no hash starts no container"
  : > "$logfile"
  case_env="PI_ALLOW_STALE_IMAGE=1"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "PI_ALLOW_STALE_IMAGE=1 runs an image with no hash"
  image_json "$pi_now" "enforcer,netlock,pi,gh" 0000 > "$world/images/pi-full_local.json"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "PI_ALLOW_STALE_IMAGE=1 runs a stale image"
  case_env="PI_ALLOW_STALE_IMAGE=yes"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 2 "only PI_ALLOW_STALE_IMAGE=1 is the escape"
  case_env=""
  # images tells stale from no hash, and names the command for each.
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  (cd "$t/project" && pi "$run_sh" images)
  expect_status 0 "images lists a stale pack"
  contains "* full    pi-full:local    stale" "$(o)" "images marks the stale pack"
  contains "  min     pi-min:local     yes" "$(o)" "images marks a current pack as built"
  contains "stale: built from other sources than this checkout; run.sh refuses it. Rebuild: $root/build.sh stale" "$(o)" "images names the rebuild"
  not_contains "nohash" "$(o)" "no nohash line without such a pack"
  image_json "$pi_now" "zig,zigpeek,enforcer,netlock,pi,gh,nvim,zls" - > "$world/images/pi-zig_local.json"
  (cd "$t/project" && pi "$run_sh" images)
  contains "  zig     pi-zig:local     nohash" "$(o)" "images marks a pack with no hash as nohash, not stale"
  contains "* full    pi-full:local    stale" "$(o)" "images marks the stale pack next to a nohash one"
  contains "nohash: records no source hash (built before build.sh recorded one, or not by build.sh); run.sh refuses it. Rebuild: $root/build.sh stale" "$(o)" "images explains nohash and names the rebuild"
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  (cd "$t/project" && pi "$run_sh" images)
  not_contains "stale:" "$(o)" "no stale line when no pack is stale"
  contains "nohash: records no source hash" "$(o)" "the nohash line stands alone"
  rm -f "$world/images/pi-zig_local.json"
  (cd "$t/project" && pi "$run_sh" images)
  not_contains "stale" "$(o)" "no stale line when every pack is current"
  not_contains "nohash" "$(o)" "no nohash line when every pack is current"
}

# machine.env: below the shell and the flags, above the defaults; one
# LOCAL_MODEL_CONTEXT sizes Pi as well as the model server.
case_machine_env() {
  offline_world machine
  local f
  put_machine() { printf "$1" > "$home/.pic/machine.env"; chmod 644 "$home/.pic/machine.env"; }
  image_json "$pi_now" "netlock,pi" > "$world/images/pi-min_local.json"
  put_machine '# pic machine v1, test Mac\nPI_IMAGE=min\nPI_EGRESS=offline\nPI_MODEL_URL=http://gateway:8090\nLOCAL_MODEL_CONTEXT=262144\n'
  case_env=""
  (cd "$t/project" && pi "$run_sh" config)
  contains 'image      min (pi-min:local)         machine' "$(o)" "config names machine.env for the image"
  contains 'egress     offline                    machine' "$(o)" "config names machine.env for egress"
  contains 'model_url  http://gateway:8090        machine' "$(o)" "config names machine.env for model_url"
  contains 'context  262144 tokens, Pi compacts below it (LOCAL_MODEL_CONTEXT, machine)' "$(o)" "LOCAL_MODEL_CONTEXT sizes Pi"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq "machine machine machine LOCAL_MODEL_CONTEXT, machine 262144" \
    "$(o | jq -r '"\(.source.image) \(.source.egress) \(.source.model_url) \(.source.model_context) \(.model_context)"')" "config --json sources"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "a run from machine.env alone"
  contains 'image=pi-min:local pack=min' "$(e)" "the run uses machine.env's image"
  contains 'egress=offline model_url=http://gateway:8090' "$(e)" "the run uses machine.env's route"
  f=$(grep -o -- "-v [^ ]*/pi-models/models-[0-9]*\.json:" "$logfile" | head -n 1) f=${f#-v } f=${f%:}
  eq 262144 "$(jq '.providers.openrouter.modelOverrides[].contextWindow' "$f" | sort -u)" "Pi gets machine.env's context"
  # The shell beats machine.env; a flag beats both.
  case_env="PI_IMAGE=full PI_MODEL_CONTEXT=131072 LOCAL_MODEL_CONTEXT=65536"
  (cd "$t/project" && pi "$run_sh" --egress standard config)
  contains 'image      full (pi-full:local)       env' "$(o)" "the shell beats machine.env"
  contains 'egress     standard                   flag' "$(o)" "a flag beats machine.env"
  contains '(PI_MODEL_CONTEXT, env)' "$(o)" "PI_MODEL_CONTEXT beats LOCAL_MODEL_CONTEXT"
  case_env="LOCAL_MODEL_CONTEXT=98304"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'context  98304 tokens, Pi compacts below it (LOCAL_MODEL_CONTEXT, env)' "$(o)" "a shell LOCAL_MODEL_CONTEXT beats the file's"
  case_env=""
  # Bad values name the file; a bad file stops every command.
  put_machine '# pic machine v1\nPI_IMAGE=agent\n'
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 2 "a bad PI_IMAGE in machine.env is refused"
  contains 'PI_IMAGE (in $HOME/.pic/machine.env) must be min, full or zig' "$(e)" "the refusal names machine.env"
  put_machine '# pic machine v1\nLOCAL_MODEL_CONTEXT=64k\n'
  (cd "$t/project" && pi "$run_sh" config)
  expect_status 2 "a bad LOCAL_MODEL_CONTEXT is refused"
  contains 'LOCAL_MODEL_CONTEXT (in $HOME/.pic/machine.env) must be a whole number of tokens' "$(e)" "the context refusal names machine.env"
  put_machine '# pic machine v1\nOPENROUTER_API_KEY=sk-or-v1-real\n'
  (cd "$t/project" && pi "$run_sh" config)
  expect_status 2 "a key in machine.env is refused"
  contains 'OPENROUTER_API_KEY looks like a secret; secrets go in the env file' "$(e)" "the secret refusal"
  log_lacks "CALL run" "a bad machine.env starts nothing"
  # Whoever can write machine.env picks where Pi sends prompts: only its owner may.
  put_machine '# pic machine v1\nPI_MODEL_URL=http://gateway:8090\n'
  chmod g+w "$home/.pic/machine.env"
  (cd "$t/project" && pi "$run_sh" config)
  expect_status 2 "a group-writable machine.env is refused"
  contains 'run.sh: $HOME/.pic/machine.env is mode 664, so group or others can change where Pi sends prompts; run: chmod go-w $HOME/.pic/machine.env' "$(e)" "the refusal gives the fix"
  run_it env HOME="$home" CONTAINER_CLI="$fake" bash "$clear_sh" help
  expect_status 2 "clear.sh refuses a group-writable machine.env"
  contains 'chmod go-w $HOME/.pic/machine.env' "$(e)" "clear.sh gives the fix"
  log_lacks "CALL run" "a writable machine.env starts nothing"
  # clear.sh picks the agent image as run.sh does.
  put_machine '# pic machine v1\nPI_IMAGE=min\n'
  run_it env HOME="$home" CONTAINER_CLI="$fake" bash "$clear_sh" help
  contains 'the agent image (pi-min:local:' "$(o)$(e)" "clear.sh reads PI_IMAGE from machine.env"
  put_machine '# pic machine v1\nPI_IMAGE=agent\n'
  run_it env HOME="$home" CONTAINER_CLI="$fake" bash "$clear_sh" help
  expect_status 1 "clear.sh refuses a bad PI_IMAGE in machine.env"
  contains 'PI_IMAGE (in $HOME/.pic/machine.env) must be min, full or zig' "$(e)" "clear.sh names machine.env"
  rm -f "$home/.pic/machine.env"
}

# The env file holds only secrets: a run that needs no key works without one.
case_no_env_file() {
  offline_world noenv
  rm -f "$cfg/env"
  case_env=""
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "openrouter without an env file is refused"
  contains "set OPENROUTER_API_KEY in $scfg/env (mode 600), or send model calls to a model server on this Mac with --model-url http://gateway:8090" "$(e)" "no env file names the key and the local route"
  log_lacks "CALL run" "no env file starts nothing on openrouter"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --allow-egress pi)
  expect_status 1 "--allow-egress without an env file is refused"
  contains "set OPENROUTER_API_KEY in $scfg/env (mode 600)" "$(e)" "--allow-egress names the key"
  not_contains "$home/" "$(e)" "run.sh shows no path below the home folder in full"
  not_contains "gateway:8090" "$(e)" "--allow-egress offers no local route"
  : > "$logfile"
  printf 'GITHUB_TOKEN=ghp_stale\n' > "$cfg/pi.env"
  case_env="PI_MODEL_URL=http://gateway:8090"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "a local model_url runs without an env file"
  [ ! -e "$cfg/env" ] && pass || fail "run.sh created an env file"
  [ -f "$cfg/private/proxy.env" ] && [ ! -s "$cfg/private/proxy.env" ] && pass || fail "proxy.env is not an empty file"
  [ ! -e "$cfg/pi.env" ] && pass || fail "a stale pi.env survived a run without an env file"
  log_has "OPENROUTER_API_KEY=sk-or-v1-placeholder" "Pi gets the placeholder key"
  log_lacks "--env-file" "no env file is mounted"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'token    none: no GITHUB_TOKEN in' "$(o)" "config says Pi gets no token"
  # A file that exists must still be private, even when no key is needed.
  printf 'GIT_AUTHOR_NAME=Test\n' > "$cfg/env"; chmod 644 "$cfg/env"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 1 "an open env file is refused on the local route"
  contains 'must be mode 600' "$(e)" "the mode problem is named"
  log_lacks "CALL run" "an open env file starts nothing"
}

# ------------------------------------------------------------------- drivers
# ---------------------------------------------------------------- ~/.pic
case_pic_home() {
  new_case pichome
  local old
  for old in .config/pi-container pi-backups .fleet; do
    mkdir -p "$home/$old"
    pi "$run_sh" config
    expect_status 2 "run.sh refuses a leftover ~/$old"
    contains "run pic migrate to move \$HOME/$old" "$(e)" "the refusal names \$HOME/$old"
    not_contains "$home" "$(e)" "the refusal does not spell out the home folder"
    pi "$clear_sh" list
    expect_status 1 "clear.sh refuses a leftover ~/$old"
    contains "pic migrate" "$(e)" "clear.sh names pic migrate for ~/$old"
    rmdir "$home/$old"
  done
  mkdir -p "$home/pi-backups"
  printf '# pic overrides v1, written x by pic migrate at y\nPI_BACKUP_DIR=%s\n' "$home/pi-backups" > "$home/.pic/overrides.env"
  chmod 600 "$home/.pic/overrides.env"
  pi "$run_sh" config
  expect_status 0 "backups kept by overrides.env are not refused"
  chmod 644 "$home/.pic/overrides.env"
  pi "$run_sh" config
  expect_status 2 "a group-readable overrides.env is refused"
  contains "overrides.env must be mode 600" "$(e)" "the refusal names the mode"
  pi "$clear_sh" list
  expect_status 2 "clear.sh refuses it too"
  printf '# pic overrides v2\n' > "$home/.pic/overrides.env"
  chmod 600 "$home/.pic/overrides.env"
  pi "$run_sh" config
  expect_status 2 "another overrides.env version is refused"
  contains "reads only v1" "$(e)" "the refusal names the version"
  rm -f "$home/.pic/overrides.env" && rmdir "$home/pi-backups"
  mkdir -p "$home/.pic/profiles/x/proj"
  (cd "$home/.pic/profiles/x/proj" && pi "$run_sh" pi)
  expect_status 1 "refuses to mount a folder in ~/.pic"
  contains "holds every profile's keys" "$(e)" "the mount refusal names ~/.pic"
}

# A v7 layout: the default profile, backups, fleet data and profile "dev".
v7_home() { # name
  t="$tmp/$1" home="$t/home" world="$t/world" logfile="$t/log"
  mkdir -p "$home/.config/pi-container/private" "$home/pi-backups/20260101" "$home/.fleet/sessions/s1" \
    "$home/.config/pi-container-dev" "$world/images" "$world/networks" "$world/containers" "$world/volumes"
  printf 'OPENROUTER_API_KEY=sk-or-v1-real\n' > "$home/.config/pi-container/env"
  chmod 600 "$home/.config/pi-container/env"
  : > "$home/pi-backups/20260101/s.jsonl"
}

migrate() { # answers
  printf '%b' "$1" | run_it env HOME="$home" CONTAINER_CLI="$fake" FAKE_CONTAINER_WORLD="$world" \
    FAKE_CONTAINER_LOG="$logfile" bash "$run_sh" migrate
}

case_migrate() {
  v7_home migrate
  # profile, backups, keep?, fleet, another profile, move dev?, go ahead?
  migrate "\\n\\nn\\n\\n$home/.config/pi-container-dev/\\nrel\\n$home/nope\\n\\033[D$home\\n-\\ny\\ny\\n"
  expect_status 0 "migrate moves a v7 layout"
  contains "is already listed" "$(e)" "a found profile typed again is listed once"
  contains "rel is not an absolute path" "$(e)" "a relative profile path is asked again"
  contains "\$HOME/nope is not a directory" "$(e)" "a missing profile path is asked again"
  contains "control characters" "$(e)" "a path with an arrow-key escape is asked again"
  eq 1 "$(e | grep -c 'move profile')" "one question per profile"
  [ -f "$home/.pic/config/env" ] && pass || fail "the env file moved with the default profile"
  [ -f "$home/.pic/backups/20260101/s.jsonl" ] && pass || fail "backups moved"
  [ -d "$home/.pic/fleet/sessions/s1" ] && pass || fail "fleet data moved"
  [ -d "$home/.pic/profiles/dev" ] && pass || fail "profile dev moved"
  [ ! -e "$home/.config/pi-container" ] && [ ! -e "$home/pi-backups" ] && [ ! -e "$home/.fleet" ] &&
    [ ! -e "$home/.config/pi-container-dev" ] && pass || fail "a v7 path is left behind"
  eq 700 "$(pi_file_mode "$home/.pic")" "~/.pic is mode 700"
  eq 600 "$(pi_file_mode "$home/.pic/overrides.env")" "overrides.env is mode 600"
  contains "# pic overrides v1, written " "$(head -n 1 "$home/.pic/overrides.env")" "overrides.env has the v1 header"
  contains "# moved \$HOME/.config/pi-container-dev -> \$HOME/.pic/profiles/dev" "$(cat "$home/.pic/overrides.env")" "overrides.env records the moves"
  not_contains "$home" "$(o)$(e)$(cat "$home/.pic/overrides.env")" "migrate never spells out the home folder"
  not_contains "PI_BACKUP_DIR" "$(cat "$home/.pic/overrides.env")" "nothing kept, nothing overridden"
  not_contains "sk-or-v1-real" "$(o)$(e)" "migrate prints no key"
  run_it env HOME="$home" PI_ENV_FILE="$home/.pic/config/env" bash "$run_sh" config
  expect_status 0 "run.sh runs after the migration"
  migrate '\n'
  expect_status 1 "a second migrate exits early"
  contains "already exists" "$(e)" "it names the existing ~/.pic"

  v7_home migrate-keep
  migrate '\n\ny\n\n-\nn\ny\n'
  expect_status 0 "migrate keeps the backups when asked"
  [ -f "$home/pi-backups/20260101/s.jsonl" ] && pass || fail "kept backups stay"
  contains "PI_BACKUP_DIR=\$HOME/pi-backups" "$(cat "$home/.pic/overrides.env")" "overrides.env names the kept backups"
  [ -d "$home/.config/pi-container-dev" ] && pass || fail "a declined profile stays"
  run_it env HOME="$home" PI_ENV_FILE="$home/.pic/config/env" bash "$run_sh" config
  expect_status 0 "kept backups don't block run.sh"

  v7_home migrate-abort
  migrate '\n\nn\n\n-\nn\nn\n'
  expect_status 1 "declining the plan aborts"
  [ ! -e "$home/.pic" ] && [ -d "$home/.config/pi-container" ] && pass || fail "an aborted migrate changed something"

  v7_home migrate-proxy
  proxy_running_json > "$world/containers/pi-proxy.json"
  migrate '\n\nn\n\n-\ny\ny\n'
  expect_status 1 "migrate refuses while pi-proxy runs"
  contains "stop pi-proxy" "$(e)" "the refusal says how to stop it"
  [ ! -e "$home/.pic" ] && pass || fail "a refused migrate created ~/.pic"

  v7_home migrate-v2
  mkdir -p "$home/.pic"
  migrate '\n'
  expect_status 1 "migrate exits early when ~/.pic exists"
  [ -d "$home/.config/pi-container" ] && pass || fail "an early exit moved something"
}

# PI_EXTRA_TUNNEL adds hosts to the profile's tunnel; a changed set recreates
# the shared proxy, and a bad entry starts nothing.
case_extra_tunnel() {
  new_case extratunnel
  image_json "$pi_now" > "$world/images/pi-full_local.json"
  image_json "$pi_now" > "$world/images/pi-proxy_local.json"
  network_json "172.30.240.0/24" > "$world/networks/pi-locked.json"
  printf 'pi-locked\n' > "$world/networks.list"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "run without an extra tunnel"
  : > "$logfile"
  case_env="PI_EXTRA_TUNNEL=https://a.convex.site"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 0 "run with PI_EXTRA_TUNNEL"
  log_has "delete --force pi-proxy" "an extra tunnel recreates the proxy"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" pi)
  log_lacks "delete --force pi-proxy" "the same extra tunnel keeps the proxy"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'extra    https://a.convex.site (PI_EXTRA_TUNNEL, env)' "$(o)" "config names the extra tunnel"
  printf 'PI_EXTRA_TUNNEL=b.convex.site\n' >> "$cfg/env"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq '["a.convex.site"] env' "$(o | jq -c -r '"\(.egress_profile.tunnel[-1:]) \(.source.extra_tunnel)"')" "the shell beats the env file"
  case_env=""
  (cd "$t/project" && pi "$run_sh" --egress offline --model-url http://gateway:8090 config --json)
  eq '["b.convex.site"] env file ["b.convex.site"]' "$(o | jq -c -r '"\(.egress_profile.tunnel) \(.source.extra_tunnel) \(.extra_tunnel)"')" "the env file adds to any profile"
  : > "$logfile"
  case_env="PI_EXTRA_TUNNEL=http://a.convex.site"
  (cd "$t/project" && pi "$run_sh" pi)
  expect_status 2 "a bad extra tunnel is refused"
  contains 'PI_EXTRA_TUNNEL (env) entry "http://a.convex.site" is not' "$(e)" "the bad entry is named"
  log_lacks "CALL run" "a bad extra tunnel starts nothing"
  rm -f "$world/containers/pi-proxy.json"
  : > "$logfile"
  case_env="PI_EXTRA_TUNNEL=a.convex.site PI_PROXY_WAIT=0"
  (cd "$t/project" && pi "$run_sh" pi)
  log_has 'PI_PROXY_TUNNEL=github.com\,api.github.com\,codeload.github.com\,objects.githubusercontent.com\,raw.githubusercontent.com\,uploads.github.com\,a.convex.site -e' "the proxy gets the merged tunnel"
}

# model_url names a provider (providers/*.json, or $cfg/providers/NAME.json):
# pi-proxy intercepts its hosts and adds its key from the env file, and Pi
# holds the placeholder in that key's name. machine.env can name one.
case_provider_route() {
  offline_world provider
  case_env=""
  local f
  (cd "$t/project" && pi "$run_sh" --model-url anthropic pi)
  expect_status 1 "anthropic without its key is refused"
  contains "set ANTHROPIC_API_KEY in $scfg/env" "$(e)" "the missing key is the provider's"
  log_lacks "CALL run" "a missing key starts nothing"
  printf 'ANTHROPIC_API_KEY=sk-ant-real\n' >> "$cfg/env"
  rm -f "$cfg/settings.json"
  # Absent proxy: the new one gets the route; the fake publishes no address.
  rm -f "$world/containers/pi-proxy.json"
  : > "$logfile"
  (cd "$t/project" && PI_PROXY_WAIT=0 pi "$run_sh" --model-url anthropic pi)
  log_has "-e PI_PROXY_ROUTE=anthropic -e PI_PROXY_ROUTE_HOSTS=api.anthropic.com -e PI_PROXY_KEY_NAME=ANTHROPIC_API_KEY -e PI_PROXY_AUTH_HEADER=x-api-key -e PI_PROXY_AUTH_PREFIX= -e PI_PROXY_PLACEHOLDER=pi-proxy-placeholder" "pi-proxy gets the provider's route"
  log_lacks "PI_PROXY_MODEL_HOST" "a provider has no model server"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --model-url anthropic pi)
  expect_status 0 "anthropic run"
  contains 'egress=standard model_url=anthropic' "$(e)" "the run announces the provider"
  eq "ANTHROPIC_API_KEY=sk-ant-real" "$(cat "$cfg/private/proxy.env")" "proxy.env holds only the provider's key"
  log_has "-e ANTHROPIC_API_KEY=pi-proxy-placeholder" "Pi holds the placeholder in the provider's name"
  log_lacks "OPENROUTER_API_KEY=" "Pi gets no OpenRouter variable"
  log_lacks "sk-ant-real" "the real key never appears in argv"
  log_lacks "pi-models/" "a provider gets no models.json"
  eq 'anthropic null' "$(jq -c -r '"\(.defaultProvider) \(.defaultModel)"' "$cfg/settings.json")" "a new settings file starts on the provider"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --model-url openrouter pi)
  expect_status 0 "back to openrouter"
  log_has "delete --force pi-proxy" "changing the provider recreates the proxy"
  eq "OPENROUTER_API_KEY=sk-or-v1-real" "$(cat "$cfg/private/proxy.env")" "proxy.env follows the provider"
  # machine.env names the provider, as it names a model server.
  printf '# pic machine v1\nPI_MODEL_URL=anthropic\n' > "$home/.pic/machine.env"
  chmod 644 "$home/.pic/machine.env"
  (cd "$t/project" && pi "$run_sh" config)
  contains 'model_url  anthropic                  machine' "$(o)" "machine.env sets the provider"
  contains "provider anthropic, $root/providers/anthropic.json" "$(o)" "config names the provider file"
  contains 'models   api.anthropic.com with ANTHROPIC_API_KEY from the env file; Pi holds a placeholder' "$(o)" "config names host and key"
  (cd "$t/project" && pi "$run_sh" config --json)
  eq 'anthropic ["api.anthropic.com"] ANTHROPIC_API_KEY ANTHROPIC_API_KEY pi-proxy-placeholder null' \
    "$(o | jq -c -r '"\(.provider.name) \(.provider.hosts | tojson) \(.provider.key) \(.provider.key_name) \(.provider.placeholder) \(.model_context)"')" "config --json names the provider"
  (cd "$t/project" && pi "$run_sh" --model-url http://gateway:8090 config --json)
  eq 'openrouter null OPENROUTER_API_KEY sk-or-v1-placeholder' \
    "$(o | jq -c -r '"\(.provider.name) \(.provider.key) \(.provider.key_name) \(.provider.placeholder)"')" "a model server takes Pi's openrouter calls, keyless"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --allow-egress pi)
  expect_status 0 "--allow-egress with a provider"
  contains 'ANTHROPIC_API_KEY=sk-ant-real' "$(cat "$cfg/private/egress.env")" "egress.env has the provider's key"
  not_contains 'OPENROUTER_API_KEY' "$(cat "$cfg/private/egress.env")" "egress.env has no other key"
  contains 'the container gets the real ANTHROPIC_API_KEY' "$(e)" "egress names the provider's key"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress offline pi)
  expect_status 2 "offline refuses a provider"
  contains 'provider anthropic is refused offline' "$(e)" "offline names the provider"
  # A tunnel host the provider intercepts is refused, for that provider only.
  mkdir -p "$cfg/egress"
  printf '{"v":1,"tunnel":["api.anthropic.com"],"model_url":"any","github_token":false}\n' > "$cfg/egress/lab.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --egress lab pi)
  expect_status 2 "a tunnel the provider intercepts is refused"
  contains 'egress lab tunnels api.anthropic.com, which provider anthropic intercepts to add its key' "$(e)" "the overlap is named"
  (cd "$t/project" && pi "$run_sh" --egress lab --model-url openrouter config)
  expect_status 0 "the same tunnel with another provider"
  case_env="PI_EXTRA_TUNNEL=api.anthropic.com"
  (cd "$t/project" && pi "$run_sh" config)
  expect_status 2 "an extra tunnel the provider intercepts is refused"
  contains 'egress standard with PI_EXTRA_TUNNEL tunnels api.anthropic.com' "$(e)" "the extra tunnel is named"
  case_env=""
  rm -rf "$cfg/egress"
  # A provider of your own, named for Pi's provider id.
  mkdir -p "$cfg/providers"
  printf '{"v":1,"hosts":["api.deepseek.com"],"key":"DEEPSEEK_API_KEY","header":"Authorization","prefix":"Bearer "}\n' > "$cfg/providers/deepseek.json"
  printf 'DEEPSEEK_API_KEY=sk-ds-real\n' >> "$cfg/env"
  rm -f "$world/containers/pi-proxy.json"
  : > "$logfile"
  (cd "$t/project" && PI_PROXY_WAIT=0 pi "$run_sh" --model-url deepseek pi)
  log_has "-e PI_PROXY_ROUTE=deepseek -e PI_PROXY_ROUTE_HOSTS=api.deepseek.com -e PI_PROXY_KEY_NAME=DEEPSEEK_API_KEY -e PI_PROXY_AUTH_HEADER=Authorization -e PI_PROXY_AUTH_PREFIX=Bearer\\  -e PI_PROXY_PLACEHOLDER=pi-proxy-placeholder" "a user provider reaches pi-proxy"
  eq "DEEPSEEK_API_KEY=sk-ds-real" "$(cat "$cfg/private/proxy.env")" "a user provider's key goes to pi-proxy"
  printf '{"v":1,"hosts":["api.deepseek.com"],"key":"GITHUB_TOKEN","header":"Authorization"}\n' > "$cfg/providers/deepseek.json"
  : > "$logfile"
  (cd "$t/project" && pi "$run_sh" --model-url deepseek pi)
  expect_status 2 "a bad provider file is refused"
  contains "deepseek.json key cannot be GITHUB_TOKEN" "$(e)" "the bad file names why"
  log_lacks "CALL run" "a bad provider file starts nothing"
  (cd "$t/project" && pi "$run_sh" --model-url mistral config)
  expect_status 2 "an unknown provider is refused"
  contains "model_url \"mistral\" is neither a built-in provider (openrouter anthropic openai google), $scfg/providers/mistral.json, nor http://HOST:PORT" "$(e)" "the unknown provider is named"
  (cd "$t/project" && pi "$run_sh" --model-url Anthropic config)
  expect_status 2 "a bad provider name is refused"
  contains "--model-url must be a provider (openrouter anthropic openai google, or NAME for $scfg/providers/NAME.json) or http://HOST:PORT" "$(e)" "the forms are named"
  rm -rf "$cfg/providers"
  proxy_running_json > "$world/containers/pi-proxy.json"
  printf '172.30.240.2\n' > "$cfg/private/proxy.addr"
  # check asks pi-proxy which route it holds and the provider through it.
  fake_vm_curl "$t/vmbin"
  printf 'standard\n' > "$t/vmbin/egress"
  printf 'anthropic\n' > "$t/vmbin/route"
  printf 200 > "$t/vmbin/connect"
  # No token, so check runs no gh against the real GitHub.
  sed -i.bak '/^GITHUB_TOKEN=/d' "$cfg/env" && rm -f "$cfg/env.bak"
  mkdir -p "$t/disk"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check
  )
  contains 'Pi has the placeholder in ANTHROPIC_API_KEY' "$(o)" "check sees the placeholder"
  contains 'pi-proxy routes anthropic' "$(o)" "check confirms the proxy's route"
  contains 'Pi has anthropic models' "$(o)" "check sees Pi's models for the provider"
  contains 'api.anthropic.com answers /v1/models (HTTP 200) with the key pi-proxy adds' "$(o)" "check asks the provider"
  contains 'anthropic-version: 2023-06-01' "$(cat "$t/vmbin/headers")" "check sends the provider's check headers"
  not_contains 'FAIL: pi-proxy' "$(o)" "check sees the route"
  printf 401 > "$t/vmbin/provider"
  printf 'openrouter\n' > "$t/vmbin/route"
  printf 'provider model\nopenrouter x/y\n' > "$t/vmbin/pi-models"
  : > "$logfile"
  (
    cd "$t/project" || exit 1
    export FAKE_CONTAINER_EXEC="$t/disk" FAKE_CONTAINER_PATH="$t/vmbin"
    pi "$run_sh" check
  )
  contains 'FAIL: api.anthropic.com refused the key pi-proxy adds (HTTP 401); check ANTHROPIC_API_KEY in the env file' "$(o)" "check fails on a refused key"
  contains "FAIL: pi-proxy reports route 'openrouter', not anthropic" "$(o)" "check fails on another route"
  contains 'FAIL: Pi lists no anthropic models' "$(o)" "check fails when Pi has no model for the provider"
  [ "$(s)" != 0 ] && pass || fail "a failed provider check exits nonzero"
  rm -f "$home/.pic/machine.env"
}

for c in case_normal_run case_check_enforcer case_tokenless_run case_tokenless_check case_pack_missing_pi \
         case_egress_run case_egress_clone case_egress_refusals case_egress_requires_key \
         case_network_nat_refused case_network_escaped_subnet \
         case_proxy_unknown_state case_manual_clone case_manual_clone_env case_manual_clone_env_mode \
         case_clear_list case_clear_list_runtime_down case_clear_list_unlabelled_profile \
         case_clear_list_dead_profile \
         case_nuke_agent case_nuke_agent_without_image case_nuke_clones_scoped \
         case_nuke_profile case_nuke_profile_rejects_instance case_export_import \
         case_option_guards case_nuke_all case_mount_guards case_fleet_state case_pi_ctr_stop \
         case_netlock_modes case_netlock_capability case_proxy_running_no_addr case_model_url \
         case_config_command case_images_command \
         case_min case_enforcer_check_script case_offline_run case_offline_refusals case_offline_check \
         case_local_model_no_key case_no_env_file case_machine_env case_stale_image case_model_context case_tokenless_clone case_clone_boot_origin case_pic_home case_migrate case_extra_tunnel case_scratch case_no_capabilities case_provider_route; do
  "$c"
done

finish
