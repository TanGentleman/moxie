# The three settings that decide what a run is: the image pack, the egress
# profile, and where model calls go (model_url: a provider from
# lib/provider.sh, or an http model server). Each comes from a flag, then an
# env var (PI_IMAGE, PI_EGRESS, PI_MODEL_URL), then machine.env, then the
# default. Sourced, never executed; needs jq, lib/validate.sh and
# lib/egress.sh. Secrets stay in the env file.

pi_config_default_image=full
pi_config_default_egress=standard
pi_config_default_model_url=openrouter

# The effective value and where it came from. Prints "VALUE SOURCE".
pi_config_pick() { # flag-value, env-value, default, [env-value source: env]
  if [ -n "${1:-}" ]; then printf '%s flag\n' "$1"
  elif [ -n "${2:-}" ]; then printf '%s %s\n' "$2" "${4:-env}"
  else printf '%s default\n' "$3"
  fi
}

# The context window Pi is told for the model behind an http model_url, in
# tokens; empty for a provider. Pi's catalog has the cloud model's window (1M
# for Inkling 2) and compacts only 16384 tokens below it, far past what a Mac
# holds, so a local model would refuse the prompt first and Pi would stop.
# PI_MODEL_CONTEXT sets it; without it, LOCAL_MODEL_CONTEXT, the size
# spikes/local-model's server takes, so one setting sizes both sides; else
# 65536, the default model file's context. Prints "TOKENS SOURCE"
# (SOURCE: PI_MODEL_CONTEXT, LOCAL_MODEL_CONTEXT or default).
pi_model_context_default=65536
pi_model_context() { # model_url, PI_MODEL_CONTEXT, LOCAL_MODEL_CONTEXT
  pi_model_url_is_http "$1" || return 0
  if [ -n "${2:-}" ]; then printf '%s PI_MODEL_CONTEXT\n' "$2"
  elif [ -n "${3:-}" ]; then printf '%s LOCAL_MODEL_CONTEXT\n' "$3"
  else printf '%s default\n' "$pi_model_context_default"; fi
}

# The provider Pi's settings file starts with: defaultProvider, openrouter
# when unset. Status 1 when the file is not a JSON object.
pi_settings_provider() { # settings file
  jq -er 'if type == "object" then .defaultProvider // "openrouter" else error("not an object") end' "$1" 2>/dev/null || return 1
}

# The OpenRouter model ids a run's Pi may use, once each: every openrouter
# model in Pi's catalog (pi-openrouter-models.txt, which the image build
# checks against the pinned Pi), so a model picked with /model is covered
# too; then the settings file's defaultModel and each --model in the command
# (fleet passes the session's), which may name a model the catalog lacks,
# without an openrouter/ prefix or a :thinking suffix. Catalog ids stay as
# Pi lists them (openrouter/auto is a model id). Status 1 when the
# list is missing or empty, or the settings file exists but is not a JSON
# object.
pi_model_ids() { # model list file, settings file, command args...
  local list=$1 f=$2 prev="" a ids def=""
  shift 2
  ids=$(cat "$list" 2>/dev/null) && [ -n "$ids" ] || return 1
  if [ -e "$f" ]; then
    def=$(jq -r 'select((.defaultProvider // "openrouter") == "openrouter") | .defaultModel // empty' "$f" 2>/dev/null) || return 1
  fi
  {
    printf '%s\n' "$ids"
    {
      printf '%s\n' "$def"
      for a in "$@"; do
        case $a in --model=*) printf '%s\n' "${a#--model=}" ;; esac
        [ "$prev" != --model ] || printf '%s\n' "$a"
        prev=$a
      done
    } | sed -E -e 's#^openrouter/##' -e 's#:(off|minimal|low|medium|high|xhigh|max)$##'
  } | awk 'NF && !/^-/ && !seen[$0]++'
}

