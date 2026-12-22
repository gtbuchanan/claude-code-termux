# shellcheck shell=bash
#
# config.sh — load claude-code-termux's configuration into the caller's shell.
# Sourced, never executed, by every script that reads a configuration key, so
# they all agree on where a value comes from and which source wins.
#
# Precedence, highest first: the environment, then the drop-ins in
# claude-code-termux.conf.d/*.conf (a lexically later file over an earlier
# one), then the conffile. The package owns no drop-in, so a tool that writes
# one never makes an upgrade stop at dpkg's conffile prompt. An empty
# environment value counts as unset, so it can't clear a pin.
#
# Each file takes plain KEY=value assignments. The files are sourced inside a
# function, so a `declare` or `local` makes its variable local to the loader,
# and the value is discarded on return.

CLAUDE_CODE_CONFIG_KEYS=(CLAUDE_CODE_CACHE_DIR CLAUDE_CODE_SKIP_SETTINGS CLAUDE_CODE_VERSION)

# Print the drop-ins in $1, NUL-terminated, in bytewise order whatever the
# user's locale. LC_ALL overrides LC_COLLATE, so setting only the latter would
# leave the order to an LC_ALL in the environment.
claude_code_dropins() { # $1 = drop-in directory
  local LC_ALL=C _cc_file
  for _cc_file in "$1"/*.conf; do
    [ -r "$_cc_file" ] && printf '%s\0' "$_cc_file"
  done
  return 0
}

# Source the conffile, then each drop-in, then restore every key the
# environment had set.
#
# The files are sourced with errexit and nounset off and the caller's options
# restored after, so a file loads the same whether the caller runs strict, as
# bootstrap.sh does, or not, as postinst does. The underscored locals keep a
# sourced file's assignments from clobbering the loop's own state.
claude_code_load_config() { # $1 = conffile, $2 = drop-in directory
  local _cc_conf="$1" _cc_dropins="$2" _cc_key _cc_file
  local -A _cc_env=()
  local -
  set +eu
  for _cc_key in "${CLAUDE_CODE_CONFIG_KEYS[@]}"; do
    [ -n "${!_cc_key:-}" ] && _cc_env[$_cc_key]="${!_cc_key}"
  done
  if [ -r "$_cc_conf" ]; then
    # shellcheck source=/dev/null
    . "$_cc_conf"
  fi
  while IFS= read -r -d '' _cc_file; do
    # shellcheck source=/dev/null
    . "$_cc_file"
  done < <(claude_code_dropins "$_cc_dropins")
  for _cc_key in "${!_cc_env[@]}"; do
    printf -v "$_cc_key" '%s' "${_cc_env[$_cc_key]}"
  done
}
