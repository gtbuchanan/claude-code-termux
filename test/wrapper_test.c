/*
 * Unit tests for the C launcher (src/claude-wrapper.c).
 *
 * The wrapper's entire job is environment shaping followed by a single exec
 * handoff, so the unit under test is claude_wrapper_run(): the env vars it
 * sets/clears and the exact (path, argv) it hands to exec. The wrapper takes
 * its exec function as a parameter (a seam), so the tests pass a recording stub
 * instead of the real execv — no process replacement, no linker tricks. The
 * Android timezone lookup is a second seam, stubbed with fixed zone names. The
 * wrapper is compiled with -DCLAUDE_WRAPPER_NO_MAIN so its main() doesn't
 * collide with greatest's here.
 *
 * The sentinel literals baked into the wrapper (see mise-tasks/test/greatest/fast)
 * need not exist on disk because exec is faked.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "greatest.h"

/* The unit under test (src/claude-wrapper.c, built with CLAUDE_WRAPPER_NO_MAIN). */
int claude_wrapper_run(int argc, char **argv,
                       int (*exec)(const char *, char *const *),
                       const char *(*system_timezone)(void));

/* --- Recording exec stub --------------------------------------------------- */

static int exec_calls;
static char *exec_path;
static char *exec_argv[64];
static int exec_argc;
/* what the stub returns (real exec only returns on failure) */
static int exec_retval;

static int recording_exec(const char *path, char *const argv[]) {
  exec_calls++;
  free(exec_path);
  exec_path = strdup(path);
  exec_argc = 0;
  for (char *const *arg = argv; *arg != NULL && exec_argc < 63; ++arg) {
    exec_argv[exec_argc++] = strdup(*arg);
  }
  exec_argv[exec_argc] = NULL;
  return exec_retval;
}

/* Clear the stub + the env vars the wrapper touches, for an isolated run. */
static void reset_fixture(void) {
  for (int i = 0; i < exec_argc; ++i) {
    free(exec_argv[i]);
    exec_argv[i] = NULL;
  }
  exec_calls = 0;
  exec_argc = 0;
  exec_retval = -1; /* default: pretend exec failed so the wrapper returns */
  free(exec_path);
  exec_path = NULL;
  unsetenv("TMPDIR");
  unsetenv("CLAUDE_CODE_TMPDIR");
  unsetenv("LD_PRELOAD");
  unsetenv("DISABLE_AUTOUPDATER");
  unsetenv("TZ");
}

/* Timezone lookup stubs, standing in for Android's persist.sys.timezone. */
static const char *chicago_timezone(void) { return "America/Chicago"; }
static const char *no_timezone(void) { return ""; }

static const char *env_or_empty(const char *name) {
  const char *v = getenv(name);
  return v != NULL ? v : "";
}

/* --- Tests ----------------------------------------------------------------- */

/*
 * The core fix: exec must receive argv verbatim. Claude's shell snapshot
 * re-execs embedded tools via `exec -a ugrep <wrapper> -G …` and dispatches on
 * argv[0], so a dropped or rewritten argv[0] breaks ripgrep/bfs routing.
 */
TEST preserves_argv_and_execs_baked_in_binary(void) {
  reset_fixture();
  char *argv[] = {"ugrep", "-G", "needle", NULL};
  claude_wrapper_run(3, argv, recording_exec, no_timezone);

  ASSERT_EQ_FMT(1, exec_calls, "%d");
  ASSERT_STR_EQ(BINARY, exec_path);
  ASSERT_EQ_FMT(3, exec_argc, "%d");
  ASSERT_STR_EQ("ugrep", exec_argv[0]); /* argv[0] preserved → tool dispatch */
  ASSERT_STR_EQ("-G", exec_argv[1]);
  ASSERT_STR_EQ("needle", exec_argv[2]);
  PASS();
}

/* Termux has no writable /tmp, so the wrapper points TMPDIR at the prefix. */
TEST sets_tmpdirs_when_unset(void) {
  reset_fixture();
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_STR_EQ(TMPDIR_PATH, env_or_empty("TMPDIR"));
  ASSERT_STR_EQ(TMPDIR_PATH, env_or_empty("CLAUDE_CODE_TMPDIR"));
  PASS();
}

