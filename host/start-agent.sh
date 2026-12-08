#!/bin/sh
# Starts this setup's own ssh-agent with only the given keys and relays it over TLS to 127.0.0.1:<port>.
# lifecycle.initialize runs it in the folder of the env file; it writes the files the sandbox needs to
# .sbx/scoped-ssh-agent and its own (agent socket, TLS server key, client certificate) to .sbx/host/scoped-ssh-agent.
# Usage: start-agent.sh <port> <key> [<key>...]
set -eu
[ $# -ge 2 ] || { echo "usage: start-agent.sh <port> <key> [<key>...]" >&2; exit 2; }
port=$1
shift

sandbox_dir=$PWD/.sbx/scoped-ssh-agent
host_dir=$PWD/.sbx/host/scoped-ssh-agent
mkdir -p "$sandbox_dir" "$host_dir"
chmod 700 "$sandbox_dir" "$host_dir"
export SSH_AUTH_SOCK="$host_dir/agent.sock"
[ ${#SSH_AUTH_SOCK} -le 103 ] || { echo "start-agent.sh: socket path is over 103 bytes: $SSH_AUTH_SOCK" >&2; exit 1; }

# ssh-add -l exits 2 when no agent answers on the socket.
agent_status=0
ssh-add -l >/dev/null 2>&1 || agent_status=$?
if [ $agent_status = 2 ]; then
  rm -f "$SSH_AUTH_SOCK"
  ssh-agent -a "$SSH_AUTH_SOCK" >/dev/null 2>&1 </dev/null
fi

# Start from an empty agent, so it holds exactly the keys named here.
ssh-add -D >/dev/null 2>&1 || true
if [ "$(uname)" = Darwin ]; then
  /usr/bin/ssh-add -q --apple-use-keychain "$@"
else
  ssh-add -q "$@"
fi

# Renew the certificates when they are missing or expire within 7 days, and restart this port's relay, which keeps
# serving the old ones otherwise.
valid_for_a_week() { openssl x509 -checkend 604800 -noout -in "$1" >/dev/null 2>&1; }
if [ ! -f "$host_dir/server.key" ] || [ ! -f "$sandbox_dir/client.key" ] ||
  ! valid_for_a_week "$sandbox_dir/server.crt" || ! valid_for_a_week "$host_dir/client.crt"; then
  cert() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=$1" \
      -addext basicConstraints=critical,CA:TRUE -keyout "$2" -out "$3" 2>/dev/null
  }
  cert ssh-agent-relay "$host_dir/server.key" "$sandbox_dir/server.crt"
  cert ssh-agent-sandbox "$sandbox_dir/client.key" "$host_dir/client.crt"
  cp "$host_dir/client.crt" "$sandbox_dir/client.crt"
  chmod 600 "$host_dir/server.key" "$sandbox_dir/client.key"
  if pkill -f "OPENSSL-LISTEN:$port,"; then sleep 1; fi
fi

if ! nc -z 127.0.0.1 "$port" 2>/dev/null; then
  nohup socat "OPENSSL-LISTEN:$port,bind=127.0.0.1,fork,reuseaddr,cert=$sandbox_dir/server.crt,key=$host_dir/server.key,cafile=$host_dir/client.crt,verify=1" \
    UNIX-CONNECT:"$SSH_AUTH_SOCK" >/dev/null 2>&1 </dev/null &
fi
