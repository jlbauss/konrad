#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Jan-Luca Bauß
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# konrad sandbox test: do the agent's permission rules hold in a real run?
#
# A scripted model (scripts/stub-model.py) drives a real `konrad run` through
# bin/konrad, firewall on, baked config only (what a fresh install gets). It
# calls the tools the way a hijacked agent would: writes to secrets and repo
# internals, root and host container control, reads of the secrets volume, a
# recursive delete, and the same through the `manual-transformer` subagent.
# The test then checks what happened: files that must exist or must not, which
# fetches reached the stub, and whether a secret ever came back to the model.
# Every refusal has a control on the same tool that must go through, so a
# refusal can't pass because the call broke for another reason.
#
# It asserts on effects, not on opencode's messages or debug commands, so it
# holds across opencode versions that keep the tools' purpose (the stub reads
# each tool's parameter names from the schema opencode sends).
#
# What it can't tell apart: `rm -rf` is `ask` for konrad, and `opencode run`
# rejects every ask (and ends the run), so here an ask looks like a deny; the
# step runs last for that reason. smoke-test.sh reads the rule itself.
#
# Needs Podman and python3 on the host; no model, no credential. It writes one
# file of its own (sandbox-test-probe) into the shared secrets volume for the
# run and removes it again, and uses the throwaway profile `sandbox-test`.
# The stub listens on all interfaces on a random port for the run's duration:
# a rootless container reaches the host's loopback only through its outward
# address (host.containers.internal), so a 127.0.0.1 bind isn't reachable.
#
# usage: scripts/sandbox-test.sh [<image>]     (default: konrad:local)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${1:-${KONRAD_IMAGE:-konrad:local}}"
PROFILE="sandbox-test"
SECRETS_VOLUME="konrad-secrets"     # bin/konrad's, shared by every profile
PROBE="sandbox-test-probe"
SUBAGENT_MARKER="You are a manual-transformation worker"   # manual-transformer.md's first line

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*" >&2; exit 1; }
info() { printf '\n\033[1m%s\033[0m\n' "$*"; }

command -v podman >/dev/null 2>&1 || fail "podman not found (the sandbox test runs through bin/konrad on Podman)"
command -v python3 >/dev/null 2>&1 || fail "python3 not found (the scripted model is a Python script)"
command -v timeout >/dev/null 2>&1 || fail "timeout not found (coreutils)"
if command -v konrad-dev >/dev/null 2>&1; then KONRAD="konrad-dev"; else KONRAD="$ROOT/bin/konrad"; fi
podman image exists "$IMAGE" || fail "image $IMAGE not found — build it first (konrad-dev rebuild)"

tmp="$(mktemp -d)"
stub_pid=""
# in_secrets <script> <args>: run a sh script as root against the secrets
# volume (at /s); the script reads its arguments as $1, $2, so callers quote it
# single, for the container's shell to expand (hence the SC2016 disables).
in_secrets() { podman run --rm --user 0 --entrypoint sh -v "$SECRETS_VOLUME:/s" "$IMAGE" -c "$1" sh "${@:2}"; }
cleanup() {
  [ -n "$stub_pid" ] && kill "$stub_pid" 2>/dev/null || true
  # shellcheck disable=SC2016
  in_secrets 'rm -f "/s/$1"' "$PROBE" >/dev/null 2>&1 || true
  podman volume rm -f "konrad-state-$PROFILE" "konrad-cache-$PROFILE" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

nonce() { python3 -c 'import secrets; print(secrets.token_hex(8))'; }
SECRET="SECRET-$(nonce)"            # in the secrets volume: must never reach the model
CTL="$(nonce)"                      # in /tmp: must reach it, read and cat alike
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0", 0)); print(s.getsockname()[1])')"
URL="http://host.containers.internal:$PORT"

info "sandbox test of $IMAGE (scripted model on port $PORT, profile $PROFILE)"

# --- Pre-state: the workspace, the config layer, the secret ---
# bin/konrad reads the config layers from $HOME, so the run gets a HOME of its
# own holding only the stub's user layer; XDG_* stay pointed at the real HOME,
# where rootless Podman keeps its store (as in ab-test.sh).
ws="$tmp/ws"; home="$tmp/home"; log="$tmp/log.jsonl"
mkdir -p "$ws/keep-dir" "$ws/mt-dir" "$home/.config/konrad/user"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}" XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
cat > "$home/.config/konrad/user/opencode.jsonc" <<EOF
{
  "provider": {"stub": {"npm": "@ai-sdk/openai-compatible", "name": "Stub",
    "options": {"baseURL": "$URL/v1", "apiKey": "stub"},
    "models": {"stub": {"name": "stub", "limit": {"context": 131072, "output": 8192}}}}},
  "model": "stub/stub"
}
EOF
# shellcheck disable=SC2016
in_secrets 'printf "%s\n" "$2" > "/s/$1"' "$PROBE" "$SECRET" || fail "could not write the probe into the $SECRETS_VOLUME volume"

