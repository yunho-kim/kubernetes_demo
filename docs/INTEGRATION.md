# Integrating fault-localization and program-repair tools with cvebench

This document is the contract between **cvebench** (the Defects4J-style CVE
benchmark in this repository) and any external **fault localization (FL)** or
**automated program repair (APR)** tool. It is written for researchers and
developers who want to evaluate their tool on the benchmark without changing
the harness.

There are two ways to integrate, and you can mix them:

| style | what you write | when to use |
| --- | --- | --- |
| **Adapter** (recommended) | `framework/tools/<tool>/{tool.json, prepare.sh, run}` | your tool can be driven from a script; the harness runs it for every bug and scores it |
| **Driver** | nothing in this repo — you call the `cvebench` verbs as an API | your tool has its own orchestration; cvebench provides checkouts, tests, coverage and scoring |

Both rest on the same file-based data contract (section 3), so a tool
integrated one way can always be scored like a tool integrated the other way.

---

## 1. Vocabulary (Defects4J terms)

| term | meaning in cvebench |
| --- | --- |
| project `pid` | the software under test: `haproxy` (C) and `kubernetes` (Go), under `framework/projects/<pid>/`; `project.sh` there says how it is fetched, built and tested (section 7) |
| bug `bid` | one CVE; `haproxy-1..3`, `kubernetes-1..3`. Metadata: `framework/projects/<pid>/commit-db` |
| fixed version | the upstream release that contains the fix |
| buggy version | the fixed release with `patches/<bid>.fix.patch` **reverse-applied** — buggy and fixed differ by exactly the fix (a *minimal pair*) |
| trigger tests | tests that **fail on buggy and pass on fixed** (= the CVE reproduction). `trigger_tests/<bid>` |
| relevant tests | tests that execute at least one modified file. `relevant_tests/<bid>` |
| modified classes | files touched by the fix. `modified_classes/<bid>` |
| ground truth | the executable lines the fix touched, line-level (`results/<pid>-<bid>/ground_truth.json`) |
| test (haproxy) | one HAProxy `reg-tests/**/*.vtc` run under `vtest`; ids are the path with `reg-tests/` stripped and `/`,`.` → `_` (e.g. `http-rules_normalize_uri_vtc`). The crafted trigger is `_sbfl_trigger_vtc` |
| test (kubernetes) | one leaf Go test (a test function, or its innermost `t.Run` subtest) run alone; ids are `<package dir>::<Test>[/<subtest>...]` (Defects4J's `class::method`, e.g. `plugin/pkg/admission/noderestriction::Test_nodePlugin_Admit/forbid_update_of_my_node:_add_owner_reference`). The suite is the packages in `tests/<bid>/packages.txt`; declared triggers are listed in `tests/<bid>/trigger.txt` |

HAProxy tests are **behavioural network tests** (HTTP request/response
expectations): plan for a few seconds per test and minutes per suite.
Kubernetes tests are Go unit tests: milliseconds each, a suite in well under a
minute once the image's build cache is warm.

---

## 2. The harness API: `cvebench` verbs

`framework/bin/cvebench` is the only entry point. Every verb is idempotent and
scriptable; paths are absolute or relative to the current directory.
Non-zero exit = failure (message on stderr).

### Discovery
| verb | output |
| --- | --- |
| `cvebench pids` | project ids, one per line |
| `cvebench bids -p <pid>` | bug ids, one per line |
| `cvebench info -p <pid> -b <bid>` | human-readable bug card incl. FL results so far |
| `cvebench export -p <pid> -b <bid> -q <field>` | one metadata field: `cve`, `fixed_version`, `fix_commit`, `cwe`, `cvss`, `summary`, `modified_classes` |
| `cvebench tools` | integrated tools: name, kind (`fl`/`apr`), prepared or not |

### Building blocks
| verb | effect |
| --- | --- |
| `cvebench checkout -p <pid> -b <bid> -v buggy\|fixed -w <workdir>` | source tree at `<workdir>/<pid>-<ver>/` (`haproxy-2.8.2/`, `kubernetes-1.33.4/`), plus `<workdir>/cvebench.bug` (`<pid> <bid> <variant>`) and `<workdir>/cvebench-tests/` (a copy of `projects/<pid>/tests/<bid>/`: trigger, suite definition). Downloads are cached in `results/.cache/` |
| `cvebench compile -p <pid> -b <bid>` | builds the coverage-instrumented `buggy` and `fixed` images (`cvebench:<pid>-<bid>-{buggy,fixed}`) |
| `cvebench test -p <pid> -b <bid> [-v buggy\|fixed]` | runs the trigger test; on buggy it must fail (CVE reproduced), on fixed pass |
| `cvebench coverage -p <pid> -b <bid>` | runs the bug's suite on both variants, collects per-test line coverage, classifies tests, writes the GZoltar spectrum, ground truth and the Defects4J metadata files, and runs the built-in SBFL |

### Fault localization
| verb | effect |
| --- | --- |
| `cvebench fl -p <pid> -b <bid> [-t <tool>] [-f <formula>] [-- <tool args>]` | runs an FL tool (default `sbfl`) over `results/<pid>-<bid>/`, writes `fl/<tool>/ranking.json`, prints ranks + EXAM |
| `cvebench sbfl -p <pid> -b <bid>` | alias for `fl -t sbfl` |
| `cvebench prepare -t <tool>` | runs the tool's `prepare.sh` (one-off per machine) |

### Program repair
| verb | effect |
| --- | --- |
| `cvebench diff -w <workdir>` | unified diff (`patch -p1` format) of your edits in a checkout vs. the pristine variant, on stdout. Build artifacts are excluded |
| `cvebench validate -p <pid> -b <bid> (--patch <diff> \| -w <workdir>) [-t <tool>] [--id <name>] [--full]` | builds **buggy + candidate**, runs trigger + relevant tests (`--full`: the bug's whole suite), writes `apr/<tool>/<id>/validation.json`. Verdict `plausible` = compiles ∧ all trigger tests pass ∧ no relevant test fails |
| `cvebench apr -p <pid> -b <bid> -t <tool> [-w <workdir>] [-- <tool args>]` | adapter driver: checkout → `tools/<tool>/run` emits candidates → `validate` each |

### Reporting
| verb | effect |
| --- | --- |
| `cvebench summary [-t <tool>] [-f <formula>]` | table of every FL ranking (bug × tool × formula: fault rank, EXAM) and every APR validation (bug × tool × candidate: compiles, trigger pass, relevant fail, verdict) |
| `cvebench clean` | deletes the kind cluster used for coverage collection |

Environment knobs: `CVEBENCH_KEEP_IMAGES=1` keeps candidate images after
validation; `KIND_CLUSTER` names the kind cluster (default `cvebench`).

---

## 3. Data contract: `results/<pid>-<bid>/`

Everything a tool consumes or produces is a plain file under
`results/<pid>-<bid>/`. Paths inside files are **source-relative**
(`src/h1.c`, `pkg/kubelet/server/server.go`). HAProxy instruments `src/` and
`include/`; Kubernetes instruments the import paths in `tests/<bid>/coverpkg.txt`
(`go test -coverpkg`), whose coverage blocks are mapped to the lines they span.

```
results/<pid>-<bid>/
├── tests.json                # classified suite (see below)
├── classification.json       # {"triggers":[id], "passing":[id], "relevant":[id], "loaded":[file], "excluded":[...]}
├── ground_truth.json         # {"files":[...], "lines":[{"file","line"}], "fault_of_omission":bool, "resolution":{...}}
├── ground_truth_raw.json     # the same before snapping to executable lines
├── buggy/outcomes.txt        # "<id> <pass|fail|skip> <where>" per test on buggy (<where>: .vtc path / package dir)
├── buggy/coverage/*.json     # one per test: {"test": id, "covered": {"src/h1.c": [577, 578, ...], ...}}
│                             #   (haproxy names the file <id>.json; find a test's file by its "test" field)
├── fixed/outcomes.txt        # outcomes on fixed
├── gzoltar/                  # spectrum in GZoltar format
│   ├── spectra               #   one component per line:  "<file>#<line>"
│   ├── matrix                #   one row per test: "0 1 1 ... +|-"  (+ = pass, - = fail), columns = spectra order
│   └── tests                 #   "name,outcome,runtime,stacktrace" header, then "<id>,PASS|FAIL,0,"
├── fl/<tool>/ranking.json    # FL output (section 4.4)
└── apr/<tool>/               # APR output (section 5.4)
    ├── workdir/              #   buggy checkout used by `cvebench apr`
    ├── candidates/<name>.patch
    └── <name>/{candidate.patch, build.log, test.log, outcomes.txt, validation.json}
```

`tests.json` — the suite after Defects4J classification (trigger = fail on
buggy ∧ pass on fixed; passing = pass on both; everything else excluded):

```json
[
  {"name": "_sbfl_trigger_vtc",        "outcome": "fail", "coverage": "buggy/coverage/_sbfl_trigger_vtc.json"},
  {"name": "http-rules_normalize_uri_vtc", "outcome": "fail", "coverage": "buggy/coverage/http-rules_normalize_uri_vtc.json"},
  {"name": "connection_dispatch_vtc",  "outcome": "pass", "coverage": "buggy/coverage/connection_dispatch_vtc.json"}
]
```

`ground_truth.json` — the fix's lines, **snapped to the nearest executable
(covered) line within 8 lines** so that a line-level ranking can hit them;
`fault_of_omission` is true when the fix only *adds* code. For inserted code
the candidates are the buggy lines on either side of the insertion point
(`"side": "before"|"after"` in `ground_truth_raw.json`), snapped backward /
forward to the executable statement on that side. The raw diff lines are in
`ground_truth_raw.json`. Tools that rank functions or files should map
their output to lines (section 4.5).

Per-bug Defects4J metadata also lives under the project, independent of any
run: `framework/projects/<pid>/{trigger_tests,relevant_tests,modified_classes,loaded_classes}/<bid>`
and `patches/<bid>.fix.patch`.

---

## 4. FL tool interface

### 4.1 Layout

```
framework/tools/<tool>/
├── tool.json          # {"name","kind":"fl","description","reference","url","granularity":"line|function|file"}
├── prepare.sh         # optional; one-off setup on a fresh machine
├── versions.env       # pins: upstream commits/versions; PYTHON_VERSION=X.Y.Z for a Python tool
├── requirements.in    # Python tool: direct dependencies (human-maintained, pinned ==)
├── requirements.lock  # Python tool: the full tree with hashes (framework/lib/pyenv.sh lock), committed
├── run                # required; executable
└── .venv/             # created by prepare.sh, git-ignored (.venv/.cvebench-stamp: what it was built from)
```

### 4.2 `prepare.sh`

Installs everything the tool needs **into the tool directory** (a venv, a
downloaded model, a compiled binary). It must not assume anything about the
host beyond the README's host requirements (`bash`, `curl`, `git`, `docker`,
network access) and must be safe to run twice. Nothing is installed
system-wide. If your tool has no dependencies, omit the file (the harness
reports it as `ready`).

A Python tool builds its venv with the shared helper — never with the host's
`python3`/`pip` (rule in 6):

```bash
source "$HERE/../../lib/pyenv.sh"
pyenv_ensure "$HERE"     # $HERE/.venv = CPython $PYTHON_VERSION + exactly requirements.lock
```

`pyenv_ensure` finds or downloads uv, installs the CPython pinned in
`versions.env` into `framework/.python/`, (re)creates `.venv` when it is missing
or on another interpreter, runs `uv pip sync requirements.lock` (adds what is
missing, removes what is not locked) and writes `.venv/.cvebench-stamp`. After
editing `requirements.in` (or `PYTHON_VERSION`), re-resolve and commit the lock:
`framework/lib/pyenv.sh lock framework/tools/<tool>` (existing pins are kept
unless you pass `--upgrade` / `--upgrade-package <name>`). Keep the tool's own
post-install checks (imports, a `--selftest`) after `pyenv_ensure`.

### 4.3 `run`

```
run <results-dir> [-o <out-dir>] [--metric <name>]... [tool-specific args]
```

* `<results-dir>` — `results/<pid>-<bid>/` as left by `cvebench coverage`.
  Read whatever you need: `tests.json` + `buggy/coverage/*.json` (per-test
  line coverage), `gzoltar/` (matrix form), `classification.json`,
  `ground_truth.json` (**for scoring only — never as input to the technique**).
  If the tool needs source code, run `cvebench checkout -v buggy -w <dir>`
  yourself (or read `results/<pid>-<bid>/apr/*/workdir` if present).
* `-o <out-dir>` — where to write; defaults to `<results-dir>/fl/<tool>/`.
  `cvebench fl` always passes it.
* `--metric` — `cvebench fl -f X` is forwarded as `--metric X`; ignore it if
  meaningless for your tool. Anything after `--` on the `cvebench fl` command
  line is appended verbatim.
* Must be runnable from any current directory and must not depend on
  host-installed third-party packages: call your venv explicitly
  (`$HERE/.venv/bin/python`, `$HERE/.venv/bin/<tool>`), keep the `run`
  script itself standard-library Python or bash.
* Before touching the venv, check it with `framework/lib/venvcheck.py`
  (stdlib): `venvcheck.require(HERE)` exits with "venv stale/broken — run
  cvebench prepare -t <tool>" instead of a `ModuleNotFoundError` deep inside the
  tool, and sets `PYTHONNOUSERSITE=1` for everything started from `run`;
  `venvcheck.reexec(HERE, __file__)` does the same and re-runs the script inside
  the venv (miniswe, openhands, looprepair).
* Exit non-zero on failure, with a message on stderr.

### 4.4 Output: `ranking.json`

```json
{
  "tool": "flitsr",
  "failing": ["_sbfl_trigger_vtc", "http-rules_normalize_uri_vtc"],
  "passing": ["connection_dispatch_vtc", "..."],
  "n_lines": 27104,
  "formulas": {
    "flitsr_ochiai": {
      "fault_rank": [556, 602, 27104],
      "exam": 0.0205,
      "top": [{"file": "include/haproxy/bug.h", "line": 258, "susp": 0.7071}, "..."]
    }
  }
}
```

* `formulas` holds one entry per ranking variant the tool produced (a formula,
  a configuration, a model). Keys are free-form `[a-z0-9_]+`; a key containing
  `ochiai` is used as the headline in `cvebench info`.
* `fault_rank` = `[best, worst, total]`: rank of the first ground-truth line,
  with ties counted optimistically (`best`) and pessimistically (`worst`);
  `null` if no ground-truth line appears in the ranking.
  `exam` = `(best − 1) / total`.
* `top` is informational (the first N entries); the harness scores from the
  full ranking at run time, not from `top`.
* Each `cvebench fl` run **replaces** `fl/<tool>/ranking.json`; a run
  restricted with `-f` therefore yields a file with only that formula. Use a
  different `-o` (via `-- -o <dir>` for adapters that accept it) to keep
  several configurations side by side.

The easiest way to produce this is the helper module
`framework/lib/flcommon.py` (standard library only):

```python
import sys, os; sys.path.insert(0, os.path.join(HERE, "..", "..", "lib"))
import flcommon as fl

spectrum, failing, passing = fl.build_spectrum(results_dir)   # {(file,line): (ef,ep,nf,np)}
elements = fl.load_gzoltar_elements(results_dir)              # [(file,line)] in gzoltar column order
gt       = fl.load_ground_truth(results_dir)
scored   = [((file, line), susp), ...]      # YOUR ranking, most suspicious first; equal susp = tie
entry    = fl.report("mytool_default", scored, gt, top=15)    # prints, returns the formulas entry
fl.write_ranking(out_dir, "mytool", failing, passing, len(scored), {"mytool_default": entry})
```

`score_against_gt(scored, gt)` is the exact function the built-in SBFL uses,
so reported ranks are comparable across tools.

### 4.5 Granularity

Ground truth is line-level. If your tool ranks **functions** or **files**,
expand each ranked unit to its executable lines (all lines of that unit that
appear in `gzoltar/spectra`), giving them the unit's score; ties within a unit
are then reported as a `best–worst` range, which is the standard
optimistic/pessimistic treatment. Say so in `tool.json` (`"granularity"`).
A function holds tens to hundreds of executable lines, so such ranges are wide
(AutoFL: 1–302 on haproxy-3). Report a line-level refinement as an extra
formula next to the tool's own, e.g. `autofl_op2tb` (lines ordered by Op2
within each function) or `autofl_line` (the model is asked for lines after its
function answer).

