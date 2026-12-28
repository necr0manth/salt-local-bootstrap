# salt-local-bootstrap

Install a Salt project's dependencies locally, prepare a Salt SSH controller
in WSL, or bootstrap a new machine.

## Local dependencies

With Git, `salt-call`, and Linux mount namespace support available, run this
from a checked-out Salt project next to `salt-local-bootstrap`:

```sh
sudo bash ../salt-local-bootstrap/salt-local-bootstrap.sh --install-dependencies "$PWD"
```

The command uses the current checkout and installs its pinned dependencies on
the current machine. It registers the project's roots for a master and for
masterless `salt-call`. You can run it with no Salt daemons or `salt-ssh`
installed. It applies only the dependency state. Use the deployment command
in the project's README to apply its services separately.

Set `PILLAR_ROOT` or `EXTRA_PILLAR_ROOTS` for external Pillar, as below. The
master serves the tracked state snapshot. Masterless Salt reads local state
files directly. Rerun dependency installation after changing a pin or adding
tracked state files to the master snapshot. Restart a running Salt Master to
pick up changes to its roots.

## Salt SSH from WSL

Run these commands in WSL with Salt's `salt-call` and `salt-ssh` installed. The
controller needs Git access to the project's dependencies and mount namespace
support (WSL 2). The target needs Python and SSH access. Configure your target in a local copy of
[`roster.example`](roster.example) and verify its host key independently before
adding it to the controller account's known hosts.

```sh
project=/mnt/c/Projects/infrastructure/salt-project
roster="$HOME/.config/salt/roster"
environment=project
target=project-host

sudo PILLAR_ROOT=/etc/salt/pillar/project bash salt-local-bootstrap.sh --prepare-salt-ssh "$project"
sudo salt-ssh --roster-file="$roster" "$target" test.ping
sudo salt-ssh --roster-file="$roster" "$target" state.apply saltenv="$environment" pillarenv="$environment" test=True
sudo salt-ssh --roster-file="$roster" "$target" state.apply saltenv="$environment" pillarenv="$environment"
```

Preparation initializes and verifies the pinned dependency manager submodule.
It leaves an initialized checkout with local changes or another revision in place
and exits. Use the `saltenv` declared in the project's
`dependency_pillars/*/dependencies.sls`. Keep custom Salt roots in their own
`master.d/*.conf` drop-ins. The target gets its files from the controller over SSH.

Schema-2 dependency declarations omit machine-specific repository paths.
Copy the project's `dependency_pillars/local.sls.example` to the ignored
`dependency_pillars/local.sls` and set each repository path and install path
there. The local override is loaded after the tracked dependency pillar. If it
is absent during bootstrap, the script uses the current checkout path and
sensible `/root/<repository>` defaults for Git dependencies. Repositories with
`mode: force` are checked out to the pinned ref even when that ref is older
than the current checkout; `mode: verify` verifies an existing repository URL
without changing it and clones the selected ref only when the path is missing.
The controller loads the project's tracked nonsecret Pillar.
For local secrets, copy the project's example files to a directory outside the
checkout and all Salt file roots. Match the SLS names included by the project's
Pillar top. `PILLAR_ROOT` adds one such directory and `EXTRA_PILLAR_ROOTS` adds
more using colon-separated paths. Omit both for projects without local Pillar.
The controller serves a snapshot of tracked state files with Pillar excluded.
For a non-root Salt Master, install `acl`. Bootstrap makes a private Pillar
snapshot readable by the configured master user. It copies tracked repository
Pillar and files from the external Pillar roots. Rerun bootstrap after Pillar
changes to refresh that snapshot. Add new state files to Git and rerun
preparation after checkout changes.
Restart a separately running Salt Master to load the updated configuration.
Schema-2 dependency declarations use `schema: 2`.

## Standalone Salt

Either command installs Salt and Git, configures SSH access for Git, checks
out the project with submodules, and applies its dependency state locally.

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/necr0manth/salt-local-bootstrap/main/salt-local-bootstrap.sh)

wget -qO- https://raw.githubusercontent.com/necr0manth/salt-local-bootstrap/main/salt-local-bootstrap.sh | bash
```

`REPO_URL`, `TARGET_DIR` and `INSTALL_STATE` select the project and dependency
state. `PILLAR_ROOT` and `EXTRA_{FILE,PILLAR}_ROOTS` add or override root paths.
`SALT_ID`, `SYNC_SALT_EXTENSIONS`, `SSH_KEY`, `SSH_KEY_COMMENT` and
`CONVERT_SUBMODULE_HTTPS_TO_SSH` control local identity and Git setup.
`SALT_BOOTSTRAP_{VERSION,URL,SHA256,ARGS}` control the pinned installer.
`BOOTSTRAP_STATE_FILE` names the optional project state selector.
