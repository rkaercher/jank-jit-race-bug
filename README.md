# jank-xa8-repro — minimal repro of a concurrent-JIT data race

A standalone, minimal jank project that reproduces  a
race in jank's lazy JIT where two threads concurrently JIT-compile
*different* functions through one shared, unsynchronized `clang::Interpreter`,
corrupting Clang's Decl graph and crashing the process (`SIGSEGV` 139 /
`SIGABRT` 134, glibc "corrupted size" / "double free").

It crashes ~10/10 on the known-bad jank pin and **0/10** with the proposed one-line fix.

---

## TL;DR

```bash
nix run .#            # crashes ~always on the pinned (bad) jank
```

Expected: a core dump (`SIGSEGV`/`SIGABRT`) with an **interleaved, corrupted JIT
input stream** — two functions' generated C++ (`input_line_N`) written into the
same buffer at once (see [crash-example.log](crash-example.log)):

```
input_line_24:2:116: input_line_23:error: 3:96:expected ')'
error: reference to non-static member function must be called; did you mean to call it with no arguments?
    3 | auto const v0(jank::runtime::var_ref{ rein    t2e | repxrteetr_nc a"sCt"< jjaannkk::::rruunnttiimmee::::voabrj*e>c(t0_xr7eefa areeepfr4o8_9f050_)4 9}_-1>(djearnekf(:)r)u;n
timeout: the monitored command dumped core
```

Note the interleaving on line 3: one function's `auto const v0(jank::runtime::
var_ref{ reinterpret_cast<jank::runtime::var*>(0x7e...) }->deref());` (from
`input_line_23`) is **written over** another's `extern "C" ... repro_f0_1(...)`
(from `input_line_24`), character by character (`jjaannkk` = `jank`,
`rruunnttiimmee` = `runtime`) — the signature of two threads writing the same
`input_line_N` Clang buffer simultaneously.

---

## One-line summary of the root cause

> jank's lazy JIT compiles each fn on first call via a **process-wide**
> `clang::Interpreter` (`jank::jit::processor::eval_string` →
> `clang::Interpreter::ParseAndExecute`) that is **not serialized process-wide**
> — only **per-function**, via `deferred_cpp_function::compilation_mutex` (a
> per-instance `recursive_mutex`). Two threads concurrently first-calling
> *different* fns both enter `ParseAndExecute` and corrupt Clang's Decl graph.

The jank header `compiler+runtime/include/cpp/jank/jit/processor.hpp` even
carries a **false** claim (now corrected by this repro's evidence):

```cpp
/*** XXX: Calls through the interpreter and LLVM JIT runtime are thread-safe. ***/
```

They are not. `clang::Interpreter` / `llvm::orc` mutate shared state (the AST
`Decl` graph, the resource tracker, the JITDylib) on every compile; with no
process-wide lock, concurrent distinct-function compiles race.

---

## Reproduce

```bash
git clone <this-repo> jank-xa8-repro && cd jank-xa8-repro
nix run .#            # ~10/10 crash on the pinned bad jank
```

The first run builds jank from source with the **binary-cached `llvmPackages_22`**
(~3 min on a 32-core box); subsequent runs are instant. We deliberately avoid
jank's own flake here -- it uses `llvmPackages_git`, which builds LLVM from source
**and runs LLVM's full `check-all` test suite** (hours). See `pkgs/jank/default.nix`.

The pin (in `flake.lock`) is the known-bad rev:

```
jank-src → c434da7eabb56cef9275f29b908370629cd48055   ("Fix inline keyword call chains (#860)")
```

Run it a few times and watch the exit codes — `139` (SIGSEGV) and `134`
(SIGABRT) dominate:

```bash
for i in $(seq 1 10); do
  timeout 30 nix run .# --impure >/dev/null 2>&1; echo "run $i: exit=$?"
done
```

### How `repro.jank` triggers it

`repro.jank` is deliberately tiny. It defines ten non-trivial functions (`f0`…`f9`)
and runs **two `future`s, each first-calling a *disjoint* set of them
concurrently**:

```jank
(let [a (future (run-set 0 5 "A"))   ; first-calls f0..f4
      b (future (run-set 5 10 "B"))] ; first-calls f5..f9
  @a @b)