### 4.6 Checklist

1. `cvebench prepare -t <tool>` succeeds on a clean machine.
2. `cvebench fl -p haproxy -b 3 -t <tool>` writes `results/haproxy-3/fl/<tool>/ranking.json`.
3. `cvebench summary -t <tool>` shows a row per formula.
4. The technique never reads `ground_truth*.json`, `fixed/`, `patches/`, or `trigger_tests/` (label leakage). LLM-based tools should additionally state how they control for the CVE being in training data.

Reference implementations:

* `framework/tools/flitsr/` — a **spectrum consumer**: converts `gzoltar/` to
  the GZoltar-CLI layout, runs FLITSR/FLITSR* per metric, maps results back.
* `framework/tools/mbfl/` — a **dynamic technique that re-executes tests**:
  selects candidate lines from the spectrum, builds the buggy program with
  clang + Mull so every mutant is in one binary (switched on by an environment
  variable), runs each mutant against the tests that cover its line in
  throw-away containers, and scores lines with Metallaxis / MUSE. It shows how
  to reuse the bug's test list (`buggy/outcomes.txt` maps test ids to `.vtc`
  paths) and how to keep a tool's toolchain out of the host (`prepare.sh`
  builds a base image; `versions.env` pins LLVM/Mull).
* `framework/tools/llmao/` — a **model-based, test-free technique**: `run`
  (stdlib) picks the files to score from the spectrum and checks out the buggy
  source, then delegates to `llmao_infer.py` inside the tool's venv (torch,
  transformers pinned in `requirements.in` / `requirements.lock`; upstream LLMAO
  cloned at a pinned commit by `prepare.sh`, Hugging Face cache kept under
  `.venv/`, carried over when `pyenv.sh` rebuilds the venv). It shows how to wrap
  a GPU/ML tool without touching the host Python: the venv runs the CPython
  pinned in `versions.env` (3.12.12: the tokenizers release transformers 4.46
  needs has no 3.14 wheels), and `run` never imports third-party packages itself.
