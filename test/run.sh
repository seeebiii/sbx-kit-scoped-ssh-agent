#!/usr/bin/env bash
# Lint and end-to-end tests in plain Docker. A "host" container runs the real host/start-agent.sh for two setups (A in
# /env with key a on port 19201, B in /env2 with key b on port 19202). An sshd shares its network and lets key a log in
# as user a and key b as user b. A "sandbox" container shares it too, so host.docker.internal is the host container's
# loopback; it runs the kit's startup steps from spec.yaml for setup A.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
FRONTEND=docker/sandbox-kit:3@sha256:fcd2684c83ae7b17dd4b757d8ff1ab207908453cd457e013c21cc574fd6e20cd
IMG=kittest-scoped-ssh-agent
temp_dir=$(mktemp -d /tmp/kt.XXXX) && chmod 755 "$temp_dir"
cleanup() {
  docker rm -fv kt-ssh-host kt-ssh-sshd kt-ssh-sbx >/dev/null 2>&1
  docker rmi -f "$IMG" >/dev/null 2>&1
  rm -rf "$temp_dir"
}
trap cleanup EXIT
failed=0
check() {
  if "${@:2}" >"$temp_dir/log" 2>&1; then
    echo "PASS $1"
    [ -z "${VERBOSE:-}" ] || sed 's/^/  /' "$temp_dir/log"
  else
    echo "FAIL $1"
    sed 's/^/  /' "$temp_dir/log"
    failed=1
  fi
}

