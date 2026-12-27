"""Sends and reads real mail on a freshly installed server.  Usage: mail_test.py EMAIL PASSWORD [MESSAGES_ALREADY_THERE]"""
import imaplib, smtplib, ssl, sys, time, uuid

email, password = sys.argv[1:3]
HOST = "127.0.0.1"
tls = ssl._create_unverified_context()  # the test install uses a self-signed certificate


def smtp():
    return smtplib.SMTP_SSL(HOST, 465, context=tls, timeout=60)


def refused(action):
    try:
        action()
    except (smtplib.SMTPAuthenticationError, smtplib.SMTPRecipientsRefused, smtplib.SMTPSenderRefused) as e:
        print("  refused:", e)
        return True
    return False


def find(token, wait=90):
    end = time.time() + wait
    while time.time() < end:
        with imaplib.IMAP4_SSL(HOST, 993, ssl_context=tls) as box:
            box.login(email, password)
            box.select("INBOX")
            ids = box.search(None, "SUBJECT", f'"{token}"')[1][0].split()
            if ids:
                return box.fetch(ids[0], "(RFC822)")[1][0][1].decode()
        time.sleep(3)
    sys.exit("FAILED: the message never arrived")


token = uuid.uuid4().hex
message = f"From: {email}\r\nTo: {email}\r\nSubject: test {token}\r\n\r\nHello\r\n"

if len(sys.argv) > 3:
    print("Mail from before the update is still there")
    with imaplib.IMAP4_SSL(HOST, 993, ssl_context=tls) as box:
        box.login(email, password)
        count = int(box.select("INBOX")[1][0])
    assert count >= int(sys.argv[3]), f"only {count} messages left"

print("Send and receive")
with smtp() as s:
    s.login(email, password)
    s.sendmail(email, email, message)
received = find(token)
assert "Hello" in received

print("Outgoing mail is DKIM signed")
# A new install loads its signing key a few seconds after the installer ends.
deadline = time.time() + 30
while "DKIM-Signature:" not in received:
    assert time.time() < deadline, received
    time.sleep(3)
    again = uuid.uuid4().hex
    with smtp() as s:
        s.login(email, password)
        s.sendmail(email, email, message.replace(token, again))
    received = find(again)

print("Postmaster address delivers")
token2 = uuid.uuid4().hex
with smtp() as s:
    s.login(email, password)
    s.sendmail(email, "postmaster@" + email.split("@")[1], message.replace(token, token2))
find(token2)

print("Strangers cannot send through this server")
with smtplib.SMTP(HOST, 25, timeout=60) as s:
    s.ehlo("client.example.org")
    assert refused(lambda: s.sendmail("a@example.org", "b@example.net", "Subject: x\r\n\r\nx"))

print("A signed-in user cannot pretend to be someone else")
with smtp() as s:
    s.login(email, password)
    assert refused(lambda: s.sendmail("boss@example.net", email, message))

print("A wrong password is refused")
with smtp() as s:
    assert refused(lambda: s.login(email, "wrong"))

print("ALL PASSED")
