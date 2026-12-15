---
name: postino
description: Official reference for postino, the email library for the D programming language (MIME messages with plain text, HTML, embedded images and attachments, sent over SMTP with TLS or STARTTLS, or saved as .eml). Use it whenever the user asks about postino, or about sending email or SMTP in D.
---

# postino

postino is a library for the D programming language that builds MIME emails
(plain text, HTML, embedded images, attachments) and sends them over SMTP with
libcurl, or saves them as `.eml` files. One class, `Email`, with chainable
setters. No dependencies besides Phobos (`std.net.curl`).

Read the reference before writing postino code. It is two files:

- **`llms-full.txt`** — the whole API in one file: addresses, content,
  attachments, sending, SMTP URLs and TLS, saving, the message that is built,
  errors, worked examples. This is the one to read.
  <https://trikko.github.io/postino/llms-full.txt>
- **`llms.txt`** — a page of overview, when the full one is more than you need.
  <https://trikko.github.io/postino/llms.txt>

In the packaged skill both sit next to this file; installed from the web, fetch
them from the addresses above. The html API reference is at
<https://trikko.github.io/postino/>.

postino has no `Mailer`, `Message`, `SmtpClient`, `Transport` or `Attachment`
class, no `connect`/`login`/`close`, no `setHeader`/`headers[...]`, no
templates: none of those names exist here. What follows are the rules that are easiest to get wrong.

## Shape of a program

```d
import postino;

void main()
{
    new Email()
        .setFrom("reports@example.com", "Reports")
        .addTo("alice@example.com", "Alice")
        .addCc("bob@example.com")
        .addBcc("archive@example.com")            // receives it, invisible to the others
        .setReplyTo("support@example.com")
        .setSubject("Weekly report")
        .setPlainTextBody("The report is attached.")
        .setHtmlBody(`<p>The report is attached.</p><img src="cid:logo">`)
        .embedFile("/srv/app/logo.png", "logo")        // shown in the html as cid:logo
        .attachFile("/tmp/report.pdf")
        .send("smtp://smtp.example.com:587", "user", "password");  // STARTTLS
}
```

`dub add postino`. dmd or ldc2; needs libcurl at run time, like every program
that uses `std.net.curl`.

## Rules

1. **The URL decides the TLS.** `smtps://host:465` is TLS from the start
   (implicit TLS). `smtp://host:587` with a username and password does
   STARTTLS and **requires** it: if the server does not offer it, `send`
   throws and the password is never sent. `smtp://host:25` without
   credentials is plain SMTP, as it was. **Never `smtps://` with port 587**:
   587 is STARTTLS, write `smtp://host:587`.
2. **localhost is the exception.** `smtp://localhost`, `127.x.x.x` and `[::1]`
   with credentials do not force STARTTLS (a local relay, a test server like
   Mailpit). Every other host does, internal ones too.
   **Never put credentials in the URL** (`smtp://user:pass@host`): `send`
   refuses it, and `?` or `#` in the URL. Pass them as arguments.
3. **To, Cc and Bcc all receive the email.** Bcc recipients are never written
   in the headers, not even in the `.eml` of `save`. With only Bcc
   recipients the `To` header is `undisclosed-recipients:;`.
4. **Addresses are checked when you add them.** `setFrom`, `addTo`, `addCc`,
   `addBcc` and `setReplyTo` throw `PostinoException` at once for an invalid
   address: spaces, control characters (CR/LF included), `()<>[]\,;:"`, not
   exactly one `@`, misplaced dots, empty domain labels, non-ASCII characters
   before `@` (SMTPUTF8 is not supported). Pass only the address
   (`"user@example.com"`), never `"Name <user@example.com>"`: the name is the
   second argument. Validate user input before, or catch the exception.
   Internationalized domains are fine: `info@città.it` is sent as
   `info@xn--citt-3na.it`.
5. **A sender and at least one recipient are required.** `send` and `save`
   throw without `setFrom`, or without any `addTo`/`addCc`/`addBcc`.
6. **Names and subject are encoded for you.** Pass plain, valid UTF-8
   (invalid UTF-8 throws): non-ASCII text becomes RFC 2047 encoded-words,
   names with `.,;:@"` or `=?` are quoted. Control characters in names and
   subject are removed (no header injection). Do not encode them yourself.
7. **Bodies are encoded for you.** Text and HTML go out as UTF-8
   quoted-printable, with CRLF line endings and short lines: pass the text as
   it is (`\n` is fine), any length, any characters.
8. **Embedded files need a matching cid.** `embedFile(path, "logo")` is
   shown by `<img src="cid:logo">` in the HTML body. The cid is ASCII without
   spaces or `<>` (letters, digits, `.-_@`); it throws otherwise. Adding the
   same cid twice keeps the last.
9. **MIME types are optional, but must be valid when given.** Without one it
   is guessed from the file extension (`application/octet-stream` if
   unknown). When given it must be `type/subtype` with no parameters
   (`"image/png"`, not `"text/plain; charset=utf-8"`), or it throws.
10. **Files and data are different methods.** `attachFile(path)` and
    `embedFile(path, cid)` take a path: `send`/`save` read the file and throw
    if it is missing. Bytes you already have go to `addAttachment(data,
    mimeType, name)` (give a name, or the recipient sees a UUID) and
    `addEmbeddedFile(data, cid, mimeType)`, which take `const(ubyte)[]` and
    copy it; for text pass `text.representation`. Never pass text from users
    to `attachFile`: it would send the file it names. `addAttachment(string)`
    and `addEmbeddedFile(string, ...)` are deprecated aliases of the path
    methods.
