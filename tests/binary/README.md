# Binary installer tests (kcov)

Tests for the shell installers under `binary/`:

| script | test file |
| --- | --- |
| `binary/one-click/install.sh` | `test_one_click_install.sh` |
| `binary/one-click/uninstall.sh` | `test_one_click_uninstall.sh` |
| `binary/one-click/configure_llm.sh` | `test_one_click_configure_llm.sh` |
| `binary/offline-install/install.sh` | `test_offline_install.sh` |
| `binary/offline-install/uninstall.sh` | `test_offline_uninstall.sh` |
| `binary/offline-install/configure_llm.sh` | `test_offline_configure_llm.sh` |
| `binary/build/pack.sh` | `test_build_pack.sh` |

Coverage is collected with [kcov](https://github.com/SimonKagstrom/kcov) using
its bash `DEBUG`-trap engine (`--bash-method=DEBUG`). The default `PS4` engine
records no hits for these scripts on the reference platform, so the harness
always selects `DEBUG`.

## Running

The scripts under test create and delete system paths (`/etc/nginx`,
`/var/www/openan`, `/var/lib/postgresql`, systemd unit files, ...), so the suite
refuses to run on a host and expects a container:

```bash
tests/binary/docker-run.sh                 # whole suite + coverage summary
tests/binary/docker-run.sh --filter purge  # only tests whose name contains "purge"
tests/binary/docker-run.sh --no-cov        # fast iteration, no kcov
tests/binary/docker-run.sh --min 60        # fail when total coverage < 60%
```

Inside an existing container (or on a disposable machine with
`OPENAN_ALLOW_HOST=1`):

```bash
bash tests/binary/run.sh [options]
bash tests/binary/coverage.sh --uncovered one-click/install.sh   # list missed lines
```

`run.sh` options: `--filter <substring>`, `--files <glob>`, `--no-cov`,
`--min <percent>`, `--uncovered <script>`, `--list`.

kcov only supports Linux and macOS; on Windows run the suite through WSL or
Docker.

## How a case works

`lib/harness.sh` gives every `test_*` function:

* a fresh sandbox copy of `binary/` (`sandbox_path <relative-path>`), so the
  script under test never touches the repository or the host;
* `reset_system_paths`, which removes the system paths the installers manage
  (`/etc/nginx/*`, `/var/www/openan`, `/etc/systemd/system/openan-*.service`,
  `/var/lib/postgresql`, `/var/lib/mysql`, the apt repository files, ...), so
  each case starts from a known state;
* a per-case stub directory in front of a curated `sysbin` of symlinks to real
  tools — a case decides per command whether it is a stub, the real tool, or
  absent (`sysbin_hide`), which is what makes the "command not available"
  branches reachable. Destructive or service commands (`curl`, `systemctl`,
  `nginx`, `apt-get`, `dpkg`, `rpm`, `psql`, `mysql`, ...) are deliberately not
  in the default sysbin: a case must stub them;
* an empty environment (`env -i`) plus `RUN_ENV`, `RUN_STDIN`, `RUN_CWD` and
  `RUN_TTY` knobs (`RUN_TTY=1` runs the script on a pseudo terminal via
  `lib/pty_run.py`, so `[ -t 0 ]` is true and `read ... < /dev/tty` prompts can
  be answered). `pty_run.py` writes the whole `RUN_STDIN` payload to the terminal
  up front; a script whose second masked read loses already buffered input (see
  the `read_masked` note in the test reports) needs a prompt-driven driver, which
  a test file can generate in its own case directory. A case that needs more
  wall-clock time can raise `CASE_TIMEOUT` (default 180 seconds) before calling
  `run_script`;
* `run_script <relative-script> [args...]`, which runs the sandbox copy under
  kcov and records exit status (`RUN_EXIT`), output (`OUTPUT_LOG`) and stub
  invocations (`STUB_LOG`);
* assertions: `assert_exit`, `assert_exit_nonzero`, `assert_output_contains`,
  `assert_output_not_contains`, `assert_output_matches`, `assert_file_exists`,
  `assert_file_absent`, `assert_file_contains`, `assert_file_not_contains`,
  `assert_file_mode`, `assert_stub_called`, `assert_stub_not_called`.

`run_script` does not execute the script directly: a generated wrapper *sources*
it. Two reasons:

* kcov sends the stdout of the program it traces to `/dev/null`, so the wrapper
  redirects the script's output to a log file (or back to the controlling
  terminal in `RUN_TTY` mode) and the assertions can read it;
