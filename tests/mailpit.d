/+ dub.sdl:
name "mailpit"
dependency "postino" path=".."
subConfiguration "postino" "pgp"
+/
// End-to-end tests: postino sends to Mailpit, the test reads what Mailpit received through its API.
// Start the servers with tests/mailpit.sh, which also builds and runs this file.
//
// Environment (defaults match tests/mailpit.sh):
//   MAILPIT_SMTP=31025 MAILPIT_API=38025          plain SMTP, any credentials accepted
//   MAILPIT_TLS_SMTP=31026 MAILPIT_TLS_API=38026  STARTTLS required, self-signed certificate
//   POSTINO_TEST_HOST                             a non-loopback address of this machine (detected if missing)
//
// Built with the "pgp" configuration of postino: gpg (GnuPG 2.1.12 or later) must be in the PATH.

import postino;

import std.algorithm : canFind, map, sort;
import std.array : array;
import std.conv : to, octal;
import std.exception : assertThrown;
import std.json : JSONValue, parseJSON;
import std.net.curl : HTTP, SMTP, get, del;
import std.process : environment;
import std.stdio : writeln;
import std.string : representation;
import etc.c.curl : CurlOption;

string apiPlain, apiTls;
string smtpPlain, smtpTls;

void main()
{
	immutable host = environment.get("POSTINO_TEST_HOST", localAddress());

	smtpPlain = environment.get("MAILPIT_SMTP", "31025");
	smtpTls = environment.get("MAILPIT_TLS_SMTP", "31026");
	apiPlain = "http://127.0.0.1:" ~ environment.get("MAILPIT_API", "38025");
	apiTls = "http://127.0.0.1:" ~ environment.get("MAILPIT_TLS_API", "38026");

	writeln("non-loopback host: ", host);

	test!"To, Cc and Bcc receive the email, Bcc is not in the message"({
		new Email()
			.setFrom("sender@example.com", "Andrè Sender")
			.addTo("alice@example.com", "Alice")
			.addTo("bob@example.com")
			.addCc("carol@example.com", "Dr. Carol")
			.addBcc("hidden@example.com", "Hidden")
			.setSubject("Report")
			.setPlainTextBody("Hi")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(addresses(msg["To"]) == ["alice@example.com", "bob@example.com"]);
		assert(addresses(msg["Cc"]) == ["carol@example.com"]);
		assert(addresses(msg["Bcc"]) == ["hidden@example.com"]); // in the envelope only
		assert(msg["From"]["Name"].str == "Andrè Sender", msg["From"].toString);
		assert(msg["Cc"].array[0]["Name"].str == "Dr. Carol");

		string raw = rawMessage(apiPlain, msg);
		assert(!raw.canFind("\nBcc:"));
		assert(!raw.canFind("\nBcc:"));
	});

	test!"save() after send() writes the message that was sent"({
		import std.file : tempDir, readText, remove;
		import std.path : buildPath;

		string path = buildPath(tempDir, "postino-mailpit-sent.eml");
		scope(exit) remove(path);

		auto email = new Email()
			.setFrom("sender@example.com")
			.addTo("alice@example.com")
			.setSubject("Sent copy")
			.setPlainTextBody("Hi")
			.setHtmlBody("<b>Hi</b>");

		email.send("smtp://localhost:" ~ smtpPlain);
		email.save(path);

		assert(normalize(rawMessage(apiPlain, onlyMessage(apiPlain))) == normalize(readText(path)));
	});

	test!"Only Bcc recipients"({
		new Email()
			.setFrom("sender@example.com")
			.addBcc("one@example.com")
			.addBcc("two@example.com")
			.setSubject("Newsletter")
			.setPlainTextBody("Hi")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(addresses(msg["Bcc"]) == ["one@example.com", "two@example.com"]);
		assert(msg["To"].array.length == 0);

		string raw = rawMessage(apiPlain, msg);
		assert(!raw.canFind("one@example.com") && !raw.canFind("two@example.com"));
	});

	test!"Subject, bodies, embedded files and attachments arrive intact"({
		string subject = "Città: perché è così? Un oggetto lungo, lungo, lungo, lungo, lungo, lungo 🎉";
		string text = "Prima riga\nè la seconda\n.\nuna riga con il punto qui sopra\n";
		string html = "<p>";
		foreach (i; 0 .. 200) html ~= "Ciao è <b>grassetto</b> ";
		html ~= "</p><img src=\"cid:logo\">";

		ubyte[] png = [0x89, 'P', 'N', 'G', 0, 1, 2, 255];

		new Email()
			.setFrom("sender@example.com")
			.addTo("alice@example.com")
			.setSubject(subject)
			.setPlainTextBody(text)
			.setHtmlBody(html)
			.addEmbeddedFile(png, "logo", "image/png")
			.addAttachment("a;b\n1;2\n".representation, "text/csv", "relazione è \"finale\".csv")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(msg["Subject"].str == subject, msg["Subject"].str);
		assert(msg["Text"].str.normalize == text.normalize, msg["Text"].str);
		assert(msg["HTML"].str.normalize == html, msg["HTML"].str);

		assert(msg["Inline"].array.length == 1);
		assert(msg["Inline"].array[0]["ContentID"].str == "logo");
		assert(msg["Inline"].array[0]["ContentType"].str == "image/png");

		auto attachments = msg["Attachments"].array;
		assert(attachments.length == 1);
		assert(attachments[0]["FileName"].str == "relazione è \"finale\".csv", attachments[0]["FileName"].str);
		assert(attachments[0]["ContentType"].str == "text/csv");

		auto part = get!(HTTP, ubyte)(apiPlain ~ "/api/v1/message/" ~ msg["ID"].str ~ "/part/" ~ msg["Inline"].array[0]["PartID"].str);
		assert(part == png);
	});

	test!"Header injection in the subject and names does not add headers"({
		new Email()
			.setFrom("sender@example.com", "Evil\r\nBcc: victim@example.com")
			.addTo("alice@example.com")
			.setSubject("Hello\r\nBcc: victim@example.com")
			.setPlainTextBody("Hi")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(msg["Bcc"].array.length == 0);
		assert(addresses(msg["To"]) == ["alice@example.com"]);
	});

	test!"localhost with credentials and no STARTTLS: sent"({
		simpleEmail("Local auth").send("smtp://localhost:" ~ smtpPlain, "user", "password");
		assert(onlyMessage(apiPlain)["Subject"].str == "Local auth");
	});

	test!"Remote host with credentials and no STARTTLS offered: refused, password not sent"({
		assertThrown(simpleEmail("Must not arrive").send("smtp://" ~ host ~ ":" ~ smtpPlain, "user", "password"));
		assert(messages(apiPlain).length == 0);
	});

	test!"Remote host with credentials and STARTTLS: sent over TLS"({
		// The server requires STARTTLS: the email arrives only if postino switched to TLS
		simpleEmail("Over STARTTLS").send("smtp://" ~ host ~ ":" ~ smtpTls, "user", "password", selfSignedSmtp());
		assert(onlyMessage(apiTls)["Subject"].str == "Over STARTTLS");
	});

	test!"Remote host without credentials: plain SMTP, as before"({
		simpleEmail("Plain relay").send("smtp://" ~ host ~ ":" ~ smtpPlain);
		assert(onlyMessage(apiPlain)["Subject"].str == "Plain relay");
	});

	test!"Custom headers arrive, reserved ones can't be added"({
		simpleEmail("Headers")
			.addHeader("List-Unsubscribe", "<https://example.com/unsubscribe?id=42>, <mailto:unsubscribe@example.com>")
			.addHeader("List-Unsubscribe-Post", "List-Unsubscribe=One-Click")
			.addHeader("X-Note", "perché sì")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		auto headers = parseJSON(fetch(apiPlain ~ "/api/v1/message/" ~ msg["ID"].str ~ "/headers"));
		assert(headers["List-Unsubscribe"].array[0].str == "<https://example.com/unsubscribe?id=42>, <mailto:unsubscribe@example.com>");
		assert(headers["List-Unsubscribe-Post"].array[0].str == "List-Unsubscribe=One-Click");
		assert(rawMessage(apiPlain, msg).canFind("X-Note: =?UTF-8?B?"));

		assertThrown!PostinoException(simpleEmail("x").addHeader("Bcc", "victim@example.com"));
	});

	test!"Internationalized domains are sent as punycode"({
		new Email()
			.setFrom("info@città.example", "Città")
			.addTo("ufficio@bücher.example")
			.setPlainTextBody("Hi")
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(msg["From"]["Address"].str == "info@xn--citt-3na.example");
		assert(addresses(msg["To"]) == ["ufficio@xn--bcher-kva.example"]);
	});

	test!"clone() and one connection for many emails"({
		auto newsletter = new Email().setFrom("news@example.com").setSubject("News").setPlainTextBody("Hi");
		auto smtp = SMTP();

		foreach (address; ["one@example.com", "two@example.com", "three@example.com"])
			newsletter.clone().addTo(address).send("smtp://localhost:" ~ smtpPlain, "", "", smtp);

		auto list = messages(apiPlain);
		assert(list.length == 3);

		foreach (m; list)
			assert(m["To"].array.length == 1 && (m["Bcc"].isNull || m["Bcc"].array.length == 0));
	});

	test!"Credentials in the URL are refused before connecting"({
		assertThrown!PostinoException(simpleEmail("Must not arrive").send("smtp://user:secret@" ~ host ~ ":" ~ smtpPlain));
		assertThrown!PostinoException(simpleEmail("Must not arrive").send("smtp://" ~ host ~ ":" ~ smtpPlain ~ "?@localhost", "user", "secret"));
		assert(messages(apiPlain).length == 0);
	});

	test!"attachFile and embedFile send the files"({
		import std.file : write, remove, tempDir;
		import std.path : buildPath;

		string path = buildPath(tempDir, "postino-mailpit-report.pdf");
		write(path, "%PDF-1.4 test");
		scope(exit) remove(path);

		simpleEmail("Files")
			.setHtmlBody(`<img src="cid:logo">`)
			.embedFile(path, "logo", "image/png")
			.attachFile(path)
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(msg["Attachments"].array[0]["FileName"].str == "postino-mailpit-report.pdf");
		assert(msg["Attachments"].array[0]["ContentType"].str == "application/pdf");
		assert(msg["Inline"].array[0]["ContentID"].str == "logo");
	});

	test!"OpenPGP: the signature is valid on the message as received, encrypted messages decrypt"({
		auto home = GpgHome.create();
		scope(exit) home.destroy();

		// Lines that SMTP and mbox change on the way, if not encoded: a lone dot, "From " at the start
		string text = "From the sender\n.\n..two dots\nend ";

		new Email()
			.setGnuPG("gpg", home.path)
			.setFrom("sender@example.com")
			.addTo("alice@example.com")
			.setSubject("Signed")
			.setPlainTextBody(text)
			.addAttachment("data".representation, "text/plain", "a.txt")
			.signWith("sender@example.com", "secret")
			.send("smtp://localhost:" ~ smtpPlain);

		string raw = rawMessage(apiPlain, onlyMessage(apiPlain));
		assert(raw.canFind("Content-Type: multipart/signed;"));

		auto parts = multipartParts(raw);
		auto verified = home.gpg(["--verify", home.write("sig.asc", partBody(parts[1])), "-"], parts[0]);
		assert(verified.status == 0 && verified.output.canFind("[GNUPG:] GOODSIG"), verified.output);

		del(apiPlain ~ "/api/v1/messages");

		new Email()
			.setGnuPG("gpg", home.path)
			.setFrom("sender@example.com")
			.addTo("alice@example.com")
			.addBcc("bob@example.com")
			.setSubject("Encrypted")
			.setPlainTextBody(text)
			.signWith("sender@example.com", "secret")
			.encrypt()
			.send("smtp://localhost:" ~ smtpPlain);

		auto msg = onlyMessage(apiPlain);
		assert(addresses(msg["Bcc"]) == ["bob@example.com"]);

		raw = rawMessage(apiPlain, msg);
		assert(raw.canFind("Content-Type: multipart/encrypted;") && !raw.canFind("sender\r\n"));

		auto decrypted = home.gpg(["--passphrase", "secret", "--decrypt", home.write("msg.asc", partBody(multipartParts(raw)[1]))]);
		assert(decrypted.status == 0 && decrypted.output.canFind("[GNUPG:] GOODSIG"), decrypted.output);
		assert(decrypted.output.canFind("=46rom the sender\r\n.\r\n..two dots\r\nend=20\r\n"), decrypted.output);
	});

	writeln("All Mailpit tests passed");
}

