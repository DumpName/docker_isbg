#!/usr/bin/env python3
"""Populate the dovecot test server with test messages.

Runs inside the docker network (invoked via the isbg image's venv python,
see tests/test-e2e.sh). Every message gets a unique body so SpamAssassin's
duplicate detection never interferes with the test assertions.

Usage: populate.py <host> <port> <action> [args]

Actions:
  probe                          login only (readiness check)
  initial <spam> <ham> <inbox>   create Spam/Ham folders + seed messages
  add SPAM|HAM|INBOX <count>     append messages to the given folder
  logseed <inbox>                seed the log-mailbox account's INBOX
                                 (second user, no Spam/Ham folders)
"""
import imaplib
import sys
import time
import uuid
from email.message import EmailMessage
from email.utils import formatdate, make_msgid

USER = "test@example.test"
PASS = "testpass"
# second account used by the e2e suite: spam handling disabled, no spam folder
LOG_USER = "log@example.test"
LOG_PASS = "logpass"

FOLDERS = {"SPAM": "Spam", "HAM": "Ham", "INBOX": "INBOX"}


def unique():
    return uuid.uuid4().hex + str(int(time.time() * 1000000))


def make_mail(subject, body, to=USER):
    m = EmailMessage()
    m["From"] = "sender@example.org"
    m["To"] = to
    m["Subject"] = subject
    m["Date"] = formatdate(localtime=True)
    m["Message-ID"] = make_msgid(domain="example.org")
    m.set_content(body)
    return m.as_bytes()


def connect(host, port, user=USER, password=PASS):
    M = imaplib.IMAP4(host, port)
    M.login(user, password)
    return M


def append(M, folder, count, prefix, to=USER):
    for i in range(count):
        subject = "{} mail {} {}".format(prefix, i, unique()[:8])
        body = "unique test content {} {}".format(prefix, unique())
        typ, resp = M.append(folder, (), None, make_mail(subject, body, to))
        if typ != "OK":
            print("APPEND FAILED to {}: {}".format(folder, resp))
            sys.exit(1)
    print("appended {} messages to {}".format(count, folder))


def main():
    host, port, action = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    user, password = USER, PASS
    if action == "logseed":
        user, password = LOG_USER, LOG_PASS
    M = connect(host, port, user, password)
    try:
        if action == "probe":
            pass
        elif action == "initial":
            spam_n, ham_n, inbox_n = int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
            for f in ("Spam", "Ham"):
                try:
                    M.create(f)
                    print("created folder {}".format(f))
                except imaplib.IMAP4.error:
                    print("folder {} already exists".format(f))
            append(M, "Spam", spam_n, "spam")
            append(M, "Ham", ham_n, "ham")
            append(M, "INBOX", inbox_n, "inbox")
        elif action == "add":
            folder, count = FOLDERS[sys.argv[4]], int(sys.argv[5])
            append(M, folder, count, "added-" + folder)
        elif action == "logseed":
            # INBOX is auto-created by dovecot on first append
            append(M, "INBOX", int(sys.argv[4]), "log-inbox", LOG_USER)
        else:
            print("unknown action: {}".format(action))
            sys.exit(1)
    finally:
        try:
            M.logout()
        except Exception:
            pass


if __name__ == "__main__":
    main()