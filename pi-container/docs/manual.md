# Manual mode

`--manual` opens a shell, or runs a command, without Pi, the proxy or the
egress lock, on the container's default network
([network boundary](../../README.md#network-boundary)). Use it only with
trusted projects. It refuses every egress profile but `standard`.

It takes any pack (`--image editor`, `tools`, `zig`), needs no env file, and
mounts the current folder or a `--clone`, which shares its volume with normal
`--clone`. It does not mount the agent volume; use `pic bash` to change state
under `/root/.pi/agent`, such as `enforcer on`.

Only manual mode mounts the Neovim paths. All instances of a profile share
them; the `PI_NVIM_*` variables override them:

| Host | Container |
| ---- | --------- |
| `~/.pic/config/nvim` | `/root/.config/nvim` |
| `~/.pic/config/nvim-data` | `/root/.local/share/nvim` |
| `~/.pic/config/nvim-state` | `/root/.local/state/nvim` |
| `~/.pic/config/nvim-cache` | `/root/.cache/nvim` |

`run.sh` seeds `init.lua` once from [`nvim/init.lua`](../nvim/init.lua), which
only enables ZLS, and never overwrites an existing `init.lua` or `init.vim`.
The image has no compiler for Treesitter parsers.

In every mode Zig's local cache is `/root/.cache/zig-local/<project-hash>` in
the container, so builds don't crawl over the mount.