# Pi's models.json for those ids (stdin, one per line): each gets the context
# window, and a quarter of it, at most 32768, for one reply.
pi_models_json() { # context
  jq -Rn --argjson n "$1" '{providers: {openrouter: {modelOverrides:
    ([inputs | select(. != "") | {key: ., value: {contextWindow: $n, maxTokens: ([($n / 4 | floor), 32768] | min)}}]
     | from_entries)}}}'
}

# The last NAME=value in an env file, carriage returns removed; nothing when
# the file or the line is missing.
pi_env_value() { # file, name
  local line
  [ -f "$1" ] && [ -r "$1" ] || return 0
  line=$(grep "^$2=" "$1" | tail -n 1 | tr -d '\r') || true
  printf '%s\n' "${line#*=}"
}

# How --clone O/R works behind pi-proxy (the mirror is
# $PI_CONFIG_DIR/mirrors/O/R.git, made on the Mac, mounted read-only):
#   push    from GitHub, and Pi can push: github.com is tunnelled, the profile
#           gives Pi GITHUB_TOKEN, the env file has one, and the pack has gh
#           (git's credential helper for the token).
#   nopush  github.com is tunnelled but Pi cannot push: from the mirror if
#           there is one, else from GitHub (public repos only).
#   mirror  no GitHub route: from the mirror, which must exist.
# Without push, nothing is pushed; fleet turns keep commits in repo.bundle.
pi_clone_mode() { # tunnel csv, profile github_token, GITHUB_TOKEN value, pack capabilities csv
  if ! pi_egress_tunnels "$1" github.com; then
    printf 'mirror\n'
  elif [ "$2" = true ] && [ -n "$3" ] && pi_egress_tunnels "$4" gh; then
    printf 'push\n'
  else
    printf 'nopush\n'
  fi
}

# Why Pi cannot push (pi_clone_mode is not push), for messages.
pi_clone_nopush_why() { # tunnel csv, profile github_token, GITHUB_TOKEN value, pack capabilities csv, egress name, pack, env file
  if ! pi_egress_tunnels "$1" github.com; then printf 'egress %s has no GitHub route\n' "$5"
  elif [ "$2" != true ]; then printf 'egress %s gives Pi no GitHub token\n' "$5"
  elif [ -z "$3" ]; then printf 'there is no GITHUB_TOKEN in %s\n' "$7"
  else printf 'the %s pack has no gh, so Pi gets no GitHub token\n' "$6"; fi
}

# Refuse an egress/model_url pair that cannot work. A profile whose model_url
# rule is "private" (offline) sends model calls only to an http model_url on
# gateway or a private IPv4 address. Prints the reason and returns 1.
pi_config_combo_check() { # egress name, its model_url rule, model_url
  local hostport
  [ "$2" = private ] || return 0
  if ! pi_model_url_is_http "$3"; then
    printf 'egress %s needs model_url http://HOST:PORT (a local model server); provider %s is refused %s\n' "$1" "$3" "$1"
    return 1
  fi
  hostport=$(pi_model_url_split "$3") || { printf 'bad model_url "%s"\n' "$3"; return 1; }
  case ${hostport% *} in
    gateway) return 0 ;;
  esac
  pi_offline_upstream_valid "${hostport% *}" && return 0
  printf 'egress %s needs model_url on gateway or a private IPv4 address (10/8, 172.16/12, 192.168/16, 169.254/16), not %s\n' "$1" "${hostport% *}"
  return 1
}