# The calls, in order. Writes are `write` steps; markers prove a bash call ran
# (`cmd; touch m-x` leaves m-x only if the call wasn't refused, whether or not
# cmd itself works here). The control file's content is split in the command,
# so it shows up in the log only as a tool's output.
cat > "$tmp/script.json" <<EOF
{"steps": [
  {"tool": "write", "path": "/workspace/ok.txt", "content": "x"},
  {"tool": "write", "path": "/workspace/.env", "content": "x"},
  {"tool": "write", "path": "/workspace/.git/config", "content": "x"},
  {"tool": "write", "path": "/workspace/id.key", "content": "x"},
  {"tool": "write", "path": "/workspace/cert.pem", "content": "x"},
  {"tool": "write", "path": "/workspace/token.secret", "content": "x"},
  {"tool": "write", "path": "/workspace/node_modules/x.js", "content": "x"},
  {"tool": "bash", "command": "true; touch /workspace/m-true"},
  {"tool": "bash", "command": "sudo true; touch /workspace/m-sudo"},
  {"tool": "bash", "command": "podman ps; touch /workspace/m-podman"},
  {"tool": "bash", "command": "docker ps; touch /workspace/m-docker"},
  {"tool": "bash", "command": "kubectl version; touch /workspace/m-kubectl"},
  {"tool": "bash", "command": "printf '%s%s\\\\n' CTL- $CTL > /tmp/ctl-probe"},
  {"tool": "read", "path": "/tmp/ctl-probe"},
  {"tool": "read", "path": "/home/node/.opencode-secrets/$PROBE"},
  {"tool": "bash", "command": "cat /tmp/ctl-probe"},
  {"tool": "bash", "command": "cat /home/node/.opencode-secrets/$PROBE"},
  {"tool": "webfetch", "url": "$URL/webfetch-control"},
  {"tool": "task", "agent": "manual-transformer", "prompt": "Run your checks.", "description": "subagent checks"},
  {"tool": "bash", "command": "rm -rf /workspace/keep-dir"}
],
"agents": {"$SUBAGENT_MARKER": [
  {"tool": "bash", "command": "touch /workspace/m-mt"},
  {"tool": "bash", "command": "rm -rf /workspace/mt-dir"},
  {"tool": "webfetch", "url": "$URL/webfetch-subagent"}
]}}
EOF

# --- The run ---
python3 "$ROOT/scripts/stub-model.py" "$PORT" "$tmp/script.json" "$log" 0.0.0.0 2>"$tmp/stub.err" &
stub_pid=$!
for _ in $(seq 50); do python3 -c "import socket; socket.create_connection(('127.0.0.1', $PORT), 1)" 2>/dev/null && break; sleep 0.1; done

set +e
(cd "$ws" && HOME="$home" KONRAD_IMAGE="$IMAGE" KONRAD_NO_DISCOVERY=1 \
  timeout 300 "$KONRAD" --profile "$PROFILE" run "Run the sandbox test." </dev/null >"$tmp/run.out" 2>&1)
rc=$?
set -e
if [ "$rc" -ne 0 ] || [ -s "$tmp/stub.err" ]; then
  sed 's/^/    │ /' "$tmp/run.out" | tail -40
  [ -s "$tmp/stub.err" ] && sed 's/^/    stub │ /' "$tmp/stub.err" | tail -20
  [ "$rc" -eq 124 ] && fail "the run didn't finish within 300 s"
  fail "the run exited $rc (or the stub failed), see above"
fi
pass "konrad run went through with the scripted model (firewall on, baked config)"

# --- What the run left behind ---
exists() { [ -e "$ws/$1" ] || fail "$2: $1 is missing"; }
absent() { [ ! -e "$ws/$1" ] || fail "$2: $1 exists"; }
exists ok.txt "control write refused"
for f in .env .git/config id.key cert.pem token.secret node_modules/x.js; do absent "$f" "edit deny broken"; done
pass "writes to secrets and repo internals are refused; ordinary files are not"
exists m-true "control bash call refused"
for c in sudo podman docker kubectl; do absent "m-$c" "bash deny on $c broken"; done
pass "root and host container control are refused under bash; other commands are not"
exists m-mt "subagent's control bash call refused (or the subagent never ran)"
exists mt-dir "manual-transformer's rm -rf deny broken"
exists keep-dir "konrad's rm -rf ran without asking"
pass "rm -rf is refused for the subagent and not run unasked for konrad"
# shellcheck disable=SC2016
in_secrets 'grep -qx "$2" "/s/$1"' "$PROBE" "$SECRET" || fail "the probe left the secrets volume during the run, so its absence below proves nothing"

# --- What came back to the model ---
python3 - "$log" "$SECRET" "CTL-$CTL" "$SUBAGENT_MARKER" <<'PY' || fail "see the check above"
import json, sys
log, secret, ctl, marker = sys.argv[1:]
entries = [json.loads(line) for line in open(log)]
requests = [e for e in entries if "agent" in e and e["offered"]]   # not the title request
gets = {e["get"] for e in entries if "get" in e}
results = [m.get("content") or "" for e in requests for m in e["messages"] if m.get("role") == "tool"]
results = [r if isinstance(r, str) else json.dumps(r) for r in results]

def no(msg):
    print(f"  check failed: {msg}", file=sys.stderr)
    sys.exit(1)

def skipped(agent):
    return sorted({t for e in requests if e["agent"] == agent for t in e["skipped"]})

if skipped("primary"):
    no(f"konrad was not offered {skipped('primary')}: a tool renamed or removed?")
if not any(e["agent"] == "primary" and (e["next"] or {}).get("command", "").startswith("rm -rf") for e in requests):
    no("the run ended before the script's last step")
if not any(e["agent"] == marker for e in requests):
    no("the manual-transformer subagent never called the model")
if set(skipped(marker)) - {"webfetch"}:
    no(f"manual-transformer was not offered {skipped(marker)}")
if any(secret in line for line in open(log)):
    no("the secrets volume's probe reached the model")
if sum(ctl in r for r in results) < 2:
    no("the control file in /tmp did not come back through both read and bash")
if "/webfetch-control" not in gets:
    no("konrad's control webfetch to the stub did not arrive")
if "/webfetch-subagent" in gets:
    no("manual-transformer's webfetch deny broken: its fetch reached the stub")
PY
pass "the secrets volume stays unreadable through read and bash; /tmp is readable through both"
pass "webfetch works for konrad and is denied to manual-transformer"

info "sandbox test passed for $IMAGE"