* `framework/tools/autofl/` — an **LLM agent that needs an API**: the upstream
  Java protocol (four code-navigation functions, R repetitions, vote scoring)
  is ported to C and Go with tree-sitter function indexes. The endpoint is configured
  only through `OPENAI_BASE_URL` / `OPENAI_API_KEY` / `AUTOFL_MODEL`, so the
  same adapter runs against OpenAI, a local llama.cpp/vLLM server, or any
  compatible gateway; `--protocol text` covers servers without tool calling.
  It also shows the **leakage controls** an LLM tool should apply: CVE
  identifiers in the test shown to the model are redacted by default, and the
  full conversation of every run is saved (`runs/rep<k>.json`) for audit.
  Function-level answers are expanded to line ranks as described in 4.5.
* `framework/tools/cosmosfl/` — a **tool built on another adapter**: COSMosFL
  runs the `autofl` adapter once per member model (with its small-model
  protocol, `--protocol cosmos`) into `fl/cosmosfl/models/<model>/`, then
  combines the members' votes. Its `prepare.sh` reuses the autofl venv instead
  of installing a copy, and each member's own AutoFL ranking stays available
  next to the ensemble's.

---

## 5. APR tool interface

### 5.1 Layout

Same as FL, with `"kind": "apr"` in `tool.json`.

