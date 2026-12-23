# The first thing a box runs: link it to its proxy, set Pi up, run the command.
set -eu

# Check the backend's promise: stop if there is a network card.
[ "$(ls /sys/class/net)" = lo ] || { echo "moxie: this box has a network card, so it is not sealed; not running" >&2; exit 1; }

# This port is the only way out; the socket is answered by moxie on the host
# (internal/egress).
socat -t 600 TCP-LISTEN:3128,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/moxie/proxy.sock 2>/tmp/socat.log &
until (: </dev/tcp/127.0.0.1/3128) 2>/dev/null; do sleep 0.05; done

# Pi's folder lives and dies with the box; only its sessions are on the host.
mkdir -p ~/.pi/agent
cp -R /moxie/agent/. ~/.pi/agent/
cp /moxie/run/models.json /moxie/run/settings.json ~/.pi/agent/

# curl, npm and others hide why the proxy refused, so tell Pi beforehand.
if [ -n "${MOXIE_OFFLINE:-}" ]; then cat >> ~/.pi/agent/AGENTS.md <<END

You run in a sealed box that is offline: you reach your model and nothing else.
Do not look for a way around it. Work with what is installed and in this folder,
and tell the user if something is missing.
END
else cat >> ~/.pi/agent/AGENTS.md <<END

You run in a sealed box. Only some sites are reachable, by https. When a tool
reports 403 from the proxy, do not look for a way around it: ask the user to
run \`moxie allow -p $MOXIE_PROFILE HOST\` on their Mac, then retry. GitHub is the
exception: use git and gh, or curl with http://github.com, not https. Keys are
added outside the box, so "held-by-moxie" in place of one is right.
END
fi

# gh speaks plain http to a socket, so moxie can add its token too.
mkdir -p ~/.config/gh
echo 'http_unix_socket: /moxie/proxy.sock' > ~/.config/gh/config.yml

exec "$@"
