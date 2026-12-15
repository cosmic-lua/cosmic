--- The test harness's epoch, which every sandboxed verdict key holds
--- ([`internal.build.declared_key`]'s `epoch` part) beside a digest of the
--- harness's own code: what every worker loads ([`internal.build.test_worker`]'s
--- `loads`), the sandbox's maker ([`internal.build.test_key`]'s `harness_own`), and
--- the code that makes a key and looks a verdict up under one
--- ([`internal.build.test_key`] and its `key_code`). That digest ([`internal.build.test_key`]'s
--- `harness`, over each module's bytecode stripped of debug information)
--- moves every key by itself when an edit changes what the harness does, and
--- not for a comment, a blank line or a moved line, so a change to a harness
--- module needs nothing recorded here. `epoch` moves every key by hand, and
--- is bumped for what no module's code says: a change to the host or the
--- toolchain the harness stands on that can alter a pass or a fail, or a
--- verdict cached wrongly under the keys as they were. The runner around
--- the harness, [`internal.build.test`], is no module of it: it schedules the workers
--- and keeps the history, the coverage and the summary, makes no key, and an
--- edit to it moves no digest.
---
--- `epoch` is a count and a token of 8 random hex digits,
--- "N-xxxxxxxx": the token makes each bump its own value. Were it a
--- count alone, two branches that each bumped 7 to 8 would make the one
--- edit, which git merges cleanly, and the merged tree, holding both
--- changes, would stand on the verdicts either branch earned under 8
--- alone (the shared verdict cache is keyed without the tree's
--- location). Two tokens conflict on the line instead. `retired` holds
--- every token `epoch` held before, in the order they were retired
--- (the counts 1 to 7 for the epochs that had none), and the count is
--- one more than how many it holds: a bump appends the old token there
--- and draws a new one, so a bump of the count alone fails, and two
--- branches that bump from one value append the same line, which
--- merges, while their `epoch` lines conflict. On a conflict, keep
--- neither side: set `epoch` to the bare count and run
--- internal/build/harness_epoch_test.tl, which fails and prints a fresh value.
--- That test holds `epoch` and `retired` to all this, and prints both
--- edits of a bump where they are not as the file keeps them.
---
--- The rule the harness keeps, which `library` and its test hold it to.
--- Its modules are:
---
--- * what every worker loads ([`worker.loads`], which [`worker.judge`] holds
---   each worker to);
--- * the sandbox's maker (`harness_own`);
--- * internal.build.test_key itself, cosmic.child, which applies a worker's
---   sandbox, and cosmic.sandbox and cosmic.sandbox.policy, which decide a
---   policy worker's grants (`harness_alone`), each held alone;
--- * the closure of the key's roots (`key_roots`) over the requires each
---   makes by value, as its bytecode names them ([`test_key.value_imports`]).
---   A `local type` require is not followed, since Teal erases it and
---   what the imported type does at run time is compiled into the
---   importer's bytecode, which the digests hold.
---
--- A module of the harness reaches the host through the core's raw
--- bindings, which the runtime's identity keys, and through the
--- standard-library modules `library` names, each with its reason, and no
--- other `cosmic.*` module. What else of the tree the runner calls is its
--- plumbing -- the probe of whether to sandbox
--- ([`internal.build.test_sandbox_probe`]), and what cosmic.child requires to start
--- a worker -- which must fail loudly, as a failure or a refusal, never
--- as a pass. What a module of the harness calls through a library table
--- a test can replace, it takes as a local when it loads.
local record harness_epoch
  mut epoch: string
  --- Every token `epoch` held before its current one, oldest first.
  mut retired: {string}
  --- The standard-library modules the harness's modules may reach, each
  --- by why it must. An edit to one moves every key, so a module whose use
  --- is a line or two is written out where the harness uses it instead.
  mut library: {string:string}
end

harness_epoch.epoch = "71-0a40aed9" -- on a conflict keep neither side: set it to the bare count and run internal/build/harness_epoch_test.tl, which prints a fresh value
harness_epoch.library = {
  ["cosmic.child"] = "its `start` turns a worker's plan into the unveils, binds and " ..
    "offline spawn holds it to; held alone, what it requires is not walked",
  ["cosmic.child.hold"] = "the half of cosmic.child's `start` that makes a worker's hold of its policy: " ..
    "the unveils, the user it runs as and the cores it shares; held alone, as cosmic.child is",
  ["cosmic.codec"] = "cosmic.hash's hex encoding of the digest `internal.build.paths` names a " ..
    "project's build directory by",
  ["cosmic.coverage"] = "the worker starts and stops the coverage a test's lines are " ..
    "counted by, whose session a test that imports it shares",
  ["cosmic.env"] = "the worker's environment, which its key holds, is read and built " ..
    "through it",
  ["cosmic.failure"] = "cosmic.fs answers its failures as one (`Fs.read` and the rest), " ..
    "which the harness reads where a read or a write of the worker fails",
  ["cosmic.fs"] = "places each read, bind and unveil (`within`, `relative`), writes " ..
    "the worker's report, and probes the paths a module requires of the host " ..
    "(`internal.build.host_requires`: `exists`, `is_dir`, `absolute`)",
  ["cosmic.hash"] = "`internal.build.paths` names a project's build directory by the SHA-256 of " ..
    "its root (`hex_sha256`), where the worker finds its tree's and builds its own",
  ["internal.cosmic.artifact_layout"] = "internal.build.artifact lays out a program by its fixed terms, which " ..
    "cosmic.store's `host_program` shares; it holds constants and pure layout code, and requires nothing",
  ["internal.cosmic.interpreter"] = "internal.build.confine names the `#!` or ELF interpreter a start " ..
    "in a sandboxed worker found missing; it reads the file with raw bindings and requires nothing else",
  ["internal.cosmic.source_run"] = "cosmic.proc requires it for the file a source run runs, which " ..
    "`relaunch` names; cosmic.web.assets for the module it is (`main`), and cosmic.doc for that and the " ..
    "build it attaches (`projection`); a worker is no source run and sets only `test`, the module it loads, which " ..
    "cosmic.web.assets reads so that a test is no built program",
  ["internal.cosmic.waits"] = "cosmic.sqlite asks it whether a call that meets a lock can park its " ..
    "task of Poll.run; it holds two fields cosmic.poll sets and no code",
  ["internal.cosmic.test_policy"] = "cosmic.test translates a policy into its `needs` through it",
  ["cosmic.proc"] = "names this program (`executable`), which a worker whose test does " ..
    "not declare `tool` is held from running; and finds a program a module requires " ..
    "of the host (`find`) and whether a portable artifact can start again " ..
    "(`relaunch`) for `internal.build.host_requires`",
  ["cosmic.project"] = "`internal.build.paths` asks its `directory` where a project's build " ..
    "directory is, where the worker finds its tree's and builds its own",
  ["cosmic.sandbox"] = "`merge` resolves a policy's profiles into the grants a worker " ..
    "is held to (`internal.build.test_key`'s `police`); held alone, what it requires is not walked",
  ["cosmic.sandbox.policy"] = "the policy layer cosmic.sandbox answers under its own " ..
    "name: its `merge` and the profiles it joins decide the grants a worker is held to " ..
    "(`internal.build.test_key`'s `police`); held alone, what it requires is not walked",
  -- Kept, though an edit to it moves every key: the harness reads rows
  -- through its typed row accessors (`text`, `blob`) and binds through
  -- its checked values, in some 90 places across internal.build.test_key,
  -- internal.build.shared_verdicts, internal.build.shared_sqlite, internal.build.declared_key and
  -- internal.build.bind, and a copy of those over the raw binding
  -- (internal.cosmic.sqlite) would be a second SQLite layer inside the
  -- key's code to keep in step with this one.
  ["cosmic.sqlite"] = "the key's code digests the rows it reads of the store, and " ..
    "shared verdicts are stored and looked up under exact keys through it",
  ["cosmic.test"] = "a test's declaration (`Test.policy`), which the worker judges, and " ..
    "the runner's hook into it",
}

harness_epoch.retired = {
  "1",
  "2",
  "3",
  "4",
  "5",
  "6",
  "7",
  "072f7458",
  "757b1277",
  "06977640",
  "e0bd3a21",
  "3b24cc73",
  "8cd21a8a",
  "09244ac2",
  "e83f51b3",
  "a2b093aa",
  "3c746d0f",
  "97867c56",
  "31549737",
  "c81fe20a",
  "b6ac3eca",
  "3da8eb88",
  "d2c79229",
  "312f48e5",
  "74e91a61",
  "5f20bcaf",
  "8a7a1acd",
  "6d092906",
  "edbfc9d7",
  "72d5649f",
  "3074f3dd",
  "385455a5",
  "a2e20ebb",
  "8d6d32ab",
  "3ef16d5d",
  "f1098f05",
  "65e16d68",
  "3ce9b8e0",
  "c7eacb64",
  "aabf64e1",
  "9ee7da50",
  "2ae6c1bc",
  "70386030",
  "f3062d3a",
  "0b25a594",
  "c2cc59fa",
  "01fb9c1b",
  "7517cd3f",
  "e102e8aa",
  "a6665ec1",
  "fddb0e02",
  "f29a420b",
  "1c38ce00",
  "dbae9496",
  "4523ed60",
  "70cb7bca",
  "69753f80",
  "692cdf96",
  "c5141a87",
  "4a96df9f",
  "b5aed75f",
  "46f7c58b",
  "2eb7fbc7",
  "0d97379f",
  "2e847ae8",
  "3cf04e65",
  "130cdab9",
  "e680128b",
  "8d5544ad",
  "c7ed4540",
}

return harness_epoch