// A temporary GnuPG keyring with a sender (passphrase "secret"), alice and bob.
// gpg runs with --batch and loopback pinentry: it never asks anything on screen.
struct GpgHome
{
	string path;

	static GpgHome create()
	{
		import std.file : mkdirRecurse, setAttributes;
		import std.uuid : randomUUID;

		auto home = GpgHome("/tmp/postino-mailpit-gpg-" ~ randomUUID().toString()[0 .. 8]);
		mkdirRecurse(home.path);
		setAttributes(home.path, octal!700);

		foreach (key; [["Sender <sender@example.com>", "secret"], ["Alice <alice@example.com>", ""], ["Bob <bob@example.com>", ""]])
		{
			auto r = home.gpg(["--passphrase", key[1], "--quick-gen-key", key[0], "default", "default", "never"]);
			assert(r.status == 0, r.output);
		}

		return home;
	}

	void destroy()
	{
		import std.file : rmdirRecurse;
		import std.process : execute;

		execute(["gpgconf", "--homedir", path, "--kill", "all"]);
		rmdirRecurse(path);
	}

	// gpg on this keyring; stdout and the status lines together in output
	auto gpg(string[] args, string input = null)
	{
		import std.process : pipeProcess, Redirect, wait;

		auto p = pipeProcess(["gpg", "--batch", "--no-tty", "--status-fd", "1", "--pinentry-mode", "loopback", "--homedir", path] ~ args,
			Redirect.stdin | Redirect.stdout | Redirect.stderrToStdout);
		p.stdin.rawWrite(input);
		p.stdin.close();

		string output;
		foreach (chunk; p.stdout.byChunk(4096))
			output ~= cast(string)chunk.idup;

		struct Result { int status; string output; }
		return Result(wait(p.pid), output);
	}

