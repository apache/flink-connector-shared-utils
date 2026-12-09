#!/usr/bin/env bash
################################################################################
#  Licensed to the Apache Software Foundation (ASF) under one
#  or more contributor license agreements.  See the NOTICE file
#  distributed with this work for additional information
#  regarding copyright ownership.  The ASF licenses this file
#  to you under the Apache License, Version 2.0 (the
#  "License"); you may not use this file except in compliance
#  with the License.  You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
# limitations under the License.
################################################################################

# Tests resolve_flink_version.sh against a local server that stands in for dlcdn.apache.org and
# archive.apache.org. A file <path>.status makes the server answer <path> with that HTTP status.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
resolver="${script_dir}/resolve_flink_version.sh"
work=$(mktemp -d)
server_pid=""
cleanup() {
  [[ -n "$server_pid" ]] && kill "$server_pid" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

release() {
  local host="$1" version="$2" status="${3:-}"
  mkdir -p "${work}/${host}/flink-${version}"
  if [[ -z "$status" ]]; then
    touch "${work}/${host}/flink-${version}/flink-${version}-bin-scala_2.12.tgz"
  elif [[ "$status" != "404" ]]; then
    echo "$status" > "${work}/${host}/flink-${version}/flink-${version}-bin-scala_2.12.tgz.status"
  fi
}

release dlcdn 2.3.0
release dlcdn 2.3.1
release dlcdn 2.3.2 404
release dlcdn 2.2.5 500
release archive 1.16.0
release archive 1.16.3
release archive 1.17.2 500

python3 - "$work" > "${work}/port" <<'EOF' &
import http.server, os, sys

root = sys.argv[1]

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=root, **kwargs)

    def send_head(self):
        status_file = self.translate_path(self.path) + ".status"
        if os.path.exists(status_file):
            with open(status_file) as f:
                self.send_response(int(f.read()))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return None
        return super().send_head()

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
EOF
server_pid=$!
for _ in $(seq 1 50); do
  [[ -s "${work}/port" ]] && break
  sleep 0.1
done
base="http://127.0.0.1:$(cat "${work}/port")"

failures=0

# check <name> <flink_version> <pin_exact> <flink_url> <cache> <locate> <exit> [expected...]
# Each expected is an output line such as resolved_version=2.3.1, or log:<text> for a log line
# that contains <text>.
check() {
  local name="$1" exit_expected="$7"
  local out="${work}/${name}.out" log="${work}/${name}.log" rc=0 expected
  : > "$out"
  INPUT_FLINK_VERSION="$2" INPUT_PIN_EXACT="$3" INPUT_FLINK_URL="$4" \
    INPUT_CACHE_FLINK_BINARY="$5" INPUT_LOCATE_BINARY="$6" \
    FLINK_DLCDN_BASE_URL="${DLCDN:-${base}/dlcdn}" FLINK_DOWNLOADS_BASE_URL="${base}/downloads" \
    FLINK_ARCHIVE_BASE_URL="${base}/archive" FLINK_NIGHTLY_BASE_URL="${base}/nightly" \
    CURL_RETRY_MAX=0 GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY="" \
    bash "$resolver" > "$log" 2>&1 || rc=$?
  shift 7
  local ok=true
  [[ "$rc" == "$exit_expected" ]] || ok=false
  for expected in "$@"; do
    if [[ "$expected" == log:* ]]; then
      grep -q -F -- "${expected#log:}" "$log" || ok=false
    else
      grep -q -x -F -- "$expected" "$out" || ok=false
    fi
  done
  if [[ "$ok" == "true" ]]; then
    echo "PASS ${name}"
  else
    echo "FAIL ${name}: exit ${rc}, expected ${exit_expected} and $*"
    sed 's/^/    /' "$log" "$out"
    failures=$((failures + 1))
  fi
}

check latest_patch 2.3 false "" true true 0 \
  "resolved_version=2.3.1" "source_host=dlcdn.apache.org" \
  "binary_url=${base}/dlcdn/flink-2.3.1/flink-2.3.1-bin-scala_2.12.tgz" \
  "checksum_url=${base}/downloads/flink-2.3.1/flink-2.3.1-bin-scala_2.12.tgz.sha512" \
  "cache_key=flink-binary-v1-2.3.1-scala_2.12" "resolution_reason=latest on dlcdn.apache.org"
check minimum_patch 2.3.1 false "" true true 0 "resolved_version=2.3.1"
check no_downgrade 2.3.3 false "" true true 1 "log:(latest available: 2.3.2). Refusing to downgrade."
check dlcdn_error_no_fallback 2.2 false "" true true 1 \
  "log:Could not probe dlcdn.apache.org for Flink 2.2.5 (HTTP 500); refusing to fall back"
check eol_minor_on_archive 1.16 false "" true true 0 \
  "resolved_version=1.16.3" "source_host=archive.apache.org" \
  "checksum_url=${base}/archive/flink-1.16.3/flink-1.16.3-bin-scala_2.12.tgz.sha512" \
  "resolution_reason=EOL minor fallback (archive.apache.org)"
check archive_error 1.17 false "" true true 1 "log:Could not probe archive.apache.org for Flink 1.17.2 (HTTP 500)."
check unknown_minor 3.0 false "" true true 1 "log:Failed to resolve Flink 3.0."
DLCDN="${base}/missing" check dlcdn_index_unavailable 2.3 false "" true true 1 "log:Failed to list Flink releases from ${base}/missing/ (HTTP 404)"
check pinned_on_dlcdn 2.3.0 true "" true true 0 \
  "resolved_version=2.3.0" "source_host=dlcdn.apache.org" "resolution_reason=pin_exact_flink_version=true"
check pinned_on_archive 1.16.0 true "" true true 0 \
  "resolved_version=1.16.0" "source_host=archive.apache.org"
check pinned_missing 2.3.5 true "" true true 1 "log:not found on dlcdn.apache.org or archive.apache.org."
check pinned_dlcdn_error 2.2.5 true "" true true 1 "log:Could not probe dlcdn.apache.org for Flink 2.2.5 (HTTP 500)"
check pinned_without_patch 2.3 true "" true true 1 "log:requires a full version with patch number"
check pinned_not_located 2.3.5 true "" true false 0 \
  "resolved_version=2.3.5" "binary_url=" "cache_key=flink-binary-v1-2.3.5-scala_2.12"
check non_semver 2.0-preview1 false "" true false 0 \
  "resolved_version=2.0-preview1" "resolution_reason=non-semver passthrough"
check snapshot 2.3-SNAPSHOT false "" true true 0 \
  "binary_url=${base}/nightly/flink-2.3-SNAPSHOT-bin-scala_2.12.tgz" "cache_binary=false"
check custom_url_cached 2.3.0 false "https://example.org/f.tgz" true true 0 \
  "binary_url=https://example.org/f.tgz" "checksum_mode=best_effort" "cache_key=https://example.org/f.tgz"
check custom_url_uncached 2.3.0 false "https://example.org/f.tgz" false true 0 "cache_binary=false"

if [[ "$failures" -gt 0 ]]; then
  echo "${failures} test(s) failed"
  exit 1
fi
