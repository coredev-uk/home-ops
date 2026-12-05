#!/usr/bin/env bash
# The container's entrypoint (Containerfile), run under tini: prepares the persistent directories
# and starts the Paseo daemon. HOME, PASEO_HOME, PI_CODING_AGENT_DIR, the listen address and the
# password come from the HelmRelease (kubernetes/apps/paseo/environment/app/helmrelease.yaml).
set -euo pipefail

: "${HOME:?}" "${PASEO_HOME:?}" "${PI_CODING_AGENT_DIR:?}"
mkdir -p "$HOME" "$PASEO_HOME" "$PI_CODING_AGENT_DIR"

# Worktrees go to the work volume (/work, not backed up) through worktrees.root in the managed
# config below. Clones go wherever a client's Add project picks; ~/projects is the work volume's
# projects directory, so picking it once keeps clones out of the backed-up home. A real directory
# left by an earlier layout is kept as it is.
mkdir -p /work/worktrees /work/projects
[[ -e "$HOME/projects" || -L "$HOME/projects" ]] || ln -s /work/projects "$HOME/projects"

# Paseo's managed settings (/etc/paseo/config.json: omp as the only provider and the metadata
# writer with the house style, the agent profiles, the image's plugins, worktrees on /work) are
# merged over the config.json the daemon and its Settings screen write, on every start: an image
# bump reaches existing environments, and a change made in Settings lasts until the next restart
# (change it in containers/paseo/config.json instead). Objects merge key by key, so plugins and
# providers added in Settings stay. Agent profiles merge by id: the managed ones replace theirs,
# and profiles made in Settings stay. The listen address, password, relay, web UI, hostnames and
# proxies are environment variables, which Settings cannot override at all.
config=$PASEO_HOME/config.json
if [[ -s "$config" ]]; then
  jq -s '
    .[0] as $local | .[1] as $managed
    | [$managed.daemon.agentProfiles[].id] as $ids
    | ($local * $managed)
    | .daemon.agentProfiles = [($local.daemon.agentProfiles // [])[] | select(.id as $id | $ids | index($id) | not)] + $managed.daemon.agentProfiles
  ' "$config" /etc/paseo/config.json > "$config.tmp"
else
  cp /etc/paseo/config.json "$config.tmp"
fi
mv -f "$config.tmp" "$config"

# omp's AGENTS.md and skills are owned by the image, not by the state volume: replace them on
# every start so an image bump reaches existing environments, and so edits made in a pod do not
# survive a restart (change them in containers/paseo/omp/ instead).
cp /opt/omp/AGENTS.md "$PI_CODING_AGENT_DIR/AGENTS.md"
rm -rf "${PI_CODING_AGENT_DIR:?}/skills"
cp -r /opt/omp/skills "$PI_CODING_AGENT_DIR/skills"

# One runaway command must not cost the whole environment: paseo-memguard kills the biggest process
# before the container reaches its memory limit, where the kernel would kill all of them (see the
# script). It stays a child of the daemon after the exec below.
paseo-memguard &

# The supervisor the official image runs: it restarts its worker on a crash or a config reload.
exec node "$(</etc/paseo-server-entry)"
