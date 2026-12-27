# OctoApate

Update Ubuntu servers from one terminal using your existing OpenSSH aliases.
Run `octoapate` once to update every configured server, or select just the
hosts you want. The terminal and the local log show each result as it arrives.

On each selected server OctoApate runs this command.

```bash
sudo apt update && sudo NEEDRESTART_MODE=a apt upgrade -y
```

The upgrade runs only if the update succeeds. Where installed, `needrestart`
uses automatic mode for affected services under the server's restart policy.
OctoApate never requests a server reboot.

## Install on Ubuntu

Install OctoApate **only on the machine where you start the run**. Use the
[OctoLeo APT setup guide](https://get.vastdevelopmentmethod.com/assets/install.html?owner=octoleo)
to enable the signed feed if you don't have it yet. Select `noble` for Ubuntu
24.04 LTS or `resolute` for 26.04 LTS. Check the key against the
[repository fingerprint](.github/vdm-apt-fingerprint),
`D7AACCAC6EDB97EF1906EB46248D29AAC16BBD7F`.

Even for a package marked `all`, use the native architecture shown by
`dpkg --print-architecture`. On amd64, check the OctoLeo entry in
`/etc/apt/sources.list.d/` to avoid requests for the `i386` index.
Keep the existing suite and keyring and use only one source.

- In the website’s `.sources` block, add `Architectures: amd64` above `Signed-By:` if missing.
- In `gitea.list`, put `arch=amd64` before `signed-by=` inside the brackets on the OctoLeo line.

```bash
sudo apt update
apt-cache policy octoapate
sudo apt install octoapate
octoapate --version
```

Run OctoApate as the user who owns your SSH configuration and keys.
The remote login account needs permission to run both commands with `sudo`,
including the `NEEDRESTART_MODE` setting for the upgrade.

## Try one server

If `ssh web01` logs in to your server, use that same alias. Verify the host
key through your usual SSH setup first. Use an explicit `Host` alias or a
`HostName` mapping. Replace `web01` with your alias.

```bash
octoapate add web01
octoapate list
octoapate run web01 --dry-run
octoapate test web01
```

A dry run prints the planned SSH command without opening a connection.
A test opens the connection and runs `true`. It leaves packages alone and
doesn't check sudo permissions.

When you're ready, start the upgrade on that server.

```bash
octoapate run web01
```

## Manage servers and gateways

Edit `~/.config/octoapate/servers.conf` directly or use `add` and `remove`.
Both commands preserve comments and the layout of unrelated lines.
Changes apply on the next invocation.

```text
# Direct connections
web01
mail01      # Primary mail server
# web02     # Temporarily disabled

# Private network
gateway
    gateway/db01
    gateway/inner
        gateway/inner/store01
```

Each active line selects one server. A slash separates SSH aliases.
Indentation is optional. Blank lines, comments and duplicate entries are
ignored when building the list. Invalid entries are reported by line number.
Commenting out a gateway disables its own update. To disable the whole
branch, comment out its children as well.

Start an alias with an ASCII letter, digit or underscore.
Subsequent characters may also include dots and hyphens.

For `gateway/db01`, your local account must know `gateway`. The SSH client on
`gateway` connects to `db01` with the gateway account's SSH configuration,
known hosts and keys. Set up and verify SSH access for every hop. The
gateway can prompt during alias checks and again during the final connection.
Trust each gateway with the input that passes through it.
The command uses no agent forwarding. No keys need to be copied.

| Task | Command |
| --- | --- |
| Add two servers | `octoapate add gateway gateway/db01` |
| Test the complete path | `octoapate test gateway/db01` |
| Update just the child via the gateway | `octoapate run gateway/db01` |
| Update the gateway and its descendants | `octoapate run gateway --recursive` |
| Preview all updates | `octoapate --dry-run` |
| Update all active entries | `octoapate` |
| Remove one entry | `octoapate remove gateway/db01` |

## Follow a run

Independent servers run in parallel. When both a gateway and a descendant
are selected, the descendant waits for the gateway to succeed. A failed
gateway skips its dependent targets while unrelated updates continue.
Use `--jobs 5` to limit concurrency or `--jobs 1` to run one at a time.
A lock prevents overlapping runs using the same local state directory.

Password requests are handled one at a time. In automatic mode OctoApate
uses Zenity when available on a local desktop or the controlling terminal on a
server. Use `--prompt terminal` or `--prompt desktop` to pick the interface.
Check the displayed server path before entering a password. When you start
OctoApate over SSH, it defaults to terminal prompts even when a display
is forwarded.
Standard password prompts and common line-based questions are supported.
Full-screen dialogs can require a separate interactive SSH session. After
two minutes without output, the terminal shows a waiting notice.

```bash
octoapate run web01 mail01 --jobs 1 --prompt terminal
octoapate test --verbose
```

The default log is `~/.local/state/octoapate/octoapate.log`. Detailed errors
go under `~/.local/state/octoapate/errors/YYYY-MM-DD/`. Use `--verbose` for
additional terminal output. If a session drops during an upgrade, check the
remote package state before retrying.

The exit status is `0` for success, `1` for a failed, uncertain or skipped
target and `2` for invalid arguments, configuration or local setup.
Interrupting an active run returns `130`.

For all options and file locations, see `man octoapate`. With Bash completion
enabled, press Tab to complete commands, options and saved paths. After
`octoapate add`, Tab suggests local SSH aliases.

## Development

From a checkout with Bash, Python 3, Pexpect, OpenSSH and the Debian build
tools installed, run `make check test` and `make deb`. The resulting
architecture-independent package is written to `dist/`.