	string write(string name, string content)
	{
		import std.path : buildPath;
		static import std.file;

		string file = buildPath(path, name);
		std.file.write(file, content);
		return file;
	}
}

// The parts of the first multipart entity of a message, exactly as they are between the boundaries
string[] multipartParts(string message)
{
	import std.string : indexOf;
	import std.array : split;

	immutable start = message.indexOf("boundary=\"") + "boundary=\"".length;
	immutable boundary = message[start .. message.indexOf('"', start)];
	immutable first = message.indexOf("\r\n--" ~ boundary ~ "\r\n");

	auto pieces = message[first .. $].split("\r\n--" ~ boundary);
	return pieces[1 .. $ - 1].map!(p => p[2 .. $]).array;
}

string partBody(string part)
{
	import std.string : indexOf;
	return part[part.indexOf("\r\n\r\n") + 4 .. $];
}

void test(string name)(void delegate() body)
{
	del(apiPlain ~ "/api/v1/messages");
	del(apiTls ~ "/api/v1/messages");
	body();
	writeln("ok - ", name);
}

Email simpleEmail(string subject)
{
	return new Email()
		.setFrom("sender@example.com")
		.addTo("alice@example.com")
		.setSubject(subject)
		.setPlainTextBody("Hi");
}

// Accept the self-signed certificate of the test server
SMTP selfSignedSmtp()
{
	auto smtp = SMTP();
	smtp.handle.set(CurlOption.ssl_verifypeer, 0);
	smtp.handle.set(CurlOption.ssl_verifyhost, 0);
	return smtp;
}

