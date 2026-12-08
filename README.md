# sbx-kit-scoped-ssh-agent

A [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (sbx) kit that gives each sandbox setup its own scoped
ssh-agent on your host. The agent holds only the keys you name for that setup, for example one client's key or your
personal key. ssh in the sandbox uses it through a TLS relay that accepts only that setup's certificate.

## Why

sbx forwards your host's SSH agent into every sandbox, with all the keys loaded in it. The `claude` agent kit asks for
the unrestricted agent, so sbx can't limit which servers it logs in to either. Any sandbox can use every key: a
sandbox for one client can push to another client's repositories, or to your own.

This kit starts a separate ssh-agent per setup and loads only that setup's keys. You turn off sbx's own forwarding
once, so the sandbox sees no other agent.

Docker tracks per-sandbox agents in
[docker/sbx-releases#121](https://github.com/docker/sbx-releases/issues/121). Once sbx ships that, this kit may no
longer be needed. Until then, it fills the gap.

## How it works

| Where | What |
|---|---|
| Host, on every `sbx env run` | `lifecycle.initialize` in your own `sbxenv.yaml` has to start this setup's ssh-agent with only its keys, prepare the TLS certificates, and start [`socat`](http://www.dest-unreach.org/socat/), which serves the agent over mutual TLS on `127.0.0.1:<port>`. [Setup](#setup) shows how. |
| Sandbox start | The kit adds `IdentityAgent ~/.ssh/agent.sock` at the top of `~/.ssh/config` and relays that socket over TLS to `host.docker.internal:<port>`, with the certificates from `/mnt/sbx/scoped-ssh-agent/`. |
| Crosses into the sandbox | The server certificate, and the sandbox's client certificate and key; signing requests go back over the relay |
| Stays on the host | Your private SSH keys (in the setup's agent), the agent socket and the relay's server key |

The setup uses two folders next to `sbxenv.yaml`:

| Folder | Mounted | Contents |
|---|---|---|
| `.sbx/scoped-ssh-agent/` | Yes, read-only at `/mnt/sbx/scoped-ssh-agent` | What the sandbox needs: the server certificate and its own client certificate and key |
| `.sbx/host/scoped-ssh-agent/` | No, host only | The agent socket, the relay's TLS server key and the client certificate socat checks against |

The certificates are valid for 30 days. The helper script renews them on `sbx env run` when they expire within 7 days
and restarts this setup's relay. The sandbox reads the certificates again for each connection, so a running sandbox
uses the new ones without a restart.

## Setup

1. Clone this repository next to your project, so the paths below find its helper script as
   `../sbx-kit-scoped-ssh-agent/host/start-agent.sh`:

   ```sh
   git clone https://github.com/seeebiii/sbx-kit-scoped-ssh-agent.git
   ```

   We recommend the helper script only to keep your `sbxenv.yaml` small and simple. A clone is the easiest way to get
   it and to track updates. You can also copy the script's content into a script file of your own without cloning
   the repository, or put the commands into `sbxenv.yaml` (see [Without the script](#without-the-script)).
2. Add the kit, the mount and one `initialize` step to your `sbxenv.yaml`. Pick a port per setup and name the keys
   that setup may use:

   ```yaml
   schemaVersion: "1"
   agent: claude
   workspace: ./
   kits:
     - source: ../sbx-kit-scoped-ssh-agent
       args:
         hostPort: "19101"
   additionalWorkspaces:
     - path: "${{ env.fileDir }}/.sbx/scoped-ssh-agent"
       target: /mnt/sbx/scoped-ssh-agent
       readOnly: true
   lifecycle:
     initialize:
       - name: Start this setup's ssh-agent
         command: sh ../sbx-kit-scoped-ssh-agent/host/start-agent.sh 19101 ~/.ssh/id_ed25519_client
   ```

   [`examples/default`](examples/default/sbxenv.yaml) has the same with the port as an env argument.
3. Add `.sbx/` to your `.gitignore`. It holds the sandbox's client key.
4. Turn off sbx's own agent forwarding, once for all sandboxes:

   ```sh
   sbx settings set ssh.agentForwardingEnabled false
   ```

   sbx says the setting needs a daemon restart, but new ssh connections in running sandboxes already go without the
   forwarded agent. Sandboxes without this kit then have no SSH agent.

The script's interface:

```sh
host/start-agent.sh <port> <key> [<key>...]
```

It runs in the folder of `sbxenv.yaml`. It writes the files the sandbox needs to `.sbx/scoped-ssh-agent/`, which the
mount above makes visible at `/mnt/sbx/scoped-ssh-agent`. It keeps the agent socket and the files only the host needs
in `.sbx/host/scoped-ssh-agent/`, which is not mounted. You can run the script again at any time. It keeps the agent
and the certificates, unless they expire within 7 days, replaces the agent's keys with the ones you name, and starts no
second relay if the port already listens.

On macOS the script loads the keys with `ssh-add --apple-use-keychain`, so the passphrase comes from your keychain.
`initialize` can't ask for a passphrase, so store it once in a terminal, in the folder of `sbxenv.yaml`:

```sh
SSH_AUTH_SOCK=$PWD/.sbx/host/scoped-ssh-agent/agent.sock /usr/bin/ssh-add --apple-use-keychain ~/.ssh/id_ed25519_client
```

On Linux, use keys without a passphrase or load them the same way after each reboot.

## Without the script

The script only runs commands you can put into `initialize` yourself. This is the setup above without it, with port
`19101`:

```yaml
lifecycle:
  initialize:
    - name: Start this setup's ssh-agent
      command: |
        sandbox_dir=$PWD/.sbx/scoped-ssh-agent
        host_dir=$PWD/.sbx/host/scoped-ssh-agent
        export SSH_AUTH_SOCK=$host_dir/agent.sock
        mkdir -p $sandbox_dir $host_dir
        ssh-add -l >/dev/null 2>&1 || [ $? = 1 ] || { rm -f $SSH_AUTH_SOCK; ssh-agent -a $SSH_AUTH_SOCK >/dev/null 2>&1 </dev/null; }
        ssh-add -q ~/.ssh/id_ed25519_client
        if ! openssl x509 -checkend 604800 -noout -in $sandbox_dir/server.crt >/dev/null 2>&1; then
          cert() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=$1" -addext basicConstraints=critical,CA:TRUE -keyout "$2" -out "$3" 2>/dev/null; }
          cert relay $host_dir/server.key $sandbox_dir/server.crt
          cert sandbox $sandbox_dir/client.key $host_dir/client.crt
          cp $host_dir/client.crt $sandbox_dir/
          if pkill -f OPENSSL-LISTEN:19101,; then sleep 1; fi
        fi
        if ! nc -z 127.0.0.1 19101; then
          nohup socat OPENSSL-LISTEN:19101,bind=127.0.0.1,fork,reuseaddr,cert=$sandbox_dir/server.crt,key=$host_dir/server.key,cafile=$host_dir/client.crt,verify=1 \
            UNIX-CONNECT:$SSH_AUTH_SOCK >/dev/null 2>&1 </dev/null &
        fi
```

The certificates need `basicConstraints=critical,CA:TRUE`, because the sandbox pins the self-signed server
certificate as its CA, and Python rejects a CA certificate without it. The sandbox needs `client.crt` next to
`client.key`. When the certificates are renewed, the running relay has to be restarted, because socat reads them only
when it starts. Start socat with `if`, not `nc -z … || socat … &`: sbx fails the step while a background process
holds its output.

## Using the kit

The setup uses a local clone next to your project (`source: ../sbx-kit-scoped-ssh-agent`). You can also let sbx fetch
the kit, pinned to a release:

```yaml
kits:
  - source: git+https://github.com/seeebiii/sbx-kit-scoped-ssh-agent?ref=v0.1.0
    args:
      hostPort: "19101"
```

The helper script still has to be on your disk. Keep a clone of the same release, or copy `host/start-agent.sh` into
your project and adjust the path in `initialize`.

## Requirements

- Host: macOS or Linux. Windows is not supported: the relay needs `socat` and Unix sockets.
- Host tools: [sbx](https://docs.docker.com/ai/sandboxes/install/) 0.55 or later, OpenSSH (`ssh-agent`, `ssh-add`),
  [`socat`](http://www.dest-unreach.org/socat/) with OpenSSL support, `openssl` and `nc` (macOS: `brew install socat`;
  Debian/Ubuntu: `apt install socat openssl netcat-openbsd`).
- The path of the agent socket, `<folder of sbxenv.yaml>/.sbx/host/scoped-ssh-agent/agent.sock`, is at most 103 bytes
  long. That is the limit for Unix sockets on macOS.
- Sandbox image: `python3` and `ssh`.

## Kit arguments

| Argument | Meaning |
|---|---|
| `hostPort` | Required. Host port the `socat` relay of this setup listens on. Use a different port for every setup. |

## Check that it works

On the host, in the folder of `sbxenv.yaml`:

```sh
SSH_AUTH_SOCK=$PWD/.sbx/host/scoped-ssh-agent/agent.sock ssh-add -l   # lists only this setup's keys
nc -z 127.0.0.1 19101                                         # the relay listens
```

In the sandbox:

```sh
SSH_AUTH_SOCK=~/.ssh/agent.sock ssh-add -l   # the same keys
ssh -T git@github.com                        # or your git server
```

## Troubleshooting

- `ssh-add -l` in the sandbox, without `SSH_AUTH_SOCK=~/.ssh/agent.sock`, still lists all your keys: sbx's own
  forwarding is on. Check `sbx settings get ssh.agentForwardingEnabled` and turn it off (see [Setup](#setup)). ssh
  itself uses the kit's agent either way, but other tools may use `SSH_AUTH_SOCK`.
- `sbx env run` fails in `initialize` at `ssh-add`: the key has a passphrase that is not in your keychain, and
  `initialize` can't ask for it. Store it as shown in [Setup](#setup).
- ssh in the sandbox finds no key: `/var/log/sbx-kit-startup.log` in the sandbox shows the relay's error. `host agent
  unreachable` means the relay on the host is down; run `sbx env run` again. A certificate error there usually means
  the certificates expired, because `sbx env run` did not run for 30 days. Run it again; it renews them.
- `socket path is over 103 bytes`: move the project to a shorter path.
- The agent and the relay keep running after the sandbox stops and end when you log out or reboot. `sbx env run`
  starts them again. To stop them, run `pkill -f "$PWD/.sbx/host/scoped-ssh-agent"` in the folder of `sbxenv.yaml`.
- The script only checks that something listens on the port. If two setups use the same port, the second one talks to
  the first one's relay and its TLS handshake fails. Give each setup its own port.
- New certificates before they expire: delete `.sbx/host/scoped-ssh-agent/server.key` and run `sbx env run` again. The
  script creates new ones and restarts the relay.

## Security

- If the env file with this kit lies inside the project, as in the examples, the sandbox also sees
  `.sbx/host/scoped-ssh-agent/` through the workspace mount: the relay's TLS server key and the agent socket. That
  gives the sandbox nothing beyond its own setup. To keep these files out of the sandbox, put the kit's parts in a
  shared env file in the folder above your projects and start the project with `sbx env run ../base.sbxenv.yaml .`.
- The sandbox can use every key in its setup's agent, on every server where that key is registered. Load only the keys
  the setup needs.
- The relay uses mutual TLS. Only a client with the certificate from `.sbx/scoped-ssh-agent/` gets through, and only
  the sandbox of this `sbxenv.yaml` mounts it. Other sandboxes still reach the port, for example with an allow-all
  network policy, but socat refuses their TLS handshake.
- The relay listens on the host's loopback. Every process on the host can reach the port, but it needs the client
  certificate too. The script makes it readable only for your user, and processes of your user can reach your keys
  anyway.
- The sandbox holds its client key. Code in the sandbox can copy it, but it is of no use without network access to the
  host's port, and it works only for this setup's agent.
- With sbx's forwarding still on, the sandbox also has sbx's agent with all your keys. Turn it off.
- The certificates are self-signed and valid for 30 days. Each `sbxenv.yaml` folder has its own.

## Works with

- [`sbx-kit-github-enterprise`](https://github.com/seeebiii/sbx-kit-github-enterprise) for `gh` and git over SSH on
  GitHub Enterprise.
- [`sbx-kit-gpg-agent`](https://github.com/seeebiii/sbx-kit-gpg-agent) for commits signed with GPG.

Each kit also works alone and has its own folder and mount (`.sbx/<kit>` at `/mnt/sbx/<kit>`), so they can be
combined in one `sbxenv.yaml`.

## Tests

`./test/run.sh` runs in CI and locally. It needs Docker with buildx and
[yq](https://github.com/mikefarah/yq). It lints `spec.yaml` with the kit frontend (`docker/sandbox-kit:3`, pinned by
digest), then runs end-to-end tests in plain Docker. A "host" container runs the real `host/start-agent.sh` for two
setups with throwaway keys, an sshd accepts each key for its own user, and a "sandbox" container in the host's network
runs the kit's startup steps and relay from `spec.yaml`. It checks the script's usage error, the agent and files of each
setup, that a second run keeps agent, relay and certificates, the `~/.ssh/config` change, a login through the relay,
that the other setup's key is not usable, that a foreign client certificate, TLS without a certificate and plain TCP
are refused, that an expiring certificate is renewed and only this setup's relay restarts while the running sandbox
relay keeps working, the restart of a stopped relay, and that a rerun with other keys replaces the agent's keys.

`./test/e2e-sbx.sh` runs locally only and skips without sbx. It creates two sandboxes from the default example with
throwaway keys, one with agent `claude` (port 19102) and one with agent `shell` (port 19101), and an sshd in Docker on
`127.0.0.1:19122`. It checks the startup log, that each sandbox's agent holds only its key, the logins, and that the
relays refuse a foreign client certificate, TLS without a certificate and plain TCP. It removes the sandboxes, agents
and relays afterwards and leaves `~/.ssh` and your own agent alone.

```sh
./test/e2e-sbx.sh
./test/e2e-sbx.sh --forwarding-off
```

With `--forwarding-off` it also turns sbx's agent forwarding off, checks that sbx's own agent is gone and that the
login still works, and restores the setting.

Set `VERBOSE=1` to see the output of passing checks.

## License

[MIT](LICENSE)
