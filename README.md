# New Outlook for Mac: IMAP sync hangs on an empty message part (`{0}`, Error 111)

This repository describes a bug in the new Outlook for Mac and contains a small local workaround. It is not affiliated with Microsoft.

## Symptoms

With a third-party IMAP account in the new Outlook for Mac:

- attachments stay on "Downloading attachments from server"
- replying fails with "Can't create new message"
- search shows no results, or keeps waiting, although the messages exist
- Outlook's log shows `Error: 111` for `downloadAttachments`, reply and `retrieveCompleteMessage`
- webmail and other mail apps work normally
- updating Outlook, adding a new profile or removing all local data does not help

## Cause

An IMAP server may send an empty body part as a zero-length literal, `{0}`. This is valid IMAP ([RFC 3501](https://www.rfc-editor.org/rfc/rfc3501#section-4.3), [RFC 9051](https://www.rfc-editor.org/rfc/rfc9051#section-4.3)). Outlook stops syncing when it receives one, although the server's response is complete:

```
10:40:36.701  C> A666 UID FETCH 96 (UID BODY.PEEK[TEXT])
10:40:36.715  S< * 80 FETCH (UID 96 BODY[TEXT] {0}
                 )
10:40:36.715  S< A666 OK Fetch completed
              (no further sync commands for more than 60 seconds)
10:41:40.191  C> A681 LOGOUT
```

Outlook then reconnects and stops at the same message. Attachments still waiting in the queue are never requested, and a search started in the meantime is not sent to the server. The message is on the server, so a clean install does not help.

Typical triggers are messages with no text, such as a meeting cancellation or a message with an empty body.

## Evidence

Tested with Outlook 16.118 (26121439) on macOS 27.3 and a Dovecot server, without Microsoft Cloud sync. The same symptoms and Error 111 also occurred in 16.115.3.

| | Without the relay's rewrite | With the rewrite |
|---|---|---|
| After a `{0}` part | sync stopped in 20 of 20 connections | next command within 10 ms |
| Full sync | did not finish | about 30 seconds |
| Attachments and replies | failed most of the time | work |
| Search for the same word | 0 results for 85 seconds, never sent to the server | 11 results within 3.5 seconds |

The only change to message data was `{0}` replaced with `""`, which means the same in IMAP.

The first three rows were measured with the first version of the relay, written in Python ([commit 5ad8e68](https://github.com/Andrzej-FuRP/outlook-mac-imap-fix/tree/5ad8e68)). The current Perl version needs nothing installed and produced identical output on 7,500 random test streams. With Outlook 16.118.1 (26121929) it rewrote the empty part of a message that used to block the sync, and the connection stayed up.

The search row was measured with 16.118.1 and the Perl version, once with the rewrite and once with only the rewrite turned off. Even without this bug, search is not instant: Outlook asks the server, which took 1 to 1.7 seconds per word in a mailbox of about 1,240 messages.

This was tested on one Mac and with one mail server. If you see the same or a different result, please open an issue. Remove addresses, passwords and message contents from any logs first.

## For Microsoft

The parser should read `{0}` as an empty string and continue. To reproduce:

1. On a server that returns empty parts as `{0}` (e.g. Dovecot), store a message with an empty body.
2. Add the account to the new Outlook for Mac without Microsoft Cloud sync.
3. Watch the IMAP traffic after Outlook fetches the empty part.

The same class of bug has been handled elsewhere:

- Apple fixed it in [swift-nio-imap #851](https://github.com/apple/swift-nio-imap/pull/851)
- Dovecot added a server-side workaround for iOS Mail in [dovecot/core #317](https://github.com/dovecot/core/pull/317)

## Workaround

`outlook_imap_fix.pl` is a relay that runs only on your Mac:

```
Outlook -> 127.0.0.1:1993 -> relay -> TLS, certificate verified -> your IMAP server
```

It replaces `{0}` with `""` and removes `STARTTLS` from the server's capability list, because the local connection is not encrypted. Everything else passes through unchanged.

### Install

There is nothing else to install: the relay uses only the Perl, TLS library and certificates that come with macOS. Your mail server must support IMAP over TLS, usually on port 993.

In Terminal, with your own server name in the last line:

```bash
curl -L https://github.com/Andrzej-FuRP/outlook-mac-imap-fix/archive/refs/heads/main.tar.gz | tar xz
cd outlook-mac-imap-fix-main
bash install.sh imap.example.com
```

Then change only the **incoming** server in Outlook's account settings:

| Setting | Value |
|---|---|
| Incoming server | `127.0.0.1` |
| Port | `1993` |
| SSL | off |

The relay starts when you log in and restarts if it crashes. One relay serves one mail server; several accounts on that server can share it.

### Uninstall

Set Outlook back to your real server, port 993, SSL on. Then run `bash uninstall.sh` in the same folder.

### Good to know

- Outlook cannot receive mail from this account while the relay is not running.
- Your password and mail pass through the relay in memory. It does not store them. The log holds the server name, connection times, byte counts and the number of rewrites.
- The connection between Outlook and the relay is not encrypted, but it never leaves your Mac.
- Apple has said that future versions of macOS may not include Perl. If that happens, the relay will need a rewrite.
- It does not work with Microsoft Cloud sync, because Microsoft's servers cannot reach your Mac's `127.0.0.1`.

### If you run the mail server

Dovecot's `imap_client_workarounds = empty-literal-as-quoted` does the same on the server. It is documented for version 2.4.6.

### Tests

```bash
perl tests/relay.t
```

They run on your Mac against a fake IMAP server with a throwaway certificate.

## Po polsku

Nowy Outlook na Maca przestaje synchronizować skrzynkę IMAP, gdy serwer wyśle pustą część wiadomości jako `{0}`. Zapis jest poprawny, błąd leży po stronie Outlooka. Skutek: załączniki wiszą na „Trwa pobieranie załączników z serwera”, a odpowiedź kończy się komunikatem „Nie można utworzyć nowej wiadomości”. Skrypt z tego repozytorium działa na Twoim Macu i zamienia `{0}` na równoważne `""`. Nie trzeba niczego doinstalowywać. Polecenia są wyżej, w części Install; w ostatnim wpisz adres swojego serwera. Potem ustaw w Outlooku serwer przychodzący `127.0.0.1`, port `1993`, bez SSL.

## License

[MIT](LICENSE)
