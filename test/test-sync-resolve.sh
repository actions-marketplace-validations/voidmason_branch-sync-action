#!/usr/bin/env bash
# Harness for sync-resolve.sh. Spins up throwaway git repos in a temp dir,
# builds each scenario (clean / resolved / conflict and edge cases) and checks
# the verdict, lockfile validity and edge behavior. No GitHub needed.
#
# A lockfile-only conflict is built by moving one crate (once_cell) to different
# versions in the lock on both branches while keeping the Cargo.toml constraint
# at "1" on both sides: the manifest merges cleanly, only Cargo.lock conflicts.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOLVE="$SCRIPT_DIR/../sync-resolve.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
check() { # description expected actual
  if [ "$2" = "$3" ]; then
    echo "  OK   $1"
    pass=$((pass + 1))
  else
    echo "  FAIL $1: expected '$2', got '$3'"
    fail=$((fail + 1))
  fi
}

RC_FILE="$TMP/rc"
run_resolve() { # base -> prints verdict; exit code into $RC_FILE
  # rc goes to a file, not a variable: run_resolve is called from $(...), and a
  # subshell assignment would not reach the parent.
  local out log
  out="$(mktemp)"
  log="$(mktemp)"
  set +e
  GITHUB_OUTPUT="$out" "$RESOLVE" "$1" > "$log" 2>&1
  echo $? > "$RC_FILE"
  set -e
  sed -n 's/^verdict=//p' "$out" | tail -n1
  rm -f "$out" "$log"
}

new_repo() { # dir
  rm -rf "$1"
  mkdir -p "$1"
  cd "$1"
  git init -q -b master
  git config user.email t@t
  git config user.name t
}

add_cargo() { # baseline once_cell 1.19.0
  cargo init --name harness > /dev/null
  cargo add 'once_cell@1' > /dev/null
  cargo update -p once_cell --precise 1.19.0 > /dev/null
}

add_npm() { # baseline left-pad from ^1.0.0
  printf '{ "name": "harness", "version": "1.0.0", "dependencies": { "left-pad": "^1.0.0" } }\n' > package.json
  npm install --package-lock-only --ignore-scripts > /dev/null 2>&1
}

echo "scenario: resolved cargo (lockfile-only conflict)"
new_repo "$TMP/r-cargo"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
cargo update -p once_cell --precise 1.20.2 > /dev/null
git commit -qam "bump (dependencies)"
git checkout -q master
cargo update -p once_cell --precise 1.21.0 > /dev/null
git commit -qam "bump (master)"
git checkout -q dependencies
check "verdict" resolved "$(run_resolve master)"
check "lock consistent" ok "$(cargo metadata --format-version 1 --locked > /dev/null 2>&1 && echo ok || echo fail)"
check "base side wins" 1.21.0 "$(cargo pkgid once_cell | sed 's/.*@//')"

echo "scenario: resolved cargo (head manifest change survives the base-side lock)"
new_repo "$TMP/r-manifest"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
cargo update -p once_cell --precise 1.20.2 > /dev/null
cargo add 'serde@1' > /dev/null
git commit -qam "bump lock, add serde (dependencies)"
git checkout -q master
cargo update -p once_cell --precise 1.21.0 > /dev/null
git commit -qam "bump (master)"
git checkout -q dependencies
check "verdict" resolved "$(run_resolve master)"
check "base side wins" 1.21.0 "$(cargo pkgid once_cell | sed 's/.*@//')"
check "head manifest dep kept" ok "$(cargo pkgid serde > /dev/null 2>&1 && echo ok || echo missing)"
check "lock consistent" ok "$(cargo metadata --format-version 1 --locked > /dev/null 2>&1 && echo ok || echo fail)"

echo "scenario: clean (different files)"
new_repo "$TMP/clean"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
cargo update -p once_cell --precise 1.20.2 > /dev/null
git commit -qam "bump (dependencies)"
git checkout -q master
echo "// touch" >> src/main.rs
git commit -qam "src (master)"
git checkout -q dependencies
check "verdict" clean "$(run_resolve master)"

echo "scenario: conflict (source conflict)"
new_repo "$TMP/conflict"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
printf 'fn main() { println!("dep"); }\n' > src/main.rs
git commit -qam "src (dependencies)"
git checkout -q master
printf 'fn main() { println!("master"); }\n' > src/main.rs
git commit -qam "src (master)"
git checkout -q dependencies
check "verdict" conflict "$(run_resolve master)"
check "clean tree after abort" "" "$(git status --porcelain)"

