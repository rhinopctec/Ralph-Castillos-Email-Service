"""Signs in to webmail like a browser and sends a message.  Usage: webmail_test.py URL EMAIL PASSWORD"""
import http.cookiejar, imaplib, re, ssl, sys, time, urllib.error, urllib.parse, urllib.request, uuid

url, email, password = sys.argv[1:4]
url += "/"


def browser():
    return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))


def get(b, data=None, **query):
    target = url + "?" + urllib.parse.urlencode(query)
    body = urllib.parse.urlencode(data).encode() if data else None
    try:
        with b.open(target, body, timeout=60) as r:
            return r.geturl(), r.read().decode()
    except urllib.error.HTTPError as e:  # a refused sign-in answers 401 with a normal page
        return e.geturl(), e.read().decode()


def token(page):
    return re.search(r'name="_token" value="([^"]+)"', page).group(1)


def sign_in(b, secret):
    page = get(b)[1]
    return get(b, {"_token": token(page), "_task": "login", "_action": "login", "_timezone": "UTC",
                   "_url": "", "_user": email, "_pass": secret}, _task="login")


assert "_task=mail" not in sign_in(browser(), "wrong")[0], "a wrong password was accepted"
print("Wrong password refused")

b = browser()
where, page = sign_in(b, password)
assert "_task=mail" in where, f"sign-in failed: {where} {re.findall('display_message.*', page)}"
print("Signed in")

where, page = get(b, _task="mail", _action="compose")
compose_id = re.search(r"_id=(\w+)", where).group(1)
sender = re.search(r'<select[^>]*name="_from".*?<option value="(\d+)"', page, re.S).group(1)
subject = uuid.uuid4().hex
reply = get(b, {"_token": token(page), "_task": "mail", "_action": "send", "_id": compose_id, "_from": sender,
                "_to": email, "_subject": subject, "_message": "Hello from webmail", "_is_html": "0",
                "_framed": "1"}, _task="mail", _action="send")[1]

tls = ssl._create_unverified_context()  # the test install uses a self-signed certificate
for _ in range(20):
    with imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=tls) as box:
        box.login(email, password)
        box.select("INBOX")
        if box.search(None, "SUBJECT", subject)[1][0]:
            print("Message sent from webmail arrived\nALL PASSED")
            sys.exit()
    time.sleep(2)
sys.exit("FAILED: the message never arrived. Webmail answered: " + reply[-1500:])
