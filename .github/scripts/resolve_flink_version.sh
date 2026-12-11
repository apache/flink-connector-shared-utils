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

# Resolves the Flink version and binary URL for _resolve_flink_version.yml. Takes the inputs
# from the INPUT_* variables and writes the outputs to GITHUB_OUTPUT. The hosts can be
# overridden, which test_resolve_flink_version.sh uses.

set -euo pipefail

FLINK_DLCDN_BASE_URL="${FLINK_DLCDN_BASE_URL:-https://dlcdn.apache.org/flink}"
FLINK_DOWNLOADS_BASE_URL="${FLINK_DOWNLOADS_BASE_URL:-https://downloads.apache.org/flink}"
FLINK_ARCHIVE_BASE_URL="${FLINK_ARCHIVE_BASE_URL:-https://archive.apache.org/dist/flink}"
FLINK_NIGHTLY_BASE_URL="${FLINK_NIGHTLY_BASE_URL:-https://s3.amazonaws.com/flink-nightly}"
CURL_RETRY_MAX="${CURL_RETRY_MAX:-3}"
CURL_RETRY_DELAY="${CURL_RETRY_DELAY:-5}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-20}"
CURL_PROBE_MAX_TIME="${CURL_PROBE_MAX_TIME:-30}"

extract_minor_versions() {
  local html_file="$1"
  local minor="$2"
  awk -v minor="$minor" '
    {
      line = $0
      while (match(line, /href="flink-[0-9]+\.[0-9]+\.[0-9]+\/"/)) {
        token = substr(line, RSTART + 12, RLENGTH - 14)
        n = split(token, parts, ".")
        if (n == 3 && (parts[1] "." parts[2]) == minor) {
          print parts[3] " " token
        }
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "$html_file" | sort -k1,1nr -u | awk '{print $2}'
}

probe_http_code() {
  local url="$1"
  local attempt=1
  local max_attempts=$((CURL_RETRY_MAX + 1))
  local code="000"
  local rc=0
  while [[ "$attempt" -le "$max_attempts" ]]; do
    code=$(curl -sS -I -L -o /dev/null -w '%{http_code}' \
      --connect-timeout "$CURL_CONNECT_TIMEOUT" \
      --max-time "$CURL_PROBE_MAX_TIME" \
      "$url" 2>/dev/null) && rc=0 || rc=$?
    code="${code:-000}"
    if [[ "$rc" -eq 0 ]] && [[ "$code" == "200" || "$code" == "206" || "$code" == "404" || "$code" == "403" ]]; then
      echo "$code"
      return 0
    fi
    if [[ "$attempt" -lt "$max_attempts" ]]; then
      local wait_s=$((CURL_RETRY_DELAY * attempt))
      echo "Transient HTTP ${code} (curl exit ${rc}) probing ${url} (attempt ${attempt}/${max_attempts}); retrying in ${wait_s}s..." >&2
      sleep "$wait_s"
    fi
    attempt=$((attempt + 1))
  done
  echo "Giving up on ${url} after ${max_attempts} attempts (HTTP ${code}, curl exit ${rc})." >&2
  echo "$code"
  return 0
}

fetch_file_with_retry() {
  local url="$1"
  local dest="$2"
  local attempt=1
  local max_attempts=$((CURL_RETRY_MAX + 1))
  local code="000"
  local rc=0
  while [[ "$attempt" -le "$max_attempts" ]]; do
    code=$(curl -sS -L -o "$dest" -w '%{http_code}' \
      --connect-timeout "$CURL_CONNECT_TIMEOUT" \
      --max-time "$CURL_PROBE_MAX_TIME" \
      "$url" 2>/dev/null) && rc=0 || rc=$?
    code="${code:-000}"
    if [[ "$rc" -eq 0 ]] && [[ "$code" == "200" || "$code" == "206" ]]; then
      echo "$code"
      return 0
    fi
    if [[ "$code" == "404" || "$code" == "403" ]]; then
      rm -f "$dest"
      echo "$code"
      return 1
    fi
    if [[ "$attempt" -lt "$max_attempts" ]]; then
      local wait_s=$((CURL_RETRY_DELAY * attempt))
      echo "Transient HTTP ${code} (curl exit ${rc}) fetching ${url} (attempt ${attempt}/${max_attempts}); retrying in ${wait_s}s..." >&2
      sleep "$wait_s"
    fi
    attempt=$((attempt + 1))
  done
  echo "Giving up on ${url} after ${max_attempts} attempts (HTTP ${code}, curl exit ${rc})." >&2
  rm -f "$dest"
  echo "$code"
  return 1
}

binary_path() {
  echo "flink-$1/flink-$1-bin-scala_2.12.tgz"
}

# Sets the versions array to the releases of $minor in a release index, newest first, from
# patch $min_patch on, and latest_known to the newest release of $minor if it isn't set yet.
read_versions() {
  local index="$1"
  local ver
  versions=()
  while IFS= read -r ver; do
    [[ -z "$ver" ]] && continue
    if [[ -z "$latest_known" ]]; then
      latest_known="$ver"
    fi
    if [[ "${ver##*.}" -ge "$min_patch" ]]; then
      versions+=("$ver")
    fi
  done < <(extract_minor_versions "$index" "$minor")
}

# Sets found_version to the first of the given versions whose binary is on the host. Any probe
# result other than found or 404 fails the job, so that a host outage never resolves to an
# older release.
find_binary() {
  local base_url="$1"
  local host="$2"
  local on_error="$3"
  shift 3
  local cand code
  found_version=""
  for cand in "$@"; do
    code=$(probe_http_code "${base_url}/$(binary_path "$cand")")
    if [[ "$code" == "200" || "$code" == "206" ]]; then
      found_version="$cand"
      return 0
    elif [[ "$code" != "404" ]]; then
      echo "::error::Could not probe ${host} for Flink ${cand} (HTTP ${code})${on_error}."
      exit 1
    fi
    echo "${host} has no binary for Flink ${cand} (HTTP 404)."
  done
}

use_dlcdn() {
  resolved_version="$1"
  binary_url="${FLINK_DLCDN_BASE_URL}/$(binary_path "$1")"
  checksum_url="${FLINK_DOWNLOADS_BASE_URL}/$(binary_path "$1").sha512"
  source_host="dlcdn.apache.org"
}

use_archive() {
  resolved_version="$1"
  binary_url="${FLINK_ARCHIVE_BASE_URL}/$(binary_path "$1")"
  checksum_url="${binary_url}.sha512"
  source_host="archive.apache.org"
}

NO_ARCHIVE_FALLBACK="; refusing to fall back to archive.apache.org"

resolved_version=""
binary_url=""
checksum_url=""
checksum_mode="strict"
source_host=""
cache_binary="true"
cache_key=""
cache_restore_key=""
resolution_reason=""

echo "Requested Flink version: ${INPUT_FLINK_VERSION}"

if [[ -n "$INPUT_FLINK_URL" ]]; then
  resolved_version="$INPUT_FLINK_VERSION"
  binary_url="$INPUT_FLINK_URL"
  checksum_url="${INPUT_FLINK_URL}.sha512"
  checksum_mode="best_effort"
  custom_host=$(printf '%s' "$INPUT_FLINK_URL" | sed -E 's|^https?://([^/]+).*|\1|')
  source_host="${custom_host} (custom flink_url)"
  if [[ "$INPUT_CACHE_FLINK_BINARY" == "true" ]]; then
    cache_binary="true"
    cache_key="$INPUT_FLINK_URL"
  else
    cache_binary="false"
  fi
  resolution_reason="custom flink_url, resolution skipped"
elif [[ "$INPUT_FLINK_VERSION" == *-SNAPSHOT ]]; then
  resolved_version="$INPUT_FLINK_VERSION"
  binary_url="${FLINK_NIGHTLY_BASE_URL}/flink-${resolved_version}-bin-scala_2.12.tgz"
  checksum_url="${binary_url}.sha512"
  checksum_mode="strict"
  source_host="s3.amazonaws.com/flink-nightly"
  cache_binary="false"
  resolution_reason="SNAPSHOT passthrough (uncached)"
else
  if [[ "$INPUT_PIN_EXACT" == "true" ]] || [[ ! "$INPUT_FLINK_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    if [[ "$INPUT_PIN_EXACT" == "true" ]] && [[ "$INPUT_FLINK_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
      echo "::error::pin_exact_flink_version=true requires a full version with patch number (got '${INPUT_FLINK_VERSION}')."
      exit 1
    fi
    resolved_version="$INPUT_FLINK_VERSION"
    if [[ "$INPUT_LOCATE_BINARY" == "true" ]]; then
      find_binary "$FLINK_DLCDN_BASE_URL" "dlcdn.apache.org" "$NO_ARCHIVE_FALLBACK" "$resolved_version"
      if [[ -n "$found_version" ]]; then
        use_dlcdn "$found_version"
      else
        find_binary "$FLINK_ARCHIVE_BASE_URL" "archive.apache.org" "" "$resolved_version"
        if [[ -z "$found_version" ]]; then
          echo "::error::Flink binary $(basename "$(binary_path "$resolved_version")") not found on dlcdn.apache.org or archive.apache.org."
          exit 1
        fi
        use_archive "$found_version"
      fi
    fi
    if [[ "$INPUT_PIN_EXACT" == "true" ]]; then
      resolution_reason="pin_exact_flink_version=true"
    else
      resolution_reason="non-semver passthrough"
    fi
  else
    if [[ "$INPUT_FLINK_VERSION" =~ ^([0-9]+\.[0-9]+)\.([0-9]+)$ ]]; then
      minor="${BASH_REMATCH[1]}"
      min_patch="${BASH_REMATCH[2]}"
    else
      minor="$INPUT_FLINK_VERSION"
      min_patch="0"
    fi

    list_dir=$(mktemp -d)
    trap 'rm -rf "$list_dir"' EXIT
    latest_known=""

    dlcdn_index="${list_dir}/dlcdn.html"
    dl_idx_code=""
    if ! dl_idx_code=$(fetch_file_with_retry "${FLINK_DLCDN_BASE_URL}/" "$dlcdn_index"); then
      echo "::error::Failed to list Flink releases from ${FLINK_DLCDN_BASE_URL}/ (HTTP ${dl_idx_code})${NO_ARCHIVE_FALLBACK}."
      exit 1
    fi
    read_versions "$dlcdn_index"
    find_binary "$FLINK_DLCDN_BASE_URL" "dlcdn.apache.org" "$NO_ARCHIVE_FALLBACK" "${versions[@]}"
    if [[ -n "$found_version" ]]; then
      use_dlcdn "$found_version"
      resolution_reason="latest on dlcdn.apache.org"
    else
      echo "No ${minor}.x (>= ${minor}.${min_patch}) binary on dlcdn.apache.org; checking archive.apache.org"
      archive_index="${list_dir}/archive.html"
      arch_idx_code=""
      if ! arch_idx_code=$(fetch_file_with_retry "${FLINK_ARCHIVE_BASE_URL}/" "$archive_index"); then
        echo "::error::Failed to list Flink releases from ${FLINK_ARCHIVE_BASE_URL}/ (HTTP ${arch_idx_code})."
        exit 1
      fi
      read_versions "$archive_index"
      find_binary "$FLINK_ARCHIVE_BASE_URL" "archive.apache.org" "" "${versions[@]}"
      if [[ -n "$found_version" ]]; then
        use_archive "$found_version"
        resolution_reason="EOL minor fallback (archive.apache.org)"
        echo "::warning::Flink minor line ${minor} is no longer on dlcdn.apache.org; using ${resolved_version} from archive.apache.org."
      fi
    fi

    if [[ -z "$resolved_version" ]]; then
      if [[ -n "$latest_known" ]]; then
        echo "::error::No released Flink version >= ${INPUT_FLINK_VERSION} found in minor line ${minor} (latest available: ${latest_known}). Refusing to downgrade."
      else
        echo "::error::Failed to resolve Flink ${INPUT_FLINK_VERSION}. Hosts tried: dlcdn.apache.org (no ${minor}.x binary), archive.apache.org (no ${minor}.x binary)."
      fi
      exit 1
    fi
  fi
  cache_binary="true"
  cache_key="flink-binary-v1-${resolved_version}-scala_2.12"
  cache_restore_key="${FLINK_DLCDN_BASE_URL}/$(binary_path "$resolved_version")"
fi

echo "Resolved Flink version: ${resolved_version} (${resolution_reason})"
if [[ -n "$binary_url" ]]; then
  echo "Binary URL: ${binary_url} (host=${source_host}, caching=${cache_binary})"
fi

{
  echo "resolved_version=${resolved_version}"
  echo "binary_url=${binary_url}"
  echo "checksum_url=${checksum_url}"
  echo "checksum_mode=${checksum_mode}"
  echo "source_host=${source_host}"
  echo "cache_binary=${cache_binary}"
  echo "cache_key=${cache_key}"
  echo "cache_restore_key=${cache_restore_key}"
  echo "resolution_reason=${resolution_reason}"
} >> "${GITHUB_OUTPUT}"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### Flink Version Resolution"
    echo "| Requested | Resolved | Resolution |"
    echo "| :--- | :--- | :--- |"
    echo "| \`${INPUT_FLINK_VERSION}\` | \`${resolved_version}\` | ${resolution_reason} |"
  } >> "${GITHUB_STEP_SUMMARY}"
fi