// Bytes as they are: std.net.curl.get takes a response without charset for Latin-1
string fetch(string url)
{
	return cast(string)get!(HTTP, ubyte)(url).idup;
}

JSONValue[] messages(string api)
{
	return parseJSON(fetch(api ~ "/api/v1/messages"))["messages"].array;
}

JSONValue onlyMessage(string api)
{
	auto list = messages(api);
	assert(list.length == 1, "expected one message, got " ~ list.length.to!string);
	return parseJSON(fetch(api ~ "/api/v1/message/" ~ list[0]["ID"].str));
}

// The message as postino sent it, without the Received header added by Mailpit
// (it can name a Bcc recipient: "for <hidden@example.com>")
string rawMessage(string api, JSONValue msg)
{
	import std.string : indexOf;

	string raw = fetch(api ~ "/api/v1/message/" ~ msg["ID"].str ~ "/raw");
	return raw[raw.indexOf("MIME-Version:") .. $];
}

string[] addresses(JSONValue list)
{
	return list.array.map!(a => a["Address"].str).array.sort.array;
}

string normalize(string s)
{
	import std.string : replace, stripRight;
	return s.replace("\r\n", "\n").stripRight;
}

// An address of this machine that is not loopback: the one used to reach the internet
string localAddress()
{
	import std.socket : UdpSocket, InternetAddress;

	auto socket = new UdpSocket();
	scope(exit) socket.close();
	socket.connect(new InternetAddress("192.0.2.1", 9)); // no packet is sent
	return socket.localAddress.toAddrString;
}
