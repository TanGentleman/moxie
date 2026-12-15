#!/usr/bin/env bash
# Unit tests for the image pack catalog and build.sh argument handling.
set -uo pipefail

here=$(CDPATH= cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
. "$here/lib.sh"
. "$root/images.sh"

eq "min full zig tools editor" "$pi_pack_names" "all pack names"
eq "min full zig" "$pi_pi_pack_names" "Pi pack names"
eq min "$(pi_pack_target min)" "min target"
eq full "$(pi_pack_target full)" "full target"
eq full-zig "$(pi_pack_target zig)" "zig target"
eq tools "$(pi_pack_target tools)" "tools target"
eq editor "$(pi_pack_target editor)" "editor target"
for p in $pi_pack_names; do
  eq "pi-$p:local" "$(pi_pack_tag "$p")" "$p tag"
done
for p in agent agent-min agent-gh full-zig nope ''; do
  rc 1 "[$p] is not a pack" pi_pack_target "$p"
  rc 1 "[$p] has no tag" pi_pack_tag "$p"
  rc 1 "[$p] has no capabilities" pi_pack_caps "$p"
done
eq "/repo/build.sh min" "$(pi_pack_build_hint min /repo)" "build hint names the pack"
rc 0 "build help needs no container" env CONTAINER_CLI=missing-container bash "$root/build.sh" --help
help=$(CONTAINER_CLI=missing-container bash "$root/build.sh" --help)
contains "changed since it was built, or that records no source" "$help" "stale help covers an image with no hash"
contains "docs and tests included" "$help" "stale help says what counts as a source"
rc 2 "unknown pack rejected" env CONTAINER_CLI=true bash "$root/build.sh" nope
rc 2 "the removed agent pack is rejected" env CONTAINER_CLI=true bash "$root/build.sh" agent
rc 2 "build.sh needs a pack" env CONTAINER_CLI=true bash "$root/build.sh"

# The catalog and Dockerfile must name the same targets, with full as the last
# stage so a plain `container build` keeps producing the default image.
for p in $pi_pack_names; do
  target=$(pi_pack_target "$p")
  if grep -q "^FROM .* AS $target$" "$root/Dockerfile"; then pass; else fail "Dockerfile is missing target $target"; fi
done
last_from=$(awk '/^FROM /{line=$0} END{print line}' "$root/Dockerfile")
contains ' AS full' "$last_from" "full is the final Dockerfile stage"
# Only the zig-bearing packs carry Zig, zigpeek, Neovim or ZLS.
stage_body() { awk -v t="$1" '/^FROM /{on = ($NF == t)} on' "$root/Dockerfile"; }
for t in core agent agent-gh full; do
  body=$(stage_body "$t")
  not_contains "/opt/zig" "$body" "$t stage has no Zig"
  not_contains "nvim" "$body" "$t stage has no Neovim"
  not_contains "zls" "$body" "$t stage has no ZLS"
done
contains "enforcer" "$(stage_body core)" "core stage has enforcer"
contains "FROM agent-gh AS full" "$last_from" "full is agent-gh: Pi, gh and enforcer"
for t in tools full-zig; do
  contains "COPY --from=zig /opt/zig" "$(stage_body "$t")" "$t stage has Zig"
  contains "skills/zigpeek" "$(stage_body "$t")" "$t stage has the zigpeek skill"
done
contains 'PI_CONTAINER_CAPABILITIES="enforcer,netlock,pi,gh"' "$(stage_body agent-gh)" "full capabilities have no zig"
eq 5 "$(for p in $pi_pack_names; do pi_pack_tag "$p"; done | sort -u | wc -l | tr -d ' ')" "pack tags are unique"

# A target's stage chain: itself, then each FROM parent that is a stage.
stage_parent() { awk -v t="$1" '/^FROM /{ if ($NF == t) print $2 }' "$root/Dockerfile"; }
stage_chain() {
  local t=$1
  while grep -q "^FROM .* AS $t$" "$root/Dockerfile"; do
    printf '%s\n' "$t"
    t=$(stage_parent "$t")
  done
}
chain_body() { local t; for t in $(stage_chain "$1"); do stage_body "$t"; done; }
# The nearest PI_CONTAINER_CAPABILITIES in the chain is what the image records.
chain_caps() { chain_body "$1" | sed -n 's/.*PI_CONTAINER_CAPABILITIES="\([^"]*\)".*/\1/p' | head -n 1; }

eq "min base" "$(stage_chain min | tr '\n' ' ' | sed 's/ $//')" "min is built FROM base only"
min=$(chain_body min)
not_contains "COPY --from" "$min" "min copies from no other stage, so it never waits for the zig stage"
not_contains "enforcer" "$min" "min has no enforcer"
not_contains " gh" "$min" "min has no gh"
not_contains "/opt/zig" "$min" "min has no Zig"
contains "pi-coding-agent@" "$min" "min installs Pi"
for tool in git jq ripgrep fd-find iptables curl; do
  contains " $tool " "$min" "min has $tool"
done
contains "COPY --from=zig /usr/local/bin/enforcer" "$(chain_body full)" "full copies enforcer from the zig stage"
# The catalog's capabilities are what each pack's stage records.
for p in $pi_pack_names; do
  eq "$(chain_caps "$(pi_pack_target "$p")")" "$(pi_pack_caps "$p")" "$p catalog capabilities match the Dockerfile"
done
for p in $pi_pi_pack_names; do
  contains ",pi," ",$(pi_pack_caps "$p")," "$p runs Pi"
  # The stage that installs Pi checks its openrouter list against the file
  # run.sh reads (offline, so pi.dev cannot change the list).
  body=$(chain_body "$(pi_pack_target "$p")")
  contains "COPY pi-container/pi-openrouter-models.txt " "$body" "$p copies Pi's model list"
  contains 'PI_OFFLINE=1 OPENROUTER_API_KEY=sk-or-v1-placeholder pi --list-models openrouter' "$body" "$p lists Pi's openrouter models offline"
  contains 'diff -u /usr/local/share/pi-container/pi-openrouter-models.txt' "$body" "$p fails when the list differs"
done
for p in tools editor; do
  not_contains ",pi," ",$(pi_pack_caps "$p")," "$p has no Pi"
done

# Capabilities match contents for every pack.
for p in $pi_pack_names; do
  t=$(pi_pack_target "$p")
  body=$(chain_body "$t")
  caps=",$(chain_caps "$t"),"
  has_cap() { case $caps in *",$1,"*) return 0 ;; esac; return 1; }
  has_body() { printf '%s' "$body" | grep -qF -- "$1"; }
  for pair in "enforcer|/usr/local/bin/enforcer" "pi|pi-coding-agent@" "gh|install -y --no-install-recommends gh" \
              "zig|/opt/zig /opt/zig" "netlock|iptables" "nvim|/opt/nvim-linux-arm64 /opt/nvim-linux-arm64" "zls|/opt/zls /opt/zls"; do
    cap=${pair%%|*} needle=${pair#*|}
    if has_cap "$cap"; then
      has_body "$needle" && pass || fail "$p lists $cap but does not install it"
    else
      has_body "$needle" && fail "$p installs $cap but does not list it" || pass
    fi
  done
done

stages=" $(awk '/^FROM /{for(i=1;i<=NF;i++) if($i=="AS") print $(i+1)}' "$root/Dockerfile" | tr '\n' ' ') "
for ref in $(sed -n 's/.*COPY --from=\([^ ]*\).*/\1/p' "$root/Dockerfile" | sort -u); do
  case $stages in
    *" $ref "*) pass ;;
    *) fail "COPY --from=$ref names no Dockerfile stage" ;;
  esac
