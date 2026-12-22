# shellcheck shell=bash
#
# config.sh — load claude-code-termux's configuration into the caller's shell.
# Sourced, never executed, by every script that reads a configuration key, so
# they all agree on where a value comes from and which source wins.
#
# A key set to a non-empty value in the environment wins over the conffile. An
# empty environment value counts as unset, so it can't clear a pin.

CLAUDE_CODE_CONFIG_KEYS=(CLAUDE_CODE_CACHE_DIR CLAUDE_CODE_VERSION)

# Source the conffile, then restore every key the environment had set.
#
# The underscored locals keep a sourced file's assignments from clobbering the
# loop's own state.
claude_code_load_config() { # $1 = conffile
  local _cc_conf="$1" _cc_key
  local -A _cc_env=()
  for _cc_key in "${CLAUDE_CODE_CONFIG_KEYS[@]}"; do
    [ -n "${!_cc_key:-}" ] && _cc_env[$_cc_key]="${!_cc_key}"
  done
  if [ -r "$_cc_conf" ]; then
    # shellcheck source=/dev/null
    . "$_cc_conf"
  fi
  for _cc_key in "${!_cc_env[@]}"; do
    printf -v "$_cc_key" '%s' "${_cc_env[$_cc_key]}"
  done
}