* a child process (`bash script.sh`) is not traced by kcov at all, while a
  sourced file is reported line by line.

The installers only use `BASH_SOURCE[0]`, never `$0`, so sourcing is
transparent. Case directories and kcov output directories are prefixed with the
test file name, so two test files that define the same `test_*` function cannot
overwrite each other's coverage.

Example:

```bash
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

test_help_exits_zero() {
    run_script one-click/uninstall.sh --help
    assert_exit 0
    assert_output_contains "Usage: uninstall.sh"
}

run_tests "$@"
```

## Coverage numbers

`coverage.sh` aggregates every per-case kcov report (one directory per case),
keys files by their path below `binary/`, and merges the hits of each line with
`max()`, so a line covered by any case counts as covered. Two numbers are
reported per script:

* **raw** — every line kcov attributes to the script;
* **reachable** — the same minus here-document bodies. kcov counts the embedded
  Python of these installers as executable lines, but bash never executes them
  and kcov cannot trace them, so no bash test can ever cover them. For
  `configure_llm.sh` that is ~28 % of the raw denominator.

`run.sh --min <percent>` gates on the reachable number, `--min-raw <percent>` on
the raw one. A script under `binary/` without any coverage data is listed as
`no data` and makes either gate fail. `--uncovered <script>` lists the reachable
lines that no case executed.

## Function and branch metrics

kcov's bash engine records line hits only, so the other dimensions are derived
from those hits plus the source by `metrics.py`. It reports reachable lines,
functions and branch (decision edge) coverage:

```bash
python3 tests/binary/metrics.py \
    --coverage-root "$OPENAN_BINARY_TEST_WORK/coverage" \
    --repo-root . [--json metrics.json]
```

* **lines** — reachable lines only: everything kcov attributes to the script
  minus here-document bodies;
* **functions** — a function is covered when at least one line kcov attributes
  to its body was executed (the definition line runs when the function is
  defined, so it is ignored);
* **branches** — decision edges, derived from kcov's per-line hit counts:
  * an `if` / `elif` is two edges. The true edge is covered when its then-arm
    ran; the false edge when control reached the next `elif`, or its `else` arm
    ran, or — for a chain that ends in `fi` — the condition was evaluated more
    often than the arm was entered;
  * a `while` / `until` loop is two edges: the body edge (the body ran) and the
    exit edge (the condition was evaluated more often than the body was
    entered). A `for` loop's "zero iterations" edge can only be proven when its
    body never ran;
  * a `case` has one edge per written arm plus, when no catch-all arm exists, an
    implicit "nothing matched" edge, covered when the case was evaluated more
    often than all arms together were entered.

  `&&` / `||` short-circuits are not counted, and a decision whose lines kcov
  never attributed is skipped. Because the numbers come from line hit counts
  rather than from instrumentation, they are an approximation of true branch
  coverage; bashcov would be the instrumented alternative.

Known limits of the numbers:

* a script started as a *child* process is not traced, so each script is
  exercised as the kcov target of its own test file;
* kcov attributes no hit to some lines that are executed — the `done` of a
  redirected `while`, the first line of a multi-line command, the continuation
  lines of an array literal — so a handful of lines stay uncovered by
  construction;
* purely defensive branches (for example a whitelist entry no caller uses) stay
  uncovered by design.