```

Each call is the **first** call to that fn → forces a lazy JIT compile. With both
futures compiling distinct fns at the same time, two threads enter the shared
interpreter → race. A tiny `spin` before each set maximizes the chance both
threads reach their first compile together.

### Control: single-threaded does NOT crash

The same ten functions called **sequentially** (no `future`) is 0/10 — proving
the race is specifically about **concurrent** compilation, not the functions
themselves:

```jank
;; control: 0/10 crash
(doseq [i (range 0 10)] (let [f (nth fns i)] (f i)))
```

### Measured rates (x86_64-linux)

| harness                    | jank pin          | runs  | crashes      |
| -------------------------- | ----------------- | ----- | ------------ |
| `repro.jank` (2 futures)   | c434da7e (bad)    | 10/10 | **10/10** ✅ |
| single-threaded control    | c434da7e (bad)    | 10    | 0/10         |
| `repro.jank` (2 futures)   | c434da7e + fix    | 10    | **0/10** ✅  |

---

## The fix that worked for me

Added a process-wide `recursive_mutex` to `jit::processor` and guarded its seven
interpreter-mutating leaf methods. This is the entire patch:

**`compiler+runtime/include/cpp/jank/jit/processor.hpp`**

```cpp
#include <mutex>                       // +

// ... inside class processor, alongside `interpreter`:
mutable std::recursive_mutex interp_mutex;   // +
```

(replacing the false `XXX: ... thread-safe` comment with a NOTE explaining why
the mutex is needed.)

**`compiler+runtime/src/cpp/jank/jit/processor_dynamic.cpp`** — wrap each leaf
with a `std::lock_guard`. Seven methods:

```cpp
void processor::eval_string(...) const {
  std::lock_guard<std::recursive_mutex> const interp_lock{ interp_mutex };  // +
  // ...
}
// ...same one line added to:
//   load_object, load_ir_module, load_bitcode, remove_symbol, find_symbol,
//   load_dynamic_library
```

The seven guarded methods are exactly the ones that touch the shared
`clang::Interpreter` / execution engine. `recursive_mutex` is required because
some of these compose (e.g. `eval_string` can reach `load_dynamic_library`).

### Why per-function locking is not enough

`deferred_cpp_function::compilation_mutex` is a `recursive_mutex` **per fn
instance** — it serializes concurrent first-calls of the *same* fn, but two
threads compiling *different* fns hold *different* mutexes and both reach the
single shared interpreter. Only a mutex on `jit::processor` (the singleton owning
the interpreter) closes the race.

---

## Test the fix

A patched jank tree is `processor.hpp` + `processor_dynamic.cpp` as above, on top
of the pinned rev. Because a nix `path:` input over a **git** checkout ignores
uncommitted working-tree changes (it reads the git index), copy the patched tree
to a **non-git** mirror and override the input:

```bash
# 1. mirror the patched jank WITHOUT its .git (so the working-tree patch is read)
rm -rf /tmp/jank-patched-nogit
cp -r <path-to-patched-jank> /tmp/jank-patched-nogit
rm -rf /tmp/jank-patched-nogit/.git

# 2. confirm the patch is present (expect 7 lock_guards + the member)
grep -rc interp_mutex /tmp/jank-patched-nogit/compiler+runtime/include/cpp/jank/jit/processor.hpp
grep -c "interp_lock{ interp_mutex }" /tmp/jank-patched-nogit/compiler+runtime/src/cpp/jank/jit/processor_dynamic.cpp

# 3. run the repro against the PATCHED jank — 0/10 crash
for i in $(seq 1 10); do
  timeout 30 nix run .# --impure \
    --override-input jank-src path:/tmp/jank-patched-nogit >/dev/null 2>&1
  echo "run $i: exit=$?"
done
```

With the fix, all runs exit `0` and print `done {...}`.

---

## Environment

- jank pin: `c434da7eabb56cef9275f29b908370629cd48055` ("Fix inline keyword call chains (#860)")
- platform: `x86_64-linux`, nix 2.34.x
