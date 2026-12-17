#!/usr/bin/env bats
# The statusline plugin-cache lookup honors CLAUDE_CONFIG_DIR (profiles that keep plugins outside ~/.claude).
setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/cfg/plugins/cache/gaiastudio-ai-gaia-framework/gaia/9.9.9/.claude-plugin"
  echo '{"version":"9.9.9"}' > "$T/cfg/plugins/cache/gaiastudio-ai-gaia-framework/gaia/9.9.9/.claude-plugin/plugin.json"
  LIB="$BATS_TEST_DIRNAME/../plugins/gaia/scripts/lib/statusline-plugin-cache-dir.sh"
}
teardown() { rm -rf "$T"; }
@test "cache dir follows CLAUDE_CONFIG_DIR" {
  run env HOME="$T/home" CLAUDE_CONFIG_DIR="$T/cfg" bash -c ". '$LIB'; _statusline_resolve_cached_version"
  [ "$status" -eq 0 ]
  [ "$output" = "9.9.9" ]
}
@test "cache dir falls back to HOME/.claude when unset" {
  run env -u CLAUDE_CONFIG_DIR HOME="$T/home" bash -c ". '$LIB'; _statusline_plugin_cache_dir"
  [ "$output" = "$T/home/.claude/plugins/cache/gaiastudio-ai-gaia-framework/gaia" ]
}
@test "statusline scripts use CLAUDE_CONFIG_DIR" {
  for f in statusline.sh statusline-update-check.sh; do
    grep -q 'CLAUDE_CONFIG_DIR:-\$HOME/.claude' "$BATS_TEST_DIRNAME/../plugins/gaia/scripts/$f"
  done
}