done

# Source hashes: what each pack is built from, path and contents.
. "$root/names.sh"
eq "pi-container/Dockerfile pi-container/pi-openrouter-models.txt" "$(pi_pack_sources min | tr '\n' ' ' | sed 's/ $//')" "min is built from the Dockerfile and Pi's model list"
eq "pi-container/Dockerfile pi-container/pi-openrouter-models.txt enforcer" "$(pi_pack_sources full | tr '\n' ' ' | sed 's/ $//')" "full adds enforcer"
for p in zig tools editor; do
  eq "pi-container/Dockerfile pi-container/pi-openrouter-models.txt enforcer zigpeek" "$(pi_pack_sources "$p" | tr '\n' ' ' | sed 's/ $//')" "$p adds zigpeek"
done
rc 1 "no sources for an unknown pack" pi_pack_sources nope
for p in $pi_pack_names; do
  case $(pi_pack_source_hash "$p" "$root/..") in
    [0-9a-f]???????????????????????????????????????????????????????????????) pass ;;
    *) fail "$p has no source hash" ;;
  esac
done
eq "$(pi_pack_source_hash zig "$root/..")" "$(pi_pack_source_hash editor "$root/..")" "packs with the same sources share a hash"
src=$(mktemp -d)
mkdir -p "$src/pi-container" "$src/enforcer/src" "$src/enforcer/.zig-cache" "$src/enforcer/zig-out" "$src/zigpeek"
printf 'FROM x\n' > "$src/pi-container/Dockerfile"; printf 'a\n' > "$src/enforcer/src/main.zig"
h0=$(pi_pack_source_hash full "$src")
m0=$(pi_pack_source_hash min "$src")
printf 'junk\n' > "$src/enforcer/.zig-cache/o"; printf 'junk\n' > "$src/enforcer/zig-out/bin"; : > "$src/enforcer/.DS_Store"
eq "$h0" "$(pi_pack_source_hash full "$src")" "build output and .DS_Store do not count"
eq "$h0" "$(cd / && pi_pack_source_hash full "$src")" "the hash does not depend on the working directory"
printf 'b\n' > "$src/enforcer/src/main.zig"
h1=$(pi_pack_source_hash full "$src")
[ "$h0" != "$h1" ] && pass || fail "an enforcer edit does not change full's hash"
eq "$m0" "$(pi_pack_source_hash min "$src")" "min ignores enforcer"
mv "$src/enforcer/src/main.zig" "$src/enforcer/src/other.zig"
[ "$h1" != "$(pi_pack_source_hash full "$src")" ] && pass || fail "a rename does not change the hash"
# Coarse by design (docs/configuration.md): any file in enforcer/ counts, a
# doc included, whether Git tracks it or not; files beside the Dockerfile do not.
h2=$(pi_pack_source_hash full "$src")
printf 'docs\n' > "$src/enforcer/README.md"
[ "$h2" != "$(pi_pack_source_hash full "$src")" ] && pass || fail "a doc in enforcer/ does not change full's hash"
printf 'notes\n' > "$src/pi-container/README.md"
eq "$m0" "$(pi_pack_source_hash min "$src")" "files beside the Dockerfile do not count"
printf '# a comment\n' >> "$src/pi-container/Dockerfile"
[ "$m0" != "$(pi_pack_source_hash min "$src")" ] && pass || fail "a Dockerfile edit does not change min's hash"
m1=$(pi_pack_source_hash min "$src")
printf 'a/b\n' > "$src/pi-container/pi-openrouter-models.txt"
[ "$m1" != "$(pi_pack_source_hash min "$src")" ] && pass || fail "adding Pi's model list does not change min's hash"
m1=$(pi_pack_source_hash min "$src")
printf 'a/c\n' > "$src/pi-container/pi-openrouter-models.txt"
[ "$m1" != "$(pi_pack_source_hash min "$src")" ] && pass || fail "a model list edit does not change min's hash"
rc 1 "no hash without the sources" pi_pack_source_hash min "$src/nowhere"
rm -rf "$src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/container" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$BUILD_LOG"
EOF
chmod +x "$tmp/container"
BUILD_LOG="$tmp/log" CONTAINER_CLI="$tmp/container" bash "$root/build.sh" min --no-cache >/dev/null 2>&1
built=$(cat "$tmp/log" 2>/dev/null || true)
hash_min=$(test_source_hash min)
contains "build --no-cache --build-arg PI_CONTAINER_SOURCE_HASH=$hash_min -t pi-min:local --target min" "$built" "build.sh passes the source hash, target and tag"
contains "-f $root/Dockerfile $root/.." "$built" "build.sh uses the repo root context"