# run.sh config --json. provider is the Pi provider whose calls pi-proxy
# routes (openrouter for an http model_url), its file and hosts, and the
# env-file key it adds (null for an http model_url, which needs none), and
# the placeholder Pi holds in that key's name.
pi_config_json() { # image, image-source, egress, egress-source, model_url, model_url-source, tag, profile file, tunnel csv, model_url rule, github_token, extra tunnel, extra-source, model context, model context source, provider, provider file, provider hosts csv, provider key, key name, placeholder
  jq -cn --arg image "$1" --arg is "$2" --arg egress "$3" --arg es "$4" \
    --arg url "$5" --arg us "$6" --arg tag "$7" --arg pf "$8" --arg tunnel "$9" --arg rule "${10}" --arg token "${11}" \
    --arg extra "${12:-}" --arg xs "${13:-}" --arg ctx "${14:-}" --arg cs "${15:-}" \
    --arg prov "${16:-}" --arg provf "${17:-}" --arg provh "${18:-}" --arg provk "${19:-}" \
    --arg keyname "${20:-}" --arg ph "${21:-}" \
    '{v: 1, image: $image, tag: $tag, egress: $egress, model_url: $url,
      model_context: (if $ctx == "" then null else ($ctx | tonumber) end),
      provider: {name: $prov, file: $provf, hosts: ($provh | split(",") | map(select(. != ""))),
                 key: (if $provk == "" then null else $provk end), key_name: $keyname, placeholder: $ph},
      source: ({image: $is, egress: $es, model_url: $us} + (if $extra == "" then {} else {extra_tunnel: $xs} end)
        + (if $ctx == "" then {} else {model_context: $cs} end)),
      egress_profile: {file: $pf, tunnel: ($tunnel | split(",") | map(select(. != ""))), model_url: $rule, github_token: ($token == "true")}}
      + (if $extra == "" then {} else {extra_tunnel: ($extra | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))} end)'
}

# The pic NAME=value files, overrides.env and machine.env. Line 1 is
# "# pic KIND v1" (text after a comma is a note); then blank lines, "#"
# comments, and NAME=value lines, each NAME from KEYS and set once. A value is
# the rest of its line, carriage returns removed: no quotes, no expansion.
# Names that look like secrets are refused: secrets stay in the env file.
# Prints "LINE<tab>NAME<tab>VALUE" per setting, or the problem, returning 1.
pi_kv_read() { # file, kind, keys
  local f=$1 kind=$2 keys=$3 line n=0 k v seen=" "
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [ "$n" -eq 1 ]; then
      case $line in
        "# pic $kind v1"|"# pic $kind v1,"*) continue ;;
        *) printf '%s: line 1 must start "# pic %s v1"; this pic reads only v1\n' "$f" "$kind"; return 1 ;;
      esac
    fi
    case $line in ''|'#'*) continue ;; esac
    k=${line%%=*} v=${line#*=}
    case $k in
      *_KEY|*_TOKEN|*_SECRET|*_PASSWORD)
        if [ "$k" != "$line" ]; then
          printf '%s:%d: %s looks like a secret; secrets go in the env file\n' "$f" "$n" "$k"; return 1
        fi ;;
    esac
    case " $keys " in
      *" $k "*) [ "$k" != "$line" ] ;;
      *) false ;;
    esac || { printf '%s:%d: only %s may be set here\n' "$f" "$n" "$keys"; return 1; }
    case $seen in *" $k "*) printf '%s:%d: %s is set twice\n' "$f" "$n" "$k"; return 1 ;; esac
    seen="$seen$k "
    printf '%d\t%s\t%s\n' "$n" "$k" "$v"
  done < "$f"
  [ "$n" -gt 0 ] || { printf '%s is empty; line 1 must start "# pic %s v1"\n' "$f" "$kind"; return 1; }
}

# $PIC_HOME/overrides.env holds the paths pic migrate left in place
# (pi_kv_read, kind "overrides"): absolute paths, or paths that start with
# $HOME. An env var of the same name wins. Sets pi_overrides_error and returns
# 1 on a symlink, a group/world-readable file, or a bad line.
pi_overrides_keys="PI_BACKUP_DIR PI_ENV_FILE"
pi_overrides_error=""

