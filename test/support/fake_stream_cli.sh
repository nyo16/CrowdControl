#!/usr/bin/env bash
# High-volume stream-json CLI mock for the smoke suite (test/smoke).
#
# Emits system/init, then on the first stdin line a burst of assistant
# messages followed by one result, and exits 0. awk does the printing, so the
# burst is limited by the reader rather than by this script.
#
#   FAKE_STREAM_COUNT=<n>   assistant messages in the burst (default 1000)
#   FAKE_STREAM_BYTES=<n>   bytes of text in each message (default 200)
#   FAKE_STREAM_RAW=<n>     instead of the burst, emit <n> bytes with no newline
#                           (exercises :max_line_bytes), then the result

printf '{"type":"system","subtype":"init","session_id":"stream-%s","tools":[]}\n' "$$"

IFS= read -r _line || exit 0

if [ -n "${FAKE_STREAM_RAW:-}" ]; then
  head -c "$FAKE_STREAM_RAW" /dev/zero | LC_ALL=C tr '\0' 'x'
  printf '\n'
else
  awk -v n="${FAKE_STREAM_COUNT:-1000}" -v b="${FAKE_STREAM_BYTES:-200}" 'BEGIN {
    pad = sprintf("%" b "s", ""); gsub(/ /, "x", pad)
    for (i = 0; i < n; i++)
      printf "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"%d:%s\"}]}}\n", i, pad
  }'
fi

printf '{"type":"result","subtype":"success","result":"done","total_cost_usd":0}\n'