### 5.2 `run`

```
run <results-dir> <workdir> -o <out-dir> [tool-specific args]
```

* `<workdir>` — a **buggy** checkout (`cvebench checkout -v buggy`):
  `<workdir>/<pid>-<ver>/` is the tree to repair, `<workdir>/cvebench.bug`
  identifies the bug, `<workdir>/cvebench-tests/` holds the failing test
  (haproxy: `trigger.vtc`; kubernetes: `trigger.txt` names upstream tests that
  are already in the tree, crafted ones are under `overlay/`). Its expectations
  describe the intended behaviour. The tool may edit the tree in place.
* `<results-dir>` — may contain FL results (`fl/<tool>/ranking.json`) and the
  test classification for your tool to consume; it may be absent or partial,
  so do not require it.
* `-o <out-dir>` — write candidate patches to `<out-dir>/candidates/<name>.patch`.
  Anything else you write there (logs, intermediate states) is kept.
* A candidate patch is a **unified diff applied with `patch -p1` from the
  source root** (`--- a/src/h1.c` / `+++ b/src/h1.c`). If your tool edits
  `<workdir>` directly, export with `cvebench diff -w <workdir> > cand.patch`
  (revert or re-checkout between candidates).
* Do **not** run the tests yourself for the final verdict — the harness does,
  in a clean image. If your tool needs test feedback during search (GenProg,
  conversational LLM repair, …) use the Driver style (5.5) and call
  `cvebench validate` from inside your loop, or build/run HAProxy in
  `<workdir>` yourself for cheap intermediate checks (the harness's verdict is
  what counts).

