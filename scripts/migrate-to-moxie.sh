#!/bin/bash
# Moves a pic install to its new name, moxie: ~/.pic becomes ~/.moxie, with its
# keys, config and sessions. Run it once, before the first moxie; a moxie that
# ran first leaves a ~/.moxie, and this will not write over it.
#
#   scripts/migrate-to-moxie.sh       PIC_HOME and MOXIE_HOME are respected
#
# It changes nothing until every check has passed. If it is interrupted, run it
# again: the folder moves last.
set -euo pipefail

old=${PIC_HOME:-$HOME/.pic}
new=${MOXIE_HOME:-$HOME/.moxie}
die() { echo "not migrated: $*" >&2; exit 1; }

[ -f "$old/config.json" ] || die "there is no pic folder at $old"
[ ! -e "$new" ] && [ ! -L "$new" ] || die "$new already exists; move it away first"
[ -d "$(dirname "$new")" ] || die "there is no folder $(dirname "$new")"
for tool in container jq pgrep shasum; do
  command -v $tool >/dev/null || die "this needs $tool"
done

# A running box has this folder mounted, and pic writes to it.
status=0; pgrep -x pic >/dev/null || status=$?
[ $status != 0 ] || die "pic is running; quit it, and 'pic ui' too"
[ $status = 1 ] || die "cannot tell whether pic is running"
boxes=$(container list --format json | jq -r '.[] | select(.configuration.labels["pic.box"]) | .id') ||
  die "cannot tell whether boxes are running; try: container system start"
[ -z "$boxes" ] || die "these boxes are running; stop them with 'container stop NAME':" $boxes

# moxie finds a past box, and its egress log, by a name that starts with moxie-.
for run in "$old"/runs/pic-*; do
  [ -d "$run" ] || continue
  id=moxie-${run##*/pic-}
  if [ -f "$run/run.json" ]; then
    jq --arg id "$id" '.id = $id' "$run/run.json" >"$run/run.json.new" || {
      rm -f "$run/run.json.new"
      die "cannot read $run/run.json; delete that folder, a past box's record, and run this again"
    }
    chmod 600 "$run/run.json.new"
    mv "$run/run.json.new" "$run/run.json"
  fi
  mv "$run" "${run%/*}/$id"
done

# moxie names a project's session folder by 32 digits of its path's hash, pic by 8.
for folder in "$old"/sessions/*/; do
  folder=${folder%/}; name=${folder%-offline}; short=${name##*-}
  for file in "$folder"/*.jsonl; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue # a box can write here
    hash=$(head -n 1 "$file" | jq -j '.cwd // empty' 2>/dev/null | shasum -a 256 | cut -c1-32) || continue
    [ "${hash:0:8}" = "$short" ] || continue
    mv "$folder" "${name%-*}-$hash${folder#"$name"}"
    break
  done
done

mv "$old" "$new"
echo "moved $old to $new"

# Your own notes and image lines may name pic; they are yours to edit.
grep -rlIwE 'pic|PIC_[A-Z]+' "$new/agent" "$new/images" "$new/config.json" | sed 's/^/this file still says pic: /' || true

# moxie builds its own images, so the old ones only take up space.
container image list --format json |
  jq -r '.[] | select(any(.variants[]; .config.config.Labels["pic.source"]?)) | .configuration.name | sub("^docker.io/library/"; "")' |
  while read -r image; do
    container image delete "$image" >/dev/null </dev/null && echo "deleted the image $image" || echo "could not delete the image $image"
  done || echo "could not list the old images; see: container image list"

# One chain, so that a failed build leaves pic in place. No comments in it: zsh
# would run them.
cat <<END

Next, in $(cd "$(dirname "$0")/.." && pwd):

  git fetch origin && git switch moxie && scripts/build.sh &&
    ln -sf "\$PWD/moxie" ~/.local/bin/moxie && rm -f ~/.local/bin/pic pic
END
if [ "$new" != "$HOME/.moxie" ]; then echo; echo "Keep MOXIE_HOME=$new set in your shell."; fi
if [ -n "${PIC_HOME:-}" ]; then echo; echo "Your shell sets PIC_HOME; remove that."; fi
jq -e .profiles.offline "$new/config.json" >/dev/null || {
  echo; echo "Your config.json is from before the offline profile. To get it, rename that file and"
  echo "run moxie, which writes a new one; keys and sessions stay, your edits to it do not."
}