echo "scenario: modify/delete source -> conflict (not a false resolved)"
new_repo "$TMP/moddel"
add_cargo
echo "fn helper() {}" > src/helper.rs
git add -A
git commit -qm base
git checkout -q -b dependencies
echo "fn helper() { /* changed */ }" > src/helper.rs
git commit -qam "modify helper (dependencies)"
git checkout -q master
git rm -q src/helper.rs
git commit -qm "delete helper (master)"
git checkout -q dependencies
check "verdict" conflict "$(run_resolve master)"

echo "scenario: modify/delete on a lockfile -> conflict (not a crash, not a silent regen)"
new_repo "$TMP/lockmoddel"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
cargo update -p once_cell --precise 1.20.2 > /dev/null
git commit -qam "bump lock (dependencies)"
git checkout -q master
git rm -q Cargo.lock
git commit -qm "drop lock (master)"
git checkout -q dependencies
check "verdict" conflict "$(run_resolve master)"
check "clean tree after abort" "" "$(git status --porcelain)"

echo "scenario: lockfile in a subdirectory -> conflict (root resolve would miss it)"
new_repo "$TMP/subdir"
add_cargo
mkdir -p sub
echo "sub lock v1" > sub/Cargo.lock
git add -A
git commit -qm base
git checkout -q -b dependencies
echo "sub lock dep" > sub/Cargo.lock
git commit -qam "sub lock (dependencies)"
git checkout -q master
echo "sub lock master" > sub/Cargo.lock
git commit -qam "sub lock (master)"
git checkout -q dependencies
check "verdict" conflict "$(run_resolve master)"

echo "scenario: dirty tree -> error (merge failed, not a conflict)"
new_repo "$TMP/dirty"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
git checkout -q master
echo "fn main() { let x = 1; }" > src/main.rs
git commit -qam "src (master)"
git checkout -q dependencies
echo "fn main() { let y = 2; }" > src/main.rs # uncommitted, blocks the merge
v="$(run_resolve master)"
check "verdict empty" "" "$v"
check "non-zero exit" nonzero "$([ "$(cat "$RC_FILE")" -ne 0 ] && echo nonzero || echo zero)"

echo "scenario: both lockfiles, only cargo conflicts (npm branch untouched)"
new_repo "$TMP/mixed"
add_cargo
add_npm
git add -A
git commit -qm base
cp package-lock.json "$TMP/pl.before"
git checkout -q -b dependencies
cargo update -p once_cell --precise 1.20.2 > /dev/null
git commit -qam "bump cargo (dependencies)"
git checkout -q master
cargo update -p once_cell --precise 1.21.0 > /dev/null
git commit -qam "bump cargo (master)"
git checkout -q dependencies
check "verdict" resolved "$(run_resolve master)"
check "package-lock.json untouched" "" "$(diff -q package-lock.json "$TMP/pl.before" > /dev/null 2>&1 && echo "" || echo changed)"

echo "scenario: resolved npm (lockfile-only conflict)"
new_repo "$TMP/r-npm"
add_npm
git add -A
git commit -qm base
# Take left-pad's version from the lock npm just generated, not a hardcoded
# literal: a registry bump would make the sed a no-op and the conflict would
# silently degrade into a clean merge.
cur="$(node -p "require('./package-lock.json').packages['node_modules/left-pad'].version")"
git checkout -q -b dependencies
sed -i "s/$cur/1.2.0/g" package-lock.json
git commit -qam "munge lock (dependencies)"
git checkout -q master
sed -i "s/$cur/1.1.3/g" package-lock.json
git commit -qam "munge lock (master)"
git checkout -q dependencies
check "verdict" resolved "$(run_resolve master)"
check "clean tree after resolve" "" "$(git status --porcelain)"
check "base side wins" 1.1.3 "$(node -p "require('./package-lock.json').packages['node_modules/left-pad'].version")"

echo "scenario: diverged histories, identical trees -> noop (no empty merge pushed)"
new_repo "$TMP/noop"
add_cargo
git add -A
git commit -qm base
git checkout -q -b dependencies
echo "// same edit" >> src/main.rs
git commit -qam "edit (dependencies)"
git checkout -q master
echo "// same edit" >> src/main.rs
git commit -qam "edit (master, identical content)"
git checkout -q dependencies
check "verdict" noop "$(run_resolve master)"
check "clean tree" "" "$(git status --porcelain)"

echo
echo "total: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
