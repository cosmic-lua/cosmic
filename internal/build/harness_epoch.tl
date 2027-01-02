--- The test harness epoch, stored in every sandboxed verdict key ([`internal.build.declared_key`]'s `epoch` part)
--- alongside a digest of the harness code. That digest covers what every worker loads
--- ([`internal.build.test_worker`]'s `loads`), the sandbox builder ([`internal.build.test_key`]'s `harness_own`), and
--- the code that builds keys and looks up verdicts ([`internal.build.test_key`] and its `key_code`).
---
--- That digest ([`internal.build.test_key`]'s `harness`) is computed over each module's bytecode stripped of debug
--- information. It changes every key automatically when an edit changes harness behavior, and ignores comments, blank
--- lines, and moved lines. Because of that, editing a harness module requires no change here.
---
--- Bump `epoch` by hand only for changes that module code does not capture: a host or toolchain change that can alter
--- test results, or a verdict cached wrongly under existing keys. The test runner ([`internal.build.test`]) is not
--- part of the harness. It schedules workers and records history, coverage, and summaries without building keys, so
--- editing it changes no digest.
---
--- `epoch` is a single token: a date followed by 8 random hex digits. The random digits give each bump a unique
--- value, so two branches that both bump it conflict on that line. On a conflict, keep neither side, because each
--- side's value already holds verdicts earned without the other's change (the shared verdict cache is keyed without
--- the tree's location). Instead, set `epoch` to "" and run internal/build/harness_epoch_test.tl, which fails and
--- prints a fresh value. A train defers a change that kept an existing value (internal/ci/train.tl's `epoch_kept`).
---
--- The harness modules, enforced by `library` and its test, are:
---
--- * what every worker loads ([`worker.loads`], enforced on each worker by [`worker.judge`]);
--- * the sandbox builder (`harness_own`);
--- * internal.build.test_key itself, cosmic.child (which applies a worker's sandbox), and cosmic.sandbox,
---   cosmic.sandbox.policy and the modules of its caps check (which decide a policy worker's grants), listed in `harness_alone` and each held alone;
--- * the transitive closure of the key roots (`key_roots`) over value `require` calls recorded in bytecode (all
---   except [`test_key.type_only_imports`]). A `local type` require is not followed, because Teal erases it and any
---   runtime behavior of the imported type is compiled into the importer's bytecode, which the digests already cover.
---
--- A harness module reaches the host only through the core's raw bindings (keyed by the runtime's identity) and the
--- standard-library modules listed in `library` (each with its reason), and no other `cosmic.*` module. Other tree
--- code that the runner calls is plumbing, such as the sandbox probe ([`internal.build.test_sandbox_probe`]) and what
--- cosmic.child requires to start a worker. That plumbing must fail loudly as a failure or refusal, never as a pass.
--- Any library-table function that a test can replace must be captured in a local when the harness module loads.
local record harness_epoch
  mut epoch: string
  --- The standard-library modules that harness modules may use, mapped to the reason each is needed. Editing one of
  --- these modules changes every key, so if the harness needs only a line or two from a module, write it inline
  --- instead.
  mut library: {string:string}
end

harness_epoch.epoch = "2026-12-23-33545359" -- to bump it, or on a conflict: set it to "" and run internal/build/harness_epoch_test.tl, which prints a fresh value

--- The reason of each module of the caps check.
local CAPS <const> = "a part of cosmic.sandbox's check that the kernel can hold a policy's caps, which decides " ..
  "whether a worker may start under it; held alone, what it requires is not walked"

harness_epoch.library = {
  ["cosmic.child"] = "its `start` turns a worker's plan into the unveils, binds and " ..
    "offline spawn holds it to; held alone, what it requires is not walked",
  ["cosmic.child.handle"] = "a worker's handle: its streams, its wait and its end, which its verdict is read from; " ..
    "held alone, as cosmic.child is",
  ["cosmic.child.hold"] = "the half of cosmic.child's `start` that makes a worker's hold of its policy: " ..
    "the unveils, the user it runs as and the cores it shares; held alone, as cosmic.child is",
  ["cosmic.child.options"] = "the check of a worker's start options; held alone, as cosmic.child is",
  ["cosmic.child.plan"] = "the part of cosmic.child's `start` that turns a worker's policy into the sandbox spawn applies: " ..
    "the binds, the grants and the environment; held alone, as cosmic.child is",
  ["cosmic.child.wiring"] = "the descriptors a worker starts with; held alone, as cosmic.child is",
  ["cosmic.codec"] = "cosmic.hash requires it to spell a file's digest (`hex_file`), which no " ..
    "module of the harness asks for",
  ["cosmic.coverage"] = "the worker starts and stops the coverage a test's lines are " ..
    "counted by, whose session a test that imports it shares",
  ["cosmic.env"] = "the worker's environment, which its key holds, is read and built " ..
    "through it",
  ["cosmic.failure"] = "cosmic.fs returns its failures as one (`Fs.read` and the rest), " ..
    "which the harness reads where a read or a write of the worker fails",
  ["cosmic.fs"] = "places each read, bind and unveil (`within`, `relative`), writes " ..
    "the worker's report, and probes the paths a module requires of the host " ..
    "(`internal.build.host_requires`: `exists`, `is_dir`, `absolute`)",
  ["cosmic.hash"] = "`internal.build.paths` names a project's build directory by the SHA-256 of " ..
    "its root (`hex_sha256`), where the worker finds its tree's and builds its own",
  ["internal.cosmic.artifact_layout"] = "internal.build.artifact lays out a program by its fixed terms, which " ..
    "cosmic.store's `host_program` shares; it holds constants and pure layout code, and requires nothing",
  ["internal.cosmic.digests"] = "cosmic.hash's `hex_sha256`, which `internal.build.paths` names a project's build " ..
    "directory by; it requires raw bindings alone",
  ["internal.cosmic.interpreter"] = "internal.build.confine names the `#!` or ELF interpreter a start " ..
    "in a sandboxed worker found missing; it reads the file with raw bindings and requires nothing else",
  ["internal.cosmic.mounts"] = "cosmic.hash asks it whether a file it digests is on a mounted cosmic.volume, " ..
    "and cosmic.proc what a program that takes this one's place is told of those; no worker mounts one for the harness",
  ["internal.cosmic.packed"] = "internal.cosmic.reach unpacks by it the address of a mounted server; it requires nothing",
  ["internal.cosmic.page_policy"] = "cosmic.proc writes by it what a program that takes this one's place under a new root may reach, in a " ..
    "page or an app; no worker is in one",
  ["internal.cosmic.reach"] = "cosmic.proc writes by it what a program that takes this one's place under a new root may reach, in a " ..
    "page or an app; no worker is in one",
  ["internal.cosmic.source_run"] = "cosmic.proc requires it for the file a source run runs, which " ..
    "`relaunch` names; cosmic.web.assets for the module it is (`main`), and cosmic.doc for that and the " ..
    "build it attaches (`projection`); a worker is no source run and sets only `test`, the module it loads, which " ..
    "cosmic.web.assets reads so that a test is no built program",
  ["internal.cosmic.measured"] = "cosmic.sqlite and cosmic.proc check whether the program measures itself; it holds two fields " ..
    "cosmic.measure sets, the databases cosmic.volume keeps out of the measures, and no code",
  ["internal.cosmic.waits"] = "cosmic.sqlite asks it whether a call that meets a lock can park its " ..
    "task of Poll.run, and cosmic.fs whether a read that has nothing yet can; it holds two fields cosmic.poll sets and no code",
  ["internal.cosmic.wasm"] = "internal.build.confine and library modules ask it whether this program runs in WebAssembly; it " ..
    "holds one field, read from uname",
  ["internal.cosmic.test_policy"] = "cosmic.test translates a policy into its `needs` through it",
  ["cosmic.proc"] = "names this program (`executable`), which a worker whose test does " ..
    "not declare `tool` is held from running; and finds a program a module requires " ..
    "of the host (`find`) and whether a portable artifact can start again " ..
    "(`relaunch`) for `internal.build.host_requires`",
  ["cosmic.project"] = "`internal.build.paths` asks its `directory` where a project's build " ..
    "directory is, where the worker finds its tree's and builds its own",
  ["cosmic.sandbox"] = "`merge` resolves a policy's profiles into the grants a worker " ..
    "is held to (`internal.build.test_key`'s `police`); held alone, what it requires is not walked",
  ["cosmic.sandbox.policy"] = "the policy layer cosmic.sandbox exposes under its own " ..
    "name: its `merge` and the profiles it joins decide the grants a worker is held to " ..
    "(`internal.build.test_key`'s `police`); held alone, what it requires is not walked",
  ["cosmic.sandbox.caps"] = CAPS,
  ["cosmic.sandbox.cap_aliases"] = CAPS,
  ["cosmic.sandbox.cap_links"] = CAPS,
  ["cosmic.sandbox.mount_table"] = CAPS,
  -- Kept even though editing it changes every key. The harness uses its typed row accessors (`text`, `blob`) and
  -- checked value bindings in about 90 places across internal.build.test_key, internal.build.shared_verdicts,
  -- internal.build.shared_sqlite, internal.build.declared_key, and internal.build.bind. Reimplementing those over the
  -- raw binding (internal.cosmic.sqlite) would create a second SQLite layer inside the key code to keep in sync with
  -- this one.
  ["cosmic.sqlite"] = "the key's code digests the rows it reads of the store, and " ..
    "shared verdicts are stored and looked up under exact keys through it",
  ["cosmic.test"] = "a test's declaration (`Test.policy`), which the worker judges, and " ..
    "the runner's hook into it",
}

return harness_epoch
