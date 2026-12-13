#!/bin/bash
# Tests two things in scripts/drive-backup.sh's stall watchdog:
#
#   1. The stall-detection accounting: given a sequence of observed
#      byte/check counts, does the STALLED_FOR counter correctly reset on
#      progress and correctly accumulate (and eventually trip) when NEITHER
#      count changes?
#   2. What happens after a stall trips: is the run retried, failed as a
#      dead destination drive, or failed as a dead source connection? The
#      three need different handling and different error mails, and getting
#      the order of the tests wrong would retry things that must not be
#      retried.
set -e
cd "$(dirname "${BASH_SOURCE[0]}")"
. ./assert.sh

# Mirrors the accounting in scripts/drive-backup.sh's watchdog loop body.
step() {
  local current_bytes="$1"
  local current_checks="$2"
  CURRENT_BYTES=${current_bytes:-$LAST_BYTES}
  CURRENT_CHECKS=${current_checks:-$LAST_CHECKS}
  if [ "$CURRENT_BYTES" = "$LAST_BYTES" ] && [ "$CURRENT_CHECKS" = "$LAST_CHECKS" ]; then
    STALLED_FOR=$(( STALLED_FOR + STALL_CHECK_INTERVAL ))
  else
    STALLED_FOR=0
  fi
  LAST_BYTES="$CURRENT_BYTES"
  LAST_CHECKS="$CURRENT_CHECKS"
}

STALL_CHECK_INTERVAL=60
STALL_MINUTES=3
STALL_SECONDS=$(( STALL_MINUTES * 60 ))

# A real, progressing transfer: bytes keep growing, must never trip.
LAST_BYTES=-1; LAST_CHECKS=-1
STALLED_FOR=0
MAX_STALLED_SEEN=0
for bytes in 1000 5000 12000 20000 31000; do
  step "$bytes" 0
  [ "$STALLED_FOR" -gt "$MAX_STALLED_SEEN" ] && MAX_STALLED_SEEN=$STALLED_FOR
done
assert_eq "$([ "$MAX_STALLED_SEEN" -lt "$STALL_SECONDS" ] && echo yes || echo no)" "yes" "a continuously progressing transfer is never flagged as stalled"

# A genuinely stalled transfer: identical byte AND check count on every
# check. Must trip once STALLED_FOR reaches STALL_SECONDS (3 checks at
# 60s = 180s = STALL_SECONDS).
LAST_BYTES=-1; LAST_CHECKS=-1
STALLED_FOR=0
step "50000" "10"   # first observation, always counts as "changed" from -1
TRIPPED=no
for _ in 1 2 3; do
  step "50000" "10"  # unchanged on both counters
  [ "$STALLED_FOR" -ge "$STALL_SECONDS" ] && TRIPPED=yes
done
assert_eq "$TRIPPED" "yes" "a transfer stuck at the same byte AND check count trips the stall threshold"

# A brief plateau that then resumes must NOT trip (progress resets the counter).
LAST_BYTES=-1; LAST_CHECKS=-1
STALLED_FOR=0
step "1000" "0"
step "1000" "0"   # one stalled check (60s)
step "2000" "0"   # byte progress again - resets STALLED_FOR to 0
assert_eq "$([ "$STALLED_FOR" -ge "$STALL_SECONDS" ] && echo yes || echo no)" "no" "a brief plateau followed by renewed byte progress does not trip the stall threshold"

# Regression test for a real false positive seen in production: after the
# actual data transfer finishes (bytes stop changing - nothing left to
# transfer), rclone can spend a long time purely verifying already-copied
# files against a very large library. "checks" keeps advancing the whole
# time even though "bytes" is flat. This must NOT be flagged as stalled.
LAST_BYTES=-1; LAST_CHECKS=-1
STALLED_FOR=0
step "342491291601" "100000"  # data transfer just completed
MAX_STALLED_SEEN=0
for checks in 105000 112000 121817 125177 130500; do
  step "342491291601" "$checks"  # bytes flat, checks still climbing
  [ "$STALLED_FOR" -gt "$MAX_STALLED_SEEN" ] && MAX_STALLED_SEEN=$STALLED_FOR