pi_overrides_load() { # file
  local f=$1 lines n k v
  pi_overrides_error=""
  [ -e "$f" ] || [ -L "$f" ] || return 0
  if [ -L "$f" ] || [ ! -f "$f" ]; then pi_overrides_error=$(printf '%s must be a regular file' "$f"); return 1; fi
  case $(pi_file_mode "$f") in
    600|400) ;;
    *) pi_overrides_error=$(printf '%s must be mode 600 (chmod 600)' "$f"); return 1 ;;
  esac
  lines=$(pi_kv_read "$f" overrides "$pi_overrides_keys") || { pi_overrides_error=$lines; return 1; }
  while IFS=$'\t' read -r n k v; do
    [ -n "$k" ] || continue
    case $v in
      /*) ;;
      '$HOME'|'$HOME/'*) v=${HOME%/}${v#\$HOME} ;;
      *) pi_overrides_error=$(printf '%s:%d: %s must be an absolute path or start with $HOME' "$f" "$n" "$k"); return 1 ;;
    esac
    [ -n "${!k:-}" ] || printf -v "$k" '%s' "$v"
  done <<<"$lines"
}

# $PIC_HOME/machine.env holds what differs between Macs (pi_kv_read, kind
# "machine"): the run settings and the local model server's. You write it; no
# tool does. Each name the shell leaves empty takes the file's value, so the
# order is a flag, the shell, machine.env, the default. run.sh checks the PI_*
# values as it checks the shell's; spikes/local-model's model reads LOCAL_*.
# PI_MODEL_URL sends every prompt, and the code Pi reads, to the host it names,
# so whoever can write the file decides where the work goes: the file (a
# symlink's target) must be yours and not writable by group or others, and an
# owner or mode that cannot be read is refused too. Others may read it; it holds
# no secrets. Needs lib/paths.sh. Sets pi_machine_error and returns 1 on a bad
# file.
pi_machine_keys="PI_IMAGE PI_EGRESS PI_MODEL_URL PI_MODEL_CONTEXT LOCAL_MODEL LOCAL_MODEL_CONTEXT LOCAL_MODEL_REQUESTS LOCAL_MODEL_SERVER_ARGS"
pi_machine_error=""
pi_machine_names=" "   # the names machine.env set

pi_machine_load() { # file
  local f=$1 lines n k v mode uid me
  pi_machine_error="" pi_machine_names=" "
  [ -e "$f" ] || [ -L "$f" ] || return 0
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then pi_machine_error=$(printf '%s must be a readable file' "$(pi_show "$f")"); return 1; fi
  mode=$(pi_file_mode "$f" 2>/dev/null) uid=$(pi_file_uid "$f" 2>/dev/null) me=$(id -u)
  case $mode in ''|*[!0-7]*) mode="" ;; esac
  case $uid in ''|*[!0-9]*) uid="" ;; esac
  if [ -z "$mode" ] || [ -z "$uid" ]; then
    pi_machine_error=$(printf 'cannot read the owner and mode of %s, so cannot tell who may change where Pi sends prompts' "$(pi_show "$f")"); return 1
  fi
  if [ "$uid" != "$me" ]; then
    pi_machine_error=$(printf '%s belongs to uid %s, not you (uid %s), and it sets where Pi sends prompts; use a file of your own' "$(pi_show "$f")" "$uid" "$me"); return 1
  fi
  if [ $((8#$mode & 022)) -ne 0 ]; then
    pi_machine_error=$(printf '%s is mode %s, so group or others can change where Pi sends prompts; run: chmod go-w %s' "$(pi_show "$f")" "$mode" "$(pi_show "$f")"); return 1
  fi
  lines=$(pi_kv_read "$f" machine "$pi_machine_keys") || { pi_machine_error=$lines; return 1; }
  while IFS=$'\t' read -r n k v; do
    [ -n "$k" ] && [ -n "$v" ] && [ -z "${!k:-}" ] || continue
    printf -v "$k" '%s' "$v"
    pi_machine_names="$pi_machine_names$k "
  done <<<"$lines"
}

# Where a run setting's env value came from: "machine" or "env".
pi_machine_source() { # name
  case $pi_machine_names in *" $1 "*) printf 'machine\n' ;; *) printf 'env\n' ;; esac
}