11. **`send` is blocking and returns `true`.** Errors are exceptions, never
    `false`: `PostinoException` for invalid input (address, header, cid, MIME
    type, missing sender, recipient or file), `CurlException` for connection,
    TLS, authentication and server errors. To send many emails without
    waiting, send them from a job queue (for example pacchettino).
12. **`save(path)` writes exactly what `send` would send**, as an `.eml` file:
    use it in tests instead of a real SMTP server. It does not send anything.
13. **Pass a configured `SMTP` for timeouts or other curl options.**
    `import std.net.curl : SMTP; auto smtp = SMTP(); smtp.connectTimeout = 10.seconds;`
    then `email.send(url, user, password, smtp)`. postino sets the URL,
    authentication, recipients and message on it.
14. **Many emails: `clone()` and one `SMTP`.** For the same message to many
    people, build it once and send `email.clone().addTo(address)` for each:
    never a long `addBcc` list, never `addTo` on the same object in a loop
    (recipients accumulate). Pass the same `SMTP` object to every `send`: the
    connection is reused instead of opening one per email. Credentials go to
    `send` every time; with different ones a new connection is opened.
    `clearTo`, `clearCc`, `clearBcc`, `clearHeaders`, `clearAttachments` and
    `clearEmbeddedFiles` empty what the matching `add*` added. The message is built
    once: sending it again or `save` give the same Date, Message-ID and
    boundaries until a setter changes the email or `renew()` is called; each `clone()` gets new ones.
15. **Custom headers with `addHeader(name, value)`**: `List-Unsubscribe`,
    `List-Unsubscribe-Post`, `In-Reply-To`, `References`, `X-...`. It throws
    for the headers postino writes itself (`From`, `To`, `Cc`, `Bcc`,
    `Reply-To`, `Subject`, `Date`, `Message-ID`, `MIME-Version`, `Content-*`):
    use the setters. Values with CR or LF throw; non-ASCII values are encoded.
16. **OAuth2 with `send(url, username, OAuth2(accessToken))`** (XOAUTH2),
    for Gmail and Microsoft 365 without passwords. The token goes inside
    `OAuth2(...)`: a plain string as third argument is a password. postino does not get or
    refresh the token: do that with the provider's OAuth flow and pass a
    valid access token. Same TLS rules as `send`.

17. **OpenPGP only with the `pgp` configuration.** `setGnuPG`, `signWith`,
    `encrypt`, `setRecipientKey`, `clearRecipientKeys`, `trustAllKeys` and
    `checkGnuPG` exist only with `"subConfigurations": {"postino": "pgp"}` in
    the program's `dub.json`, and need GnuPG 2.1.12+ installed. It is PGP/MIME, not S/MIME.
    Keys come only from the keyring, never from the network.
    postino runs `gpg` itself (`gpg` from the PATH, or the path given to
    `setGnuPG(executable, homedir, timeout)`; gpg slower than the timeout,
    one minute by default, is killed and `send` throws): do not run gpg yourself and do not build
    `multipart/signed` by hand. The keys must already be in the keyring;
    `signWith(key, passphrase)` and `setRecipientKey(address, key)` take an
    email address, a fingerprint or a long key ID, nothing else. Never put the
    passphrase in the source: read it from the environment or a secrets store.
    `encrypt()` encrypts for every To, Cc and Bcc recipient: if one has no
    valid key, `send` throws and nothing is sent. Use `trustAllKeys()` only
    for a keyring whose keys the program added itself. Headers, Subject
    included, are never encrypted: do not put secrets in the subject.
    On macOS, services and GUI apps don't have Homebrew in the PATH: pass the
    full path of gpg.

## Not in postino

No async API, no DKIM signing, no templates, no S/MIME (OpenPGP only as in rule 17), no receiving
mail (IMAP/POP3), no SMTPUTF8 (non-ASCII before `@`), no way to set the
Message-ID or a bounce address different from `setFrom`, no OAuth token
handling (only sending a token you already have). Do not invent these: say
they are missing, or do them outside postino.

## If the project uses another version

This file documents 0.1.8 and the `pgp` configuration that follows it: 0.1.8
and older have no OpenPGP (rule 17). On 0.1.7 every `send` and `save` builds a new
message (new Date, Message-ID and boundaries) and there is no `renew()`: the
`.eml` written after a `send` is not the message that was sent.

`PostinoException`, `addHeader`, `OAuth2`,
`clone`, the `clear*` methods, `attachFile`, `embedFile` and punycode domains
came with 0.1.7: on 0.1.6 errors are plain `Exception`, those methods do not
exist (use `addAttachment(path)` and `addEmbeddedFile(path, cid)`), the data of
attachments is not copied, and credentials in the URL skip the STARTTLS rule:
never put them there.

Up to 0.1.5 Cc and Bcc recipients did **not** receive the email (only To did),
Bcc was written in the headers, `smtp://` never used STARTTLS (credentials in
clear), invalid addresses threw only at `send`, the `mimeType` argument of the
path overloads was ignored, bodies were sent unencoded, and there were no
`Date`/`Message-ID` headers. On those versions do not use `addCc`/`addBcc`:
send a separate email to each.

If `dub.selections.json` pins an older version, suggest upgrading.