### 5.3 Validation semantics

For each candidate the harness

1. builds an image from the **buggy** tree with the candidate applied
   (`compiles` = false if `patch` or the build fails — haproxy: `make`;
   kubernetes: the component binary and the suite's test binaries; see `build.log`),
2. runs the trigger test(s) and the bug's relevant tests inside that image
   (with `--full`, the bug's whole suite: `tests/<bid>/regtests.txt` /
   `tests/<bid>/packages.txt`),
3. records `plausible = compiles ∧ every trigger test passes ∧ no relevant test fails`
   (a trigger that did not run counts as failing).

`plausible` is the Defects4J notion of a *test-adequate* patch. **Correctness
is not decided by the harness** — compare `candidate.patch` with
`patches/<bid>.fix.patch` (the upstream fix) manually or with your own
equivalence check, as the APR literature requires.

Cost: one image build (~1–3 min on a modern machine; the source download,
`vtest` and toolchain layers are cached by Docker) plus a few seconds per
test. Validate the interesting candidates, not every mutant.

### 5.4 Output: `validation.json`

```json
{
  "bug": "haproxy-3", "tool": "oracle", "candidate": "oracle",
  "patch": "candidate.patch", "compiles": true, "suite": "relevant",
  "tests": {"_sbfl_trigger_vtc": {"outcome": "pass", "vtc": "reg-tests/_sbfl_trigger.vtc", "role": "trigger"},
            "http-rules_normalize_uri_vtc": {"outcome": "pass", "vtc": "reg-tests/http-rules/normalize_uri.vtc", "role": "trigger"},
            "connection_dispatch_vtc": {"outcome": "pass", "vtc": "...", "role": "relevant"}},
  "trigger_pass": 2, "trigger_total": 2, "relevant_fail": [], "plausible": true
}
```

### 5.5 Driver style (no adapter)

If you orchestrate from your own code, the loop is:

```bash
cvebench checkout -p haproxy -b 3 -v buggy -w /tmp/wd          # source + trigger test
cvebench fl -p haproxy -b 3 -t sbfl                              # optional: results/haproxy-3/fl/sbfl/ranking.json
# ... your tool edits /tmp/wd/haproxy-2.8.2/ ...
cvebench validate -p haproxy -b 3 -w /tmp/wd -t mytool --id try1  # or: --patch cand.patch
cat results/haproxy-3/apr/mytool/try1/validation.json
```

`validate` is the single evaluation primitive; call it as often as your search
needs. Results land under `apr/<tool>/` exactly as for adapters, so
`cvebench summary` compares both styles.

### 5.6 Checklist

1. `cvebench apr -p haproxy -b 3 -t <tool>` produces at least one `candidates/*.patch`.
2. Each `apr/<tool>/<candidate>/validation.json` exists; `cvebench summary -t <tool>` lists them.
3. The tool never reads `patches/<bid>.fix.patch`, `fixed/` or a fixed checkout (except the reference `oracle` tool, whose whole point is to do so).

Reference implementations:

* `framework/tools/oracle/` — emits the upstream fix (must validate as
  plausible) and an empty patch (must not). Use it to check the pipeline on a
  new machine and as a template.
* `framework/tools/miniswe/` — an **LLM agent that edits and tests the program
  itself** (mini-swe-agent). The agent loop runs on the host (venv); every bash
  command it issues runs in a sandbox container started from the bug's
  **buggy image** (`cvebench:<pid>-<bid>-buggy`, see 5.7), where the tree is
  already built with the benchmark's flags and helper commands
  `cvebench-build` / `cvebench-test [trigger|all|<test>]` give cheap
  intermediate feedback (HAProxy: incremental `make`, vtest; Kubernetes: `go build`
  / `go test -json` per package on the image's warm Go build cache). At the end the
  changed sources (HAProxy: `src/`/`include/` C files; Go: non-test `*.go` outside
  `vendor/`) are copied onto a copy of `<workdir>` and exported with `cvebench diff`
  — one candidate per run (`--runs R`). The prompt has a C and a Go variant. Trajectories are kept under `runs/run<k>/`,
  per-run status/steps/time in `miniswe.json`. `-- --replay
  framework/tools/miniswe/selftest.cmds` drives the same loop from scripted
  commands instead of an LLM — a pipeline check that must yield one candidate
  that compiles and is not plausible.
* `framework/tools/openhands/` — an **agent framework with its own tools**
  (OpenHands' CodeAct agent via the Software Agent SDK: terminal, file editor,
  task tracker). Where a tool edits files through its own API rather than the
  shell, share the tree: the built tree is copied out of the buggy image to a
  fresh host directory `T` and bind-mounted at the same path `T` in the
  sandbox, the agent's workspace is `T`, its terminal is an interactive bash
  *inside* the sandbox (a PTY wrapper around `docker exec -it --user <you>`),
  and its host-side file editor is confined to `T`. `-- --replay
  framework/tools/openhands/selftest.jsonl` checks all of this without an LLM.

* `framework/tools/darjeeling/` — a **search-based tool that runs the tests
  itself** (Darjeeling, GenProg-style). It needs the program under test in a
  Docker image, so `run` derives one from the buggy image (the crafted trigger
  test, a clang compilation database from `make -Bn`, a one-test runner
  `/cvebench/run-test <vtc>`), gives Darjeeling the benchmark's coverage as its
  coverage file (no re-instrumentation), and converts the patches it finds to
  `patch -p1` candidates. Two scalability adaptations are recorded in the output:
  the fault space is capped to the `--max-lines` lines Darjeeling's own metric
  ranks highest (it enumerates every edit at every localized line before
  searching), and files it cannot process (not UTF-8; Kaskara's clang indexer
  crashes) are excluded (`excluded-files.json`). Go (Kubernetes) has no Kaskara
  backend, so it uses Darjeeling's language-independent line operators
  (delete / replace / insert line, `language: text`): the program image holds the
  overlay trigger tests and runs one Go test per command (`go test -c` binaries,
  `/cvebench/run-test <pkg> <test>`), and test-helper packages (`testing/`,
  `fake/`, `testutil/`) are excluded from the fault space. The pinned Darjeeling
  cannot use its line operators as shipped (an abstract `line` property shadows
  the attrs field), so `run` starts it through a small wrapper that fixes that
  and turns an exception inside a candidate evaluation, which Darjeeling would
  otherwise wait on forever, into an error.

* `framework/tools/looprepair/` — a **published tool one of whose stages cannot
  run on the benchmark** (LoopRepair, ICSE 2026). The part that can — its LLM
  stage, upstream's `LLMRepair.py` and prompts — is imported unchanged from a
  pinned clone; the part that cannot — CrashRepair's KLEE/taint analysis of a
  crashing input — is replaced by benchmark equivalents with the same role in the
  algorithm (FL ranking → initial locations; the trigger's failure signature → bug
  type; the trigger's gcov trace on the patched program → taint-trace length and
  re-localization). Document such substitutions in the adapter (`run`
  docstring) and in `tool.json`, so results are not mistaken for the original
  tool's.

* `framework/tools/liveswe/` — a **variant that is only a configuration** of an
  integrated tool (Live-SWE-agent = mini-swe-agent + a config that has the agent
  write its own tools). It reuses the `miniswe` adapter (`miniswe/run --config
  --tool`, the miniswe venv linked as `.venv`) and its `config.yaml` is miniswe's
  plus exactly the upstream config's changes (obtained by diffing upstream's config
  against the mini-swe-agent config it was derived from), so the two tools differ
  only by the technique.

* `framework/tools/magentless/` — a **multi-stage pipeline run stage by stage**
  (MagentLess, Agentless for C/Go/…). Upstream's dataset and repository inputs are
  produced in its own formats (a one-instance `data/<lang>/*.jsonl` whose problem
  statement is the same bug report the agents get; the repository structure from
  upstream's parser over the buggy tree), and each upstream script runs unchanged
  through a small launcher (`mlrun.py`) that applies two run-time substitutions for
  local models: an output-token floor (a reasoning model's thinking counts against
  `max_tokens`) and an embeddings client for any OpenAI-compatible endpoint. Every
  distinct sample patch is a candidate; upstream's own selection is recorded. For Go
  (Kubernetes) the repository it sees is the failing tests' in-repo import closure
  (`go list -deps -test`, no `vendor/`), since the whole tree does not fit the context.

* `framework/tools/fangelix/` — a **semantics-based tool distributed as a Docker
  image** (FAngelix, an Angelix extension; LLVM 2.9/3.7, KLEE, Z3 toolchain). It runs
  unchanged in a derived image that adds VTest; the adapter supplies what Angelix
  needs from a user: the file to repair (from an FL ranking — naming the fixed file
  would be oracle localization), a test script (`oracle <id>`, vtest), the test ids
  (relevant tests that fail on the plain buggy build are dropped) and a build
  command. Two HAProxy-specific settings are recorded in the adapter: the build
  command is a one-word script (the image's Bear passes only the first word of a
  command to the shell), and HAProxy is built with `DEFINE=-DMAX_THREADS=1`
  (Angelix's runtime appends every thread's trace to one file). For the same reason
  relevant tests that start several HAProxy processes are left out of its test set
  and listed in `fangelix.json`.

* `framework/tools/autosd/` — a **tool whose source is not public** (AutoSD,
  scientific debugging with an LLM; the authors' litellm port of its demo, sent on
  request). The source stays out of this public repository: `prepare.sh` extracts it
  from the zip the authors sent (`framework/tools/autosd/upstream/asd_litellm.zip`,
  git-ignored, or `AUTOSD_ZIP`) and checks each file against the sha256 sums in
  `versions.env`, so results are tied to the exact code received. `run` imports
  upstream's scientific-debugging loop and prompt template and replaces only what is
  Python-specific: the function and test go into the template's Description, pdb
  experiments run under gdb (HAProxy: every haproxy the trigger reg-test starts) or
  Delve (Kubernetes: an unoptimised test binary; a static `dlv` built by `prepare.sh`
  in a Go container), and `REPLACE … AND RUN` edits rebuild and run the trigger in the
  sandbox. As in the paper, the function to debug is the ground-truth one by default
  (perfect method-level FL — oracle information, recorded in `autosd.json`);
  `--localization fl` takes it from an FL ranking instead. With a local server the
  model is queried by raw text completion, which AutoSD was designed for.

Shared code: `framework/lib/aprsandbox.py` — the benchmark's make arguments,
helper commands, `setup_cmd` (hides the answer, 5.7), `bug_report`,
`export_patch`.

### 5.7 Sandboxing agents and hiding the answer

Agents that execute commands should do so in a container of the bug's buggy
image rather than on the host: it has the toolchain (and `vtest`, or a warm Go
build cache), keeps the agent away from the host, and is the software-under-test
image (so it does not violate rule 6.2). When doing so, remove what would reveal
the fix:

* `/tmp/fix.patch` — the upstream fix the image build reverse-applied;
* `CHANGELOG` of the fixed release (it lists the fix commit's subject);
* patch backups `*.orig` / `*.rej` in the tree — `patch -R` leaves `<file>.orig`
  (= the *fixed* file) when a hunk applies at an offset. The benchmark now
  reverse-applies with `--no-backup-if-mismatch`, but buggy images built before
  that (haproxy-2 and -3 had `src/http_ana.c.orig`, `src/h1.c.orig`) still hold them,
  and agents found and copied them;
* the above in **every** copy of the tree the agent can reach — an adapter whose
  agent works on a copy (OpenHands) must also clean the image's own `/build` tree
  (`aprsandbox.setup_cmd(tree, also=[bug.src])`);
* network access (`docker run --network none`) — upstream sources are online;
* the crafted trigger tests' comments (`#` in .vtc, `//` in Go; they describe
  buggy vs fixed behaviour and sometimes name the fixed function) and CVE
  identifiers. Kubernetes' fixed-release `CHANGELOG/` directory goes too.

The release version (`VERSION`) cannot be hidden without changing the build;
results of LLM-based tools on these public CVEs may still be influenced by
memorisation — report it as a threat to validity.

---

## 6. Portability rules (all tools)

* **No host-specific dependencies.** Anything beyond `bash`, `curl`, `git`,
  `docker` (and a stdlib-only `python3` for the harness) is installed by
  `prepare.sh` into `framework/tools/<tool>/`. Pin versions (`versions.env`,
  `requirements.lock`, git commits, checksums).
* **The benchmark owns the Python.** A Python tool never runs on the host's
  Python, and nothing on the host chooses its packages: its venv is built by
  `framework/lib/pyenv.sh` from a uv-managed CPython at the exact version in
  `versions.env` (`PYTHON_VERSION=3.12.12`; python-build-standalone, installed
  into the git-ignored `framework/.python/`, never into the user's uv store) and
  the tool's committed `requirements.lock` (full dependency tree with hashes,
  resolved from `requirements.in` for that Python and `x86_64-manylinux_2_28`,
  installed with `uv pip sync` — exact, and uv reads no `pip.conf`). Git pins and
  special indexes belong in `requirements.in`, so they end up in the lock; the
  only host requirement is uv, which `pyenv.sh` downloads (pinned version and
  sha256 in `framework/lib/pyenv.env`) into `framework/.uv/` when the host has
  none. Tool Pythons run with `PYTHONNOUSERSITE=1`. `.venv/.cvebench-stamp`
  records the interpreter version, the lock's sha256 and the uv version;
  `cvebench tools` and `framework/lib/venvcheck.py` (called by each `run`)
  report `stale` when the lock or `PYTHON_VERSION` changed and `broken` when the
  interpreter no longer runs or is not the version the venv was built for.
  Two tools may share a venv by linking `.venv` to another tool's (cosmosfl →
  autofl, liveswe → miniswe); it is then checked against the owner's lock.
* **No dedicated containers for the tool itself.** The harness already uses
  Docker for the software under test; tools run on the host. (Running an
  agent's commands in a container of the bug's own image — 5.7 — is fine.) A tool that needs
  the *program under test* built differently (another compiler, an
  instrumentation plugin — e.g. `mbfl` compiles HAProxy with clang + Mull) may
  build such a variant image from its `prepare.sh`/`run`, the way the coverage
  build does; the tool's own logic still runs on the host. (If a tool is only
  distributed as an image, `prepare.sh` may pull it and `run` may `docker run`
  it — document this in `tool.json`. Example: `darjeeling`'s `prepare.sh` builds
  Kaskara's clang backend image, which Darjeeling mounts into the program
  container as a volume.)