fleet=$(cd "$root/../fleet" && pwd -P)
rm -f "$tmp/log"
BUILD_LOG="$tmp/log" CONTAINER_CLI="$tmp/container" bash "$root/build.sh" fleet >/dev/null 2>&1
built=$(cat "$tmp/log" 2>/dev/null || true)
contains "run --rm -e GOTOOLCHAIN=local -e GOPROXY=off" "$built" "fleet build never fetches a toolchain or module"
contains "GOOS=darwin GOARCH=arm64 go build" "$built" "fleet build targets macOS arm64"
contains "-v $fleet:/src:ro -v $fleet/bin:/out" "$built" "fleet source is read-only; only bin is written"
contains "golang:" "$built" "fleet build uses the Go image"
contains "@sha256:" "$built" "fleet Go image is pinned by digest"
contains 'go build -trimpath -ldflags "-X main.commit=$FLEETD_COMMIT" -o /out/fleetd ./cmd/fleetd' "$built" "fleet build compiles fleetd"
contains "-e FLEETD_COMMIT=$(git -C "$root/.." rev-parse HEAD)" "$built" "fleet build stamps the commit"
contains "go vet ./... && go test -count=1 ./... &&" "$built" "fleet build runs vet and tests first, and stops if they fail"
rc 2 "fleet takes no options" env CONTAINER_CLI="$tmp/container" BUILD_LOG="$tmp/log" bash "$root/build.sh" fleet --no-cache

