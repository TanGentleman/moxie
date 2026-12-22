# The first thing a box runs: link it to its proxy, set Pi up, run the command.
set -eu

# The box has no network card. This port is its only way out; the socket is
# answered by pic on the host (internal/egress).
socat TCP-LISTEN:3128,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/pic/proxy.sock &
until (: </dev/tcp/127.0.0.1/3128) 2>/dev/null; do sleep 0.05; done

# Pi's folder lives and dies with the box; only its sessions are on the host.
mkdir -p ~/.pi/agent
cp -R /pic/agent/. ~/.pi/agent/
cp /pic/run/models.json /pic/run/settings.json ~/.pi/agent/

exec "$@"
