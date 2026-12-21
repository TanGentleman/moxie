# Model providers: which cloud API pi-proxy sends Pi's model calls to, and
# how it adds the key. model_url names one (or is an http model server, which
# Pi reaches through the openrouter provider). The built-ins are
# pi-container/providers/*.json; a provider of your own is
# $PI_CONFIG_DIR/providers/NAME.json and cannot reuse a built-in name. NAME is
# Pi's provider id (pi --list-models NAME), since Pi picks the provider by
# the key it holds and fleet passes --provider NAME.
#   {"v": 1, "about": "one line",
#    "hosts": ["api.example.com", "*.example.com"],
#    "key": "EXAMPLE_API_KEY", "header": "Authorization", "prefix": "Bearer ",
#    "placeholder": "...", "check": {"path": "/v1/models", "headers": {...}}}
# hosts: what pi-proxy intercepts (with its own CA) for this provider; "*."
#   matches one more label, as a certificate's wildcard does.
# key: the env-file name of the real key, and the name Pi reads; Pi gets the
#   placeholder (default pi-proxy-placeholder) in it, and pi-proxy replaces
#   Pi's auth headers with HEADER: PREFIX KEY. Header auth only.
# check: optional; what run.sh check asks the provider through pi-proxy.
# Sourced, never executed; needs jq.

pi_provider_builtin_names="openrouter anthropic openai google"
pi_provider_default_placeholder="pi-proxy-placeholder"

pi_provider_jq_defs='
  def bad($m): "error:" + $m;
  def host: type == "string" and test("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$");
  def pattern: type == "string" and ((startswith("*.") and (.[2:] | host)) or host);
  def line($n): type == "string" and length <= $n and (explode | all(. >= 32 and . < 127));'

# Prints the provider's file. Returns 1 when NAME is neither built in nor in
# the user directory.
pi_provider_file() { # name, builtin-dir, user-dir
  case " $pi_provider_builtin_names " in
    *" $1 "*) printf '%s/%s.json\n' "$2" "$1"; return 0 ;;
  esac
  [ -f "$3/$1.json" ] || return 1
  printf '%s/%s.json\n' "$3" "$1"
}

# Prints "HOSTS<US>KEY<US>HEADER<US>PREFIX<US>PLACEHOLDER<US>CHECK_PATH<US>CHECK_HEADERS"
# (US is \x1f; HOSTS is comma-separated; CHECK_HEADERS is "Name: value"
# lines joined by \x1e; CHECK_PATH and CHECK_HEADERS may be empty). On a bad
# file prints the reason and returns 1.
pi_provider_read() { # file
  local out
  if [ ! -f "$1" ] || [ ! -r "$1" ]; then
    printf 'is not a readable file\n'
    return 1
  fi
  if ! out=$(jq -rs '
      '"$pi_provider_jq_defs"'
      def known: ["v", "about", "hosts", "key", "header", "prefix", "placeholder", "check"];
      def reserved: ["host", "content-length", "transfer-encoding", "connection", "proxy-authorization", "proxy-connection", "cookie"];
      if length != 1 or (.[0] | type) != "object" then bad("must hold one JSON object")
      else .[0]
        | if .v != 1 then bad("needs \"v\": 1, not \(.v | tojson)")
          elif (keys - known) != [] then bad("has unknown key \((keys - known)[0] | tojson)")
          elif has("about") and (.about | line(200) | not) then bad("about must be one line of at most 200 characters")
          elif (.hosts | type) != "array" or (.hosts | length) < 1 or (.hosts | length) > 16 or (.hosts | any(pattern | not)) then
            bad("hosts must be a list of 1 to 16 lowercase host names, each may start with *.")
          elif (.hosts | unique | length) != (.hosts | length) then bad("hosts lists a host twice")
          elif (.key | type) != "string" or (.key | test("^[A-Z][A-Z0-9_]{0,62}_(KEY|TOKEN)$") | not) then
            bad("key must be an env-file name in capitals that ends in _KEY or _TOKEN, such as EXAMPLE_API_KEY")
          elif .key == "GITHUB_TOKEN" then bad("key cannot be GITHUB_TOKEN; pi-proxy would send it to the provider")
          elif (.header | type) != "string" or (.header | test("^[A-Za-z][A-Za-z0-9-]{0,62}$") | not) then
            bad("header must be an HTTP header name, such as Authorization or x-api-key")
          elif (.header | ascii_downcase) as $h | reserved | index([$h]) then bad("header cannot be \(.header)")
          elif has("prefix") and (.prefix | line(32) | not) then bad("prefix must be at most 32 printable characters, such as \"Bearer \"")
          elif has("placeholder") and ((.placeholder | type) != "string" or (.placeholder | test("^[A-Za-z0-9._-]{8,64}$") | not)) then
            bad("placeholder must be 8 to 64 letters, digits, dots, dashes or underscores")
          elif has("check") and ((.check | type) != "object" or (.check | keys - ["path", "headers"]) != []) then
            bad("check must be {\"path\": ..., \"headers\": {...}}")
          elif has("check") and (.check.path | type == "string" and test("^/[!-~]{0,199}$") | not) then
            bad("check.path must start with / and hold no spaces")
          elif has("check") and (.check | has("headers")) and ((.check.headers | type) != "object"
              or (.check.headers | to_entries | any((.key | test("^[A-Za-z][A-Za-z0-9-]{0,62}$") | not) or (.value | line(200) | not)))) then
            bad("check.headers must map header names to one-line values")
          else [(.hosts | join(",")), .key, .header, (.prefix // ""), (.placeholder // "'"$pi_provider_default_placeholder"'"),
                (.check.path // ""), ((.check.headers // {}) | to_entries | map("\(.key): \(.value)") | join("\u001e"))]
            | join("\u001f")
          end
      end' "$1" 2>/dev/null); then
    printf 'is not valid JSON\n'
    return 1
  fi
  case $out in
    error:*) printf '%s\n' "${out#error:}"; return 1 ;;
  esac
  printf '%s\n' "$out"
}

# Whether HOST is one of the provider's hosts: an exact name, or "*.DOMAIN"
# with one label in front of DOMAIN.
pi_provider_has_host() { # hosts csv, host
  local IFS=, p d label
  for p in $1; do
    case $p in
      "*."*)
        d=${p#\*.}
        case $2 in
          *."$d")
            label=${2%."$d"}
            case $label in ''|*.*) ;; *) return 0 ;; esac ;;
        esac ;;
      *) [ "$p" != "$2" ] || return 0 ;;
    esac
  done
  return 1
}

# The first tunnel host the provider intercepts, or nothing. pi-proxy cannot
# both tunnel a host and intercept it to add the key.
pi_provider_overlap() { # hosts csv, tunnel csv
  local IFS=, h
  for h in $2; do
    if pi_provider_has_host "$1" "$h"; then printf '%s\n' "$h"; return 0; fi
  done
}

# Every key name the built-in providers read, one per line.
pi_provider_builtin_keys() { # builtin-dir
  local n
  for n in $pi_provider_builtin_names; do
    jq -r '.key // empty' "$1/$n.json" 2>/dev/null
  done
}