# build.sh stale rebuilds only built packs whose recorded hash differs.
cat > "$tmp/stalectr" <<'CTR'
#!/usr/bin/env bash
case "$1 $2" in
  "system status") exit 0 ;;
  "image inspect")
    f="$STALE_WORLD/${3%%:*}.json"
    [ -f "$f" ] && cat "$f" || exit 1 ;;
  build\ *) printf '%s\n' "$*" >> "$BUILD_LOG" ;;
  *) exit 1 ;;
esac
CTR
chmod +x "$tmp/stalectr"
mkdir -p "$tmp/sw"
label() { printf '[{"variants":[{"config":{"config":{"Labels":{"pi-container.source-hash":"%s"}}}}]}]' "$1"; }
label "$hash_min" > "$tmp/sw/pi-min.json"            # current
label 0000 > "$tmp/sw/pi-full.json"                  # stale
printf '[{"variants":[{"config":{"config":{}}}]}]' > "$tmp/sw/pi-editor.json"   # no hash recorded
rm -f "$tmp/log"
out=$(STALE_WORLD="$tmp/sw" BUILD_LOG="$tmp/log" CONTAINER_CLI="$tmp/stalectr" bash "$root/build.sh" stale 2>&1)
eq 0 "$?" "build.sh stale succeeds"
built=$(cat "$tmp/log" 2>/dev/null || true)
contains "--target full " "$built" "a stale pack is rebuilt"
contains "--target editor " "$built" "a pack with no recorded hash is rebuilt"
not_contains "--target min " "$built" "a current pack is not rebuilt"
not_contains "--target full-zig" "$built" "an unbuilt pack stays unbuilt"
not_contains "--target tools" "$built" "an unbuilt pack stays unbuilt"
contains "build.sh: rebuilt full editor" "$out" "stale names what it rebuilt"
contains "build.sh: full is stale: built from other sources than this checkout" "$out" "stale says why a stale pack is rebuilt"
contains "build.sh: editor records no source hash (built before build.sh recorded one, or not by build.sh)" "$out" "stale says why a pack with no hash is rebuilt"
not_contains "editor is stale" "$out" "a pack with no hash is not called stale"
not_contains "build.sh: min " "$out" "a current pack gets no reason"
label "$(test_source_hash full)" > "$tmp/sw/pi-full.json"; label "$(test_source_hash editor)" > "$tmp/sw/pi-editor.json"
rm -f "$tmp/log"
out=$(STALE_WORLD="$tmp/sw" BUILD_LOG="$tmp/log" CONTAINER_CLI="$tmp/stalectr" bash "$root/build.sh" stale 2>&1)
[ ! -s "$tmp/log" ] && pass || fail "build.sh stale built a current pack: $(cat "$tmp/log")"
contains "every built pack is up to date" "$out" "stale says nothing to do"
printf '#!/bin/sh\nexit 1\n' > "$tmp/deadctr"; chmod +x "$tmp/deadctr"
rc 1 "stale needs the container system" env CONTAINER_CLI="$tmp/deadctr" bash "$root/build.sh" stale
image_go=$(sed -n 's/^fleet_go_image=golang:\([0-9.]*\)-.*/\1/p' "$root/build.sh")
mod_go=$(sed -n 's/^go //p' "$fleet/go.mod")
eq "$mod_go" "$(printf '%s\n%s\n' "$mod_go" "$image_go" | sort -V | head -n 1)" "the Go image ($image_go) is at least go.mod's Go ($mod_go)"

finish
