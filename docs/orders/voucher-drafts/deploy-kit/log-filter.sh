# Sourced by postcheck.sh and test-kit-offline.sh. Removes from an app log (stdin -> stdout) ONLY the gateway retries that RECOVERED
# (src/lib/supabase/transient-retry.ts): they contain " 503 " but the request succeeded, so they are not a 5xx of the release.
# Only the exact message is removed, in its one-line form or in the five-line form Node uses when the operation name is long.
# Anything else, including `recovered: false`, extra fields or a truncated / interleaved block, is passed through and still counted.
drop_recovered_gateway_retries() {
  awk -v q="'" '
    function flush(   i) { for (i = 1; i <= n; i++) print buf[i]; n = 0 }
    BEGIN {
      head = "^\\[gateway-retry\\] 503 retried \\{"
      op = "operation: " q "[A-Za-z0-9_.:-]+" q ","
      one = head " " op " retries: [0-9]+, recovered: true \\}$"
      want[2] = "^  " op "$"; want[3] = "^  retries: [0-9]+,$"; want[4] = "^  recovered: true$"; want[5] = "^\\}$"
    }
    n > 0 { if ($0 ~ want[n + 1]) { buf[++n] = $0; if (n == 5) n = 0; next } flush() }
    $0 ~ one { next }
    $0 ~ (head "$") { buf[++n] = $0; next }
    { print }
    END { flush() }
  '
}
