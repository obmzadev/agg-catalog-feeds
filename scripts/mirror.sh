#!/usr/bin/env bash
# Fetch, validate and stage the catalogue feeds.
#
# Env:
#   SOURCE_BASE    folder URL holding the plugin CSVs
#   EVENT_NAME     github.event_name (schedule | workflow_dispatch)
#   SCHEDULE       github.event.schedule (cron line that started this run)
#   FINAL_CRON     cron line of the day's last attempt
# Writes skipped / alert to $GITHUB_OUTPUT.
set -uo pipefail

SKIP_WINDOW_H=10     # a good refresh this recent means today's work is done
SOURCE_FRESH_H=12    # source file older than this = plugin has not regenerated yet
UA="OBM-Catalog-Mirror/1.0 (+https://github.com/obmzadev/agg-catalog-feeds)"
STAMP=docs/last-success.txt
OUT="${GITHUB_OUTPUT:-/dev/stdout}"

now=$(date -u +%s)
stamp=$(cat "$STAMP" 2>/dev/null || true)
last=$(date -u -d "${stamp:-1970-01-01}" +%s 2>/dev/null || echo 0)
recent=0
if (( now - last < SKIP_WINDOW_H * 3600 )); then recent=1; fi

if [[ "$EVENT_NAME" == "schedule" && "$recent" == 1 ]]; then
  echo "Already refreshed at $stamp - skipping this attempt"
  { echo "skipped=1"; echo "alert=0"; } >> "$OUT"
  exit 0
fi

# Describe a rejected response. The body is untrusted, so workflow commands are
# disabled while it prints. Cookies are left out because the log is public.
show_response() {
  local name=$1 token
  token="stop-$RANDOM$RANDOM$RANDOM"
  echo "--- Rejected response for $name ---"
  cat "tmp/$name.meta" 2>/dev/null
  echo "::stop-commands::$token"
  tr -d '\r' < "tmp/$name.headers" 2>/dev/null \
    | grep -iE '^(HTTP/|server:|content-type:|content-length:|last-modified:|location:|cache-control:|retry-after:|x-|cf-)' || true
  echo "First 600 bytes of body:"
  head -c 600 "tmp/$name" 2>/dev/null | tr -c '[:print:]\n' '.'
  echo
  echo "::$token::"
  echo "--- end ---"
}

mkdir -p docs tmp
critical_fail=0
source_fresh=0
# kind:filename:required(1)/optional(0)
for spec in "facebook:autotrader-facebook-catalog.csv:1" "tiktok:autotrader-tiktok-catalog.csv:0"; do
  IFS=: read -r kind name required <<< "$spec"
  rm -f "tmp/$name" "tmp/$name.headers" "tmp/$name.meta"
  ok=0
  if curl -sSL --fail-with-body --retry 3 --retry-delay 10 --max-time 90 -A "$UA" \
       -D "tmp/$name.headers" -o "tmp/$name" \
       -w 'status=%{http_code} type=%{content_type} bytes=%{size_download} server_ip=%{remote_ip} final_url=%{url_effective}\n' \
       "$SOURCE_BASE/$name" > "tmp/$name.meta"; then
    if python3 scripts/validate.py "$kind" "tmp/$name" "docs/$name"; then
      cp "tmp/$name" "docs/$name"; ok=1
    else
      echo "::warning::Validation failed for $name - keeping last published copy"
    fi
  else
    echo "::warning::Fetch failed for $name"
  fi

  if [[ "$ok" == 0 ]]; then
    show_response "$name"
    if [[ "$required" == 1 ]]; then critical_fail=1; fi
  elif [[ "$required" == 1 ]]; then
    modified=$(tr -d '\r' < "tmp/$name.headers" | sed -n 's/^last-modified: //Ip' | tail -1)
    # No Last-Modified header: treat as fresh rather than refetching all day.
    mod_s=$(date -u -d "${modified:-now}" +%s 2>/dev/null || echo "$now")
    echo "Source file last modified: ${modified:-unknown}"
    if (( now - mod_s < SOURCE_FRESH_H * 3600 )); then source_fresh=1; fi
  fi
done

date -u +"%Y-%m-%dT%H:%M:%SZ" > docs/last-checked.txt
if [[ "$critical_fail" == 0 ]]; then
  if [[ "$source_fresh" == 1 ]]; then
    cp docs/last-checked.txt "$STAMP"
  else
    echo "::warning::Published, but the source file is over ${SOURCE_FRESH_H}h old - a later attempt will check again"
  fi
fi

# Fail (and so email) only on a manual run or the day's last attempt.
alert=0
if [[ "$critical_fail" == 1 ]]; then
  if [[ "$EVENT_NAME" != "schedule" || "$SCHEDULE" == "$FINAL_CRON" ]]; then
    alert=1
  else
    echo "Facebook feed not refreshed; a later attempt today will retry"
  fi
fi
{ echo "skipped=0"; echo "alert=$alert"; } >> "$OUT"
