#!/usr/bin/env bash
# Local end-to-end test in real sandboxes, built from examples/default with throwaway keys:
#   setup A: agent claude, relay port 19102, key a      setup P: agent shell, relay port 19101, key p
# An sshd in Docker on 127.0.0.1:19122 lets key a log in as user a and key p as user p. A small extra kit allows the
# sandboxes to reach it. The real host/start-agent.sh starts both agents; they and their relays stop at the end.
# --forwarding-off sets ssh.agentForwardingEnabled to false for the last checks and restores the old value.
set -uo pipefail
command -v sbx >/dev/null || { echo "SKIP sbx not installed"; exit 0; }
cd "$(dirname "$0")/.." || exit
KIT=$(pwd -P)
IMG=kittest-scoped-ssh-agent
SSHD_PORT=19122
temp_dir=$(cd "$(mktemp -d /tmp/kt.XXXX)" && pwd -P)
forwarding=''
cleanup() {
  for setup in a p; do
    sbx env rm --force --no-input --name "kittest-ssh-$setup-$$" "$temp_dir/$setup/sbxenv.yaml" >/dev/null 2>&1
  done
  [ -z "$forwarding" ] || sbx settings set ssh.agentForwardingEnabled "$forwarding" >/dev/null 2>&1
  docker rm -f kt-ssh-sshd >/dev/null 2>&1
  docker rmi -f "$IMG" >/dev/null 2>&1
  pkill -f "$temp_dir/"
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

mkdir -m 700 "$temp_dir/keys" "$temp_dir/net"
for setup in a p; do ssh-keygen -q -t ed25519 -N '' -C "kittest-$setup" -f "$temp_dir/keys/$setup" || exit 1; done
docker build -q --load -t $IMG test >/dev/null || exit 1
docker run -d --name kt-ssh-sshd -u 0 -p 127.0.0.1:$SSHD_PORT:22 -v "$temp_dir/keys:/keys:ro" $IMG sh -c '
  for user in a p; do
    useradd -m $user && install -d -o $user -m 700 /home/$user/.ssh
    install -o $user -m 600 /keys/$user.pub /home/$user/.ssh/authorized_keys
  done
  ssh-keygen -A && exec /usr/sbin/sshd -D -e -o PasswordAuthentication=no' >/dev/null || exit 1
cat >"$temp_dir/net/spec.yaml" <<EOF
schemaVersion: "3"
kind: mixin
displayName: kittest sshd access
version: "0.0.1"
capabilities:
  - type: com.docker.sandbox/network-policy@2
    config:
      runtime:
        allow:
          - host.docker.internal:$SSHD_PORT
EOF

create_sandbox() { # setup agent port
  mkdir "$temp_dir/$1"
  SETUP=$1 AGENT=$2 PORT=$3 KIT=$KIT TEMP_DIR=$temp_dir yq '.agent = strenv(AGENT)
    | .args.ssh_agent_port.default = strenv(PORT)
    | .kits[0].source = strenv(KIT) | .kits += [{"source": strenv(TEMP_DIR) + "/net"}]
    | .lifecycle.initialize[0].command = "sh " + strenv(KIT) + "/host/start-agent.sh " + strenv(PORT) + " "
      + strenv(TEMP_DIR) + "/keys/" + strenv(SETUP)' \
    examples/default/sbxenv.yaml >"$temp_dir/$1/sbxenv.yaml" &&
    sbx env run --detach --force --no-input --name "kittest-ssh-$1-$$" "$temp_dir/$1/sbxenv.yaml"
}
check 'setup P (agent shell): sbx env run' create_sandbox p shell 19101
check 'setup A (agent claude): sbx env run' create_sandbox a claude 19102

SSH="ssh -p $SSHD_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=8"
sbxsh() { sbx exec "kittest-ssh-$1-$$" sh -c "$2"; }
for setup in a p; do
  other=$([ $setup = a ] && echo p || echo a)
  check "$setup: every startup step ok" sbxsh $setup 'log=/var/log/sbx-kit-startup.log; cat $log
    [ "$(grep -c "^ok " $log)" = "$(grep -c "^> " $log)" ]'
  check "$setup: relayed agent holds key $setup only" sbxsh $setup "SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -l | grep kittest-$setup &&
    [ \$(SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -l | wc -l) = 1 ]"
  check "$setup: ssh logs in with key $setup" sbxsh $setup "$SSH $setup@host.docker.internal echo logged in"
  check "$setup: ssh as $other fails, key $other is not here" sbxsh $setup "! $SSH $other@host.docker.internal echo logged in"
done
probe() { sbx exec "kittest-ssh-a-$$" python3 -c "$(cat test/probe.py)" "$@"; }
refused() { ! out=$(probe "$@" 2>&1) && echo "$out" && grep -q '^refused' <<<"$out"; }
foreign() { refused 19101 cert && grep -q UNKNOWN_CA <<<"$out"; }
check "a: A's relay answers A's client certificate" probe 19102 cert
check "a: P's relay refuses A's client certificate (unknown CA)" foreign
check "a: A's relay refuses TLS without a client certificate" refused 19102 nocert
check "a: A's relay refuses plain TCP" refused 19102 plain

if [ "${1:-}" = --forwarding-off ]; then
  forwarding=$(sbx settings get ssh.agentForwardingEnabled) || exit 1
  sbx settings set ssh.agentForwardingEnabled false >/dev/null 2>&1 && sleep 6
  check "a: with forwarding off, sbx's own agent is gone" sbxsh a '! SSH_AUTH_SOCK=/run/ssh-agent.sock timeout 5 ssh-add -l'
  check 'a: with forwarding off, ssh still logs in with key a' sbxsh a "$SSH a@host.docker.internal echo logged in"
fi
exit $failed