lc='.capabilities[] | select(.type == "com.docker.sandbox/lifecycle@1") | .config'
startup() {
  yq "$lc.startup[] | select(.description | test(\"$1\")) | .command | (select(tag == \"!!seq\") | .[-1]) // ." spec.yaml \
    | sed 's/\${{ kit.args.hostPort }}/$PORT/g'
}
yq "$lc.files[] | select(.path == \"/usr/local/share/sbx-scoped-ssh-agent/relay.py\") | .content" spec.yaml >"$temp_dir/relay.py"
startup '^Point ssh' >"$temp_dir/identity.sh"
startup '^Relay the agent' >"$temp_dir/relay.sh"
for file in "$temp_dir"/*; do
  if [ ! -s "$file" ] || grep -q '\${{' "$file"; then echo "FAIL extract $(basename "$file")"; exit 1; fi
done

check lint docker buildx build -q --build-arg BUILDKIT_SYNTAX=$FRONTEND -f spec.yaml --output type=cacheonly .
docker build -q --load -t $IMG test >/dev/null || exit 1

docker run -d --init --name kt-ssh-host -v /env -v /env2 -v "$PWD/host:/kit:ro" $IMG sleep infinity >/dev/null
docker exec kt-ssh-host sh -euc 'mkdir -m 700 keys
  for key in a b; do ssh-keygen -q -t ed25519 -N "" -C "kittest-$key" -f keys/$key; done' || exit 1
docker run -d --name kt-ssh-sshd --network container:kt-ssh-host -u 0 $IMG sh -c '
  ssh-keygen -A && exec /usr/sbin/sshd -D -e -p 2222 -o ListenAddress=127.0.0.1 -o PasswordAuthentication=no' >/dev/null
for key in a b; do
  docker exec kt-ssh-host cat keys/$key.pub | docker exec -i kt-ssh-sshd sh -euc "
    useradd -m $key && install -d -o $key -m 700 /home/$key/.ssh && install -o $key -m 600 /dev/stdin /home/$key/.ssh/authorized_keys"
done

start() { # dir port keys...
  docker exec -w "$1" kt-ssh-host sh /kit/start-agent.sh "${@:2}" &&
    docker exec kt-ssh-host sh -c "for _ in \$(seq 50); do nc -z 127.0.0.1 $2 2>/dev/null && exit; sleep 0.1; done; exit 1"
}
agent_keys() { docker exec -e SSH_AUTH_SOCK="$1/.sbx/host/scoped-ssh-agent/agent.sock" kt-ssh-host ssh-add -l; }
only_key() { # dir comment
  keys=$(agent_keys "$1") && echo "$keys" && grep -q "kittest-$2" <<<"$keys" && [ "$(grep -c . <<<"$keys")" = 1 ]
}

check 'host: start-agent.sh without a key prints usage and exits 2' docker exec -w /env kt-ssh-host sh -c '
  sh /kit/start-agent.sh 19201 2>err; rc=$?; cat err; [ $rc = 2 ] && grep -q usage err'
setup_a() {
  start /env 19201 /home/agent/keys/a && only_key /env a && docker exec -w /env kt-ssh-host sh -euc '
    ls .sbx/scoped-ssh-agent; [ "$(ls .sbx/scoped-ssh-agent | tr "\n" " ")" = "client.crt client.key server.crt " ]
    [ "$(stat -c %a .sbx/host/scoped-ssh-agent .sbx/scoped-ssh-agent | tr "\n" " ")" = "700 700 " ] && [ "$(stat -c %a .sbx/host/scoped-ssh-agent/server.key)" = 600 ]
    test -S .sbx/host/scoped-ssh-agent/agent.sock
    openssl x509 -checkend 2505600 -noout -in .sbx/scoped-ssh-agent/server.crt
    ! openssl x509 -checkend 2678400 -noout -in .sbx/scoped-ssh-agent/server.crt'
}
check 'host: setup A gets its own agent with key a only, 30-day certificates and the TLS relay' setup_a
setup_b() { start /env2 19202 /home/agent/keys/b && only_key /env2 b; }
check 'host: setup B gets its own agent with key b only' setup_b
state() {
  docker exec kt-ssh-host sh -c 'pgrep -o -f "[O]PENSSL-LISTEN:19201"; pgrep -o -f "[s]sh-agent -a /env/"; cat /env/.sbx/host/scoped-ssh-agent/client.crt'
}
rerun() {
  before=$(state) && echo "$before" && [ "$(head -2 <<<"$before" | grep -c '^[0-9]*$')" = 2 ] &&
    start /env 19201 /home/agent/keys/a && [ "$(state)" = "$before" ] && only_key /env a
}
check 'host: rerun with valid certificates keeps agent, relay and certificates' rerun

docker run -d --name kt-ssh-sbx --network container:kt-ssh-host --volumes-from kt-ssh-host -e PORT=19201 \
  -v "$temp_dir:/t:ro" $IMG sleep infinity >/dev/null
docker exec -u 0 kt-ssh-sbx sh -euc 'echo "127.0.0.1 host.docker.internal" >>/etc/hosts; mkdir -p /mnt/sbx && ln -s /env/.sbx/scoped-ssh-agent /mnt/sbx/scoped-ssh-agent
  install -D -m 755 /t/relay.py /usr/local/share/sbx-scoped-ssh-agent/relay.py' || exit 1
identity() {
  docker exec kt-ssh-sbx sh -euc 'install -d -m 700 ~/.ssh && printf "Host x\n  User y\n" >~/.ssh/config
    sh /t/identity.sh && sh /t/identity.sh 2>err && cat ~/.ssh/config err
    [ "$(head -1 ~/.ssh/config)" = "IdentityAgent ~/.ssh/agent.sock" ] && [ "$(grep -c IdentityAgent ~/.ssh/config)" = 1 ]
    grep -q "^Host x" ~/.ssh/config && [ ! -s err ]'
}
check 'startup: IdentityAgent first in ~/.ssh/config, existing config kept, rerun adds no duplicate' identity
check 'startup: empty /mnt/sbx/scoped-ssh-agent warns, does not fail' docker run --rm -v "$temp_dir:/t:ro" $IMG sh -c '
  sh /t/identity.sh 2>err || exit 1; cat err; grep -q "/mnt/sbx/scoped-ssh-agent is empty" err'
docker exec -d kt-ssh-sbx sh /t/relay.sh
docker exec kt-ssh-sbx sh -c 'for _ in $(seq 50); do [ -S ~/.ssh/agent.sock ] && exit; sleep 0.1; done; exit 1' || exit 1

SSH='ssh -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=5'
check 'sandbox A: relayed agent lists key a only' docker exec kt-ssh-sbx sh -c '
  SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -l | tee /dev/stderr | grep -q kittest-a &&
    [ "$(SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -l | wc -l)" = 1 ]'
check 'sandbox A: ssh logs in with key a through the relay' docker exec kt-ssh-sbx sh -c "$SSH a@host.docker.internal echo logged in"
check 'sandbox A: key b of setup B is not usable' docker exec kt-ssh-sbx sh -c "! $SSH b@host.docker.internal echo logged in"
check 'sandbox A: no private SSH key in the sandbox' docker exec kt-ssh-sbx sh -c '! grep -rl "OPENSSH PRIVATE KEY" ~ /mnt/sbx/'

probe() { docker exec kt-ssh-sbx python3 -c "$(cat test/probe.py)" "$@"; }
check 'probe: setup A relay answers A client certificate' probe 19201 cert
refused() { ! out=$(probe "$@" 2>&1) && echo "$out" && grep -q '^refused' <<<"$out"; }
foreign() { refused 19202 cert && grep -q UNKNOWN_CA <<<"$out"; }
check 'probe: setup B relay refuses A client certificate (unknown CA)' foreign
check 'probe: setup A relay refuses TLS without a client certificate' refused 19201 nocert
check 'probe: setup A relay refuses plain TCP' refused 19201 plain

# A client certificate that expires in a day makes the rerun renew both certificates and restart A's relay only.
renew() {
  before=$(state) && echo "$before" && other_relay=$(docker exec kt-ssh-host pgrep -o -f "[O]PENSSL-LISTEN:19202") &&
    docker exec -w /env kt-ssh-host sh -euc 'openssl req -x509 -new -key .sbx/scoped-ssh-agent/client.key -days 1 \
      -subj /CN=expiring -addext basicConstraints=critical,CA:TRUE -out .sbx/host/scoped-ssh-agent/client.crt 2>/dev/null' &&
    start /env 19201 /home/agent/keys/a && after=$(state) && echo "$after" &&
    [ "$(sed -n 1p <<<"$after")" != "$(sed -n 1p <<<"$before")" ] && [ "$(sed -n 2p <<<"$after")" = "$(sed -n 2p <<<"$before")" ] &&
    [ "$(docker exec kt-ssh-host pgrep -c -f "[O]PENSSL-LISTEN:19201")" = 1 ] &&
    [ "$(docker exec kt-ssh-host pgrep -o -f "[O]PENSSL-LISTEN:19202")" = "$other_relay" ] &&
    docker exec -w /env kt-ssh-host openssl x509 -checkend 2505600 -noout -in .sbx/host/scoped-ssh-agent/client.crt &&
    docker exec kt-ssh-sbx sh -c "$SSH a@host.docker.internal echo logged in"
}
check 'renewal: expiring certificate is renewed, relay restarted, running sandbox relay logs in' renew

docker exec kt-ssh-host pkill -f OPENSSL-LISTEN:19201
check 'relay down: ssh fails' docker exec kt-ssh-sbx sh -c "! $SSH a@host.docker.internal echo logged in"
restart() { start /env 19201 /home/agent/keys/a && docker exec kt-ssh-sbx sh -c "$SSH a@host.docker.internal echo logged in"; }
check 'relay down: rerun of start-agent.sh restarts it, ssh works again' restart
replace() { start /env2 19202 /home/agent/keys/a && only_key /env2 a && start /env2 19202 /home/agent/keys/b && only_key /env2 b; }
check 'host: rerun with other keys leaves only those keys in the agent' replace

exit $failed
