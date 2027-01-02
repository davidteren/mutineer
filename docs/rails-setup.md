# Rails setup

Use `--rails` to boot Rails once. With Minitest it uses the daemon by default: parallel workers with separate databases. RSpec does the same with a written `--daemon`. See [More than one database](#more-than-one-database) for an app with several.
For Ruby older than 3.4, use `--test-command`. `--strategy full_reload` is the exception: it runs in the app process and needs MRI Ruby 3.2 or later there.
Start with one model, then follow the [Rails rollout guide](rails.md) to a CI gate.

**Prompt for your coding agent**

```text
Check this Rails app for Mutineer's --daemon backend. Report: the test framework (Minitest or RSpec), the test database adapter and version from config/database.yml (sqlite3 file, :memory:, postgresql, mysql2/trilogy and the MySQL server version), whether there is more than one database, and whether tests commit rows outside a transaction. Using the support matrix at https://github.com/davidteren/mutineer#is-it-production-ready, say whether to run with --rails --daemon or with --rails alone, and give the exact command for app/models.
```

## Set up

Install Mutineer and create `.mutineer.yml` with
[First run to steady state, step 1](getting-started.md#1-install).
Run one model with [step 2](getting-started.md#2-first-run-on-one-file).
Run inside the project bundle (`bundle exec`).
Add `--test PATH` for a file, a directory, or a quoted glob.

`--test test` also selects files under `test/system/`.
To skip system tests, list each test directory you use.
The glob selects only the directories it names.
Add any other directory, such as `test/services`, and each root-level test file:

```sh
RAILS_ENV=test bundle exec mutineer run app/models/order.rb --rails --test 'test/{channels,controllers,helpers,integration,jobs,lib,mailers,middleware,models}/**/*_test.rb' --test test/routes_test.rb
```

| Setting | Behaviour |
| --- | --- |
| `--rails` | Boots `config/environment` once. Each mutant forks from that process and reconnects ActiveRecord for a safe database connection. |
| `--boot FILE` | Boots another entry point. |
| Tests | A real run in boot mode requires a conventionally found test, a matching `tests:` map entry, or `--test`. A dry run needs no `--test`, with or without `--rails` or `--boot`, and its human listing counts mutants in sources with no paired test (`--format json` omits that count). Mutants run only tests covering their line. |
| Coverage | Captured in a fork of the booted app, then cached. |
| Default strategy | `reload` for a Minitest run, which uses the daemon. `redefine` for an in-process run (`--no-daemon`, RSpec without a written `--daemon`, `--matrix`, `--coverage-from`), unless `--strategy` is written. `full_reload` is opt-in and needs the daemon. |
| `redefine` | Reloads the mutated method and each directly enclosing method, not the whole file. |
| Methods nested in blocks | A method inside a block such as `define_method` can falsely survive. Use `--strategy reload`. |

A file at `app/<dir>/concerns/<rest>.rb` pairs with a namespace test when the `concerns/` path has no pairable test.
For example, `app/models/concerns/storage/totaled.rb` pairs with `test/models/storage/totaled_test.rb` or an unclaimed split such as `test/models/storage/totaled_bytes_test.rb`; a longer source or an already-paired model can retain that split.
A source at `packs/<pack path>/app/` or `packs/<pack path>/lib/` with no test by those rules pairs by the same rules inside its pack. For example, `packs/catalog/app/models/item.rb` pairs with `packs/catalog/test/models/item_test.rb`.
See the [pairing table](ci.md).

A controller concern often has no test at the conventional path.
Map it to the controller and integration tests that exercise it:

```yaml
# .mutineer.yml
tests:
  - sources: app/controllers/concerns/**/*.rb
    tests: [test/controllers/**/*_test.rb, test/integration/**/*_test.rb]
```

See [Extra tests for a source](cli.md#extra-tests-for-a-source) for cost notes.

Both strategies write a hidden `.mutineer_mutant*.rb` beside the source.
Under `--strategy redefine`, a read-only directory falls back to a system temporary file.
The method still resolves `__dir__`, `__FILE__`, and `require_relative` against the original source file, so those mutants are not false kills.
`reload`, in process and on the daemon, does not fall back. It needs a writable source directory, and a read-only directory scores the mutant `error`, which stays out of the score.

Code executed during boot or class loading runs before mutation. Forked tests do not repeat it.
Examples include constant-building calls, `to_prepare` initializers, and source calls from `.mutineer.yml` `require:` files.

| Result | Treatment |
| --- | --- |
| A mutant survives on a line executed during loading | Classified as `ran_at_load`, not `survived` or `no_coverage`. Excluded from the score and `--threshold` failures. A mutant in a `define_method` or `define_singleton_method` whose line ran at load counts too, including the block that call stores (#435). A survivor in another block or lambda, such as a block that a class macro stores, counts too when the call that holds the block ran at load and a probe that can speak saw no return of the mutated expression during a test (#493, after 1.9.0). A probed expression that holds `return`, `next`, `break`, `raise` or a similar exit, or one in a `defined?` operand, keeps its verdict. When it returned during a test, the mutant stays `survived`. An empty `each` that shares the line with `define_method` can still mark that call `ran_at_load` when the call did not run ([#588](https://github.com/davidteren/mutineer/issues/588)). |
| A `ran_at_load` mutant survived its tests first | The JSON report marks it `tested: true` and counts it in `summary.ran_at_load_tested`. It can be a missing test or a kill that this run cannot see. Check it before you write a test: run its method with `--only Class#method` and a `--test-command` that boots the app, such as `--test-command "bundle exec rails test %{files}"`. `--test-command` refuses a boot file (`--rails`, `--boot`, or a `rails:` or `boot:` key in `.mutineer.yml`), because the test command boots the app itself. It also refuses `--strategy redefine`. Leave those out of that run. |
| A mutant is killed | The kill counts. |
| Strategy is `reload` | Repeats the mutated file's class body, but not initializers or other files. Survivors on these lines remain untrusted. |
| A class runs a callback twice after a reload | Reload keeps both copies of a callback when it cannot tell which old copy a new one repeats, for example the same `before_save(&:stamp)` in a concern and in the class body. The run then prints one warning that starts with `[mutineer] after a reload,` and gives the number of classes, then one line for each class and file. A test that counts callback runs or errors can kill mutants of that file falsely. The warning changes no score and no exit code. `--format json` lists the same classes in `summary.callback_growth`. To check those kills, run the file with `--no-daemon --strategy redefine`, with `--test-command`, or with `--strategy full_reload` (see Full reload below). `callback_growth` is `[]` under `full_reload`. |
| A verdict is needed | Use `--test-command` to boot a fresh process per mutant. For a mutant in a block that a class macro stored, a daemon run with `--strategy full_reload` gives the verdict too. |
| The caller loaded before the mutant | `reload` updates the macro method and does not run the class that already called it. Those mutants stay `ran_at_load`. A daemon run with `--strategy full_reload` builds the calling class again with the mutant in place, so a mutant in a block that the macro stored gets a verdict (see [Full reload (opt-in)](#full-reload-opt-in)). A statement of the macro that no test runs after the load stays `ran_at_load` there ([#669](https://github.com/davidteren/mutineer/issues/669)). |
| The macro and the class that calls it are both sources | An in-process `--rails` run with the default `redefine` strategy loads the class of each method in the sources before the mutants, also with eager load off and with `--only` (1.11.0, [#596](https://github.com/davidteren/mutineer/issues/596)). A class that defines no method still loads after the mutant. The class then keeps the blocks that the macro stored. A survivor that only such a stored block runs is `ran_at_load`. `--daemon` with eager load off loads the class after the mutant and can kill these mutants, and so can a daemon run with `--strategy full_reload` ([#507](https://github.com/davidteren/mutineer/issues/507)). A statement of the macro that no test runs after the load stays `ran_at_load` under `full_reload` ([#669](https://github.com/davidteren/mutineer/issues/669)). `--daemon` with eager load off gives that statement a verdict too. |
| A `ran_at_load` mutant is in a block | Check that a test runs the block and checks its result. Then confirm with one of three runs. `--daemon --strategy full_reload` needs a Rails Minitest run on the daemon, and it still applies when `CI` is set. `--daemon` with eager load off needs the daemon, and `CI` must not be set. `--test-command` is the run for RSpec, `--no-daemon` and a plain `--boot` run, and it is the only run that confirms a survivor. |

Mutineer does not read `CI`. In the Rails test environment, `config.eager_load` follows `CI`, so a run with `CI` set loads the class before the mutant and these mutants are `ran_at_load`. With eager load off, the class loads after the mutant and the same mutants are killed. The exception is an in-process `redefine` run where that class is a source too: it loads the class before the mutants. With `CI` set, a daemon run with `--strategy full_reload` still gives the block mutants a verdict. A statement of the macro that no test runs after the load stays `ran_at_load` there ([#669](https://github.com/davidteren/mutineer/issues/669)): use `--test-command` for it, or a daemon run with eager load off.

Continue from the first report to a CI gate with the
[Rails rollout guide](https://davidteren.github.io/mutineer/rails.html).

### Rails parallel tests, Spring, Bootsnap, and Redis

| Setting | Behaviour |
| --- | --- |
| `PARALLEL_WORKERS=1` | Set for every run. Overrides existing values with a message. Each mutant's Rails tests run in one process. |
| `parallelize(workers:)` | Keep it in `test_helper.rb`. It does not start Rails workers during mutation runs. |
| `parallelize_setup` | Hooks do not run. Rails' database hook shares this list and would select `<base>-<n>` instead of Mutineer's database. |
| `MUTINEER_WORKER` | Set by Mutineer in each process that runs tests: `0` to one less than the number of workers. When the run has worker databases, it is the number in the worker database name. Two runs at the same time use the same numbers. |
| `DISABLE_SPRING=1` | Set for `--test-command`, preventing Spring from starting. |
| Spring with `--daemon` | Does not start because Mutineer loads `config/environment` directly. |
| Wrapper overrides | A wrapper can reset these variables. Its values win. |

Remove wrapper assignments to `PARALLEL_WORKERS`, or use `PARALLEL_WORKERS=${PARALLEL_WORKERS:-4}` to preserve Mutineer's value of 1:

```sh
# in a wrapper script your --test-command runs
export PARALLEL_WORKERS="${PARALLEL_WORKERS:-4}"
```

Parallel workers share every store that is not an Active Record database: Redis, a search server, files.
Mutineer does not check them ([#616](https://github.com/davidteren/mutineer/issues/616)).
Use `MUTINEER_WORKER` to give each worker its own key prefix or folder. Read it when a test runs, for example in a `setup` block:

```ruby
# test/test_helper.rb
class ActiveSupport::TestCase
  setup do
    worker = ENV["MUTINEER_WORKER"]
    MyApp.redis_namespace = "test-#{worker}" if worker # your app's own setting
  end
end
```

- Only Mutineer sets the variable. Under a plain `rails test` it is not set, so keep your `parallelize_setup` number for that case: Mutineer does not run those hooks.
- On the daemon each worker boots its own app, so code that runs at boot sees the number of its worker.
- A `--rails` run that stays in process has one worker, so the value is `0` there.
- An in-process run with `--boot FILE` and no `--rails` can run parallel workers (`--jobs N`). It boots the app once, so code that runs at boot sees `0` in every worker there ([#616](https://github.com/davidteren/mutineer/issues/616)).

Bootsnap checks file paths, sizes, and modification times in whole seconds, without reading matching files.
In-process and `--daemon` runs use a new file per mutant, preventing cache collisions.
`--test-command` rewrites the source. Same-size mutants written within one second can load the previous mutant's cached code.

| Bootsnap setting | Action or effect |
| --- | --- |
| `DISABLE_BOOTSNAP_COMPILE_CACHE=1` | Set by `--test-command`. Recompiles files on every boot, which slows each mutant. |
| `require "bootsnap/setup"` | Uses the variable through Rails' `config/boot.rb`. Requires Bootsnap 1.7.0 or later; upgrade older versions. |
| Direct `Bootsnap.setup` calls | Pass `compile_cache_iseq: ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"].nil?`. Other boots keep the cache. |
| `DISABLE_BOOTSNAP_COMPILE_CACHE=0` | Still disables the cache. Bootsnap checks whether the variable exists. |
| Keep the cache | Run through a wrapper that first runs `unset DISABLE_BOOTSNAP_COMPILE_CACHE`. Boots accelerate, but stale mutant code can load. |
| Stale code | Delete `tmp/cache/bootsnap`, or the directory set by `$BOOTSNAP_CACHE_DIR`, then rerun. |

Call `Bootsnap.setup` directly, disabling the compile cache under `--test-command`:

```ruby
Bootsnap.setup(
  cache_dir: "tmp/cache",
  compile_cache_iseq: ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"].nil?
)
```

| Redis version | Fork behaviour |
| --- | --- |
| `redis-client`, used by `redis` 5 | Reconnects automatically. No Mutineer setup is needed. |
| `redis` 4.x | Raises `Redis::InheritedError`. Open the connection after boot or reconnect in an after-fork hook. |

### Full reload (opt-in)

`--strategy full_reload` reloads the Rails app for each mutant, on a Minitest `--daemon` run. The default stays `reload`.

1. Use it when the run prints the warning that starts with `[mutineer] after a reload,`, when many mutants are `unplaceable` under `--daemon`, or when mutants `error` because a class body ran twice.
2. The command is `mutineer run app/models --rails --daemon --strategy full_reload`. `--no-daemon`, `--test-command` and RSpec exit 2.
3. Each daemon boots with class reloading on and loads every class. On Fizzy that adds about 0.5 seconds to each fork, and each coverage capture reloads once.
4. State set at boot belongs in `config.to_prepare`. A red check stops the run and says: `This run uses --strategy full_reload, so each check reloads the app first. If these tests pass without --strategy full_reload, the app sets state at boot outside config.to_prepare and the reload loses it. Move that setup into config.to_prepare, or run without --strategy full_reload.`
5. A mutant is `no_coverage` on a file that has tests when those tests called a class kept from boot. The run prints one line that counts those tests and sources and says to set the reference in `config.to_prepare`. A class with no name from before the reload is treated the same. A test that runs old code only through a stored block gets no stale-reach line, and its mutants can be `no_coverage`: set that reference in `config.to_prepare`, or run without `--strategy full_reload` to compare. A test that calls a source's method on a module with no name that the reload does not build again (a gem or boot code made it) loses real credit for the whole file, and it does not run for the file's macro mutants, so one can be a false `survived`: run without `--strategy full_reload` to compare. The run does not see old code when boot code gave a class with no name a constant, or when a test calls a method defined on one object kept from boot: a mutant there can be a false `survived` ([#668](https://github.com/davidteren/mutineer/issues/668)).
6. A source the reloading autoloader does not manage, and a method or a class-body macro behind a guard the reload does not run again, are `unplaceable`. A mutant in a constant `||=` inside a stored lambda is an `error` when the constant is already set after the reload ([#655](https://github.com/davidteren/mutineer/issues/655)).
7. Limits: Minitest and the daemon only ([#671](https://github.com/davidteren/mutineer/issues/671)); the app's Ruby must be MRI 3.2 or later; `ran_at_load` is unchanged ([#669](https://github.com/davidteren/mutineer/issues/669)); a second role such as `reading:` keeps the shared database ([#673](https://github.com/davidteren/mutineer/issues/673)); an older Zeitwerk, with no `cpath_expected_at`, reports `error` instead of `unplaceable`.

### Faster, parallel-safe Rails (the `--daemon` backend)

A Minitest `--rails` run uses the daemon by default (2.0): it boots once in a persistent helper, forks per mutant,
and gives each worker its own database, with the `reload` strategy and one worker per CPU.
CI compares each mutant's verdict by id between `--jobs 8` and `--jobs 1` on SQLite, PostgreSQL 16 and MySQL 8.
An in-process run cannot run in parallel: its workers would share a test database and overwrite fixtures.
So `--no-daemon` (or `daemon: false`), RSpec with no written daemon, `--matrix` and `--coverage-from` runs are in-process and serial,
and use `redefine` unless `--strategy` is written. A written `--strategy redefine` also keeps the run in-process
when daemon was not also written. A written `--daemon` or `daemon: true` wins, for Minitest and for RSpec: the run stays
on the daemon, `--strategy redefine` is forced to `reload`, and the requested `jobs` value is preserved
(subject to daemon worker constraints such as one-worker fallback or `--fail-fast`). `--matrix --daemon` exits 2.

When the default daemon cannot set up worker databases, because Mutineer refuses the database on purpose (SQLite in
memory, an adapter it cannot copy, MySQL older than 8.0, a PostgreSQL role without CREATEDB, a lost connection, or a
template database that another session uses), the run prints one warning and keeps the daemon and `reload` with one worker on the test database itself, unrouted:
the one-worker fallback. No other worker of this run shares the database. The fallback worker takes no run lock, as an in-process run does, so run only one Mutineer run at a time on each test database (#641). When the cause is a missing permission,
the warning names the grant that gives each worker its own copy (for PostgreSQL, `ALTER ROLE <role> CREATEDB`).
A written `--daemon` exits 3 for the same failure. A held run lock never falls back (see "Concurrent runs"), and any
other daemon failure exits 3 and names `--no-daemon`. The JSON report says which path ran (`summary.backend` and
`summary.strategy`). Some verdicts differ between `redefine` and `reload`, so a score can change between the two paths
([#284](https://github.com/davidteren/mutineer/issues/284)).

```sh
RAILS_ENV=test bundle exec mutineer run \
  app/models/order.rb --test test/models/order_test.rb \
  --rails --jobs 4
```

| Feature | Behaviour |
| --- | --- |
| Shared boot | Boots once, then forks per mutant. |
| Mutant run | Stops at the first failing test, as the in-process run does. |
| App bundle without `prism` | From Ruby 4.1, an app's bundle has the `prism` gem only when its Gemfile lists it or another gem, such as `mutineer`, depends on it. Without it the daemon still runs (1.13.0, [#777](https://github.com/davidteren/mutineer/issues/777)), but after a source changes it captures every test. To recapture only the affected tests, add `gem "prism"` to the app's Gemfile. The next changed source can still cause one full capture, because the saved map has no record of its shape. |
| Coverage | Runs only covering tests. Uncovered lines receive `no_coverage`, keeping scores comparable with in-process `--rails`. If coverage is unavailable, each mutant runs the full test set and the score is not comparable. |
| Worker databases | Separate databases prevent fixture interference. On a SQLite primary with Rails 7.1 or later, each worker copies every SQLite file database that `shared_databases` does not list, so an app whose test databases are all SQLite files runs in parallel. On Postgres and MySQL, an extra database forces one worker, unless `shared_databases` lists it (Rails 7.1 or later, [More than one database](#more-than-one-database)). A connection that is not in `config/database.yml` also forces one worker; on a SQLite primary, an inline SQLite connection to a file, or a `file:` name for a file, stops the run (a written `--daemon`; the default daemon takes the one-worker fallback) when registered at boot. Initial copies include rows written during boot by initializers or `require:` files. In a worker, the primary's entry in `ActiveRecord::Base.configurations` names the worker database, so a `connects_to` that names the primary stays on the worker database. When the primary has no declared Rails `HashConfig`, or the declared one has other settings than the connection (such as a `schema_search_path`), the worker connects from a copy of the connection's settings, and a later `connects_to` moves it back to the base database ([#695](https://github.com/davidteren/mutineer/issues/695)). When more than one worker runs, Mutineer prints one warning for this case and keeps the worker count. If the app calls `connects_to`, pass `--jobs 1`. A reading role on a replica config is not routed on SQLite with Rails 7.0 ([#694](https://github.com/davidteren/mutineer/issues/694)) or on PostgreSQL and MySQL ([#628](https://github.com/davidteren/mutineer/issues/628)). |
| Workers without their own database | With `--boot` and no `--rails` in an app that has ActiveRecord, or with `--rails` in an app with no ActiveRecord, Mutineer gives the workers no database of their own. The default daemon of a `--rails` run then runs one worker and says so ([#640](https://github.com/davidteren/mutineer/issues/640)). It also runs one worker when Mutineer refuses to set up the worker databases. A written `--daemon` keeps its worker count in an app with no ActiveRecord, and so does `--boot` without `--rails` in an app that has it; when more than one worker runs, Mutineer prints a warning. If the tests write to a shared database or store, pass `--jobs 1` (or `--rails` for a Rails app): a verdict can be wrong otherwise. A `--boot` run in an app with no ActiveRecord at boot prints no warning, also when only the test helper loads ActiveRecord ([#702](https://github.com/davidteren/mutineer/issues/702)). A `--boot` run whose first daemon fails to boot keeps its worker count and prints no warning ([#696](https://github.com/davidteren/mutineer/issues/696)). |
| Load paths | Does not pass `RUBYOPT` or `RUBYLIB` to the app, so a `-I` path set there is missing. Set `load_path:` or `-I DIR` instead; see [Extra load paths](#extra-load-paths). When you set `RUBYLIB`, or a `RUBYOPT` with `-I`, a mutant that errors on a missing file says so in the JSON report's `no_verdict[].details`. The coverage build and the clean check add the same note to their message when they fail that way. So does the first `coverage skipped for <file>` warning for a test file that could not load a file ([#537](https://github.com/davidteren/mutineer/issues/537)). `--verbose` adds the full message and the first backtrace frame. |
| Backend choice | Requires `--rails` or `--boot`. Cannot combine with `--test-command`. |

For SQLite, Mutineer compares the copied database with the app's Ruby schema.
It loads an existing schema file if the version or `schema_sha1` differs, or the stored checksum is missing.
This includes empty databases, outdated databases, and databases created with plain `load "db/schema.rb"`.
Loading the schema removes copied rows from tables it defines.

| SQLite schema selection | Result |
| --- | --- |
| `SCHEMA` is set | Uses that file. |
| Otherwise, `schema_dump:` is set in `config/database.yml` | Uses that setting. |
| Neither is set | Uses `db/schema.rb`. |
| Missing file or `structure.sql` | Leaves the copy unchanged. |
| `schema_dump: false` | Leaves the copy unchanged unless `SCHEMA` is set. |

`--daemon` supports **SQLite files**, **PostgreSQL**, and **MySQL 8**, with Minitest and RSpec.

| Database | Worker provisioning and cleanup |
| --- | --- |
| SQLite | Copies each worker file on first use. For `storage/test.sqlite3`, worker files are `storage/test-<N>.sqlite3` and the run lock is `storage/test.sqlite3-mutineer.lock`. On Rails 7.1 or later, each other SQLite file database gets the same: `<name>-<N>.sqlite3` copies and a `<file>-mutineer.lock` beside it. |
| SQLite lock file | The lock file never goes stale. Do not delete it while a run is active. Wait for the other run to finish, or stop it. Add `*-mutineer.lock` and the worker copies of each SQLite file to `.gitignore` unless your rules already cover them (for example `storage/*`). On a SQLite primary, `--rails --daemon` does not support a `file:` name for a file: the run stops before it takes any lock, so use a plain file path (#626). A memory URI (`file::memory:` or `mode=memory`) and an empty `file:` name take no lock. Other known gaps are tracked in #416. |
| PostgreSQL | Copies the test database before workers start. Names use `<base>-mutineer-<N>`, shortened to fit 63 bytes. Databases remain after the run. |
| PostgreSQL cleanup | Run `DROP DATABASE "myapp_test-mutineer-0";`, using your test database name and worker slot. |
| MySQL 8 | Creates `<base>-mutineer-<N>`, shortened to fit 64 bytes. Loads `schema.rb` or `structure.sql`, then copies rows before workers start. |
| MySQL recovery | Does not recopy after an error or timeout. The exception is a run whose first daemon did not boot: when its one worker daemon respawns, it copies again. Databases remain after the run; the next run drops and rebuilds them. |
| MySQL cleanup | Run ``DROP DATABASE `myapp_test-mutineer-0`;``. MySQL requires backticks around the name. |
| `:memory:` | Not supported by the daemon. A SQLite primary in memory, blank, or a memory URI is refused before coverage: the default daemon takes the one-worker fallback, and a written `--daemon` exits 3. |
| Concurrent runs | A second daemon run (`--rails` with Minitest, or `--rails --daemon`) on the same test database stops with `another Mutineer run is using <base>`. This covers PostgreSQL, MySQL, and file-backed SQLite databases, including a `file:` URI that names a disk file (a `--rails --daemon` run on a `file:` primary stops before the lock, #626). A memory URI takes no lock. On a SQLite primary with Rails 7.1 or later, the lock also covers every other SQLite file database of the test environment, also one in `shared_databases` (#626): each file gets a `<file>-mutineer.lock` beside it, and a run that uses one of them stops with `another Mutineer run is using <file>`. A one-worker run keeps its first daemon, and that daemon's lock, until the run ends, unless that daemon dies (see "First daemon dies mid-run" below). When the first daemon fails to boot with an error, the run's one worker daemon takes the lock itself, and the run copies its worker database as a normal run does. Such a run prints `daemon coverage map unavailable` first. When another run holds the lock, it stops with `mutineer: daemon failed to boot under the app bundle: Mutineer::RailsWorkerDb::RunLocked: another Mutineer run is using <base>` and exit 3. A boot timeout of the first daemon stops the run instead, with no fallback. A `--boot` run without `--rails` routes no database and takes no lock. |

The run lock does not cover every case. Each limit below is tracked in #416.
In each case, run one Mutineer run per test database at a time.
When a run stops with `another Mutineer run is using <base>`, wait for the other run to finish, or stop it.

| Run lock limit | Detail |
| --- | --- |
| In-process runs | An in-process `--rails` run (`--no-daemon`, RSpec without a written `--daemon`, `--matrix`, `--coverage-from`), the one worker of the one-worker fallback (a daemon `reload` run), and a `--test-command` run, take no database lock. Beside a `--daemon` run, such a run can change the test database while a worker copies from it. A SQLite worker can copy it more than once during a run. |
| Boot file and `--require` files | A run takes its lock after its boot file and its `--require` files have loaded. A second run can write the test database in those files before it stops. |
| First daemon dies mid-run | If the first daemon of a one-worker run dies after it has booted, the run does not replace it. The worker daemon still holds its shared lock, but while that worker respawns no process holds the lock. |
| Parallel worker respawn | A parallel run holds no lock while all of its worker daemons are down at the same moment, until one of them has booted again. |
| Fallback run respawn | A run whose first daemon did not boot holds no lock while its one worker daemon respawns. The new daemon asks for the lock again and copies the worker database again. So the run stops with the lock message when another run took the lock in that window. On PostgreSQL and MySQL it also stops when that copy fails, for example while another session uses the PostgreSQL test database. |

| MySQL requirement or limit | Detail |
| --- | --- |
| Adapters | Supports `mysql2` and `trilogy`. |
| Triggers | Drops worker triggers before copying rows, then recreates them. Triggers do not fire during copying. |
| Worker permissions | Needs CREATE, DROP, TRIGGER, and schema-load and row-copy privileges, such as ALTER, INDEX, REFERENCES, and INSERT. |
| Test database permissions | Needs SELECT. |
| Another account's trigger DEFINER | Also needs SET_USER_ID. |
| `structure.sql` | Requires the `mysql` client on `PATH`. |
| Worker limit | At most 256 workers. |
| MySQL older than 8.0, including 5.7 | Unsupported. Stops before copying with `could not provision <base>: MySQL <version> is not supported`. |
| Older MySQL fallback | The default daemon takes the one-worker fallback by itself, with one warning. With a written `--daemon`, use `--no-daemon` or `daemon: false`. The run is serial. |
| MariaDB or MySQL 9 or later | Untested. Prints a warning and runs, also on the default daemon. |
| Unreadable server version | Prints a warning and runs. |

#### Extra load paths

Mutineer 1.10.0 and later put the directories you name on `$LOAD_PATH` before the boot file, the sources and the tests.
This works in-process and under `--daemon`. In Mutineer 1.11.0 and later, `--test-command` gets the directories in `RUBYLIB` ([#535](https://github.com/davidteren/mutineer/issues/535)). It skips an entry that is not a directory, or that has the path separator in its path, with a warning; 2.0 exits 2 there ([#581](https://github.com/davidteren/mutineer/issues/581)).
Use it for a test helper outside the test folder, such as `test/support`:

```yaml
# .mutineer.yml
load_path: [test/support]
```

Or on the command line: `mutineer run ... --rails --daemon -I test/support`.
A `RUBYOPT=-Itest/support` you used before becomes `load_path: test/support`.
The [`load_path` row in the CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md#configuration) gives the search order and the error rules.
The note on a missing file can still appear after you set `load_path`, when a different file is missing.

Mutineer 1.9 and earlier have no such setting.
There, set `boot:` to a file at the project root that adds the path and then boots the app: `$LOAD_PATH.unshift(File.expand_path("test/support", __dir__))`, then `require_relative "config/environment"`.

### More than one database

On a SQLite primary with Rails 7.1 or later, each worker copies every SQLite file database in `config/database.yml`, except one that `shared_databases` lists.
`storage/cable.sqlite3` becomes `storage/cable-0.sqlite3` for worker 0, and so on.
Each copy starts from the base file. When a secondary copy's schema is out of date, Mutineer loads its configured schema dump (`db/cable_schema.rb`, for example).
The primary copy loads its schema as "SQLite schema selection" above says.
A replica on the same file uses the same copy.
Aliases of a secondary file must use matching schema dumps. Conflicting dumps produce an error before any secondary schema loads.
So an app whose test databases are all SQLite files runs in parallel with no extra config.

On a SQLite primary, a pool opened with an inline hash (`establish_connection(adapter: "sqlite3", database: ...)`) is separate from the named configs in `config/database.yml`, even when it uses the same file.
Mutineer cannot copy it. If the pool is registered at boot, the run stops with the routing error before any mutant runs.
If it opens later, the mutant scores `error`, even with one worker.
Declare the plain file path in `config/database.yml`, then replace the inline hash with its name, for example `establish_connection(:archive)` for a config named `archive`.
Adding the YAML entry alone does not change the inline pool.
A SQLite pool given as a `file:` URI is refused in the same way. Declare a plain file path and connect by its name with `establish_connection(:archive)`.
These two rules are stricter than one worker needs (#626).
On Rails 7.0, an extra database outside `shared_databases` means one worker, and only the primary database is copied (#626).

On Postgres and MySQL, each worker copies only the primary database, the one `ActiveRecord::Base` uses.
An app with an extra test database outside `shared_databases` runs one worker on those adapters. The same limit applies when a SQLite app has a database that is not a SQLite file.
A copy of a second PostgreSQL or MySQL database for each worker is tracked in #618.
A database with `database_tasks: false` counts too. A replica does not.

| Your test setup | What Mutineer does |
| --- | --- |
| One database | Each worker gets its own copy. |
| A second SQLite file database in `config/database.yml`, on a SQLite primary with Rails 7.1 or later | Each worker gets its own copy of it too. |
| Any other second database in `config/database.yml` | One worker, unless `shared_databases` lists it. |
| On a SQLite primary: a SQLite connection to a file that is not a plain file in `config/database.yml` (an inline hash on a file, or a `file:` name for a file) | Registered at boot: the run stops before any mutant (a written `--daemon`; the default daemon takes the one-worker fallback). Opened in a test and still registered when its tests end: the mutant scores `error`, also with one worker. |
| On a SQLite primary: a SQLite file config whose class has no `_database=` (a custom config class, not Rails' hash or URL config) | The run stops before any mutant and names the config (a written `--daemon`; the default daemon takes the one-worker fallback) (#626). |
| Any other connection that is not from `config/database.yml`, registered when the app has booted (an inline `establish_connection` hash or URL) | One worker. The warning names the class and the database. |
| A second class connected to the primary database | One worker. The warning names the class. On a SQLite primary with Rails 7.1 or later, it follows the worker copy instead. On PostgreSQL and MySQL a class that uses the primary's config with `connects_to` and is loaded at boot still gives one worker (#629). |
| Such a connection, or a replica of the primary, first used in a test of a parallel run | The mutant scores `error`. Run with `--jobs 1`. A class that uses the primary's own config entry with `connects_to` reads the worker copy instead. On a SQLite primary with Rails 7.1 or later, a replica or a class on a SQLite file entry that `shared_databases` does not list also uses a worker copy. |
| `connects_to` in `ApplicationRecord` (the primary class) that names the config entry `ActiveRecord::Base` already uses (by default the first one under `test:` in `config/database.yml`) | Each worker keeps its own copy, also when a test loads the class first, and for a mutant of that file. |
| On PostgreSQL and MySQL: `connects_to` in `ApplicationRecord` that names another config entry than that one (also another entry on the same database), first loaded in a test of a parallel run. On a SQLite primary with Rails 7.1 or later, a SQLite file entry that `shared_databases` does not list has its own worker copy, so it gets a verdict | The mutant scores `error`, and the cause says that `ActiveRecord::Base` left its worker database. Turn on eager load (#627). |
| An inline SQLite connection in memory (`database: ":memory:"`) | Private to each process. Not counted. On Rails 7.0 with a SQLite primary, a memory URI (`file::memory:`) is refused like any `file:` name. A `:memory:` config in `config/database.yml` counts as a second database that no worker copies, so the run uses one worker. |
| A database reached without Active Record | Not seen (#616). Use `MUTINEER_WORKER` to separate the workers ([see above](#rails-parallel-tests-spring-bootsnap-and-redis)). |

In a worker, the entry of the primary database in `ActiveRecord::Base.configurations` names the worker's copy, as it does under Rails' own parallel tests.
A second class that uses the same config with `connects_to` reads the copy too.
If your code needs the name of the base database, read it from where `config/database.yml` reads it (an environment variable or the literal name), not from `configurations`.
On PostgreSQL and MySQL, an app that registers its own database config class (not a hash or URL config) gets `error` for a `connects_to` in `ApplicationRecord` that runs in a parallel worker (#627).

A named config in `config/database.yml` does not give a parallel run by itself, unless it is a SQLite file on a SQLite primary with Rails 7.1 or later, which each worker copies.
Any other one counts as a second database, so the run uses one worker, unless `shared_databases` lists it.
If your tests never use the other databases, list them in `.mutineer.yml`:

```yaml
shared_databases: [cable, queue]
```

The workers then share those databases, and `--jobs N` runs in parallel.
On SQLite, a database you list there and all other names for the same file share its base file, unless it is the primary file.
Every name for the primary file uses the worker copy, even if an alias is listed in `shared_databases`.
This needs Rails 7.1 or later. On Rails 7.0, every mutant of a parallel run that shares extra databases scores `error`.

After each mutant, a parallel worker checks the shared databases.
The mutant scores `error` when a pool for a shared database is still connected after the tests, or ran SQL during them.
A connected pool counts even when a test did not open it, for example a pool connected at boot or in `setup`.
A replica of a shared database counts as that database.
An `error` is never a false kill or survive, and it leaves the score.
The check does not see a database reached without Active Record, such as a raw driver connection (#616).
Use `MUTINEER_WORKER` to separate the workers ([see above](#rails-parallel-tests-spring-bootsnap-and-redis)).
One worker shares nothing, so it skips the check.

A parallel worker also checks, after each mutant, every connection pool its tests used.
The mutant scores `error` when a used pool is on any database other than the worker's own copy.
A pool counts as used when it ran SQL during the tests, or is still connected after them, even when no test opened it.
A SQLite file that the worker copies is the worker's own.
That covers an inline `establish_connection` hash or URL, a second class connected to the primary through another config entry, and a replica of the primary read outside a transaction (#628).
The cause reads `a test used a database that parallel workers share: <class> (<database>)`, and it names `--jobs 1` as the way out.
When the class is `ActiveRecord::Base`, the cause also says that it left its worker database, and it names eager load.
It shows in the JSON report under `no_verdict` and on stderr.

One app can meet either rule. It depends on when the class with that connection is loaded.
A class other than `ApplicationRecord` loaded when the app boots gives one worker and one warning.
The same class, first loaded by a test, gives `error` for each parallel mutant, unless it uses the primary's own config entry.
Rails 7.1 and later generate `config.eager_load = ENV["CI"].present?` for the test environment, so the outcome can differ between CI and your machine.

PostgreSQL with MySQL in one app is not tested in CI (#619).
These checks need `--rails`. A `--daemon --boot` run without `--rails` routes no database and runs no check (#625).
With one worker, Mutineer runs neither of these two checks. On a SQLite primary, the check for a SQLite connection it cannot copy still runs.
`ActiveRecord::Base` then uses the worker copy, but such a connection still reads the base test database (#617).
A class that uses the primary's config with `connects_to` reads the worker copy.

| Case | Result |
| --- | --- |
| `shared_databases` lists the primary database | The run stops with exit 2. |
| A name matches no test database | A warning. The name lifts nothing. |
| Mutineer cannot list the app's databases | One worker. |
| The first daemon fails to boot with an error, with `--rails` | One worker. For its database lock, see "Concurrent runs" above. With `--boot` alone, the run keeps its worker count. A boot timeout stops the run instead. |

Transactional tests connect every database that has a connection pool in the test environment.
So if the test environment registers a pool for a shared database, every mutant scores `error`.
A `connects_to` for solid_cable or solid_queue in the test environment does this.
To fix it, register no pool for that database in test.
For Action Cable, use `adapter: test` in `config/cable.yml`.
For the queue database, do not call `connects_to` for it in the test environment.
On Rails 8.1 or later, `skip_transactional_tests_for_database :cable` in `ActiveSupport::TestCase` also works.
Otherwise leave that database out of `shared_databases`.
On a SQLite primary with Rails 7.1 or later, each worker copies the file and the run stays parallel.
On Postgres or MySQL, an extra database keeps the run on one worker.

### Class-body macros

The operators `macro_removal` and `macro_option_removal` change a class-body macro, such as a `has_many`, a `validates`, a `scope` or a callback ([#397](https://github.com/davidteren/mutineer/issues/397)).
They are off by default. In 2.0 they run with `--test-command`, and with `--daemon --strategy full_reload` on Minitest. Each mutant needs a class body that Ruby runs from the start.
On any other backend Mutineer exits 2 and names both commands.

On a Rails app, use the daemon. `strategy` has no key in `.mutineer.yml`, so the command needs `--strategy full_reload`. A run from the file below without that flag exits 2.

```sh
SEED=1 mutineer run app/models --test test/models \
  --rails --daemon --strategy full_reload \
  --operators arithmetic,comparison,boolean_connector,boolean_literal,statement_removal,macro_removal,macro_option_removal
```

```yaml
# .mutineer.yml
rails: true
operators:
  - arithmetic
  - comparison
  - boolean_connector
  - boolean_literal
  - statement_removal
  - macro_removal
  - macro_option_removal
```

Pass a wide `--test` that includes every test directory and root-level test file the app uses, such as `--test test/models --test test/controllers`. Only the test files of the run judge a macro mutant, so a test in another file that checks the macro cannot kill it.
A macro mutant runs those files except a failed capture and a test that reached the source through a class from before the reload, because no line coverage can choose tests for a class body. A survivor takes about as long as the whole test set. On one Rails app, a survivor with 108 test files took 55 s.
A test that holds the class from before the reload, and that calls no method the source defines, is not in that dropped set and can miss the mutant ([#683](https://github.com/davidteren/mutineer/issues/683), the macro form of [#668](https://github.com/davidteren/mutineer/issues/668)). A cheaper selection that still matches a fresh process is [#684](https://github.com/davidteren/mutineer/issues/684).

`--test-command` is the other way. It exits 2 when `.mutineer.yml` sets `rails: true` or `boot:`, and no flag turns `rails` off for one run ([#660](https://github.com/davidteren/mutineer/issues/660)).
Mutineer reads one `.mutineer.yml`, so take those lines out of it for this run, for example on a branch or with a copy you restore after. The sample file has no `daemon:` key. `--test-command` and `daemon: true` cannot be combined, and the daemon command passes `--daemon` itself.

```sh
SEED=1 mutineer run app/models --test test/models \
  --test-command "bin/rails test %{files}" \
  --operators arithmetic,comparison,boolean_connector,boolean_literal,statement_removal,macro_removal,macro_option_removal
```

If the clean run fails with `Gem::LoadError` for `uri`, your Mutineer has issue [#611](https://github.com/davidteren/mutineer/issues/611): no setting of Mutineer avoids it, so update to a release with its fix.
The README part [Class-body macros](https://github.com/davidteren/mutineer#class-body-macros) gives the list of macros, the cost and what is not mutated.

### Apps on Ruby < 3.4

Mutineer needs Ruby ≥ 3.4.
`--rails` boots your app inside Mutineer's process.
An older Ruby pin, such as `ruby "3.1.6"` in the Gemfile, makes Bundler reject Ruby 3.4.

Use `--test-command` to run tests in the app's runtime while Mutineer runs on Ruby 3.4+.
That split does not apply to `--strategy full_reload`. The daemon reloads the app in the app's Ruby, which must be MRI 3.2 or later.

```sh
RAILS_ENV=test mutineer run app/models/order.rb \
  --test test/models/order_test.rb \
  --test-command "bundle exec rails test %{files}"
```

| Setting | Behaviour |
| --- | --- |
| `%{files}` | Required, as a word of its own: `--files=%{files}` exits 2. Expands `--test` paths into separate arguments. Paths containing spaces remain single arguments. No shell runs. |
| Environment | Inherits variables such as `RAILS_ENV` and `DATABASE_URL`. |
| Removed variables | Unsets `BUNDLE_*`, `GEM_*`, `RUBY*`, `RBENV_VERSION`, `ASDF_RUBY_VERSION`, and `RBENV_DIR` so Mutineer's Ruby cannot pin the suite. Then sets `RUBYLIB` to the `load_path` directories, when there are any. |
| `PATH` | Removes version-manager version bins, such as `~/.rbenv/versions/3.4.x/bin`. Prepends rbenv/asdf shims when a pin was removed. |
| App Ruby selection | Use `.ruby-version` or a wrapper. Do not rely on `RBENV_VERSION=…` on the Mutineer command. |
| `KEY=val` inside `--test-command` | Unsupported. Without a shell, it becomes the program name. |
| Forced child settings | Replaces existing values with `PARALLEL_WORKERS=1`, `DISABLE_SPRING=1`, `DISABLE_BOOTSNAP_COMPILE_CACHE=1`, and `MUTINEER_WORKER=0`. |
| Test order | Only for `--test-command`. Other runs share one seed; see the [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md#test-order). This command must use a fixed order. Mutineer sets no seed, so each run picks its own order. An order-dependent suite can then fail a mutant run for a reason the mutant did not cause, a false kill. For Minitest, put `SEED=1` before the `mutineer` command (`SEED=1 mutineer run ...`), not inside `--test-command`. For RSpec, add `--order defined` to the command, and keep `--order rand` out of `SPEC_OPTS`, which RSpec reads after the command. When the clean run prints a random seed and Mutineer finds no fixed one, it prints one warning. Mutineer only warns: it cannot know the seed flag of an arbitrary command, so it never sets a seed. It reads the seed line of Minitest, minitest-reporters and RSpec, and a seed in `.rspec` or `.rspec-local` in the working directory. It cannot see a seed set in a wrapper script, in `~/.rspec`, with `config.seed = N` in a spec helper or `--require` file, inside an inactive ERB branch of `.rspec` (RSpec renders the file as ERB, Mutineer scans its text), in the file that `--options FILE` names, or a Minitest `test_order` such as `:alpha` (Minitest still prints a seed line then). In those cases the warning can print when the order is already fixed. A seed-like argument meant for a wrapper (`bin/run --seed 7 %{files}`, where the wrapper does not pass it on) hides the warning while the tests still shuffle. For RSpec, Mutineer reads the order options in RSpec's order: `.rspec`, `.rspec-local`, the command, then `SPEC_OPTS`. The last `--seed` or `--order` option decides, so a later `--order rand` gets the warning although `.rspec` has a seed. With `--options FILE` or `-O FILE` in the command, RSpec skips both files, and so does Mutineer. RSpec ignores `--options` in `SPEC_OPTS` ([#522](https://github.com/davidteren/mutineer/issues/522)). Mutineer reads `.rspec` in its own working directory, so a `cd` inside a wrapper can make RSpec read another file than Mutineer does. Mutineer reads shell tokens and skips the text of an RSpec example filter (`-e`, `--example`, `-E`, `--example-matches`, `-t`, `--tag`), so `--example 'handles --order rand'` and `--example='...'` are not read as options. The attached short form `-e'...'` is read as text, so its value can give a false warning or hide one. It reads tokens, not programs, so some commands, such as `docker run -e SPEC_OPTS=...`, can give a false warning or hide a real one. [#549](https://github.com/davidteren/mutineer/issues/549) lists these blind spots. |

See [Rails parallel tests, Spring, Bootsnap, and Redis](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#rails-parallel-tests-spring-bootsnap-and-redis) for wrapper behaviour.

#### Under a version manager (rbenv / asdf / chruby)

Mutineer automatically handles **rbenv** and **asdf** shims and version bins.
For **chruby**, it removes `…/rubies/…/bin`, but needs a wrapper to source chruby and select the app's Ruby.

If the smoke check still reports a **Ruby version mismatch**, wrap the suite.
Example rbenv wrapper, saved as `bin/mutineer-test`:

```sh
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset GEM_HOME GEM_PATH RUBYOPT BUNDLE_GEMFILE BUNDLE_BIN_PATH BUNDLER_VERSION
export RBENV_VERSION="$(cat .ruby-version 2>/dev/null || true)"
export RAILS_ENV="${RAILS_ENV:-test}"
export PATH="${HOME}/.rbenv/shims:${PATH}"
exec bundle exec rails test "$@"
```

Mutineer clears the tool's `RUBYLIB` itself. A wrapper that unsets `RUBYLIB` also drops the `load_path` directories.

Make it executable:

```sh
chmod +x bin/mutineer-test
```

```sh
# Mutineer on 3.4+; suite on the app's Ruby via the wrapper
mutineer run app/models/order.rb \
  --test test/models/order_test.rb \
  --test-command "bin/mutineer-test %{files}"
```

When Bundler prints `RubyVersionMismatch`, Mutineer reports that cause instead of only suggesting database or migration problems.

| `--test-command` trade-off | Behaviour |
| --- | --- |
| Speed | Reboots the app for every mutant. No shared boot. |
| Test selection | Runs the full `--test` set for every mutant, without coverage narrowing. |
| Parallelism | Runs serially by default and forces `--jobs` to 1; a wrapper can reset `PARALLEL_WORKERS` to re-enable Rails test workers. |
| Strategy | Supports only `reload`. Rejects `--strategy redefine` and `--strategy full_reload`. |
| Time limit | Three times the clean run, at least 30 and at most 300 seconds for each mutant. Ignores `--timeout`. In a container, see [In a Docker container](#in-a-docker-container). |
| Smoke check | Aborts before mutation if the unmutated suite fails. |
| Load paths | Gets the `load_path` directories in `RUBYLIB`, and not your own `RUBYOPT` or `RUBYLIB`. When the clean run cannot load a file, the smoke check names the file. With a `load_path`, or a load variable of yours, it also names the likely cause: a wrapper that unsets `RUBYLIB`, a Ruby that the command starts in a container, or a load variable that Mutineer did not pass. |
| Score comparison | Uncovered mutants count as survivors. Do not compare with in-process scores. Mutineer prints this warning every run. |

| Subprocess result | Verdict |
| --- | --- |
| Exit code other than 1, or a signal | `error`, except for the SimpleCov case below. |
| RSpec `--failure-exit-code` other than 1 | Test failures become `error`. |
| Clean run prints a recognised summary | Exit 1 requires a reported test failure or a Minitest run stopped during a test. Otherwise, `error`. |
| Recognised summaries | Examples: `3 runs, 3 assertions, 0 failures, 0 errors` and `3 examples, 0 failures`. When a summary of the clean run starts a line, a mutant run's summary and its `# Running:` line count only at the start of a line ([#515](https://github.com/davidteren/mutineer/issues/515)). When no summary of the clean run starts a line (a wrapper that prefixes each line), they count at any position. |
| Exit 1, or a SimpleCov gate exit, with a failing summary that does not start a line, when the clean run's summary did. After a SimpleCov gate, also a passing summary when no summary starts a line. | `error`, with a reason that contains "summary is in its output, but not at the start of a line" and says whether the summary was failing or passing. A wrapper prefix or a parallel runner moved the summary, or a test printed failing summary-like text (in its name or its output) and no real failing summary starts a line. `--verbose` shows which. For a moved summary, remove that prefix or the parallel runner from `--test-command`. For a test's text, rename the test or stop printing that text. An exit 1 still scores `killed` when Minitest printed `# Running:` at a line start and no summary starts a line after it, as for a run that stopped during a test. The exception: when only passing summary text away from a line start follows it, the run scores `error` with the same reason, because a moved real summary and a test name look the same. |
| Crash during loading | `error` when summary validation applies. |
| SimpleCov `minimum_coverage` failure with its gate message and a recognised summary | Summary decides: a failing test is a kill. All tests passing means `survived` when the run printed at least as many summary lines as the clean run. When the clean run's summary started a line, only summaries at the start of a line count. |
| SimpleCov gate message, all tests passing, and fewer summary lines than the clean run (at the start of a line, when the clean run's summary started one) | `error`, with the reason "printed 1 summary line where the clean run printed 2" ([#516](https://github.com/davidteren/mutineer/issues/516)). The gate stopped a chain of suites, and a suite that did not run could kill the mutant. Turn the coverage gate off for mutation runs. |
| SimpleCov without a recognised summary, or with `print_error_status = false` | The coverage gate's exit scores `error`. |
| Clean run prints no summary | Warns once, then counts every exit 1 as a kill. |

#### In a Docker container

Mutineer can run on the host while the tests run in a container that mounts the project folder.
Example wrapper for a running Compose service named `app`, whose working directory is the project folder.
Save it as `bin/mutineer-docker-test`:

```sh
#!/usr/bin/env bash
set -euo pipefail
root="$(pwd -P)"
exec docker compose exec -T \
  -e RAILS_ENV=test -e PARALLEL_WORKERS=1 -e DISABLE_SPRING=1 -e DISABLE_BOOTSNAP_COMPILE_CACHE=1 \
  app timeout -s KILL 25 bundle exec rspec --order defined "${@#"$root"/}"
```

Make it executable, then run Mutineer on the host, from the project folder:

```sh
chmod +x bin/mutineer-docker-test
mutineer run app/models/order.rb \
  --test spec/models/order_spec.rb \
  --test-command "bin/mutineer-docker-test %{files}"
```

| Part of the wrapper | Reason |
| --- | --- |
| `"${@#"$root"/}"` | `%{files}` expands to absolute host paths. This removes the project folder from each one, so the container finds the file. |
| `-e NAME=value` | `docker compose exec` does not pass the host's environment, so the variables that Mutineer sets for the command do not reach the container. `RUBYLIB` with the `load_path` directories does not reach it either: pass `-I` inside the wrapper ([#580](https://github.com/davidteren/mutineer/issues/580)). |
| `timeout -s KILL 25` | At its time limit, Mutineer kills the `docker` client on the host. The tests in the container keep running, next to those of the next mutant. |

Mutineer's time limit for a mutant is three times the clean run, but at least 30 and at most 300 seconds.
The `25` in the wrapper is an example: set it above the time of the clean run and below that limit.
When the clean run takes 300 seconds or more, no value fits, so give `--test` fewer files.
A mutant that `timeout` stops scores `error`, not `timeout`. Both stay out of the score.

For Minitest, replace `bundle exec rspec --order defined` with `bundle exec rails test`, and add `-e SEED` to the wrapper.
Then put `SEED=1` before the `mutineer` command. `-e SEED` passes that value to the container.

#### Known limits of reading test output ([#549](https://github.com/davidteren/mutineer/issues/549))

Mutineer reads the output of `--test-command` to tell a crash from a kill. [#342](https://github.com/davidteren/mutineer/issues/342) listed these 12 limits. [#515](https://github.com/davidteren/mutineer/issues/515) closed most of limit 4, [#516](https://github.com/davidteren/mutineer/issues/516) closed most of limit 9, and the other limits stay. [#549](https://github.com/davidteren/mutineer/issues/549) tracks each open limit, with the reason it is accepted. The `--daemon` path is separate ([#296](https://github.com/davidteren/mutineer/issues/296)).

A verdict that can be wrong is marked.

| # | Limit | Result |
| --- | --- | --- |
| 1 | Code under test calls `exit 1` or `abort` during a test. | `killed` under the default Minitest reporter, as in process. Under RSpec or minitest-reporters it is `error`, because only the default reporter prints `# Running:`. |
| 2 | `SimpleCov.print_error_status = false`. | The gate prints no message, so its exit scores `error`. |
| 3 | An exception escapes `Minitest.run` (a reporter plugin bug). | **False `killed`**, where in process it is `error`. Accepted: the output and exit status are the same as code under test that runs `warn e.full_message; exit 1` in a test, a real kill. |
| 4 | A test prints summary-like text that starts a line, even with no newline, such as the first output after `# Running:` or at the start of RSpec output. Or an RSpec top-level group name holds summary-like text in documentation format. Summary-like text in a Minitest `-v` test name, after a progress dot, or in an indented RSpec example name no longer counts, because the clean run's summary starts a line. | **False `killed`** for a crash. When a wrapper prefixes each line, a summary counts at any position, so the whole limit stays. |
| 5 | A custom failure exit code, such as RSpec `--failure-exit-code 3`. | Every kill scores `error`. This matches the in-process rule: only exit 1 kills. |
| 6 | Code under test calls `exit!(1)`. | The output flush is skipped and `# Running:` can be lost, so it scores `error`, where in process it is `killed`. |
| 7 | A reporter with no Minitest or RSpec summary line (JUnit-only, Cucumber). | The crash check is off, with one warning. **Every exit 1 counts as a kill**. Accepted: the output has no sign that a test ran. |
| 8 | Code under test calls `exit` with any status during a Minitest test. | Minitest's `autorun` ends the process with 1, and the output has no summary. Under the default reporter it scores **`killed`** (under minitest-reporters, `error`), where in process `exit 0` is `survived` and `exit 2` is `error`. Accepted: the output is the same for each status. |
| 9 | A wrapper chains two suites (`sh -c 'bin/rails test "$@" && bundle exec rspec' sh %{files}`) and the SimpleCov gate stops the first. | The run printed fewer summary lines than the clean run, so it scores `error`, not `survived`. Mutineer does not run the skipped suite. When the clean run printed no summary line, or when a plain first suite is followed by a prefixed second suite, a passing first summary still scores **`survived`**, although the skipped suite might kill. |
| 10 | SimpleCov older than 0.19 prints a different gate message. | The gate exit scores `error`, not `survived`. |
| 11 | RSpec exits 1 in the middle of an example. | The `error` reason text can name the wrong cause. The verdict is right. |
| 12 | test-unit. | Its summary line matches `MINITEST_SUMMARY`, so the summary check is on, not the exit-code fallback. Scoring is right. |

Each `error` verdict leaves the score's denominator, so the score stays honest, but real kills can drop out of it.

For Ruby ≥ 3.4 with Minitest or RSpec and a [supported database](https://github.com/davidteren/mutineer#is-it-production-ready), use [the daemon backend](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#faster-parallel-safe-rails-the---daemon-backend) for safe parallelism. RSpec needs a written `--daemon` there. Other setups stay in-process under `--rails`, and serial.
