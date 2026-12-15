# Image pack catalog. Sourced by build.sh, run.sh and clear.sh, and
# documented in docs/configuration.md. min, full and zig run Pi; tools and
# editor do not. The config file picks one of the Pi packs (default full).

pi_pack_names="min full zig tools editor"
pi_pi_pack_names="min full zig"

pi_pack_target() { # pack
  case ${1:-} in
    min) printf 'min\n' ;;
    full) printf 'full\n' ;;
    zig) printf 'full-zig\n' ;;
    tools) printf 'tools\n' ;;
    editor) printf 'editor\n' ;;
    *) return 1 ;;
  esac
}

pi_pack_tag() { # pack
  case ${1:-} in
    min|full|zig|tools|editor) printf 'pi-%s:local\n' "$1" ;;
    *) return 1 ;;
  esac
}

# What the pack's Dockerfile stage records in PI_CONTAINER_CAPABILITIES.
pi_pack_caps() { # pack
  case ${1:-} in
    min) printf 'netlock,pi\n' ;;
    full) printf 'enforcer,netlock,pi,gh\n' ;;
    zig) printf 'zig,zigpeek,enforcer,netlock,pi,gh,nvim,zls\n' ;;
    tools) printf 'zig,zigpeek,enforcer,netlock\n' ;;
    editor) printf 'zig,zigpeek,enforcer,netlock,nvim,zls\n' ;;
    *) return 1 ;;
  esac
}

pi_pack_build_hint() { # pack, here
  printf '%s/build.sh %s' "$2" "$1"
}

# What each pack is built from, below the repo root: the Dockerfile and Pi's
# model list (it changes only with PI_VERSION, so every pack lists it), then
# enforcer/ for the packs with enforcer, and zigpeek/ for the Zig packs.
# (full's build stage compiles zigpeek too, but full holds only enforcer.)
pi_pack_sources() { # pack
  case ${1:-} in
    min) printf 'pi-container/Dockerfile\npi-container/pi-openrouter-models.txt\n' ;;
    full) printf 'pi-container/Dockerfile\npi-container/pi-openrouter-models.txt\nenforcer\n' ;;
    zig|tools|editor) printf 'pi-container/Dockerfile\npi-container/pi-openrouter-models.txt\nenforcer\nzigpeek\n' ;;
    *) return 1 ;;
  esac
}

# A hash of the pack's sources as the build context sees them (no
# .zig-cache, zig-out or .DS_Store): each file's path and contents. build.sh
# records it in the image's pi-container.source-hash label; run.sh refuses an
# image whose label differs, so a pull that moves a pin or the enforcer cannot
# run on an old image. Deliberately coarse: every file below the pack's
# sources counts, tracked or not (the Dockerfile COPYs enforcer/ and zigpeek/
# whole), so it cannot miss a file the build reads; the cost is that a README,
# test, fixture or stray file edited there also marks the image stale.
# PI_ALLOW_STALE_IMAGE=1 runs it anyway. Needs pi_sha256 (names.sh).
pi_pack_source_hash() { # pack, repo root
  local src sums
  src=$(pi_pack_sources "$1") || return 1
  sums=$(
    f="" files=()
    cd "$2" || exit 1
    # shellcheck disable=SC2086
    while IFS= read -r f; do files+=("$f"); done < <(find $src -type f \
      ! -path '*/.zig-cache/*' ! -path '*/zig-out/*' ! -name .DS_Store 2>/dev/null | LC_ALL=C sort)
    [ ${#files[@]} -gt 0 ] || exit 1
    pi_sha256 "${files[@]}"
  ) || return 1
  printf '%s\n' "$sums" | pi_sha256 | awk '{print $1}'
}
