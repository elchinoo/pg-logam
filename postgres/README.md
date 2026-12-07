# PostgreSQL 19 research source

`source/` is the buildable PostgreSQL 19.0 tree. Its upstream baseline is the local release archive `postgresql-19.0.tar.bz2` with SHA-256 `a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d`. PostgreSQL's license is in [source/COPYRIGHT](source/COPYRIGHT).

The import compared the release archive against the working source in `/proj/pgsql/pg19-heapnd-src`. It retained every changed release member and the five added C/header files used by the heap and write-placement code. It excluded generated files, binaries, configured Makefiles, temporary installs, and regression output. `src/port/win32ver.rc` was in the release archive, so the vendored ignore file explicitly makes it trackable.

- [Consolidated PostgreSQL 19.0 delta](patches/against-19.0.patch) can be reversed from the vendored snapshot to reconstruct stock PostgreSQL.
- [Historical series](patches/history/series) keeps the phase-by-phase patches in application order. The final import patch captures adaptive debug logging and a coordination comment that were only in the external working tree, plus the vendoring ignore rule. Earlier patch replay alone did not reproduce these changes.
- From the repository root, `make verify-postgres` reverses the consolidated delta and replays the historical series with zero fuzz in a temporary directory. It compares the resulting tree against the vendored source. Build from `source/`; the build script always configures outside the source tree.

The verified application order is allocator, stamp, classifier, coordination, bulk, FDP, directory, TTL, adaptive decay, heat, and import tail. The external `ptree2` equivalents of the adaptive and heat patches had the same contents as the patches already in this repository. Generated test trees use these patches as inputs.

## Local builds

`make postgres` builds the research server. `make stock` reconstructs and builds the release control from the same inputs. Both install the extension and the contrib modules used by the tests into repository-local prefixes. They require a working PostgreSQL GNU Make toolchain, including a C compiler, Bison, Flex and Perl. For additional configure arguments, call `tools/build-postgres.sh heapnd OPTIONS` or `tools/build-postgres.sh stock OPTIONS`. The imported research changes are wired into the GNU Make build; Meson support for the added sources is unverified.

Keep the live tree and canonical delta in sync when changing code. Archive a new research patch or update the appropriate replay history before expecting `make verify-postgres` to pass. PostgreSQL runtime settings and workload flags are recorded by the research plans and drivers.
