#!/bin/sh
# Send a real test message through the relay to the addresses you name, and
# report what each receiving MX answered.
#
#   ./test-email.sh someone@example.com [other@example.com ...]
#
# Run from this directory against the running stack. It sends as the address the
# relay is configured for (SENTRY_SERVER_EMAIL in .env), so it also proves the
# sender allow-list accepts real traffic. Nothing is written to the database.
#
# Delivery results are read from the relay's mainlog: that is where exim writes
# them, not the container's stdout.
#
# Exit code is the number of addresses that were not accepted.
set -eu

DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cd "$DIR"

LOG=/var/log/exim4/mainlog

dc() { docker compose "$@"; }
inrelay() { dc exec -T smtp "$@"; }

# mainlog lines this run added, without exim's cosmetic macro warning.
newlog() {
  inrelay sh -c "tail -n +$(($1 + 1)) $LOG" 2>/dev/null \
    | grep -v 'exim user lost privilege for using -D option' || true
}

# exim prefixes each line with "date host process"; drop it for display.
strip_prefix() { sed 's/^[^ ]* [^ ]* [^ ]* //'; }
indent() { sed 's/^/             /'; }

# verdict TYPE ADDRESS < log — the last line exim wrote for this outcome,
# e.g. "=> " delivered, "** " refused, "== " deferred.
verdict() {
  grep "$1 $2" | tail -1 | strip_prefix | indent
}

reported() { printf '%s\n' "$NEW" | grep -q "$1 $2"; }

send() {
  inrelay exim -C /etc/exim4/ipv4-only.conf -DRELAY_SENDERS="$SENDER" \
     -f "$SENDER" -t >/dev/null 2>&1 <<EOF
From: $SENDER
To: $1
Subject: [$TAG] error tracking relay test
Date: $(date -R)
Message-Id: <$TAG.$1@$DOMAIN>

This message was sent by test-email.sh to check that the error tracking relay
can deliver mail to $1.

If you received it, delivery works.
EOF
}

if [ $# -eq 0 ]; then
  echo "usage: $0 recipient@example.com [recipient@example.com ...]" >&2
  exit 2
fi

SENDER=$(sed -n 's/^SENTRY_SERVER_EMAIL *= *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' .env | head -1 || true)
if [ -z "$SENDER" ]; then
  echo "SENTRY_SERVER_EMAIL is not set in $DIR/.env; the relay has nothing to send as." >&2
  exit 2
fi
if ! dc ps --status running --format '{{.Service}}' 2>/dev/null | grep -qx smtp; then
  echo "the smtp service is not running; start the stack first." >&2
  exit 2
fi

DOMAIN=${SENDER#*@}
TAG="probe-$$-$(date -u +%Y%m%d%H%M%S)"
BEFORE=$(inrelay sh -c "wc -l < $LOG" 2>/dev/null | tr -d ' ' || true)
BEFORE=${BEFORE:-0}

echo "From:     $SENDER"
echo "Reply-Id: <$TAG@$DOMAIN>"
echo "To:       $*"
echo

for RCPT in "$@"; do
  send "$RCPT"
done

# Delivery runs in a child process and takes as long as the receiving MX needs:
# poll for one verdict per address rather than guessing a wait.
i=0
while [ "$i" -lt 90 ]; do
  NEW=$(newlog "$BEFORE")
  DONE=0
  for RCPT in "$@"; do
    if reported '=>' "$RCPT" || reported '\*\*' "$RCPT" || reported '==' "$RCPT"; then
      DONE=$((DONE + 1))
    fi
  done
  if [ "$DONE" -eq $# ]; then break; fi
  i=$((i + 1))
  sleep 2
done
NEW=$(newlog "$BEFORE")

echo "== results =="
BAD=0
for RCPT in "$@"; do
  if reported '=>' "$RCPT"; then
    printf '  delivered  %s\n' "$RCPT"
    printf '%s\n' "$NEW" | verdict '=>' "$RCPT"
  elif reported '\*\*' "$RCPT"; then
    printf '  REFUSED    %s\n' "$RCPT"
    printf '%s\n' "$NEW" | verdict '\*\*' "$RCPT"
    BAD=$((BAD + 1))
  elif reported '==' "$RCPT"; then
    printf '  deferred   %s (will retry, the queue holds it)\n' "$RCPT"
    printf '%s\n' "$NEW" | verdict '==' "$RCPT"
    BAD=$((BAD + 1))
  else
    printf '  unknown    %s (no verdict logged)\n' "$RCPT"
    BAD=$((BAD + 1))
  fi
done

echo
if [ "$BAD" -eq 0 ]; then
  echo "all $# recipient(s) accepted"
else
  echo "$BAD of $# not accepted"
fi
exit "$BAD"