done
assert_eq "$([ "$MAX_STALLED_SEEN" -lt "$STALL_SECONDS" ] && echo yes || echo no)" "yes" "a post-transfer verification pass with advancing checks (but flat bytes) is never flagged as stalled"

# Static regression guard for a real production incident: the curl call
# that fetches /core/stats MUST fall back with "|| true". Without it, a
# single failed connection attempt (curl exit 7) kills the entire script
# instantly and silently under `set -e` - no error mail, no log line. This
# happened for real: a run finished 2.5h of verification work and simply
# vanished, because this exact line was missing "|| true" when the
# checks-tracking feature was first added.
SCRIPT=../scripts/drive-backup.sh
STATS_LINE=$(grep -n 'STATS_JSON=\$(curl' "$SCRIPT")
assert_eq "$(echo "$STATS_LINE" | grep -c '|| true')" "1" "the /core/stats curl call in $SCRIPT falls back with '|| true' (a failed request must not kill the whole script)"

# --------------------------------------------------------------------
# Part 2: what happens after a stall trips.
# --------------------------------------------------------------------
# Mirrors the classification in scripts/drive-backup.sh after the watchdog
# loop ends. Arguments are the four facts the script has at that point;
# "retry" means the outer loop goes round again.
classify() {  # classify <rclone_ok> <was_killed> <dest_intact> <attempt> <attempts>
  local rclone_ok="$1" was_killed="$2" dest_intact="$3" attempt="$4" attempts="$5"
  if [ "$rclone_ok" = yes ]; then
    echo ok
  elif [ "$was_killed" -ne 1 ]; then
    echo failed
  elif [ "$dest_intact" != yes ]; then
    echo stalled_destination
  elif [ "$attempt" -ge "$attempts" ]; then
    echo stalled_source
  else
    echo retry
  fi
}

assert_eq "$(classify yes 0 yes 1 2)" "ok" "a run that simply succeeds is reported as success"

# Ordering guard. A non-stall failure (expired token, bad flag, no network
# at all) must NOT be retried just because the pool happens to be healthy
# and an attempt is left - it would fail again the same way, and the
# second failure would delay the mail by another STALL_MINUTES.
assert_eq "$(classify no 0 yes 1 2)" "failed" "a non-stall failure is never retried, even with the pool intact and an attempt left"

# The reason this watchdog exists in the first place: a destination drive
# that vanished mid-write. rclone would hang again immediately on the same
# dead drive, so this must never be retried however many attempts remain.
assert_eq "$(classify no 1 no 1 2)" "stalled_destination" "a stall with a missing pool/marker is not retried - rclone would hang again on the same dead drive"
assert_eq "$(classify no 1 no 1 9)" "stalled_destination" "a missing pool/marker still wins over a large retry budget"

# A stall with an intact pool is a source-side stall. Retry while a budget
# remains, then report it as what it is - not as a disk problem.
assert_eq "$(classify no 1 yes 1 2)" "retry" "a stall with an intact pool and an attempt left is retried"
assert_eq "$(classify no 1 yes 2 2)" "stalled_source" "a stall with an intact pool and no attempt left is reported as a source-side stall"

# STALL_RETRIES=0 must restore exactly the old behaviour: fail on the
# first stall, no restart.
assert_eq "$(classify no 1 yes 1 1)" "stalled_source" "STALL_RETRIES=0 (one attempt) fails on the first stall, as before"

# The loop must terminate. Worst case - every attempt stalls with an
# intact pool - it runs exactly SYNC_ATTEMPTS times and then stops.
run_loop() {  # run_loop <attempts> <outcome-of-every-attempt...> -> "<attempts used>|<outcome>"
  local attempts="$1"; shift
  local attempt=0 outcome=
  while [ -z "$outcome" ]; do
    attempt=$(( attempt + 1 ))
    [ "$attempt" -gt 50 ] && { echo "RUNAWAY|$attempt"; return; }
    local verdict
    verdict=$(classify "$1" 1 yes "$attempt" "$attempts")
    [ "$#" -gt 1 ] && shift
    [ "$verdict" = retry ] || outcome="$verdict"
  done
  echo "$attempt|$outcome"
}

