/*
 * claude-wrapper — launcher for the Termux-patched Claude Code binary.
 *
 * A compiled ELF wrapper (not a shell script) is required: Claude's shell
 * snapshot re-execs its embedded tools via `exec -a ugrep $WRAPPER -G …`,
 * relying on argv[0]="ugrep" to dispatch to ripgrep/bfs/rg. The kernel drops
 * the original argv[0] when it reinterprets a script shebang, so a bash
 * wrapper would arrive as argv[0]="…/bash". execv() preserves argv verbatim.
 *
 * The wrapper is itself a bionic binary, so Termux's libtermux-exec loads into
 * it cleanly; it then overwrites LD_PRELOAD with its own shims before exec'ing
 * the glibc Claude binary (see the LD_PRELOAD comment in claude_wrapper_run).
 * Being bionic also lets it read the Android system timezone, which the glibc
 * binary can't, and hand it over as TZ.
 *
 * The patched Claude Code binary, the Termux prefix tmp dir, and the LD_PRELOAD
 * shim paths are all baked in at compile time; the #error guards below name the
 * macros that carry them.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef BINARY
#error "BINARY must be defined at compile time (-DBINARY=\"/path/to/claude\")"
#endif

#ifndef TMPDIR_PATH
#error "TMPDIR_PATH must be defined at compile time (-DTMPDIR_PATH=\"/…/tmp\")"
#endif

#ifndef UNAME_SHIM
#error                                                                         \
    "UNAME_SHIM must be defined at compile time (-DUNAME_SHIM=\"/…/uname-spoof.so\")"
#endif

#ifndef RESOLV_SHIM
#error                                                                         \
    "RESOLV_SHIM must be defined at compile time (-DRESOLV_SHIM=\"/…/resolv-redirect.so\")"
#endif

#ifndef EXECPATH_SHIM
#error                                                                         \
    "EXECPATH_SHIM must be defined at compile time (-DEXECPATH_SHIM=\"/…/execpath-redirect.so\")"
#endif

/*
 * The launch logic, with the exec call injected as a parameter so unit tests
 * can substitute a fake and observe the (path, argv) handoff — and the env it
 * shapes — without the real execv replacing the process. main() binds the real
 * execv below; test/wrapper_test.c passes a recording stub. On the success path
 * exec never returns; any return is a failure, so the error report follows it
 * unconditionally. The system timezone lookup is injected the same way: main()
 * binds the bionic property read, which a host-built test can't link.
 */
int claude_wrapper_run(int argc, char **argv,
                       int (*exec)(const char *, char *const *),
                       const char *(*system_timezone)(void)) {
  (void)argc;
  /* Termux has no writable /tmp (it's shell:shell 0771), so Claude's temp
     paths must land in the Termux prefix. Two env vars cover the env-honoring
     sites (see anthropics/claude-code#15637):
       - TMPDIR drives os.tmpdir() (`env.TMPDIR||…||"/tmp"`) — the main resolver.
       - CLAUDE_CODE_TMPDIR drives the sandbox subprocess TMPDIR, which falls
         back to "/tmp/claude" and does NOT consult TMPDIR.
     overwrite=0 sets each only when unset, so Termux/user values still win.
     The MCP-browser-bridge dir is hardcoded to /tmp and unreachable this way;
     it's a documented limitation (the compiled binary can't be byte-patched to
     grow the literal). */
  (void)setenv("TMPDIR", TMPDIR_PATH, 0);
  (void)setenv("CLAUDE_CODE_TMPDIR", TMPDIR_PATH, 0);
  /* Defense-in-depth against Claude's self-updater. postinst sets
     `autoUpdates: false` in settings.json, but that is a per-file flag the user
     can drift (or a stray native install can ignore); when it does, the updater
     fetches a stock glibc build that replaces the ELF-patched binary (or the
     ~/.local/bin/claude launcher symlink) with one that can't exec on Termux.
     DISABLE_AUTOUPDATER is the documented env kill switch, applied here as a
     second, settings-independent layer that travels with every launch.
     overwrite=0 so an explicit user value still wins. */
  (void)setenv("DISABLE_AUTOUPDATER", "1", 0);
  /* The glibc binary resolves its timezone from TZ, else /etc/localtime.
     Android has no /etc/localtime, and its tzdata is a packed bionic format
     glibc can't read, so without TZ Claude runs in UTC and reports the wrong
     date and time. Export the Android system timezone (persist.sys.timezone)
     as TZ; Bun resolves the zone name from its bundled ICU data, so no zoneinfo
     files are needed. overwrite=0 so an explicit user value still wins; an
     unknown zone leaves TZ unset rather than exporting an empty one. */
  const char *timezone = system_timezone();
  if (timezone[0] != '\0') {
    (void)setenv("TZ", timezone, 0);
  }
  /* Replace (not clear) LD_PRELOAD with our own shims. termux-exec's
     unversioned libc.so text-script would crash the glibc binary's ld.so, so
     overwriting it evicts that and preloads the shim interposers, freestanding
     glibc ELFs the ugrep/bfs re-exec tolerates. overwrite=1
     intentionally displaces whatever was inherited (termux-exec, or a stale
     value). */
  (void)setenv("LD_PRELOAD", UNAME_SHIM ":" RESOLV_SHIM ":" EXECPATH_SHIM, 1);
  exec(BINARY, argv);
  fprintf(stderr, "claude wrapper: execv %s failed: %s\n", BINARY,
          strerror(errno));
  return 127;
}

/* CLAUDE_WRAPPER_NO_MAIN lets the unit test link claude_wrapper_run() without
   this entry point colliding with the test harness's own main(). */
#ifndef CLAUDE_WRAPPER_NO_MAIN
#include <sys/system_properties.h>

/* The Android system timezone, or "" when the property is unset. */
static const char *android_timezone(void) {
  static char value[PROP_VALUE_MAX];
  (void)__system_property_get("persist.sys.timezone", value);
  return value;
}

int main(int argc, char **argv) {
  return claude_wrapper_run(argc, argv, execv, android_timezone);
}
#endif
