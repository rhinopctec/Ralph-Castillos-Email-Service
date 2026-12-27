# Email server in one command

Runs a complete email server on a Linux machine with Docker, using
[docker-mailserver](https://github.com/docker-mailserver/docker-mailserver): sending, receiving, spam filtering,
DKIM signing and blocking of password guessing. There is no webmail; use Outlook, Thunderbird or a phone.

## Install

Copy `install.sh` to the server, then run this with your own names:

```bash
sudo bash install.sh mail.example.com you@example.com
```

It prints your password, the mail app settings and the DNS records to add. Everything is kept in `/opt/mailserver`
(change it with `--dir PATH`).

## Before using it on the internet

1. **Port 25 must be open in both directions.** Many home and office internet providers block it. If outgoing port 25
   is blocked, use `--relay` (below). If incoming is blocked, other servers cannot deliver to you.
2. **Forward ports 25, 465, 587 and 993** from your router to the server if it is behind one.
3. **Add the DNS records** from `/opt/mailserver/dns-records.txt`. Changing the MX record moves *all* mail for that
   domain to this server, so try a spare domain first if yours already receives mail.
4. **Ask your provider for reverse DNS (PTR).** Without it, Gmail and Outlook often reject mail or mark it as spam.
5. **Use a real certificate**, otherwise mail apps show a warning:

```bash
# Domain on Cloudflare; no web port needed. The token needs the "Edit zone DNS" permission for this domain only.
sudo CF_API_TOKEN=... bash install.sh mail.example.com you@example.com --tls cloudflare

# Any other DNS provider; port 80 must be free on the server and reachable from the internet.
sudo bash install.sh mail.example.com you@example.com --tls http
```

Sending through a relay service:

```bash
sudo RELAY_USER=... RELAY_PASSWORD=... bash install.sh mail.example.com you@example.com --relay smtp.example.net:587
```

You can run the installer again to change options; mailboxes are kept. Give every option you want each time, because
it rewrites `compose.yaml` and `mailserver.env` (the previous versions are saved as `.bak`).

## Everyday tasks

```bash
sudo docker exec -it mailserver setup email add someone@example.com       # new mailbox, asks for a password
sudo docker exec -it mailserver setup email update someone@example.com    # change a password
sudo docker exec -it mailserver setup alias add info@example.com you@example.com
sudo docker exec -it mailserver setup help                                # everything else
sudo docker logs --tail 100 mailserver                                    # what happened to a message
sudo bash install.sh                                                      # update to the newest version 18 release
```

**Back up** the whole `/opt/mailserver` folder. It holds all mail, passwords and private keys, so keep the copy private.

## Tests

`.github/workflows/test.yml` installs the server on a clean Linux machine, then checks that mail is delivered and signed,
that strangers cannot send through it, that senders cannot be faked, and that an update keeps it working.