assert_eq "$(run_loop 2 no)" "2|stalled_source" "a run where every attempt stalls uses exactly its attempt budget and then gives up"
assert_eq "$(run_loop 1 no)" "1|stalled_source" "with no retries configured the loop makes exactly one attempt"
assert_eq "$(run_loop 4 no)" "4|stalled_source" "a larger retry budget is honoured exactly, and the loop still terminates"
assert_eq "$(run_loop 3 no yes)" "2|ok" "a run that stalls once and then succeeds is a success, not a failure"

# --------------------------------------------------------------------
# Static guards on the script itself. The logic above is a mirror; these
# check that the real script still has the shape the mirror assumes.
# --------------------------------------------------------------------
assert_eq "$(grep -c '^destination_intact() {' "$SCRIPT")" "1" "$SCRIPT defines destination_intact()"
assert_eq "$(grep -c 'elif ! destination_intact; then' "$SCRIPT")" "1" "the post-stall classification actually re-checks the destination"
assert_eq "$(grep -c 'mountpoint -q "\$POOL" && \[ -f "\$DISK1_MARKER" \] && \[ -f "\$DISK2_MARKER" \]' "$SCRIPT")" "1" "destination_intact() checks the pool AND both disk markers, like the mount check in step 1"

# The retry must be bounded, or a permanently stalling source would loop
# until somebody notices - with no mail, because fail() is never reached.
assert_eq "$(grep -c 'SYNC_ATTEMPTS=\$(( STALL_RETRIES + 1 ))' "$SCRIPT")" "1" "the attempt budget is derived from STALL_RETRIES"
assert_eq "$(grep -c '\[ "\$SYNC_ATTEMPT" -ge "\$SYNC_ATTEMPTS" \]' "$SCRIPT")" "1" "the retry loop is bounded by the attempt budget"

# Order guard: the "not a stall" test must come before the destination
# test, so an ordinary rclone failure can never be reported as a disk
# problem or retried.
KILLED_LINE=$(grep -n 'elif \[ "\$WAS_KILLED_FOR_STALL" -ne 1 \]; then' "$SCRIPT" | cut -d: -f1)
DEST_LINE=$(grep -n 'elif ! destination_intact; then' "$SCRIPT" | cut -d: -f1)
assert_eq "$([ -n "$KILLED_LINE" ] && [ -n "$DEST_LINE" ] && [ "$KILLED_LINE" -lt "$DEST_LINE" ] && echo yes || echo no)" "yes" "the non-stall test precedes the destination test, so a plain failure is never mistaken for a disk fault"

# Which mail says what. The drive-seating advice is right in the two mails
# that really are about a missing pool - the mount check in step 1, and a
# stall where the pool turned out to be gone - and wrong in the mail for a
# source-side stall. Sending it there is the actual defect this change
# fixes: a run was killed on a completely healthy pool and the mail told
# its reader to go check that both drives were firmly seated.
assert_eq "$(grep -c 'stalled_source)' "$SCRIPT")" "1" "a source-side stall has its own mail, separate from the disk-failure one"
SOURCE_MAIL=$(sed -n '/^  stalled_source)/,/^    ;;/p' "$SCRIPT")
DEST_MAIL=$(sed -n '/^  stalled_destination)/,/^    ;;/p' "$SCRIPT")
assert_eq "$(printf '%s\n' "$SOURCE_MAIL" | grep -c 'firmly seated\|lsblk')" "0" "the source-side stall mail does not send its reader to the drive hardware"
assert_eq "$(printf '%s\n' "$SOURCE_MAIL" | grep -c 'NOT a disk problem')" "1" "the source-side stall mail says plainly that this is not a disk problem"
assert_eq "$(printf '%s\n' "$DEST_MAIL" | grep -c 'firmly seated')" "1" "the missing-pool stall mail does still send its reader to the drive hardware"


assert_summary
