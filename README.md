# salt-local-bootstrap

Installs Salt and Git, creates an SSH key for Git access, clones a Salt project
with submodules, and runs the project's own `dependencies.sh` when its local
dependency configuration is present.

## Fresh machine

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/necr0manth/salt-local-bootstrap/main/salt-local-bootstrap.sh)

wget -qO- https://raw.githubusercontent.com/necr0manth/salt-local-bootstrap/main/salt-local-bootstrap.sh | bash
```

The script installs Salt and Git, prints an SSH public key, asks for the
repository URL, clones the repository with submodules, and runs
`./dependencies.sh` if `dependency_pillars/local.sls` already exists.

For a fresh checkout, create `dependency_pillars/local.sls` from
`dependency_pillars/local.sls.example`, set the repository paths and other
local settings, then run:

```sh
sudo ./dependencies.sh
```

After that the repository is ready for deployment. Re-running the bootstrap
updates the checkout and submodules and runs `dependencies.sh` again when the
local override is configured.

`REPO_URL`, `TARGET_DIR`, `SSH_KEY`, `SSH_KEY_COMMENT` and
`CONVERT_SUBMODULE_HTTPS_TO_SSH` control the bootstrap flow.
`SALT_BOOTSTRAP_{VERSION,URL,SHA256,ARGS}` control the pinned Salt installer.

## Existing checkout

From an existing checkout with `dependency_pillars/local.sls` configured:

```sh
sudo ./dependencies.sh
```

The bootstrap script can also invoke it:

```sh
sudo bash ../salt-local-bootstrap/salt-local-bootstrap.sh --install-dependencies "$PWD"
```

`--prepare-salt-ssh` is accepted as an alias for the same dependency-script
invocation. The Salt roots themselves are written by the project's
`dependencies.sh` and `salt_dependency_manager`; the bootstrap script does not
parse dependency declarations or create its own Salt root snapshots.

## Salt SSH from WSL

Configure the project's `dependency_pillars/local.sls`, run
`sudo ./dependencies.sh`, then use Salt SSH with a local roster:

```sh
sudo salt-ssh --roster-file="$HOME/.config/salt/roster" "$target" test.ping
sudo salt-ssh --roster-file="$HOME/.config/salt/roster" "$target" state.apply saltenv="$environment" pillarenv="$environment" test=True
sudo salt-ssh --roster-file="$HOME/.config/salt/roster" "$target" state.apply saltenv="$environment" pillarenv="$environment"
```

See [`roster.example`](roster.example) for the roster format. Verify target
host keys independently before adding them to known hosts.
