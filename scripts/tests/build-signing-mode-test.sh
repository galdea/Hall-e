#!/bin/bash
# Exercise scripts/build.sh's SIGNING_MODE validation without compiling anything.
#
# Every case here is expected to exit before `swift build` is reached. The
# accepted-identity cases get there by passing an invalid EDITION, which
# build.sh rejects immediately after the signing check — so reaching that
# message proves the signing mode was accepted.
#
# `security` is shimmed on PATH, so no real keychain is read and no identity is
# created. Nothing is installed and nothing is signed.
set -euo pipefail
cd "$(dirname "$0")/../.."
BUILD="$PWD/scripts/build.sh"

TEMP="$(mktemp -d "${TMPDIR:-/tmp}/halle-signing-mode.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
failures=0

# A `security` shim whose find-identity output lists the names given to it.
make_security_shim() { # <dir> [identity-name...]
  local dir="$1"; shift
  mkdir -p "$dir"
  {
    echo '#!/bin/bash'
    echo 'if [[ "${1:-}" == find-identity ]]; then'
    for name in "$@"; do
      printf '  printf %%s\\\\n "  1) 0000000000000000000000000000000000000000 \\"%s\\""\n' "$name"
    done
    echo '  echo "     1 identities found"'
    echo '  exit 0'
    echo 'fi'
    echo 'exit 1'
  } > "$dir/security"
  chmod +x "$dir/security"
}

expect_script() { # <script> <name> <expected-exit> <expected-substring> <env assignments...>
  local script="$1" name="$2" expected="$3" needle="$4"; shift 4
  local actual=0
  env "$@" "$script" >"$TEMP/out" 2>&1 || actual=$?
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL $name: expected exit $expected, got $actual"
    sed 's/^/     /' "$TEMP/out"
    failures=$((failures + 1))
    return
  fi
  if ! grep -qF "$needle" "$TEMP/out"; then
    echo "FAIL $name: output did not mention '$needle'"
    sed 's/^/     /' "$TEMP/out"
    failures=$((failures + 1))
    return
  fi
  echo "ok   $name (exit $actual)"
}

expect() { # <name> <expected-exit> <expected-substring> <env assignments...>
  expect_script "$BUILD" "$@"
}

EMPTY_BIN="$TEMP/bin-empty"
MATCH_BIN="$TEMP/bin-match"
CUSTOM_BIN="$TEMP/bin-custom"
PREFIX_BIN="$TEMP/bin-prefix"
make_security_shim "$EMPTY_BIN"
make_security_shim "$MATCH_BIN" 'Hall-e Dev'
make_security_shim "$CUSTOM_BIN" 'Another Dev Identity'
make_security_shim "$PREFIX_BIN" 'Hall-e Dev 2'

SCRATCH="BUILD_DIR=$TEMP/scratch"

expect 'unknown signing mode is rejected' 1 'Invalid SIGNING_MODE' \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" SIGNING_MODE=bogus

expect 'local-cert without the identity explains how to create it' 1 'make-cert.sh' \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert

expect 'local-cert names the missing identity' 1 "'Hall-e Dev'" \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert

expect 'local-cert with the identity present passes the signing check' 1 'EDITION must be' \
  "PATH=$MATCH_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert EDITION=bogus

expect 'LOCAL_CERT_NAME selects a different local identity' 1 'EDITION must be' \
  "PATH=$CUSTOM_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert \
  'LOCAL_CERT_NAME=Another Dev Identity' EDITION=bogus

expect 'LOCAL_CERT_NAME still has to exist' 1 'make-cert.sh' \
  "PATH=$MATCH_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert \
  'LOCAL_CERT_NAME=Absent Identity'

expect 'a longer identity name does not satisfy the requested one' 1 'make-cert.sh' \
  "PATH=$PREFIX_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert

expect 'adhoc remains the default and still rejects a certificate name' 1 'SIGNING_MODE=developer-id' \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" 'SIGN_ID=Hall-e Dev'

expect 'developer-id still requires a Developer ID identity' 1 'Developer ID Application identity' \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" SIGNING_MODE=developer-id 'SIGN_ID=Hall-e Dev'

expect_script "$PWD/scripts/release.sh" 'release packaging refuses local-cert' 1 \
  'local-cert is for local builds only' \
  "PATH=$EMPTY_BIN:$PATH" "$SCRATCH" SIGNING_MODE=local-cert

if [[ "$failures" != 0 ]]; then
  echo "$failures signing-mode check(s) failed"
  exit 1
fi
echo 'All signing-mode checks passed.'