/* overwrite=0: a TMPDIR the user/Termux already exported must win. */
TEST preserves_existing_tmpdirs(void) {
  reset_fixture();
  setenv("TMPDIR", "/keep", 1);
  setenv("CLAUDE_CODE_TMPDIR", "/keep-cc", 1);
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_STR_EQ("/keep", env_or_empty("TMPDIR"));
  ASSERT_STR_EQ("/keep-cc", env_or_empty("CLAUDE_CODE_TMPDIR"));
  PASS();
}

/*
 * Defense-in-depth: the wrapper disables Claude's self-updater via env, so a
 * stock glibc build can't replace the patched binary even if settings.json's
 * `autoUpdates: false` drifts.
 */
TEST sets_disable_autoupdater_when_unset(void) {
  reset_fixture();
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_STR_EQ("1", env_or_empty("DISABLE_AUTOUPDATER"));
  PASS();
}

/* overwrite=0: an explicit user DISABLE_AUTOUPDATER must win. */
TEST preserves_existing_disable_autoupdater(void) {
  reset_fixture();
  setenv("DISABLE_AUTOUPDATER", "0", 1);
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_STR_EQ("0", env_or_empty("DISABLE_AUTOUPDATER"));
  PASS();
}

/*
 * The wrapper overwrites LD_PRELOAD with its shims (colon-joined, uname first),
 * displacing any inherited value (e.g. termux-exec) rather than preserving it.
 */
TEST sets_ld_preload_to_all_shims(void) {
  reset_fixture();
  setenv("LD_PRELOAD", "/usr/lib/libtermux-exec-ld-preload.so", 1);
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_STR_EQ(UNAME_SHIM ":" RESOLV_SHIM ":" EXECPATH_SHIM,
                env_or_empty("LD_PRELOAD"));
  PASS();
}

/*
 * The glibc binary can't read Android's timezone (no /etc/localtime, and
 * bionic's packed tzdata is unreadable to glibc), so without TZ it runs in
 * UTC. The wrapper exports the Android system timezone as TZ.
 */
TEST sets_tz_from_system_timezone_when_unset(void) {
  reset_fixture();
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, chicago_timezone);

  ASSERT_STR_EQ("America/Chicago", env_or_empty("TZ"));
  PASS();
}

/* overwrite=0: a TZ the user already exported must win. */
TEST preserves_existing_tz(void) {
  reset_fixture();
  setenv("TZ", "Europe/Paris", 1);
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, chicago_timezone);

  ASSERT_STR_EQ("Europe/Paris", env_or_empty("TZ"));
  PASS();
}

/* An unknown system timezone leaves TZ unset rather than exporting TZ="". */
TEST leaves_tz_unset_when_system_timezone_unknown(void) {
  reset_fixture();
  char *argv[] = {"claude", NULL};
  claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_EQ(NULL, getenv("TZ"));
  PASS();
}

/* exec only returns on failure; when it does the wrapper reports it and exits 127. */
TEST exec_failure_returns_127(void) {
  reset_fixture();
  exec_retval = -1;
  char *argv[] = {"claude", NULL};
  /* The wrapper prints a diagnostic to stderr here; that output is expected. */
  int rc = claude_wrapper_run(1, argv, recording_exec, no_timezone);

  ASSERT_EQ_FMT(127, rc, "%d");
  PASS();
}

GREATEST_MAIN_DEFS();

int main(int argc, char **argv) {
  /* The wrapper writes an exec-failure diagnostic to stderr after every faked
     exec (any return models failure), so silence it — only the return codes and
     the captured handoff/env are under test, not the message text. */
#if defined(_WIN32)
  (void)freopen("NUL", "w", stderr);
#else
  (void)freopen("/dev/null", "w", stderr);
#endif

  GREATEST_MAIN_BEGIN();
  RUN_TEST(preserves_argv_and_execs_baked_in_binary);
  RUN_TEST(sets_tmpdirs_when_unset);
  RUN_TEST(preserves_existing_tmpdirs);
  RUN_TEST(sets_disable_autoupdater_when_unset);
  RUN_TEST(preserves_existing_disable_autoupdater);
  RUN_TEST(sets_ld_preload_to_all_shims);
  RUN_TEST(sets_tz_from_system_timezone_when_unset);
  RUN_TEST(preserves_existing_tz);
  RUN_TEST(leaves_tz_unset_when_system_timezone_unknown);
  RUN_TEST(exec_failure_returns_127);
  GREATEST_MAIN_END();
}