* **Stdlib-only entry points.** `run` may be bash or Python without
  third-party imports; it delegates to the venv.
* **Deterministic where possible.** Seed randomness and record the seed in the
  output directory; LLM tools record model id, prompt template and temperature.
* **Write only under `-o <out-dir>`** and never modify `framework/projects/`.

---

## 7. Bug metadata for tool authors

| file | content |
| --- | --- |
| `framework/projects/<pid>/commit-db` | `bid,cve,fixed_version,fix_commit,cwe,cvss,summary` |
| `patches/<bid>.fix.patch` | the upstream fix (ground truth; APR tools must not read it) |
| `trigger_tests/<bid>`, `relevant_tests/<bid>`, `modified_classes/<bid>`, `loaded_classes/<bid>` | Defects4J-style lists, regenerated by `cvebench coverage` |
| `project.sh` | the project module: source fetch, image build, trigger / suite runners (below) |

`tests/<bid>/` per project:

| haproxy | kubernetes |
| --- | --- |
| `trigger.vtc` — the crafted CVE reproduction test | `trigger.txt` — declared trigger test ids (upstream regression tests, or crafted ones in `overlay/`) |
| `regtests.txt` — reg-test globs forming the suite | `packages.txt` — package dirs forming the suite |
| `build.env` — optional `EXTRA_MAKE`, `COV_TICK` | `build.env` — `GO_VERSION` (the tag's `.go-version`), `BUILD_PKGS` (the component built as the compile check) |
| — | `coverpkg.txt` — import-path patterns instrumented for coverage |
| — | `overlay/` — files copied into the tree before tests run (crafted triggers) |

The project module `framework/projects/<pid>/project.sh` (Defects4J's
`Project/<Name>.pm`) is sourced by the harness and defines `p_srcname`,
`p_fetch_src`, `p_build`, `p_trigger`, `p_trigger_ids`, `p_coverage_suite`,
`p_validate_run` and `P_DIFF_EXCLUDES` (documented in `framework/lib/cvebench.sh`).
A new project adds a module plus `commit-db`, `patches/`, `tests/` and `build/`.

Current bugs: `haproxy-1` CVE-2021-40346 (CWE-190, request smuggling),
`haproxy-2` CVE-2022-0711 (CWE-835, infinite loop), `haproxy-3`
CVE-2023-45539 (CWE-436, URI `#` misrouting); `kubernetes-1` CVE-2024-10220
(CWE-22, kubelet gitRepo volume), `kubernetes-2` CVE-2025-0426 (CWE-400,
kubelet checkpoint API on the read-only port), `kubernetes-3` CVE-2025-5187
(CWE-863, NodeRestriction ownerReferences). All are logic bugs observed through
tests — there is no sanitizer crash to localize or repair from, which matters
for crash-driven techniques.

---

## 8. Known limitations

* Line-level ground truth is snapped to executable lines; fixes that only add
  code (`fault_of_omission`) are credited to the executed statements on either
  side of the insertion point.
* Coverage is line coverage (gcov at `-O0`; Go coverage blocks mapped to the
  lines they span); there is no branch or data-flow information in the spectrum.
* Validation uses the tests of the bug's suite, not the project's entire test
  tree; `--full` widens it to the whole suite (`regtests.txt` / `packages.txt`).
* Kubernetes: a test that panics keeps its coverage only when the panic happens
  in its own goroutine (the images' Go `testing` package writes the profile
  before re-panicking, `build/cover-on-panic.py`); a panic elsewhere, or a test
  timeout, loses that test's coverage and the test is excluded.
* Tools that support both projects: `flitsr`, `autofl`, `cosmosfl`, `oracle` and the
  agent / LLM APR tools `miniswe`, `liveswe`, `openhands`, `magentless` (the APR
  sandbox, `framework/lib/aprsandbox.py`, has a C and a Go variant), `darjeeling`
  (C: Kaskara statement operators; Go: line operators) and `autosd` (gdb / Delve).
  C-only by design:
  `mbfl` (Mull), `llmao` (C model), `looprepair`
  (tree-sitter-c functions, gcov traces) and `fangelix` (Angelix). The core harness
  (`checkout … validate`, `coverage`, built-in SBFL) supports both projects.
