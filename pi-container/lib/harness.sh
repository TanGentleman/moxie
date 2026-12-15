# Harnesses: the coding agents a run can start (pi, crush). Sourced, never
# executed; needs jq.
#
# A harness is
#   - a name in pi_harness_names and pi_harness_valid (lib/validate.sh): the
#     value of --harness / PI_HARNESS, the command a run starts by default,
#     and the image capability the run needs (images.sh pi_pack_caps, the
#     Dockerfile's PI_CONTAINER_CAPABILITIES);
#   - a binary in every Pi pack (Dockerfile), with its network switches off
#     in the image's env;
#   - an adapter here: what run.sh writes on the host and mounts read-only so
#     the harness calls https://openrouter.ai/api/v1 through pi-proxy with the
#     placeholder key, and, with an http model_url, knows the model server's
#     context window (pi_model_context) so it compacts in time;
#   - its state below /root/.pi/agent, the instance's agent volume;
#   - a section in run.sh check.
# pi-proxy, the egress lock, keys, clones and mounts are the same for every
# harness. Fleet turns run pi only (pi-ctr --harness pi).

# ---------------------------------------------------------------------- pi

# The OpenRouter model ids a run's Pi may use, once each: the settings file's
# defaultModel, then each --model in the command (fleet passes the session's),
# without an openrouter/ prefix or a :thinking suffix.
pi_model_ids() { # settings file, command args...
  local f=$1 prev="" a
  shift
  {
    jq -r 'select((.defaultProvider // "openrouter") == "openrouter") | .defaultModel // empty' "$f" 2>/dev/null || true
    for a in "$@"; do
      case $a in --model=*) printf '%s\n' "${a#--model=}" ;; esac
      [ "$prev" != --model ] || printf '%s\n' "$a"
      prev=$a
    done
  } | sed -E -e 's#^openrouter/##' -e 's#:(off|minimal|low|medium|high|xhigh|max)$##' | awk 'NF && !/^-/ && !seen[$0]++'
}

# Pi's models.json for those ids (stdin, one per line): each gets the context
# window, and a quarter of it, at most 32768, for one reply.
pi_models_json() { # context
  jq -Rn --argjson n "$1" '{providers: {openrouter: {modelOverrides:
    ([inputs | select(. != "") | {key: ., value: {contextWindow: $n, maxTokens: ([($n / 4 | floor), 32768] | min)}}]
     | from_entries)}}}'
}

# ------------------------------------------------------------------- crush

# Crush's config, as run.sh mounts it at /etc/pi-crush/crush.json (the image
# sets CRUSH_GLOBAL_CONFIG=/etc/pi-crush): the profile's crush.json (stdin,
# yours to edit) with what the run needs on top.
#   - Crush's built-in openrouter provider takes $OPENROUTER_API_KEY, Pi's
#     placeholder behind pi-proxy, so no key in the file reaches the VM. It
#     always calls https://openrouter.ai/api/v1 (Crush ignores its base_url),
#     so pi-proxy routes it as it routes Pi: to OpenRouter, or to model_url.
#   - No provider catalog fetch and no metrics (the image's env says the
#     same; the file keeps it so for a crush started with env -i).
#   - models.large defaults to the Pi default, thinkingmachines/inkling-2-small
#     on openrouter; models.small to models.large.
#   - With a context (an http model_url), each openrouter model the run may
#     use (large, small, and each -m/--model/--small-model in the command,
#     without an openrouter/ prefix) is defined with that context_window and
#     a quarter of it, at most 32768, for one reply, as for Pi: Crush
#     summarizes before the model server refuses a prompt. Crush's catalog
#     providers are off, and openrouter is an OpenAI-compatible provider on
#     https://openrouter.ai/api/v1, so the model picker offers only those
#     models, all of which the model server answers.
#   - Behind pi-proxy, web_search and sourcegraph are off: pi-proxy refuses
#     their hosts.
pi_crush_default_model=thinkingmachines/inkling-2-small
pi_crush_config() { # context or "", proxied (1/0), command args... ; stdin: the profile's crush.json
  local ctx=$1 proxied=$2 prev="" a ids
  shift 2
  ids=$(
    for a in "$@"; do
      case $a in --model=*|--small-model=*) printf '%s\n' "${a#*=}" ;; esac
      case $prev in -m|--model|--small-model) printf '%s\n' "$a" ;; esac
      prev=$a
    done
  )
  jq --arg ctx "$ctx" --argjson proxied "$proxied" --arg def "$pi_crush_default_model" --arg ids "$ids" '
    if type != "object" then error("crush.json must be a JSON object") else . end
    | (.models // {}) as $m
    | ($m.large // {provider: "openrouter", model: $def}) as $large
    | ($m.small // $large) as $small
    | (.options // {}) as $o
    | (.providers // {}) as $p
    | . + {
        models: ($m + {large: $large, small: $small}),
        options: ($o + {disable_provider_auto_update: true, disable_metrics: true}
          + (if $proxied == 1 then {disabled_tools: ((($o.disabled_tools // []) + ["web_search", "sourcegraph"]) | unique)} else {} end)
          + (if $ctx == "" then {} else {disable_default_providers: true} end)),
        providers: ($p + {openrouter: (($p.openrouter // {}) + {api_key: "$OPENROUTER_API_KEY"}
          + (if $ctx == "" then {} else
              ($ctx | tonumber) as $n
              | {models: ([($large, $small) | select((.provider // "openrouter") == "openrouter") | .model // empty]
                  + ($ids | split("\n")) | map(select(. != "" and (startswith("-") | not)) | sub("^openrouter/"; "")) | unique
                  | map({id: ., name: (. + " (model_url)"), context_window: $n,
                         default_max_tokens: ([($n / 4 | floor), 32768] | min),
                         pricing: {input: 0, output: 0, cache_create: 0, cache_hit: 0},
                         reasoning: {thinking: "toggleable",
                           effort_levels: [{value: "low", display: "Low"}, {value: "medium", display: "Medium"}, {value: "high", display: "High"}],
                           default_effort_level: "medium"},
                         capabilities: {vision: false, audio: false}})),
                 type: "completions", base_url: "https://openrouter.ai/api/v1",
                 name: ($p.openrouter.name // "OpenRouter"), discover_models: false}
            end))})
      }'
}

# The profile's crush.json as run.sh seeds it, once; then it is yours.
pi_crush_seed() {
  jq -n --arg def "$pi_crush_default_model" '{"$schema": "https://charm.land/crush.json",
    models: {large: {provider: "openrouter", model: $def}, small: {provider: "openrouter", model: $def}}}'
}
