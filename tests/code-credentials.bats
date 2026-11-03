#!/usr/bin/env bats
# SPDX-FileCopyrightText: 2026 Jan-Luca Bauß
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# konrad code's git credential helper: a project token reaches only its own
# project, so another project on the same forge host answers it with 401, and
# git then tells the helper to erase the credential. The helper must keep it.
# A local node server stands in for the forge; no engine, no network.

load helpers

ENTRYPOINT="$REPO_ROOT/image/konrad-code-entrypoint.sh"

# Start a server that answers every request with 401, as GitLab does for a
# project the token can't read. Sets $port.
forge_401() {
  node -e '
    const s = require("http").createServer((q, r) => {
      r.writeHead(401, { "WWW-Authenticate": "Basic realm=\"forge\"" }); r.end();
    });
    s.listen(0, "127.0.0.1", () => require("fs").writeFileSync(process.argv[1], String(s.address().port)));
  ' "$BATS_TEST_TMPDIR/port" >/dev/null 2>&1 &
  echo "$!" > "$BATS_TEST_TMPDIR/server.pid"
  local i
  for i in $(seq 1 50); do
    [[ -s "$BATS_TEST_TMPDIR/port" ]] && break
    sleep 0.1
  done
  port="$(cat "$BATS_TEST_TMPDIR/port")"
}

teardown() {
  [[ -f "$BATS_TEST_TMPDIR/server.pid" ]] && kill "$(cat "$BATS_TEST_TMPDIR/server.pid")" 2>/dev/null || true
}

# Store a token for the server's host the way ask_token does, then run a git
# command against another project there, without a terminal prompt.
token_then_401() {
  forge_401
  CREDS="$BATS_TEST_TMPDIR/.git-credentials"
  ( umask 077; printf 'http://oauth2:%s@127.0.0.1:%s\n' secret-token "$port" > "$CREDS" )
  GIT_TERMINAL_PROMPT=0 run git ls-remote "http://127.0.0.1:$port/someone/other-project.git"
}

@test "baseline: git's plain store helper erases the token after a 401" {
  git config --global credential.helper "store --file=$BATS_TEST_TMPDIR/.git-credentials"
  token_then_401
  [ "$status" -ne 0 ]
  [[ "$output" == *"Authentication failed"* ]]
  ! grep secret-token "$CREDS"
}

@test "konrad code's helper keeps the token after a 401 from another project" {
  line="$(grep '^git config --global credential.helper ' "$ENTRYPOINT")"
  [ -n "$line" ]
  CREDS="$BATS_TEST_TMPDIR/.git-credentials"
  eval "$line"
  token_then_401
  [ "$status" -ne 0 ]
  [[ "$output" == *"Authentication failed"* ]]
  grep -x "http://oauth2:secret-token@127.0.0.1:$port" "$CREDS"
  # ... and still hands it out, which is what a push and scripts/forge-api.sh ask for.
  run git credential fill <<<"$(printf 'protocol=http\nhost=127.0.0.1:%s\n' "$port")"
  [ "$status" -eq 0 ]
  [[ "$output" == *"password=secret-token"* ]]
}
