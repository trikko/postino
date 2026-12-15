/**
 * postino: build MIME emails (plain text, HTML, embedded images, attachments)
 * and send them over SMTP, or save them as .eml files.
 *
 * Example:
 * ---
 * new Email()
 *     .setFrom("sender@example.com", "Sender")
 *     .addTo("alice@example.com", "Alice")
 *     .setSubject("Hello")
 *     .setPlainTextBody("Hello Alice")
 *     .send("smtp://smtp.example.com:587", "user", "password");
 * ---
 */
module postino;

import std.algorithm : map, sort;
import std.array : array, join, split;
import std.algorithm.searching : canFind;
import std.string : replace, toLower, strip;
import std.conv : to;
import std.file : exists, read;
import std.path : baseName, extension;
import std.base64 : Base64;
import std.datetime : Clock, SysTime;
import std.range : chunks;
import std.net.curl : SMTP;
import std.utf : toUTF8, stride;
import std.format : format;
import std.algorithm.searching : startsWith, endsWith, count;
import etc.c.curl : CurlOption, CurlUseSSL;
import core.time : Duration, seconds;

/**
 * Thrown by postino for invalid input: an invalid address, header, Content-ID or MIME type,
 * a missing sender, recipient or file. Errors of the connection and of the SMTP server
 * are std.net.curl.CurlException.
 */
class PostinoException : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/**
 * An OAuth 2.0 access token, for Email.send(url, username, OAuth2(token)).
 * A type of its own, so that a token can't be passed as a password by mistake.
 */
struct OAuth2
{
	/// The access token, as given by the provider (Google, Microsoft, ...)
	string accessToken;
}

version(PostinoPGP)
{
	/**
	 * Checks that gpg runs, answers to --version and is GnuPG 2.1.12 or later, and that
	 * homedir, if given, is a directory. Only with the "pgp" configuration of postino:
	 * `"subConfigurations": {"postino": "pgp"}`.
	 *
	 * send() and save() of a signed or encrypted email do the same check, once per program:
	 * call it to find a problem at startup instead.
	 *
	 * Params:
	 *     executable = The gpg program: a path, or a name looked up in the PATH
	 *     homedir = The GnuPG home directory, with the keyring (gpg's default if not given)
	 *     timeout = How long gpg can take to answer
	 *
	 * Returns: The version of GnuPG, e.g. "2.4.9"
	 *
	 * Throws: PostinoException if gpg can't be run, does not answer in time, is not GnuPG or is too old,
	 *         or if homedir is not a directory
	 *
	 * Example:
	 * ---
	 * writeln("GnuPG ", checkGnuPG("/usr/local/bin/gpg", "/srv/mailer/gnupg"));
	 * ---
	 */
	string checkGnuPG(string executable = "gpg", string homedir = string.init, Duration timeout = defaultGnuPGTimeout)
	{
		if (executable.length == 0)
			throw new PostinoException("checkGnuPG: empty path of gpg");

		if (timeout <= Duration.zero)
			throw new PostinoException("checkGnuPG: the timeout must be positive");

		return GnuPG(executable, homedir, timeout).check();
	}

	/// How long gpg can take to sign or encrypt an email, unless setGnuPG() gives another timeout
	enum Duration defaultGnuPGTimeout = 60.seconds;

	// The gpg program and its home directory (Email.setGnuPG). postino runs gpg as a separate
	// program, always with --batch and loopback pinentry: it never asks anything on screen.
	private struct GnuPG
	{
		string executable = "gpg";
		string homedir;   // gpg's default (GNUPGHOME, ~/.gnupg) if empty
		Duration timeout = defaultGnuPGTimeout;

		// Is gpg there, answering, GnuPG 2.1.12 or later? Returns its version
		string check() const
		{
			import std.file : isDir;
			import std.string : indexOf, lineSplitter;
			import std.algorithm.searching : findSplitAfter;

			if (homedir.length > 0 && (!exists(homedir) || !isDir(homedir)))
				throw new PostinoException("GnuPG home directory not found: " ~ homedir);

			auto result = runGpg(executable, ["--version"], null, timeout);

			if (result.exitCode != 0)
				throw new PostinoException("GnuPG (" ~ executable ~ ") does not answer to --version: " ~ result.lastError);

			string firstLine;
			foreach (line; (cast(string)result.output).lineSplitter) { firstLine = line; break; }

			// "gpg (GnuPG) 2.4.9", or with the name of a distribution: "gpg (GnuPG/MacGPG2) 2.2.41"
			auto found = firstLine.findSplitAfter("(GnuPG");
			auto close = found ? found[1].indexOf(") ") : -1;

			if (!found || close < 0)
				throw new PostinoException(executable ~ " is not GnuPG: it answers `" ~ Email.sanitizeHeader(firstLine) ~ "`");

			string ver = found[1][close + 2 .. $].strip;
			uint[3] numbers;

			foreach (i, part; ver.split("."))
			{
				if (i >= 3) break;
				size_t digits = 0;
				while (digits < part.length && part[digits] >= '0' && part[digits] <= '9') digits++;
				if (digits == 0) break;
				numbers[i] = part[0 .. digits].to!uint;
			}

			if (numbers[0] < 2 || (numbers[0] == 2 && (numbers[1] < 1 || (numbers[1] == 1 && numbers[2] < 12))))
				throw new PostinoException("GnuPG " ~ ver ~ " is too old: postino needs 2.1.12 or later");

			return ver;
		}

		// check(), once per program for each gpg and home directory
		private void ensureChecked() const
		{
			immutable key = executable ~ "\0" ~ homedir;

			synchronized (checkedGnuPGLock)
				if (key in checkedGnuPG)
					return;

			check();

			synchronized (checkedGnuPGLock)
				checkedGnuPG[key] = true;
		}
	}

	private __gshared bool[string] checkedGnuPG;
	private __gshared Object checkedGnuPGLock;

	shared static this() { checkedGnuPGLock = new Object(); }

	// What gpg wrote: stdout, the status lines (--status-fd 2, without "[GNUPG:] ") and the other messages
	private struct GpgResult
	{
		int exitCode;
		ubyte[] output;
		string[] status;
		string[] messages;

		// The last message of gpg, or the exit code
		string lastError() const
		{
			return messages.length > 0 ? messages[$ - 1] : "exit code " ~ exitCode.to!string;
		}
	}

	// Runs gpg with args, writing input to its stdin, and collects what it writes.
	// Input and output go through threads of their own: gpg may write before it has read everything.
	// If gpg takes longer than timeout (a smartcard waiting for a touch, a stuck gpg-agent) it is
	// killed and runGpg throws: send() never waits forever.
	private GpgResult runGpg(string executable, string[] args, const(ubyte)[] input, Duration timeout)
	{
		import std.process : pipeProcess, Redirect, wait, kill, ProcessException, ProcessPipes;
		import core.thread : Thread;
		import core.sync.event : Event;
		import core.atomic : atomicStore, atomicLoad;

		ProcessPipes pipes;

		try pipes = pipeProcess([executable] ~ args, Redirect.all);
		catch (ProcessException e) throw new PostinoException("Can't run GnuPG (" ~ executable ~ "): " ~ e.msg);

		auto writer = new Thread({
			version(Posix)
			{
				// gpg may exit before reading all the input: a write error here, not a SIGPIPE that ends the program
				import core.sys.posix.signal : sigset_t, sigemptyset, sigaddset, pthread_sigmask, SIG_BLOCK, SIGPIPE;
				sigset_t set;
				sigemptyset(&set);
				sigaddset(&set, SIGPIPE);
				pthread_sigmask(SIG_BLOCK, &set, null);
			}

			// gpg stopped reading: its exit code and status say why
			try { if (input.length > 0) pipes.stdin.rawWrite(input); }
			catch (Exception) { }

			try pipes.stdin.close();
			catch (Exception) { }
		});

		string errors;
		auto reader = new Thread({
			try {
				foreach (chunk; pipes.stderr.byChunk(4096))
					errors ~= cast(string)chunk.idup;
			}
			catch (Exception) { }
		});

		// Killed when the time is up; set means that gpg is done
		Event done;
		done.initialize(true, false);
		shared bool timedOut;

		auto watchdog = new Thread({
			if (done.wait(timeout))
				return;

			atomicStore(timedOut, true);
			version(Posix) { import core.sys.posix.signal : SIGKILL; try kill(pipes.pid, SIGKILL); catch (Exception) { } }
			else try kill(pipes.pid); catch (Exception) { }
		});

		writer.start();
		reader.start();
		watchdog.start();

		GpgResult result;
		string readError;

		try {
			foreach (chunk; pipes.stdout.byChunk(65_536))
				result.output ~= chunk;
		}
		catch (Exception e) {
			import std.process : kill;
			readError = e.msg;
			try kill(pipes.pid); catch (Exception) { }
		}

		// Whatever happened, the threads end and gpg is waited for: no zombie process
		writer.join(false);
		reader.join(false);
		result.exitCode = wait(pipes.pid);

		done.setIfInitialized();
		watchdog.join(false);

		if (atomicLoad(timedOut))
			throw new PostinoException("GnuPG did not answer within " ~ timeout.toString ~ ": stopped");

		if (readError.length > 0)
			throw new PostinoException("Can't read the output of GnuPG: " ~ readError);

		parseGpgErrors(result, errors);
		return result;
	}

	// The status lines and messages of gpg, from what it wrote on stderr
	private void parseGpgErrors(ref GpgResult result, string errors)
	{
		import std.string : lineSplitter;

		foreach (line; errors.lineSplitter)
		{
			if (line.startsWith("[GNUPG:] "))
				result.status ~= line["[GNUPG:] ".length .. $];
			else if (line.strip.length > 0)
				result.messages ~= Email.sanitizeHeader(line);
		}
	}
}

/**
 * An email message. Every setter returns the same object, so calls can be chained.
 * Addresses are checked when they are added; send() delivers to every To, Cc and Bcc
 * recipient, and save() writes the same message as an .eml file.
 */
class Email
{
	/**
	 * Sets the sender's email address and optional display name.
	 *
	 * Params:
	 *     address = The sender's email address
	 *     name = Optional display name for the sender
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the address is not a valid email address
	 *
	 * Example:
	 * ---
	 * email.setFrom("sender@example.com", "John Doe")
	 *      .addTo("recipient@example.com");
	 * ---
	 */
	auto setFrom(string address, string name = string.init)
	{
		this.from = Recipient(validateEmailAddress(address), validateText("name", name));
		return renew();
	}

	/**
	 * Adds a recipient to the email's "To" field.
	 * Multiple recipients can be added by calling this method multiple times.
	 *
	 * Params:
	 *     address = The recipient's email address
	 *     name = Optional display name for the recipient
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the address is not a valid email address
	 *
	 * Example:
	 * ---
	 * email.addTo("recipient1@example.com", "Jane Smith")
	 *      .addTo("recipient2@example.com");
	 * ---
	 */
	auto addTo(string address, string name = string.init)
	{
		this.to ~= Recipient(validateEmailAddress(address), validateText("name", name));
		return renew();
	}

	/**
	 * Sets the email subject line.
	 * The subject will be automatically encoded if it contains non-ASCII characters.
	 *
	 * Params:
	 *     subject = The email subject
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Example:
	 * ---
	 * email.setSubject("Important Meeting Tomorrow")
	 *      .addTo("team@example.com");
	 * ---
	 */
	auto setSubject(string subject)
	{
		this.subject = validateText("subject", subject);
		return renew();
	}

	/**
	 * Adds a recipient to the email's "Cc" (Carbon Copy) field.
	 * Multiple Cc recipients can be added by calling this method multiple times.
	 * Cc recipients receive the email and are listed in the "Cc" header.
	 *
	 * Params:
	 *     address = The Cc recipient's email address
	 *     name = Optional display name for the recipient
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the address is not a valid email address
	 *
	 * Example:
	 * ---
	 * email.addCc("manager@example.com", "Project Manager")
	 *      .addCc("team@example.com");
	 * ---
	 */
	auto addCc(string address, string name = string.init)
	{
		this.cc ~= Recipient(validateEmailAddress(address), validateText("name", name));
		return renew();
	}

	/**
	 * Adds a recipient to the email's "Bcc" (Blind Carbon Copy) field.
	 * Multiple Bcc recipients can be added by calling this method multiple times.
	 * Bcc recipients receive the email but are never written in its headers,
	 * so the other recipients cannot see them.
	 *
	 * Params:
	 *     address = The Bcc recipient's email address
	 *     name = Optional display name for the recipient
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the address is not a valid email address
	 *
	 * Example:
	 * ---
	 * email.addBcc("archive@example.com", "Email Archive")
	 *      .addBcc("backup@example.com");
	 * ---
	 */
	auto addBcc(string address, string name = string.init)
	{
		this.bcc ~= Recipient(validateEmailAddress(address), validateText("name", name));
		return renew();
	}

	/**
	 * Sets the "Reply-To" email address for the email.
	 * This determines where replies to this email will be sent.
	 *
	 * Params:
	 *     address = The reply-to email address
	 *     name = Optional display name for the reply-to address
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the address is not a valid email address
	 *
	 * Example:
	 * ---
	 * email.setReplyTo("noreply@example.com", "No Reply")
	 *      .setSubject("Newsletter");
	 * ---
	 */
	auto setReplyTo(string address, string name = string.init)
	{
		this.replyTo = Recipient(validateEmailAddress(address), validateText("name", name));
		return renew();
	}

	/**
	 * Sets the plain text body of the email.
	 * This will be displayed in email clients that don't support HTML.
	 *
	 * Params:
	 *     body = The plain text content of the email
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Example:
	 * ---
	 * email.setPlainTextBody("Hello,\n\nThis is a plain text email.")
	 *      .setHtmlBody("<h1>Hello!</h1>");
	 * ---
	 */
	auto setPlainTextBody(string body)
	{
		this.plainTextBody = validateText("plain text body", body);
		return renew();
	}

	/**
	 * Sets the HTML body of the email.
	 * This allows for rich formatting, images, and styling.
	 *
	 * Params:
	 *     body = The HTML content of the email
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Example:
	 * ---
	 * email.setHtmlBody("<html><body><h1>Hello!</h1></body></html>")
	 *      .addAttachment("/path/to/file.pdf");
	 * ---
	 */
	auto setHtmlBody(string body)
	{
		this.htmlBody = validateText("html body", body);
		return renew();
	}

	/**
	 * Adds a custom header, e.g. List-Unsubscribe, In-Reply-To, References or X-Mailer.
	 * The same header can be added more than once; headers are written in the order they are added.
	 * Non-ASCII values are encoded according to RFC 2047, which is right for unstructured headers
	 * (X-..., Comments, Keywords): in structured ones (List-Unsubscribe, In-Reply-To, References)
	 * use ASCII only, e.g. percent-encoded URLs.
	 *
	 * The headers that postino writes itself can't be added: MIME-Version, Date, Message-ID,
	 * From, To, Cc, Bcc, Reply-To, Subject and the Content-* headers.
	 *
	 * Params:
	 *     name = Header name, e.g. "List-Unsubscribe"
	 *     value = Header value, without CR or LF
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the name is not valid or is reserved, or the value contains CR, LF or NUL
	 *
	 * Example:
	 * ---
	 * email.addHeader("List-Unsubscribe", "<https://example.com/unsubscribe?id=42>, <mailto:unsubscribe@example.com>")
	 *      .addHeader("List-Unsubscribe-Post", "List-Unsubscribe=One-Click");
	 * ---
	 */
	auto addHeader(string name, string value)
	{
		this.headers ~= Header(validateHeaderName(name), validateHeaderValue(name, value));
		return renew();
	}

	/**
	 * Embeds a file in the email (inline attachment), to show it in the HTML body
	 * through its Content-ID: `<img src="cid:logo">`.
	 * The file is read when the email is sent or saved.
	 *
	 * Params:
	 *     path = Path to the file to embed
	 *     cid = Content-ID for referencing in HTML (e.g., "logo" for src="cid:logo")
	 *     mimeType = Optional MIME type (detected from the extension if not provided)
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if path is empty, or cid or mimeType are not valid.
	 *         A missing or unreadable file is reported by send() and save()
	 *
	 * Example:
	 * ---
	 * email.embedFile("/path/to/logo.png", "logo")
	 *      .setHtmlBody("<img src='cid:logo'>");
	 * ---
	 */
	auto embedFile(string path, string cid, string mimeType = string.init)
	{
		if (path.length == 0)
			throw new PostinoException("embedFile: empty path");

		if (mimeType.length == 0)
			mimeType = getMimeType(path);

		this.embeddedFiles[validateContentId(cid)] = Attachment(validateText("file name", baseName(path)), path, null, validateMimeType(mimeType), true);
		return renew();
	}

	/**
	 * Embeds data from memory in the email (inline attachment), to show it in the HTML body
	 * through its Content-ID. The data is copied: changing the array afterwards does not change the email.
	 *
	 * Params:
	 *     data = The content, e.g. the bytes of a PNG image
	 *     cid = Content-ID for referencing in HTML (e.g., "chart" for src="cid:chart")
	 *     mimeType = MIME type of the data (e.g., "image/png")
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if cid or mimeType are not valid
	 *
	 * Example:
	 * ---
	 * email.addEmbeddedFile(png, "chart", "image/png")
	 *      .setHtmlBody("<img src='cid:chart'>");
	 * ---
	 */
	auto addEmbeddedFile(const(ubyte)[] data, string cid, string mimeType)
	{
		if (mimeType.length == 0)
			mimeType = "application/octet-stream";

		this.embeddedFiles[validateContentId(cid)] = Attachment(string.init, string.init, data.idup, validateMimeType(mimeType), false);
		return renew();
	}

	/// Old name of embedFile(). A string given here is always read as a file path, never used as data.
	deprecated("use embedFile(path, cid): a string passed to addEmbeddedFile is read as a file path")
	auto addEmbeddedFile(string path, string cid, string mimeType = string.init)
	{
		return embedFile(path, cid, mimeType);
	}

	/**
	 * Attaches a file to the email. Attachments appear as downloadable files in the email client.
	 * The file is read when the email is sent or saved.
	 *
	 * Params:
	 *     path = Path to the file to attach
	 *     mimeType = Optional MIME type (detected from the extension if not provided)
	 *     name = Optional file name shown to the recipient (the base name of path if not provided)
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if path is empty or mimeType is not valid.
	 *         A missing or unreadable file is reported by send() and save()
	 *
	 * Example:
	 * ---
	 * email.attachFile("/path/to/document.pdf")
	 *      .attachFile("/tmp/export-1234.csv", "text/csv", "orders.csv");
	 * ---
	 */
	auto attachFile(string path, string mimeType = string.init, string name = string.init)
	{
		if (path.length == 0)
			throw new PostinoException("attachFile: empty path");

		if (name.length == 0)
			name = baseName(path);

		if (mimeType.length == 0)
			mimeType = getMimeType(path);

		this.attachments ~= Attachment(validateText("file name", name), path, null, validateMimeType(mimeType), true);
		return renew();
	}

	/**
	 * Attaches data from memory to the email. The data is copied: changing the array
	 * afterwards does not change the email. For text, pass `text.representation`
	 * (from std.string).
	 *
	 * Params:
	 *     data = The content of the file
	 *     mimeType = MIME type of the data (detected from the extension of name if empty)
	 *     name = File name shown to the recipient (a random one if not provided)
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if mimeType or name are not valid
	 *
	 * Example:
	 * ---
	 * import std.string : representation;
	 * email.addAttachment(pdfBytes, "application/pdf", "invoice.pdf")
	 *      .addAttachment(csv.representation, "text/csv", "orders.csv");
	 * ---
	 */
	auto addAttachment(const(ubyte)[] data, string mimeType, string name = string.init)
	{
		import std.uuid : randomUUID;

		if (name.length == 0)
			name = randomUUID().toString();

		if (mimeType.length == 0)
			mimeType = getMimeType(name);

		this.attachments ~= Attachment(validateText("file name", name), string.init, data.idup, validateMimeType(mimeType), false);
		return renew();
	}

	/// Old name of attachFile(). A string given here is always read as a file path, never used as data.
	deprecated("use attachFile(path): a string passed to addAttachment is read as a file path")
	auto addAttachment(string path, string mimeType = string.init, string name = string.init)
	{
		return attachFile(path, mimeType, name);
	}

	/// Removes every recipient added with addTo().
	auto clearTo() { this.to = null; return renew(); }

	/// Removes every recipient added with addCc().
	auto clearCc() { this.cc = null; return renew(); }

	/// Removes every recipient added with addBcc().
	auto clearBcc() { this.bcc = null; return renew(); }

	/// Removes every header added with addHeader().
	auto clearHeaders() { this.headers = null; return renew(); }

	/// Removes every file added with addEmbeddedFile().
	auto clearEmbeddedFiles() { this.embeddedFiles = null; return renew(); }

	/// Removes every file added with addAttachment().
	auto clearAttachments() { this.attachments = null; return renew(); }

	version(PostinoPGP)
	{
		/**
		 * Chooses the gpg program and the keyring used by signWith() and encrypt().
		 * Without it, postino runs "gpg" from the PATH with its default keyring.
		 * gpg (GnuPG 2.1.12 or later) is checked when the email is sent or saved; checkGnuPG()
		 * does the same check at once. Only with the "pgp" configuration.
		 *
		 * gpg runs as a separate program, always with --batch and loopback pinentry:
		 * it never asks anything on screen.
		 *
		 * If gpg takes longer than timeout, for example with a key on a smartcard that waits
		 * for a touch or PIN, or a stuck gpg-agent, it is stopped and send() or save() throw.
		 *
		 * Params:
		 *     executable = The gpg program: a path, or a name looked up in the PATH
		 *     homedir = The GnuPG home directory, with the keyring (gpg's default, GNUPGHOME or ~/.gnupg, if not given)
		 *     timeout = How long gpg can take to sign or encrypt the email (defaultGnuPGTimeout, one minute)
		 *
		 * Returns: Reference to this Email object for method chaining
		 *
		 * Throws: PostinoException if executable is empty or timeout is not positive
		 *
		 * Example:
		 * ---
		 * import core.time : seconds;
		 * email.setGnuPG("/opt/homebrew/bin/gpg", "/srv/mailer/gnupg", 20.seconds);
		 * ---
		 */
		auto setGnuPG(string executable = "gpg", string homedir = string.init, Duration timeout = defaultGnuPGTimeout)
		{
			if (executable.length == 0)
				throw new PostinoException("setGnuPG: empty path of gpg");

			if (timeout <= Duration.zero)
				throw new PostinoException("setGnuPG: the timeout must be positive");

			this.gnupg = GnuPG(executable, homedir, timeout);
			return renew();
		}

		/**
		 * Encrypts also for keys that the keyring does not consider valid (gpg --trust-model always).
		 * Without it, a recipient whose key is not signed or trusted in the keyring makes send()
		 * and save() throw. Use it only with a keyring whose keys you added yourself, e.g. one
		 * dedicated to the program. Only with the "pgp" configuration.
		 *
		 * Params:
		 *     enabled = false to check the validity of the keys again
		 *
		 * Returns: Reference to this Email object for method chaining
		 *
		 * Example:
		 * ---
		 * email.setGnuPG("gpg", "/srv/mailer/gnupg")
		 *      .trustAllKeys()
		 *      .encrypt();
		 * ---
		 */
		auto trustAllKeys(bool enabled = true)
		{
			this.trustAll = enabled;
			return renew();
		}

		/**
		 * Signs the email with OpenPGP (PGP/MIME, RFC 3156): multipart/signed, or signed and
		 * encrypted together with encrypt(). The headers (From, To, Subject, ...) are not signed:
		 * the body, the embedded files and the attachments are.
		 * Only with the "pgp" configuration.
		 *
		 * The key must be in the keyring, with its secret part. gpg never asks for the passphrase:
		 * pass it here if the key has one and the gpg-agent does not have it already, or send()
		 * and save() throw. The passphrase is kept in this object until it is destroyed.
		 *
		 * Params:
		 *     key = The signing key: an email address of one of its user IDs, or its
		 *           fingerprint (40 or 64 hex digits) or long key ID (16 hex digits)
		 *     passphrase = The passphrase of the key, if it has one
		 *
		 * Returns: Reference to this Email object for method chaining
		 *
		 * Throws: PostinoException if key is not an email address, a fingerprint or a long key ID,
		 *         or if the passphrase contains a line break or NUL
		 *
		 * Example:
		 * ---
		 * email.setFrom("sender@example.com")
		 *      .signWith("sender@example.com", passphrase);
		 * ---
		 */
		auto signWith(string key, string passphrase = string.init)
		{
			if (passphrase.canFind('\n') || passphrase.canFind('\r') || passphrase.canFind('\0'))
				throw new PostinoException("signWith: the passphrase can't contain line breaks or NUL");

			this.signingKey = gpgKeySpec(key);
			this.passphrase = passphrase;
			return renew();
		}

		/// Stops signing the email. The passphrase given to signWith() is forgotten.
		auto clearSignature()
		{
			this.signingKey = null;
			this.passphrase = null;
			return renew();
		}

		/**
		 * Encrypts the email with OpenPGP (PGP/MIME, RFC 3156, multipart/encrypted) for every
		 * To, Cc and Bcc recipient, and for the signing key of signWith(), if any, so that the
		 * sender can read the copy it keeps. Only with the "pgp" configuration.
		 *
		 * Each recipient's key is looked up in the keyring by email address (an exact match of
		 * the address in a user ID), or is the one given with setRecipientKey(). Keys are never
		 * looked up on the network (WKD, keyservers): only the keyring counts. If a recipient
		 * has no valid key, send() and save() throw and nothing is sent: no one receives a message
		 * they can't read, and nothing is sent in clear.
		 *
		 * The headers (Subject included) are not encrypted. Bcc recipients are hidden recipients
		 * (gpg --hidden-recipient): the others can see that the message is encrypted for one more key,
		 * not whose it is.
		 *
		 * Params:
		 *     enabled = false to stop encrypting
		 *
		 * Returns: Reference to this Email object for method chaining
		 *
		 * Example:
		 * ---
		 * email.addTo("alice@example.com")
		 *      .signWith("sender@example.com", passphrase)
		 *      .encrypt();
		 * ---
		 */
		auto encrypt(bool enabled = true)
		{
			this.encrypted = enabled;
			return renew();
		}

		/**
		 * Uses a specific key to encrypt for a recipient, instead of the one found by its email
		 * address: when the address is not in the user IDs of the key, or more keys have it.
		 * Only with the "pgp" configuration.
		 *
		 * Params:
		 *     address = The recipient, as given to addTo(), addCc() or addBcc()
		 *     key = The key: its fingerprint (40 or 64 hex digits), long key ID (16 hex digits), or an email address of it
		 *
		 * Returns: Reference to this Email object for method chaining
		 *
		 * Throws: PostinoException if address or key are not valid
		 *
		 * Example:
		 * ---
		 * email.addTo("alice@example.com")
		 *      .setRecipientKey("alice@example.com", "0123456789ABCDEF0123456789ABCDEF01234567")
		 *      .encrypt();
		 * ---
		 */
		auto setRecipientKey(string address, string key)
		{
			this.recipientKeys[recipientKeyMapKey(address)] = gpgKeySpec(key);
			return renew();
		}

		/// Removes every recipient key mapping added with setRecipientKey().
		auto clearRecipientKeys()
		{
			this.recipientKeys = null;
			return renew();
		}
	}

	/**
	 * Makes the next send() or save() build a new message: new Date, Message-ID and boundaries,
	 * and the files of attachFile() and embedFile() are read again.
	 * Without it, send() and save() reuse the message built the first time, until a setter changes the email.
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Example:
	 * ---
	 * email.send(url, user, password);    // message A
	 * email.save("sent/a.eml");           // the same message A
	 * email.renew().send(url, user, password); // message B, with a new Message-ID
	 * ---
	 */
	auto renew()
	{
		builtMessage = null;
		return this;
	}

	/**
	 * Returns a copy of this email, to change it without touching the original:
	 * for example the same message for many recipients, one at a time.
	 * The copy shares the data of the attachments added from memory, so don't modify those arrays.
	 *
	 * Example:
	 * ---
	 * auto newsletter = new Email()
	 *     .setFrom("news@example.com")
	 *     .setSubject("News")
	 *     .setHtmlBody(html);
	 *
	 * auto smtp = SMTP(); // the same SMTP object reuses the connection
	 *
	 * foreach (subscriber; subscribers)
	 *     newsletter.clone()
	 *         .addTo(subscriber.email, subscriber.name)
	 *         .addHeader("List-Unsubscribe", "<https://example.com/unsubscribe?id=" ~ subscriber.id ~ ">")
	 *         .send("smtp://smtp.example.com:587", "user", "password", smtp);
	 * ---
	 */
	Email clone()
	{
		auto copy = new Email();
		copy.from = from;
		copy.to = to.dup;
		copy.cc = cc.dup;
		copy.bcc = bcc.dup;
		copy.replyTo = replyTo;
		copy.subject = subject;
		copy.headers = headers.dup;
		copy.plainTextBody = plainTextBody;
		copy.htmlBody = htmlBody;
		copy.embeddedFiles = embeddedFiles.dup;
		copy.attachments = attachments.dup;

		version(PostinoPGP)
		{
			copy.gnupg = gnupg;
			copy.trustAll = trustAll;
			copy.signingKey = signingKey;
			copy.passphrase = passphrase;
			copy.encrypted = encrypted;
			copy.recipientKeys = recipientKeys.dup;
		}

		return copy;
	}

	/**
	 * Sends the email using the specified SMTP server.
	 * The email is delivered to every To, Cc and Bcc recipient.
	 *
	 * Use "smtps://" for implicit TLS (usually port 465) and "smtp://" for
	 * plain SMTP (port 25) or STARTTLS (usually port 587). With "smtp://" and a
	 * username and password, STARTTLS is required, so the credentials never
	 * travel in clear: the server must support it, or send() throws.
	 * Servers on localhost are the exception.
	 *
	 * Pass the same smtp object to many sends to reuse the connection. Each send sets its own
	 * credentials on it, or none: those of a previous send are never reused.
	 *
	 * Params:
	 *     smtpServerUrl = SMTP server URL (e.g., "smtps://smtp.gmail.com:465" or "smtp://smtp.example.com:587")
	 *     username = SMTP authentication username (optional)
	 *     password = SMTP authentication password (optional)
	 *     smtp = Pre-configured SMTP object (optional)
	 *
	 * Returns: true if the email was sent successfully
	 *
	 * Throws: PostinoException if the URL is not valid (credentials, "?" or "#" in it), if the email has
	 *         no sender or no recipients, or if a file to attach is missing or unreadable;
	 *         CurlException if the connection, TLS, authentication or the SMTP operation fails
	 *
	 * Example:
	 * ---
	 * email.send("smtps://smtp.gmail.com:465", "user@gmail.com", "app_password");
	 * email.send("smtp://smtp.example.com:587", "user", "password"); // STARTTLS
	 * email.send("smtp://localhost:25"); // No authentication
	 * ---
	 */
	bool send(string smtpServerUrl, string username = string.init, string password = string.init, SMTP smtp = SMTP())
	{
		immutable hasCredentials = username.length > 0 && password.length > 0;

		// A reused SMTP object may hold the credentials or the token of a previous send
		clearCredentials(smtp);

		if (hasCredentials)
			smtp.setAuthentication(username, password);

		return deliver(smtpServerUrl, hasCredentials, smtp);
	}

	/**
	 * Sends the email authenticating with an OAuth 2.0 access token (SASL XOAUTH2),
	 * as Gmail and Microsoft 365 require when passwords are not allowed.
	 * Getting and refreshing the token is up to you; postino only sends it.
	 *
	 * As with the password version, "smtp://" requires STARTTLS, except on localhost.
	 *
	 * Params:
	 *     smtpServerUrl = SMTP server URL (e.g., "smtp://smtp.office365.com:587" or "smtps://smtp.gmail.com:465")
	 *     username = The account the token belongs to, usually its email address
	 *     auth = The OAuth 2.0 access token, as OAuth2(token)
	 *     smtp = Pre-configured SMTP object (optional)
	 *
	 * Returns: true if the email was sent successfully
	 *
	 * Throws: PostinoException if username or the token are empty, if the URL is not valid, if the email
	 *         has no sender or no recipients, or if a file to attach is missing or unreadable;
	 *         CurlException if the server refuses the token or the SMTP operation fails
	 *
	 * Example:
	 * ---
	 * email.send("smtp://smtp.office365.com:587", "user@example.com", OAuth2(accessToken));
	 * ---
	 */
	bool send(string smtpServerUrl, string username, OAuth2 auth, SMTP smtp = SMTP())
	{
		if (username.length == 0 || auth.accessToken.length == 0)
			throw new PostinoException("OAuth2 needs a username and an access token");

		clearCredentials(smtp);
		smtp.handle.set(CurlOption.username, username);
		smtp.handle.set(curlOptionXOAuth2Bearer, auth.accessToken);

		return deliver(smtpServerUrl, true, smtp);
	}

	/**
	 * Saves the email as a .eml file to the specified path.
	 * The .eml format is a standard email format that can be opened by most email clients.
	 * The file contains exactly the message that send() would deliver: Bcc recipients are not in it.
	 * The message is built once: after a send(), save() writes the same message, with the same
	 * Date, Message-ID and boundaries, for example to keep a copy of what was sent.
	 * Any setter, or renew(), makes the next send() or save() build a new one.
	 *
	 * Params:
	 *     path = The file path where the .eml file will be saved
	 *
	 * Returns: Reference to this Email object for method chaining
	 *
	 * Throws: PostinoException if the email has no sender or no recipients, if a file to attach is missing,
	 *         or if the file cannot be written to the specified path
	 *
	 * Example:
	 * ---
	 * email.setFrom("sender@example.com")
	 *      .addTo("recipient@example.com")
	 *      .setSubject("Test Email")
	 *      .setPlainTextBody("Hello World!")
	 *      .save("/path/to/email.eml");
	 * ---
	 */
	auto save(string path)
	{
		import std.file : write;
		write(path, build());
		return this;
	}

   private:

	// CURLOPT_XOAUTH2_BEARER, missing from etc.c.curl
	enum curlOptionXOAuth2Bearer = cast(CurlOption)10_220;

	// Forget username, password and token: each send sets its own, or none
	static void clearCredentials(SMTP smtp)
	{
		smtp.handle.clear(CurlOption.userpwd);
		smtp.handle.clear(CurlOption.username);
		smtp.handle.clear(CurlOption.password);
		smtp.handle.clear(curlOptionXOAuth2Bearer);
	}

	bool deliver(string smtpServerUrl, bool hasCredentials, SMTP smtp)
	{
		// Check the URL and build first: nothing is sent if something is wrong
		immutable startTls = requiresStartTls(smtpServerUrl);
		string message = build();

		smtp.url = smtpServerUrl; // sets use_ssl for smtps://

		// Never send credentials in clear: plain smtp:// must upgrade the connection with STARTTLS.
		// Set at every send: a reused SMTP object keeps the value of the previous one.
		if (smtpServerUrl.toLower.startsWith("smtp://"))
			smtp.handle.set(CurlOption.use_ssl, hasCredentials && startTls ? CurlUseSSL.all : CurlUseSSL.none);

		// Envelope recipients: To, Cc and Bcc. Bcc is not written in the headers.
		smtp.mailTo = envelopeRecipients().map!(r => formatEmailOnly(r).to!(const(char)[])).array;
		smtp.mailFrom = formatEmailOnly(from);
		smtp.message = message;

		smtp.perform();
		return true;
	}

	struct Attachment
	{
		string name;
		string path;
		immutable(ubyte)[] data;   // a copy: the caller can't change it afterwards
		string mimeType;
		bool fromFile;
	}

	struct Header
	{
		string name;
		string value;
	}

	struct Recipient
	{
		string address;
		string name;
	}

	// A random boundary that does not appear in the parts it separates, so no content can close a part
	static string randomBoundary(string prefix, string[] parts)
	{
		import std.uuid : randomUUID;
		import std.algorithm.searching : any;

		while (true)
		{
			string boundary = "postino_" ~ prefix ~ "_" ~ randomUUID().toString().replace("-", "") ~ randomUUID().toString().replace("-", "");

			if (!parts.any!(p => p.canFind(boundary)))
				return boundary;
		}
	}

	// The message, built once: send() and save() use the same one, with the same Date, Message-ID
	// and boundaries, until a setter changes the email
	string build()
	{
		if (builtMessage is null)
			builtMessage = compose();

		return builtMessage;
	}

	string compose()
	{
		if (from.address.length == 0)
			throw new PostinoException("Missing sender: call setFrom()");

		if (to.length + cc.length + bcc.length == 0)
			throw new PostinoException("Missing recipients: call addTo(), addCc() or addBcc()");

		// Headers. Bcc recipients are never written here, or everyone would see them.
		string result = "MIME-Version: 1.0\r\n";
		result ~= "Date: " ~ formatDate(Clock.currTime) ~ "\r\n";
		result ~= "Message-ID: " ~ messageId() ~ "\r\n";
		result ~= "From: " ~ formatRecipient(from) ~ "\r\n";

		if (to.length > 0)
			result ~= "To: " ~ to.map!(r => formatRecipient(r)).join(",\r\n ") ~ "\r\n";
		else
			result ~= "To: undisclosed-recipients:;\r\n";

		if (cc.length > 0)
			result ~= "Cc: " ~ cc.map!(r => formatRecipient(r)).join(",\r\n ") ~ "\r\n";

		if (replyTo.address.length > 0)
			result ~= "Reply-To: " ~ formatRecipient(replyTo) ~ "\r\n";

		result ~= "Subject: " ~ encodeHeaderText(subject, true) ~ "\r\n";

		foreach (header; headers)
			result ~= header.name ~ ": " ~ encodeHeaderText(header.value) ~ "\r\n";

		// Body: text and html are alternatives, embedded files are related to them,
		// attachments are mixed with all of that.
		string[] alternatives;

		if (plainTextBody.length > 0 || htmlBody.length == 0)
			alternatives ~= buildTextPart("text/plain", plainTextBody);

		if (htmlBody.length > 0)
			alternatives ~= buildTextPart("text/html", htmlBody);

		string content = alternatives.length == 1 ? alternatives[0] : buildMultipart("alternative", alternatives);

		if (embeddedFiles.length > 0) {
			string[] related = [content];

			foreach (cid; embeddedFiles.keys.sort)
				related ~= buildEmbeddedFile(embeddedFiles[cid], cid);

			content = buildMultipart("related", related);
		}

		if (attachments.length > 0) {
			string[] mixed = [content];

			foreach (ref attachment; attachments)
				mixed ~= buildAttachment(attachment);

			content = buildMultipart("mixed", mixed);
		}

		// OpenPGP: the whole body, signed or encrypted, in one more part
		version(PostinoPGP)
			content = protectWithOpenPGP(content);

		return result ~ content;
	}

	// Everyone who receives the email: To, Cc and Bcc
	Recipient[] envelopeRecipients()
	{
		return to ~ cc ~ bcc;
	}

	// A MIME part (headers, empty line, body) made of other parts
	string buildMultipart(string subtype, string[] parts, string parameters = string.init)
	{
		string boundary = randomBoundary(subtype, parts);
		string result = "Content-Type: multipart/" ~ subtype ~ parameters ~ "; boundary=\"" ~ boundary ~ "\"\r\n\r\n";

		foreach (part; parts)
			result ~= "--" ~ boundary ~ "\r\n" ~ part ~ "\r\n";

		result ~= "--" ~ boundary ~ "--\r\n";
		return result;
	}

	version(PostinoPGP)
	{
		// A key as gpg wants it: "<address>" (an exact match of the address in a user ID, not a
		// substring) or a hex fingerprint. Nothing else: no gpg option can be passed this way.
		static string gpgKeySpec(string key)
		{
			import std.ascii : isHexDigit, toUpper;

			string spec = key.strip;

			if (spec.canFind('@'))
				return "<" ~ validateEmailAddress(spec) ~ ">";

			if (spec.startsWith("0x") || spec.startsWith("0X"))
				spec = spec[2 .. $];

			string hex = "";
			foreach (char c; spec)
			{
				if (c == ' ') continue;
				if (!isHexDigit(c))
					throw new PostinoException("Invalid OpenPGP key `" ~ sanitizeHeader(key) ~ "`: use an email address, a fingerprint or a long key ID");
				hex ~= toUpper(c);
			}

			if (hex.length != 16 && hex.length != 40 && hex.length != 64)
				throw new PostinoException("Invalid OpenPGP key `" ~ sanitizeHeader(key) ~ "`: a fingerprint has 40 or 64 hex digits, a long key ID 16");

			return hex;
		}

		// Normalized key for the recipient-key map: the ASCII domain is case-insensitive.
		static string recipientKeyMapKey(string address)
		{
			import std.string : indexOf, toLower;

			immutable clean = validateEmailAddress(address);
			immutable at = clean.indexOf('@');
			return clean[0 .. at] ~ "@" ~ clean[at + 1 .. $].toLower;
		}

		// The key to encrypt for a recipient: the one of setRecipientKey(), or its address
		string recipientKey(Recipient recipient)
		{
			immutable key = recipientKeyMapKey(recipient.address);

			if (auto mapped = key in recipientKeys)
				return *mapped;

			immutable address = validateEmailAddress(recipient.address);
			return "<" ~ address ~ ">";
		}

		// The body signed (multipart/signed) or encrypted (multipart/encrypted), as RFC 3156 says.
		// content is a MIME part with CRLF line endings and 7-bit only (quoted-printable and base64):
		// what is signed is exactly what is sent.
		string protectWithOpenPGP(string content)
		{
			if (signingKey.length == 0 && !encrypted)
				return content;

			gnupg.ensureChecked();

			string[] args = ["--batch", "--no-tty", "--status-fd", "2", "--pinentry-mode", "loopback"];

			if (gnupg.homedir.length > 0)
				args ~= ["--homedir", gnupg.homedir];

			if (passphrase.length > 0)
				args ~= ["--passphrase-fd", "0"]; // the first line of stdin, before the message

			args ~= "--armor";

			if (signingKey.length > 0)
				args ~= ["--local-user", signingKey];

			if (encrypted) {
				// Keys only from the keyring: gpg would otherwise look up the missing ones on the
				// recipients' domains (WKD), telling them who is writing to whom
				args ~= "--no-auto-key-locate";

				if (trustAll)
					args ~= ["--trust-model", "always"];

				args ~= signingKey.length > 0 ? ["--sign", "--encrypt"] : ["--encrypt"];

				foreach (recipient; to ~ cc)
					args ~= ["--recipient", recipientKey(recipient)];

				foreach (recipient; bcc)
					args ~= ["--hidden-recipient", recipientKey(recipient)];

				// The sender's copy, e.g. in the Sent folder
				if (signingKey.length > 0)
					args ~= ["--recipient", signingKey];
			}
			else args ~= "--detach-sign";

			const(ubyte)[] input = cast(const(ubyte)[])(passphrase.length > 0 ? passphrase ~ "\n" ~ content : content);
			auto result = runGpg(gnupg.executable, args, input, gnupg.timeout);

			if (result.exitCode != 0 || result.output.length == 0)
				throw new PostinoException((encrypted ? "OpenPGP encryption failed: " : "OpenPGP signature failed: ") ~ gpgFailure(result));

			// Armored text, with CRLF line endings as every line of the message
			string armored = (cast(string)result.output.idup).replace("\r\n", "\n").replace("\n", "\r\n");

			if (encrypted) {
				string versionPart = "Content-Type: application/pgp-encrypted\r\n"
					~ "Content-Description: PGP/MIME version identification\r\n\r\n"
					~ "Version: 1\r\n";

				string encryptedPart = "Content-Type: application/octet-stream; name=\"encrypted.asc\"\r\n"
					~ "Content-Description: OpenPGP encrypted message\r\n"
					~ "Content-Disposition: inline; filename=\"encrypted.asc\"\r\n\r\n"
					~ armored;

				return buildMultipart("encrypted", [versionPart, encryptedPart], "; protocol=\"application/pgp-encrypted\"");
			}

			string signaturePart = "Content-Type: application/pgp-signature; name=\"signature.asc\"\r\n"
				~ "Content-Description: OpenPGP digital signature\r\n"
				~ "Content-Disposition: attachment; filename=\"signature.asc\"\r\n\r\n"
				~ armored;

			return buildMultipart("signed", [content, signaturePart],
				"; micalg=" ~ micalg(result) ~ ";\r\n protocol=\"application/pgp-signature\"");
		}

		// micalg of multipart/signed: the hash algorithm gpg used, from SIG_CREATED
		static string micalg(GpgResult result)
		{
			static immutable string[string] names = [
				"1" : "pgp-md5", "2" : "pgp-sha1", "3" : "pgp-ripemd160",
				"8" : "pgp-sha256", "9" : "pgp-sha384", "10" : "pgp-sha512", "11" : "pgp-sha224"
			];

			foreach (line; result.status)
			{
				auto fields = line.split(" ");

				if (fields.length > 3 && fields[0] == "SIG_CREATED")
					if (auto name = fields[3] in names)
						return *name;
			}

			throw new PostinoException("OpenPGP signature failed: unknown hash algorithm");
		}

		// Why gpg failed, from its status lines
		string gpgFailure(GpgResult result)
		{
			static immutable reasons = [
				"0" : "not found or not usable", "1" : "not found", "2" : "ambiguous: more keys match, use setRecipientKey()",
				"3" : "it can't be used for this", "4" : "revoked", "5" : "expired", "9" : "the secret key is missing",
				"10" : "not trusted in the keyring (sign it, or use trustAllKeys())", "13" : "disabled"
			];

			string reason(string code) { if (auto r = code in reasons) return *r; return "code " ~ code; }

			bool needsPassphrase = false;

			foreach (line; result.status)
			{
				auto fields = line.split(" ");

				if (fields.length >= 3 && fields[0] == "INV_RECP")
					return "no usable key for " ~ fields[2 .. $].join(" ") ~ ": " ~ reason(fields[1]);

				if (fields.length >= 3 && fields[0] == "INV_SGNR")
					return "no usable signing key " ~ fields[2 .. $].join(" ") ~ ": " ~ reason(fields[1]);

				if (fields.length >= 2 && fields[0] == "BAD_PASSPHRASE")
					return "wrong passphrase for the signing key";

				if (fields[0] == "NO_SGNR")
					return "no signing key " ~ fields[1 .. $].join(" ");

				if (fields[0] == "NEED_PASSPHRASE")
					needsPassphrase = true;

				// FAILURE <where> <gpg-error>: the code is in the low 16 bits
				if (fields.length >= 3 && fields[0] == "FAILURE")
				{
					try {
						immutable code = fields[2].to!uint & 0xFFFF;
						if (code == 11) return "wrong passphrase for the signing key";
					}
					catch (Exception) { }
				}
			}

			if (needsPassphrase && passphrase.length == 0)
				return "the signing key needs a passphrase: pass it to signWith()";

			return result.lastError;
		}
	}

	string buildTextPart(string mimeType, string text)
	{
		string result = "Content-Type: " ~ mimeType ~ "; charset=\"UTF-8\"\r\n";
		result ~= "Content-Transfer-Encoding: quoted-printable\r\n\r\n";
		result ~= encodeQuotedPrintable(text);
		return result;
	}

	// Format the recipient address and name
	string formatRecipient(Recipient recipient)
	{
		string cleanAddress = validateEmailAddress(recipient.address);

		if (recipient.name.length > 0) {
			string formattedName = encodeDisplayName(recipient.name);
			return formattedName ~ " <" ~ cleanAddress ~ ">";
		} else {
			return cleanAddress;
		}
	}

	// Encode the display name according to RFC 2047
	string encodeDisplayName(string name)
	{
		string sanitized = sanitizeHeader(name);

		// Check if it contains special characters that require quotes. "=?" too: unquoted, a client
		// would decode it as an encoded-word and show something else (e.g. a fake address)
		bool needsQuotes = sanitized.canFind("=?");
		foreach (char c; sanitized) {
			if (c == '"' || c == '\\' || c == ',' || c == ';' || c == ':' ||
				c == '<' || c == '>' || c == '@' || c == '[' || c == ']' ||
				c == '(' || c == ')' || c == '.') {
				needsQuotes = true;
				break;
			}
		}

		if (hasNonAscii(sanitized)) {
			// Encode RFC 2047 for non-ASCII characters
			return encodeWords(sanitized);
		} else if (needsQuotes) {
			// Escape quotes and backslash, then enclose in quotes
			string escaped = sanitized.replace("\\", "\\\\").replace("\"", "\\\"");
			return "\"" ~ escaped ~ "\"";
		} else {
			return sanitized;
		}
	}

	// Check an email address (addr-spec, without display name) and return it, with an
	// internationalized domain converted to punycode.
	// CR, LF and every other control character are rejected, not removed: a header can't be injected.
	static string validateEmailAddress(string email)
	{
		import std.string : indexOf, split;
		import std.uni : normalize, NFKC, isAlpha, isMark, isNumber, uniToLower = toLower;

		void fail(string reason) { throw new PostinoException("Invalid email address `" ~ sanitizeHeader(email) ~ "`: " ~ reason); }

		if (email.length == 0) fail("empty");

		{
			import std.utf : validate, UTFException;
			try validate(email);
			catch (UTFException) fail("not valid UTF-8");
		}
		if (email.length > 254) fail("longer than 254 characters");

		foreach (char c; email) {
			if (c < 33 || c == 127) fail("contains spaces or control characters");
			if ("()<>[]\\,;:\"".canFind(c)) fail("contains a forbidden character");
		}

		if (email.count('@') != 1) fail("must contain exactly one @");

		immutable at = email.indexOf('@');
		string local = email[0 .. at];
		string domain = email[at + 1 .. $];

		if (local.length == 0 || local.length > 64) fail("the part before @ must be 1 to 64 characters");
		if (local.startsWith(".") || local.endsWith(".") || local.canFind("..")) fail("misplaced dot before @");
		if (hasNonAscii(local)) fail("non-ASCII characters before @ need SMTPUTF8, which postino does not support");

		if (domain.length == 0) fail("missing domain");

		// Internationalized domain (città.it): mapped as browsers and other mailers do (UTS #46):
		// compatibility forms (fullwidth letters, ideographic dots) become their plain form, case is folded
		if (hasNonAscii(domain)) {
			domain = domain.normalize!NFKC.uniToLower.normalize!NFKC.replace("\u3002", ".");

			foreach (char c; domain)
				if (c < 33 || c == 127 || "()<>[]\\,;:\"@".canFind(c))
					fail("the domain contains a forbidden character");
		}

		string[] labels = domain.split(".");

		foreach (ref label; labels) {
			if (label.length == 0) fail("empty label in domain");

			// Written as punycode (xn--citt-3na.it). Only letters, digits, marks and - are allowed:
			// invisible characters (soft hyphen, zero width space, ...) would make a domain that looks like another
			if (hasNonAscii(label)) {
				foreach (dchar c; label)
					if (!isAlpha(c) && !isMark(c) && !isNumber(c) && c != '-')
						fail("the domain contains a character that is not allowed (invisible or a symbol)");

				label = "xn--" ~ punycode(label.to!dstring);
			}

			if (label.length > 63) fail("domain label longer than 63 characters");
			if (label.startsWith("-") || label.endsWith("-")) fail("domain label starts or ends with -");
		}

		string result = local ~ "@" ~ labels.join(".");

		if (result.length > 254) fail("longer than 254 characters once the domain is converted");

		return result;
	}

	// Punycode encoding of a domain label (RFC 3492), without the xn-- prefix
	static string punycode(dstring input)
	{
		enum uint base = 36, tmin = 1, tmax = 26, skew = 38, damp = 700;

		char digit(uint d) { return cast(char)(d < 26 ? 'a' + d : '0' + d - 26); }

		uint adapt(uint delta, uint numPoints, bool first)
		{
			delta = first ? delta / damp : delta / 2;
			delta += delta / numPoints;

			uint k = 0;
			while (delta > ((base - tmin) * tmax) / 2) {
				delta /= base - tmin;
				k += base;
			}

			return k + (base - tmin + 1) * delta / (delta + skew);
		}

		// Basic (ASCII) code points first, then a "-" if there are any
		string output = "";
		foreach (c; input)
			if (c < 0x80)
				output ~= cast(char)c;

		uint handled = cast(uint)output.length;
		immutable uint basic = handled;

		if (basic > 0)
			output ~= '-';

		uint n = 0x80, delta = 0, bias = 72;

		while (handled < input.length)
		{
			uint m = uint.max;
			foreach (c; input)
				if (c >= n && c < m)
					m = c;

			delta += (m - n) * (handled + 1);
			n = m;

			foreach (c; input)
			{
				if (c < n) delta++;
				if (c != n) continue;

				uint q = delta;
				for (uint k = base; ; k += base)
				{
					immutable uint t = k <= bias ? tmin : (k >= bias + tmax ? tmax : k - bias);
					if (q < t) break;
					output ~= digit(t + (q - t) % (base - t));
					q = (q - t) / (base - t);
				}

				output ~= digit(q);
				bias = adapt(delta, handled + 1, handled == basic);
				delta = 0;
				handled++;
			}

			delta++;
			n++;
		}

		return output;
	}

	// Header name: printable ASCII without ":" (RFC 5322), not one of those written by postino
	static string validateHeaderName(string name)
	{
		static immutable reserved = ["mime-version", "date", "message-id", "from", "to", "cc", "bcc", "reply-to", "subject"];

		if (name.length == 0)
			throw new PostinoException("Invalid header name: empty");

		foreach (char c; name)
			if (c < 33 || c > 126 || c == ':')
				throw new PostinoException("Invalid header name `" ~ sanitizeHeader(name) ~ "`: use letters, digits and -");

		immutable lower = name.toLower;

		if (reserved.canFind(lower) || lower.startsWith("content-"))
			throw new PostinoException("Header `" ~ name ~ "` is written by postino: use its own setter");

		return name;
	}

	// Header value: no CR, LF or NUL, and not longer than a header line can be
	static string validateHeaderValue(string name, string value)
	{
		foreach (char c; value)
			if ((c < 32 && c != '\t') || c == 127)
				throw new PostinoException("Invalid value for header `" ~ name ~ "`: it contains CR, LF or other control characters");

		validateText("value for header `" ~ name ~ "`", value);

		if (!hasNonAscii(value) && name.length + 2 + value.length > 998)
			throw new PostinoException("Header `" ~ name ~ "` is longer than 998 characters");

		return value;
	}

	// Content-ID of an embedded file: printable ASCII, no spaces and no <>
	static string validateContentId(string cid)
	{
		if (cid.length == 0)
			throw new PostinoException("Invalid Content-ID: empty");

		foreach (char c; cid)
			if (c < 33 || c > 126 || "<>()[]\\,;:\"".canFind(c))
				throw new PostinoException("Invalid Content-ID `" ~ sanitizeHeader(cid) ~ "`: use letters, digits and .-_@");

		return cid;
	}

	// MIME type as type/subtype, made of RFC 2045 token characters
	static string validateMimeType(string mimeType)
	{
		import std.string : split;

		bool isToken(string s)
		{
			if (s.length == 0) return false;

			foreach (char c; s)
				if (c < 33 || c > 126 || "()<>@,;:\\\"/[]?=".canFind(c))
					return false;

			return true;
		}

		auto parts = mimeType.split("/");

		if (parts.length != 2 || !isToken(parts[0]) || !isToken(parts[1]))
			throw new PostinoException("Invalid MIME type `" ~ sanitizeHeader(mimeType) ~ "`: expected type/subtype, e.g. image/png");

		return mimeType;
	}

	const(ubyte)[] readAttachmentData(ref Attachment attachment)
	{
		import std.file : isDir, FileException;

		// Data given directly
		if (!attachment.fromFile)
			return attachment.data;

		// Read from file
		if (!exists(attachment.path))
			throw new PostinoException("File not found: " ~ attachment.path);

		if (isDir(attachment.path))
			throw new PostinoException("Not a file: " ~ attachment.path);

		try return cast(const(ubyte)[])read(attachment.path);
		catch (FileException e) throw new PostinoException("Can't read " ~ attachment.path ~ ": " ~ e.msg);
	}

	string encodeBase64Lines(const(ubyte)[] data)
	{
		string result = "";

		// Divide in lines of 76 characters as per RFC standard
		foreach(line; Base64.encode(data).chunks(76))
			result ~= line.to!string ~ "\r\n";

		return result;
	}

	string buildEmbeddedFile(ref Attachment attachment, string contentId)
	{
		string result = "";

		result ~= "Content-Type: " ~ attachment.mimeType ~ "\r\n";
		result ~= "Content-ID: <" ~ contentId ~ ">\r\n";

		if (attachment.name.length > 0)
			result ~= "Content-Disposition: inline;" ~ filenameParameters(attachment.name) ~ "\r\n";
		else
			result ~= "Content-Disposition: inline\r\n";

		result ~= "Content-Transfer-Encoding: base64\r\n\r\n";
		result ~= encodeBase64Lines(readAttachmentData(attachment));
		return result;
	}

	string buildAttachment(ref Attachment attachment)
	{
		string result = "";

		result ~= "Content-Type: " ~ attachment.mimeType ~ "\r\n";
		result ~= "Content-Disposition: attachment;" ~ filenameParameters(attachment.name) ~ "\r\n";
		result ~= "Content-Transfer-Encoding: base64\r\n\r\n";
		result ~= encodeBase64Lines(readAttachmentData(attachment));
		return result;
	}

	// filename="..." for every client and, if the name is not ASCII, filename*=UTF-8''... (RFC 2231)
	string filenameParameters(string fileName)
	{
		string sanitized = sanitizeHeader(fileName);
		string ascii = "";

		foreach (dchar c; sanitized)
			ascii ~= (c > 126 || c < 32) ? '_' : cast(char)c;

		// Escape backslash first, then quotes: the other way round doubles the escapes
		string result = "\r\n filename=\"" ~ ascii.replace("\\", "\\\\").replace("\"", "\\\"") ~ "\"";

		// filename* first: parsers that read only one of the two take the first
		if (hasNonAscii(sanitized))
			result = "\r\n filename*=UTF-8''" ~ percentEncode(sanitized) ~ ";" ~ result;

		return result;
	}

	// RFC 2231 value: attr-chars as they are, every other byte as %XX
	static string percentEncode(string text)
	{
		string result = "";

		foreach (char c; text)
		{
			if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || "!#$&+-.^_`|~".canFind(c))
				result ~= c;
			else
				result ~= format("%%%02X", cast(ubyte)c);
		}

		return result;
	}

	string getMimeType(string filePath)
	{
		immutable mimes =
		[
			// Text/document formats
			".html" : "text/html", ".htm" : "text/html", ".shtml" : "text/html", ".css" : "text/css", ".xml" : "text/xml",
			".txt" : "text/plain", ".md" : "text/markdown", ".csv" : "text/csv", ".yaml" : "text/yaml", ".yml" : "text/yaml",
			".jad" : "text/vnd.sun.j2me.app-descriptor", ".wml" : "text/vnd.wap.wml", ".htc" : "text/x-component",

			// Image formats
			".gif" : "image/gif", ".jpeg" : "image/jpeg", ".jpg" : "image/jpeg", ".png" : "image/png",
			".tif" : "image/tiff", ".tiff" : "image/tiff", ".wbmp" : "image/vnd.wap.wbmp",
			".ico" : "image/x-icon", ".jng" : "image/x-jng", ".bmp" : "image/x-ms-bmp",
			".svg" : "image/svg+xml", ".svgz" : "image/svg+xml", ".webp" : "image/webp",
			".avif" : "image/avif", ".heic" : "image/heic", ".heif" : "image/heif", ".jxl" : "image/jxl",

			// Web fonts
			".woff" : "application/font-woff", ".woff2": "font/woff2", ".ttf" : "font/ttf", ".otf" : "font/otf",
			".eot" : "application/vnd.ms-fontobject",

			// Archives and applications
			".jar" : "application/java-archive", ".war" : "application/java-archive", ".ear" : "application/java-archive",
			".json" : "application/json", ".hqx" : "application/mac-binhex40", ".doc" : "application/msword",
			".pdf" : "application/pdf", ".ps" : "application/postscript", ".eps" : "application/postscript",
			".ai" : "application/postscript", ".rtf" : "application/rtf", ".m3u8" : "application/vnd.apple.mpegurl",
			".xls" : "application/vnd.ms-excel", ".ppt" : "application/vnd.ms-powerpoint", ".wmlc" : "application/vnd.wap.wmlc",
			".kml" : "application/vnd.google-earth.kml+xml", ".kmz" : "application/vnd.google-earth.kmz",
			".7z" : "application/x-7z-compressed", ".cco" : "application/x-cocoa",
			".jardiff" : "application/x-java-archive-diff", ".jnlp" : "application/x-java-jnlp-file",
			".run" : "application/x-makeself", ".pl" : "application/x-perl", ".pm" : "application/x-perl",
			".prc" : "application/x-pilot", ".pdb" : "application/x-pilot", ".rar" : "application/x-rar-compressed",
			".rpm" : "application/x-redhat-package-manager", ".sea" : "application/x-sea",
			".swf" : "application/x-shockwave-flash", ".sit" : "application/x-stuffit", ".tcl" : "application/x-tcl",
			".tk" : "application/x-tcl", ".der" : "application/x-x509-ca-cert", ".pem" : "application/x-x509-ca-cert",
			".crt" : "application/x-x509-ca-cert", ".xpi" : "application/x-xpinstall", ".xhtml" : "application/xhtml+xml",
			".xspf" : "application/xspf+xml", ".zip" : "application/zip",
			".br" : "application/x-brotli", ".gz" : "application/gzip",
			".bz2" : "application/x-bzip2", ".xz" : "application/x-xz",

			// Generic binary files
			".bin" : "application/octet-stream", ".exe" : "application/octet-stream", ".dll" : "application/octet-stream",
			".deb" : "application/octet-stream", ".dmg" : "application/octet-stream", ".iso" : "application/octet-stream",
			".img" : "application/octet-stream", ".msi" : "application/octet-stream", ".msp" : "application/octet-stream",
			".msm" : "application/octet-stream",

			// Office documents
			".docx" : "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
			".xlsx" : "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
			".pptx" : "application/vnd.openxmlformats-officedocument.presentationml.presentation",

			// Audio formats
			".mid" : "audio/midi", ".midi" : "audio/midi", ".kar" : "audio/midi",
			".mp3" : "audio/mpeg", ".ogg" : "audio/ogg", ".m4a" : "audio/x-m4a",
			".ra" : "audio/x-realaudio", ".opus" : "audio/opus", ".aac" : "audio/aac",
			".flac" : "audio/flac",

			// Video
			".3gpp" : "video/3gpp", ".3gp" : "video/3gpp", ".ts" : "video/mp2t", ".mp4" : "video/mp4",
			".mpeg" : "video/mpeg", ".mpg" : "video/mpeg", ".mov" : "video/quicktime",
			".webm" : "video/webm", ".flv" : "video/x-flv", ".m4v" : "video/x-m4v",
			".mng" : "video/x-mng", ".asx" : "video/x-ms-asf", ".asf" : "video/x-ms-asf",
			".wmv" : "video/x-ms-wmv", ".avi" : "video/x-msvideo",
			".mkv" : "video/x-matroska", ".ogv" : "video/ogg",

			// Web development
			".js" : "application/javascript", ".wasm" : "application/wasm",
			".atom" : "application/atom+xml", ".rss" : "application/rss+xml",
			".mml" : "text/mathml"
		];

		if (auto mime = filePath.extension.toLower in mimes)
			return *mime;

		return "application/octet-stream";
	}

	// Remove the control characters (CR, LF, NUL, ESC, ...) but tab: they could break or hide headers
	static string sanitizeHeader(string input)
	{
		string result = "";

		foreach (char c; input)
			if ((c >= 32 && c != 127) || c == '\t')
				result ~= c;

		return result;
	}

	// Text must be valid UTF-8: it is declared as such in the message
	static string validateText(string what, string text)
	{
		import std.utf : validate, UTFException;

		try validate(text);
		catch (UTFException) throw new PostinoException("Invalid " ~ what ~ ": not valid UTF-8");

		return text;
	}

	static bool hasNonAscii(string s)
	{
		foreach (char c; s)
			if (c > 127)
				return true;

		return false;
	}

	// Text for a header: RFC 2047 if it contains non-ASCII characters, or "=?" that a client would
	// decode as an encoded-word. With fold, long ASCII text is folded at spaces (the subject).
	string encodeHeaderText(string text, bool fold = false)
	{
		string sanitized = sanitizeHeader(text);

		if (hasNonAscii(sanitized) || sanitized.canFind("=?"))
			return encodeWords(sanitized);

		if (fold && sanitized.length > 70)
			return foldText(sanitized);

		return sanitized;
	}

	// Long ASCII text on more lines, breaking at spaces (RFC 5322 2.2.3): unfolding gives the text back.
	// A word too long for a line (998 characters) is encoded instead.
	string foldText(string text)
	{
		string[] lines = [""];

		foreach (i, word; text.split(" "))
		{
			if (word.length > 900)
				return encodeWords(text);

			if (i == 0)
				lines[$ - 1] = word;
			else if (lines[$ - 1].length + 1 + word.length > 70 && lines[$ - 1].strip.length > 0)
				lines ~= " " ~ word;
			else
				lines[$ - 1] ~= " " ~ word;
		}

		return lines.join("\r\n");
	}

	// RFC 2047 encoded-words of at most 75 characters each, on folded lines,
	// never splitting a UTF-8 character between two words.
	string encodeWords(string text)
	{
		enum maxBytes = 39; // 52 base64 characters, 64 with =?UTF-8?B? and ?=: "Subject: " fits in 76

		string[] words;
		size_t start = 0;

		while (start < text.length)
		{
			size_t end = start;

			while (end < text.length)
			{
				immutable len = stride(text, end);
				if (end + len - start > maxBytes) break;
				end += len;
			}

			words ~= "=?UTF-8?B?" ~ Base64.encode(cast(const(ubyte)[])text[start .. end]).to!string ~ "?=";
			start = end;
		}

		return words.join("\r\n ");
	}

	// Quoted-printable (RFC 2045): CRLF line endings and lines of at most 76 characters,
	// whatever the line length or the characters of the text.
	static string encodeQuotedPrintable(string text)
	{
		// Only CRLF, LF and CR end a line: VT, FF, NEL, U+2028 and U+2029 are content, encoded as they are
		auto lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n");

		// A final line break does not start another line
		if (lines.length > 0 && lines[$ - 1].length == 0)
			lines = lines[0 .. $ - 1];

		string result = "";

		foreach (line; lines)
		{
			string encodedLine = "";
			size_t lineLength = 0;

			foreach (i, char c; line)
			{
				string encoded;
				immutable isLast = i == line.length - 1;

				if ((c >= 33 && c <= 126 && c != '=') || ((c == ' ' || c == '\t') && !isLast))
					encoded = [c];
				else
					encoded = format("=%02X", cast(ubyte)c);

				// Soft line break: "=" at the end of a line is not part of the text
				if (lineLength + encoded.length > (isLast ? 76 : 75)) {
					encodedLine ~= "=\r\n";
					lineLength = 0;
				}

				// "From " at the start of a line, also after a soft line break, is encoded: mbox files
				// write it as ">From ", which would break an OpenPGP signature (RFC 3156)
				if (lineLength == 0 && c == 'F' && line[i .. $].startsWith("From "))
					encoded = "=46";

				encodedLine ~= encoded;
				lineLength += encoded.length;
			}

			result ~= encodedLine ~ "\r\n";
		}

		return result;
	}

	string formatEmailOnly(Recipient recipient)
	{
		return "<" ~ validateEmailAddress(recipient.address) ~ ">";
	}

	// Date in RFC 5322 format, e.g. "Fri, 06 Nov 2026 14:05:09 +0100"
	static string formatDate(SysTime time)
	{
		static immutable days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
		static immutable months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

		immutable offset = time.utcOffset.total!"minutes";
		immutable absOffset = offset < 0 ? -offset : offset;

		return format("%s, %02d %s %04d %02d:%02d:%02d %s%02d%02d",
			days[time.dayOfWeek], time.day, months[time.month - 1], time.year,
			time.hour, time.minute, time.second,
			offset < 0 ? "-" : "+", absOffset / 60, absOffset % 60);
	}

	// Unique Message-ID with the domain of the sender
	string messageId()
	{
		import std.uuid : randomUUID;
		import std.string : indexOf;

		string domain = from.address[from.address.indexOf('@') + 1 .. $];
		return "<" ~ randomUUID().toString() ~ "@" ~ domain ~ ">";
	}

	// The host of an SMTP URL, after checking the URL. Credentials, query and fragment are refused:
	// libcurl would read credentials from the URL and send them without the STARTTLS check,
	// and "?" or "#" followed by "@" would make the host here differ from the one libcurl connects to.
	static string smtpHost(string smtpServerUrl)
	{
		import std.string : indexOf;

		string url = smtpServerUrl.toLower;
		string rest;

		if (url.startsWith("smtp://")) rest = url["smtp://".length .. $];
		else if (url.startsWith("smtps://")) rest = url["smtps://".length .. $];
		else throw new PostinoException("Invalid SMTP URL: it must start with smtp:// or smtps://");

		foreach (char c; url)
			if (c < 33 || c == 127)
				throw new PostinoException("Invalid SMTP URL: it contains spaces or control characters");

		if (url.canFind('?') || url.canFind('#'))
			throw new PostinoException("Invalid SMTP URL: ? and # are not allowed");

		auto slash = rest.indexOf('/');
		string authority = slash >= 0 ? rest[0 .. slash] : rest;

		if (authority.canFind('@'))
			throw new PostinoException("Invalid SMTP URL: don't put credentials in the URL, pass them to send()");

		string host;

		if (authority.startsWith("[")) {
			auto close = authority.indexOf(']');
			if (close < 0) throw new PostinoException("Invalid SMTP URL: missing ]");
			host = authority[1 .. close];
		} else {
			auto colon = authority.indexOf(':');
			host = colon >= 0 ? authority[0 .. colon] : authority;
		}

		if (host.length == 0)
			throw new PostinoException("Invalid SMTP URL: missing host");

		return host;
	}

	// localhost, or an IP address of this machine's loopback: 127.0.0.0/8 or ::1.
	// Names are not resolved: 127.example.com is not local.
	static bool isLoopback(string host)
	{
		import std.socket : InternetAddress, Internet6Address;

		static immutable ubyte[16] loopback6 = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];

		if (host == "localhost")
			return true;

		// An IPv4 address (in host byte order), or ADDR_NONE if host is not one
		immutable v4 = InternetAddress.parse(host);
		if (v4 != InternetAddress.ADDR_NONE)
			return (v4 >> 24) == 127;

		try return Internet6Address.parse(host) == loopback6;
		catch (Exception) return false;
	}

	// With smtp:// and credentials STARTTLS is required, unless the server is on this machine
	static bool requiresStartTls(string smtpServerUrl)
	{
		// smtpHost first: it checks the URL, smtps:// included
		immutable host = smtpHost(smtpServerUrl);
		return smtpServerUrl.toLower.startsWith("smtp://") && !isLoopback(host);
	}

	Attachment[string] embeddedFiles;
	Attachment[] attachments;

	Recipient from;
	Recipient[] to;
	string subject;
	Recipient[] cc;
	Recipient[] bcc;
	Recipient replyTo;
	Header[] headers;

	string plainTextBody;
	string htmlBody;

	string builtMessage;

	version(PostinoPGP)
	{
		GnuPG gnupg;
		bool trustAll;
		string signingKey;          // as gpg wants it: <address> or hex fingerprint
		string passphrase;
		bool encrypted;
		string[string] recipientKeys;
	}

}

version(unittest)
{
	import std.file : tempDir, remove, readText, write;
	import std.array : split, replicate;
	import std.algorithm : filter, countUntil, any;
	import std.exception : collectExceptionMsg;
	import std.string : representation;
	import core.atomic : atomicLoad;
	import std.path : buildPath;
	import std.string : indexOf, splitLines;
	import std.exception : assertThrown, assertNotThrown;

	// Headers of a message: everything before the first empty line
	string headersOf(string message)
	{
		return message[0 .. message.indexOf("\r\n\r\n") + 2];
	}

	// An address of this machine that is not loopback: postino treats it as a remote server.
	// It is the address used to reach the internet; no packet is sent to find it.
	string remoteTestHost()
	{
		import std.socket : UdpSocket, InternetAddress;

		try {
			auto socket = new UdpSocket();
			scope(exit) socket.close();
			socket.connect(new InternetAddress("192.0.2.1", 9));
			return socket.localAddress.toAddrString;
		}
		catch (Exception) return "0.0.0.0"; // no network: on Linux and macOS 0.0.0.0 reaches this machine
	}

	string tempFile(string name)
	{
		import std.uuid : randomUUID;
		return buildPath(tempDir, "postino-test-" ~ randomUUID().toString() ~ "-" ~ name);
	}
}

// Cc and Bcc receive the email, Bcc is not in the headers
unittest
{
	auto email = new Email()
		.setFrom("sender@example.com", "Sender")
		.addTo("to@example.com", "To")
		.addCc("cc@example.com")
		.addBcc("hidden@example.com", "Hidden")
		.setSubject("Hello")
		.setPlainTextBody("Hi");

	assert(email.envelopeRecipients().map!(r => email.formatEmailOnly(r)).array
		== ["<to@example.com>", "<cc@example.com>", "<hidden@example.com>"]);

	string path = tempFile("bcc.eml");
	scope(exit) remove(path);
	email.save(path);

	string message = readText(path);
	assert(!message.canFind("hidden@example.com"));
	assert(!message.canFind("Hidden"));
	assert(!message.canFind("Bcc:"));
	assert(headersOf(message).canFind("\r\nCc: cc@example.com\r\n"));
	assert(headersOf(message).canFind("\r\nTo: To <to@example.com>\r\n"));
}

// Only Bcc recipients: an empty group in To, not an empty header
unittest
{
	string message = new Email()
		.setFrom("sender@example.com")
		.addBcc("hidden@example.com")
		.setPlainTextBody("Hi")
		.build();

	assert(headersOf(message).canFind("\r\nTo: undisclosed-recipients:;\r\n"));
	assert(!message.canFind("hidden@example.com"));
}

// Sender and recipients are required, send() checks them before connecting
unittest
{
	import std.exception : collectExceptionMsg;

	assertThrown(new Email().addTo("to@example.com").build());
	assertThrown(new Email().setFrom("sender@example.com").build());

	assert(collectExceptionMsg(new Email().addTo("to@example.com").send("smtp://localhost:1")).startsWith("Missing sender"));
	assert(collectExceptionMsg(new Email().setFrom("sender@example.com").send("smtp://localhost:1")).startsWith("Missing recipients"));
}

// Date and Message-ID
unittest
{
	import std.datetime : DateTime, TimeZone, SimpleTimeZone;
	import core.time : hours, minutes;

	string headers = headersOf(new Email().setFrom("a@example.com").addTo("b@example.com").build());
	assert(headers.canFind("\r\nDate: "));
	assert(headers.canFind("\r\nMessage-ID: <") && headers.canFind("@example.com>\r\n"));

	auto time = SysTime(DateTime(2026, 11, 6, 14, 5, 9), new immutable SimpleTimeZone(1.hours));
	assert(Email.formatDate(time) == "Fri, 06 Nov 2026 14:05:09 +0100");

	time = SysTime(DateTime(2026, 1, 1, 0, 0, 0), new immutable SimpleTimeZone(-(3.hours + 30.minutes)));
	assert(Email.formatDate(time) == "Thu, 01 Jan 2026 00:00:00 -0330");
}

// Invalid addresses are rejected as soon as they are added
unittest
{
	auto email = new Email();

	foreach (bad; [
		"", "plain", "a@b@c.com", "@example.com", "user@", "user@.com", "user@example..com",
		".user@example.com", "user.@example.com", "us..er@example.com", "user@-example.com",
		"user name@example.com", "user@example.com\r\nBcc: evil@example.com", "user@example.com\nX: y",
		"<user@example.com>", "\"user\"@example.com", "user@example.com,other@example.com",
		"user@exa\0mple.com"
	])
	{
		assertThrown(email.addTo(bad), bad);
		assertThrown(email.addCc(bad), bad);
		assertThrown(email.addBcc(bad), bad);
		assertThrown(email.setFrom(bad), bad);
		assertThrown(email.setReplyTo(bad), bad);
	}

	foreach (good; ["user@example.com", "first.last+tag@sub.example.com", "x@localhost", "o'brien@example.com"])
		assertNotThrown(email.addTo(good), good);
}

// CR and LF in subject and names can't inject headers
unittest
{
	string message = new Email()
		.setFrom("sender@example.com", "Evil\r\nBcc: victim@example.com")
		.addTo("to@example.com", "Name\nX-Injected: yes")
		.setSubject("Hello\r\nBcc: victim@example.com\r\n\r\nfake body")
		.setPlainTextBody("Hi")
		.build();

	foreach (line; headersOf(message).splitLines)
		assert(!line.startsWith("Bcc:") && !line.startsWith("X-Injected:"), line);

	assert(headersOf(message).canFind("\r\nSubject: HelloBcc: victim@example.comfake body\r\n"));
}

// Content-ID and MIME type are checked, the given MIME type is used
unittest
{
	auto email = new Email();

	assertThrown(email.addEmbeddedFile(cast(ubyte[])"x", "id\r\nX-Injected: yes", "image/png"));
	assertThrown(email.addEmbeddedFile(cast(ubyte[])"x", "<id>", "image/png"));
	assertThrown(email.addEmbeddedFile(cast(ubyte[])"x", "", "image/png"));
	assertThrown(email.addEmbeddedFile(cast(ubyte[])"x", "id", "image/png\r\nX-Injected: yes"));
	assertThrown(email.addAttachment(cast(ubyte[])"x", "text"));
	assertThrown(email.attachFile("file.txt", "text/plain; charset=utf-8"));

	string path = tempFile("data.bin");
	write(path, "data");
	scope(exit) remove(path);

	string message = email
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.setHtmlBody("<img src='cid:logo'>")
		.embedFile(path, "logo", "image/png")
		.attachFile(path, "application/x-custom", "custom.bin")
		.build();

	assert(message.canFind("Content-Type: image/png\r\nContent-ID: <logo>\r\n"));
	assert(message.canFind("Content-Type: application/x-custom\r\n"));
}

// MIME structure: alternative, related and mixed, only when needed
unittest
{
	auto email = new Email().setFrom("sender@example.com").addTo("to@example.com");

	string message = email.setPlainTextBody("Hi").build();
	assert(headersOf(message).canFind("Content-Type: text/plain; charset=\"UTF-8\"\r\n"));
	assert(!message.canFind("multipart/"));

	message = email.setHtmlBody("<b>Hi</b>").build();
	assert(headersOf(message).canFind("Content-Type: multipart/alternative;"));

	message = email.addEmbeddedFile(cast(ubyte[])"png", "logo", "image/png").build();
	assert(headersOf(message).canFind("Content-Type: multipart/related;"));

	message = email.addAttachment(cast(ubyte[])"pdf", "application/pdf", "doc.pdf").build();
	assert(headersOf(message).canFind("Content-Type: multipart/mixed;"));
	assert(message.canFind("Content-Type: multipart/related;"));
	assert(message.canFind("Content-Type: multipart/alternative;"));
	assert(message.canFind("Content-Disposition: attachment;\r\n filename=\"doc.pdf\"\r\n"));
	assert(message.canFind(Base64.encode(cast(ubyte[])"pdf")));
}

// A missing file is an error, not an empty attachment
unittest
{
	auto email = new Email()
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.attachFile("/nonexistent/postino/report.pdf");

	assertThrown(email.build());
	assertThrown(email.save(tempFile("never.eml")));
}

// File names: quotes and backslashes escaped, non-ASCII names in filename*
unittest
{
	string message = new Email()
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.addAttachment(cast(ubyte[])"x", "text/plain", "a\"b\\c.txt")
		.addAttachment(cast(ubyte[])"x", "text/plain", "perché è così.txt")
		.addAttachment(cast(ubyte[])"x", "text/plain", "evil\r\nX-Injected: yes.txt")
		.build();

	assert(message.canFind(`filename="a\"b\\c.txt"`));
	assert(message.canFind("filename*=UTF-8''perch%C3%A9%20%C3%A8%20cos%C3%AC.txt;\r\n filename=\"perch_ _ cos_.txt\""));
	assert(!message.canFind("\r\nX-Injected"));
}

// Non-ASCII subject and names: RFC 2047 encoded-words of at most 75 characters
unittest
{
	string subject = "Città, perché è così? ";
	foreach (i; 0 .. 5) subject ~= subject;

	auto email = new Email()
		.setFrom("sender@example.com", "Andrè")
		.addTo("to@example.com")
		.setSubject(subject)
		.setPlainTextBody("Hi");

	string headers = headersOf(email.build());
	assert(headers.canFind("\r\nFrom: =?UTF-8?B?" ~ Base64.encode(cast(ubyte[])"Andrè") ~ "?= <sender@example.com>\r\n"));

	string decoded = "";
	bool inSubject = false;

	foreach (line; headers.splitLines)
	{
		assert(line.length <= 78, line);

		if (line.startsWith("Subject: ")) { inSubject = true; line = line["Subject: ".length .. $]; }
		else if (!line.startsWith(" ")) inSubject = false;

		if (!inSubject) continue;

		line = line.startsWith(" ") ? line[1 .. $] : line;
		assert(line.startsWith("=?UTF-8?B?") && line.endsWith("?=") && line.length <= 75);
		decoded ~= cast(string)Base64.decode(line[10 .. $ - 2]);
	}

	// Each word is valid UTF-8 on its own and the whole subject is there
	assert(decoded == subject);
}

// Quoted-printable body: CRLF, short lines, non-ASCII and = encoded
unittest
{
	assert(Email.encodeQuotedPrintable("a=b") == "a=3Db\r\n");
	assert(Email.encodeQuotedPrintable("è") == "=C3=A8\r\n");
	assert(Email.encodeQuotedPrintable("one\ntwo\r\nthree") == "one\r\ntwo\r\nthree\r\n");
	assert(Email.encodeQuotedPrintable("trailing space ") == "trailing space=20\r\n");
	// "From " at the start of a line is encoded, for mbox files and OpenPGP signatures (RFC 3156)
	assert(Email.encodeQuotedPrintable("From me\nFrom\nsent From x") == "=46rom me\r\nFrom\r\nsent From x\r\n");

	// Also when a soft line break puts it at the start of a line
	foreach (n; 60 .. 90)
		foreach (line; Email.encodeQuotedPrintable("x".replicate(n) ~ " From here From there").split("\r\n"))
			assert(!line.startsWith("From ") && line.length <= 76, line);

	string longLine = "";
	foreach (i; 0 .. 500) longLine ~= "è<a href=\"x\">";

	string encoded = Email.encodeQuotedPrintable(longLine);

	foreach (line; encoded.splitLines)
		assert(line.length <= 76, line);

	// Decode it back
	string decoded = "";
	foreach (line; encoded.splitLines)
	{
		bool soft = line.endsWith("=");
		if (soft) line = line[0 .. $ - 1];

		for (size_t i = 0; i < line.length; i++)
		{
			if (line[i] == '=') { decoded ~= cast(char)line[i + 1 .. i + 3].to!ubyte(16); i += 2; }
			else decoded ~= line[i];
		}
	}

	assert(decoded == longLine);
}

// STARTTLS is required for smtp:// with credentials, except on this machine
unittest
{
	assert(Email.requiresStartTls("smtp://smtp.example.com:587"));
	assert(Email.requiresStartTls("SMTP://smtp.example.com"));
	assert(Email.requiresStartTls("smtp://smtp.example.com:587/client.example.com"));
	assert(Email.requiresStartTls("smtp://[2001:db8::1]:587"));

	assert(!Email.requiresStartTls("smtps://smtp.example.com:465"));
	assert(!Email.requiresStartTls("smtp://localhost:25"));
	assert(!Email.requiresStartTls("smtp://127.0.0.1:1025"));
	assert(!Email.requiresStartTls("smtp://[::1]:25"));
}

// save() writes the same message that send() delivers
unittest
{
	string path = tempFile("full.eml");
	scope(exit) remove(path);

	new Email()
		.setFrom("sender@example.com", "Sender")
		.addTo("to@example.com")
		.setReplyTo("reply@example.com")
		.setSubject("Report")
		.setPlainTextBody("See attachment")
		.addAttachment(cast(ubyte[])"%PDF", "application/pdf", "report.pdf")
		.save(path);

	string message = readText(path);
	assert(message.startsWith("MIME-Version: 1.0\r\n"));
	assert(headersOf(message).canFind("\r\nReply-To: reply@example.com\r\n"));
	assert(headersOf(message).canFind("\r\nSubject: Report\r\n"));
	assert(message.endsWith("--\r\n"));

	// Every line ends with CRLF and is short
	foreach (line; message.split("\r\n"))
		assert(!line.canFind("\n") && !line.canFind("\r") && line.length <= 998);
}

// The message is built once: save() after save() (or after send()) writes the same message,
// a setter or clone() builds a new one
unittest
{
	string first = tempFile("first.eml"), second = tempFile("second.eml");
	scope(exit) { remove(first); remove(second); }

	auto email = new Email()
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.setPlainTextBody("Hi")
		.setHtmlBody("<b>Hi</b>")
		.addAttachment(cast(ubyte[])"%PDF", "application/pdf", "report.pdf");

	email.save(first).save(second);
	assert(readText(first) == readText(second));

	string messageIdOf(string message)
	{
		auto headers = headersOf(message);
		auto start = headers.indexOf("\r\nMessage-ID: ");
		return headers[start .. start + headers[start + 2 .. $].indexOf("\r\n") + 2];
	}

	string cloned = email.clone().build();
	assert(messageIdOf(cloned) != messageIdOf(readText(first)));

	email.setSubject("Changed").save(second);
	assert(messageIdOf(readText(second)) != messageIdOf(readText(first)));
	assert(headersOf(readText(second)).canFind("\r\nSubject: Changed\r\n"));

	// renew() gives a new message without changing anything, and reads the files again
	email.save(first).renew().save(second);
	assert(messageIdOf(readText(second)) != messageIdOf(readText(first)));

	string data = tempFile("data.txt");
	scope(exit) remove(data);
	write(data, "old");
	email.attachFile(data, "text/plain").save(first);
	write(data, "new");
	assert(email.save(second).build() == readText(first));
	assert(!readText(second).canFind("bmV3")); // "new" in base64: the cached message
	assert(email.renew().save(second).build().canFind("bmV3"));
}

version(unittest)
{
	// A minimal SMTP server on 127.0.0.1, in a thread: it records the commands it receives
	// and the number of connections. Enough to test what postino and libcurl send.
	class FakeSmtpServer
	{
		import std.socket : TcpSocket, Socket, InternetAddress, SocketShutdown;
		import core.thread : Thread;
		import core.sync.mutex : Mutex;

		ushort port;
		shared int connections;

		// On 127.0.0.1 by default; on 0.0.0.0 (every interface) to be reached as a remote host too
		this(string bindAddress = "127.0.0.1")
		{
			listener = new TcpSocket();
			listener.bind(new InternetAddress(bindAddress, 0));
			listener.listen(5);
			port = (cast(InternetAddress)listener.localAddress).port;
			mutex = new Mutex();
			thread = new Thread(&run);
			thread.isDaemon = true;
			thread.start();
		}

		string[] commands()
		{
			mutex.lock(); scope(exit) mutex.unlock();
			return log.dup;
		}

		void stop()
		{
			listener.shutdown(SocketShutdown.BOTH);
			listener.close();
		}

	private:

		TcpSocket listener;
		Thread thread;
		Mutex mutex;
		string[] log;

		void record(string line)
		{
			mutex.lock(); scope(exit) mutex.unlock();
			log ~= line;
		}

		void run()
		{
			import core.atomic : atomicOp;

			while (true)
			{
				Socket client;
				try client = listener.accept();
				catch (Exception) return;

				connections.atomicOp!"+="(1);

				// One thread per connection: libcurl keeps a connection open while it opens another
				auto worker = new Thread(serveAndClose(client));
				worker.isDaemon = true;
				worker.start();
			}
		}

		void delegate() serveAndClose(Socket client)
		{
			return () {
				try serve(client);
				catch (Exception) {}
				client.close();
			};
		}

		void serve(Socket client)
		{
			import std.string : indexOf, toUpper;

			string buffer;

			string readLine()
			{
				while (buffer.indexOf("\r\n") < 0)
				{
					char[1024] chunk;
					auto n = client.receive(chunk[]);
					if (n <= 0) return null;
					buffer ~= chunk[0 .. n].idup;
				}

				auto end = buffer.indexOf("\r\n");
				string line = buffer[0 .. end];
				buffer = buffer[end + 2 .. $];
				return line;
			}

			void reply(string text) { client.send(text ~ "\r\n"); }

			reply("220 fake");

			while (true)
			{
				string line = readLine();
				if (line is null) return;

				record(line);
				string command = line.toUpper;

				if (command.startsWith("EHLO")) reply("250-fake\r\n250 AUTH PLAIN LOGIN XOAUTH2");
				else if (command == "AUTH XOAUTH2" || command == "AUTH PLAIN") { reply("334 "); record(readLine()); reply("235 ok"); }
				else if (command.startsWith("AUTH")) reply("235 ok");
				else if (command == "DATA") {
					reply("354 go");
					while (true) { string data = readLine(); if (data is null || data == ".") break; }
					reply("250 queued");
				}
				else if (command == "QUIT") { reply("221 bye"); return; }
				else reply("250 ok");
			}
		}
	}
}

// send() puts To, Cc and Bcc in the envelope, and the sender in MAIL FROM
unittest
{
	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	new Email()
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.addCc("cc@example.com")
		.addBcc("bcc@example.com")
		.setPlainTextBody("Hi")
		.send("smtp://localhost:" ~ server.port.to!string);

	auto commands = server.commands();
	assert(commands.canFind("MAIL FROM:<sender@example.com>"));
	assert(commands.canFind("RCPT TO:<to@example.com>"));
	assert(commands.canFind("RCPT TO:<cc@example.com>"));
	assert(commands.canFind("RCPT TO:<bcc@example.com>"));
}

// send() with OAuth2 authenticates with XOAUTH2: "user=...^Aauth=Bearer ...^A^A" in base64
unittest
{
	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	auto email = new Email().setFrom("user@example.com").addTo("to@example.com").setPlainTextBody("Hi");

	assertThrown!PostinoException(email.send("smtp://localhost:" ~ server.port.to!string, "", OAuth2("token")));
	assertThrown!PostinoException(email.send("smtp://localhost:" ~ server.port.to!string, "user@example.com", OAuth2("")));

	email.send("smtp://localhost:" ~ server.port.to!string, "user@example.com", OAuth2("ya29.token"));

	// A plain string is still a password: PLAIN, not XOAUTH2
	email.send("smtp://localhost:" ~ server.port.to!string, "user@example.com", "password");
	assert(server.commands().filter!(c => c == "AUTH XOAUTH2").count == 1);
	assert(server.commands().canFind("AUTH PLAIN"));

	auto commands = server.commands();
	auto auth = commands.countUntil("AUTH XOAUTH2");
	assert(auth >= 0, commands.join(" | "));
	assert(cast(string)Base64.decode(commands[auth + 1]) == "user=user@example.com\x01auth=Bearer ya29.token\x01\x01");
	assert(commands.canFind("RCPT TO:<to@example.com>"));
}

// The same SMTP object reuses the connection: one connection for many emails
unittest
{
	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	auto newsletter = new Email()
		.setFrom("news@example.com")
		.setSubject("News")
		.setPlainTextBody("Hi");

	auto smtp = SMTP();

	foreach (address; ["one@example.com", "two@example.com", "three@example.com"])
		newsletter.clone().addTo(address).send("smtp://localhost:" ~ server.port.to!string, "user", "password", smtp);

	import core.atomic : atomicLoad;
	assert(atomicLoad(server.connections) == 1, atomicLoad(server.connections).to!string);

	// Each email went to its own recipient only
	auto rcpt = server.commands().filter!(c => c.startsWith("RCPT TO:")).array;
	assert(rcpt == ["RCPT TO:<one@example.com>", "RCPT TO:<two@example.com>", "RCPT TO:<three@example.com>"], rcpt.join(" | "));
	assert(newsletter.to.length == 0);
}

// One SMTP object, different credentials: each send uses its own, never those of the previous one
unittest
{
	import core.atomic : atomicLoad;

	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	immutable url = "smtp://localhost:" ~ server.port.to!string;
	auto smtp = SMTP();
	auto mail(string to) { return new Email().setFrom("a@example.com").addTo(to).setPlainTextBody("Hi"); }

	// The credentials sent after each AUTH, decoded
	string[] logins()
	{
		string[] result;
		auto commands = server.commands();

		foreach (i, c; commands)
			if (c.startsWith("AUTH") && i + 1 < commands.length)
				result ~= cast(string)Base64.decode(commands[i + 1]);

		return result;
	}

	mail("1@example.com").send(url, "mario", "pw1", smtp);
	mail("2@example.com").send(url, "mario", "pw1", smtp);           // same credentials: same connection
	assert(atomicLoad(server.connections) == 1);

	mail("3@example.com").send(url, "mario", "pw2", smtp);           // new password: new login
	mail("4@example.com").send(url, "luigi", OAuth2("tok"), smtp);   // OAuth2 after a password
	mail("5@example.com").send(url, "luigi", "pw3", smtp);           // a password after OAuth2: no token left
	mail("6@example.com").send(url, "", "", smtp);                   // no credentials: no login at all

	assert(logins() == ["\0mario\0pw1", "\0mario\0pw2", "user=luigi\x01auth=Bearer tok\x01\x01", "\0luigi\0pw3"], logins().join(" | "));

	// The last email did not reuse the authenticated connection
	assert(atomicLoad(server.connections) == 5, atomicLoad(server.connections).to!string);
	assert(server.commands().canFind("RCPT TO:<6@example.com>"));
}

// A new SMTP object for each email opens a new connection
unittest
{
	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	foreach (i; 0 .. 2)
		new Email().setFrom("a@example.com").addTo("b@example.com").setPlainTextBody("Hi")
			.send("smtp://localhost:" ~ server.port.to!string);

	import core.atomic : atomicLoad;
	assert(atomicLoad(server.connections) == 2);
}

// Custom headers
unittest
{
	auto email = new Email()
		.setFrom("sender@example.com")
		.addTo("to@example.com")
		.setSubject("Hi")
		.addHeader("List-Unsubscribe", "<https://example.com/u?id=1>, <mailto:u@example.com>")
		.addHeader("List-Unsubscribe-Post", "List-Unsubscribe=One-Click")
		.addHeader("X-Note", "perché sì")
		.addHeader("References", "<a@example.com>")
		.addHeader("References", "<b@example.com>");

	string headers = headersOf(email.build());
	assert(headers.canFind("\r\nSubject: Hi\r\nList-Unsubscribe: <https://example.com/u?id=1>, <mailto:u@example.com>\r\n"
		~ "List-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n"));
	assert(headers.canFind("\r\nX-Note: =?UTF-8?B?" ~ Base64.encode(cast(ubyte[])"perché sì") ~ "?=\r\n"));
	assert(headers.canFind("\r\nReferences: <a@example.com>\r\nReferences: <b@example.com>\r\n"));

	// Reserved, invalid names and values
	foreach (name; ["From", "to", "BCC", "Subject", "Date", "Message-ID", "MIME-Version", "Reply-To", "Content-Type", "content-transfer-encoding"])
		assertThrown!PostinoException(email.addHeader(name, "x"), name);

	foreach (name; ["", "X Note", "X:Note", "X-Nötè", "X\r\nBcc"])
		assertThrown!PostinoException(email.addHeader(name, "x"), name);

	assertThrown!PostinoException(email.addHeader("X-Evil", "a\r\nBcc: victim@example.com"));
	assertThrown!PostinoException(email.addHeader("X-Evil", "a\nb"));
	assertThrown!PostinoException(email.addHeader("X-Long", "a".replicate(1000)));

	string message = email.clearHeaders().build();
	assert(!message.canFind("List-Unsubscribe") && !message.canFind("X-Note"));
}

// clone() copies everything, the copy and the original are independent
unittest
{
	auto original = new Email()
		.setFrom("sender@example.com", "Sender")
		.addTo("to@example.com")
		.addCc("cc@example.com")
		.addBcc("bcc@example.com")
		.setReplyTo("reply@example.com")
		.setSubject("Subject")
		.setPlainTextBody("Text")
		.setHtmlBody("<p>Html</p>")
		.addHeader("X-Test", "1")
		.addEmbeddedFile(cast(ubyte[])"png", "logo", "image/png")
		.addAttachment(cast(ubyte[])"pdf", "application/pdf", "doc.pdf");

	auto copy = original.clone();
	assert(copy !is original);

	string a = original.build(), b = copy.build();
	foreach (piece; ["From: Sender <sender@example.com>", "To: to@example.com", "Cc: cc@example.com", "Reply-To: reply@example.com",
		"Subject: Subject", "X-Test: 1", "Content-ID: <logo>", "filename=\"doc.pdf\""])
		assert(a.canFind(piece) && b.canFind(piece), piece);
	assert(copy.envelopeRecipients() == original.envelopeRecipients());

	copy.clearTo().clearCc().clearBcc().addTo("other@example.com").clearHeaders().clearEmbeddedFiles().clearAttachments();

	assert(original.envelopeRecipients().length == 3);
	assert(original.headers.length == 1 && original.embeddedFiles.length == 1 && original.attachments.length == 1);
	assert(copy.envelopeRecipients().map!(r => r.address).array == ["other@example.com"]);

	string c = copy.build();
	assert(!c.canFind("X-Test") && !c.canFind("Content-ID") && !c.canFind("doc.pdf")
		&& !c.canFind("multipart/mixed") && !c.canFind("multipart/related") && c.canFind("multipart/alternative"));
}

// Internationalized domains become punycode, non-ASCII before @ is refused
unittest
{
	assert(Email.punycode("bücher"d) == "bcher-kva");
	assert(Email.punycode("città"d) == "citt-3na");
	assert(Email.punycode("日本"d) == "wgv71a");
	assert(Email.punycode("münchen"d) == "mnchen-3ya");
	assert(Email.punycode("straße"d) == "strae-oqa");

	assert(Email.validateEmailAddress("info@città.example") == "info@xn--citt-3na.example");
	assert(Email.validateEmailAddress("info@CITTÀ.example") == "info@xn--citt-3na.example");
	assert(Email.validateEmailAddress("a@mail.bücher.example") == "a@mail.xn--bcher-kva.example");
	assert(Email.validateEmailAddress("a@日本.example") == "a@xn--wgv71a.example");
	assert(Email.validateEmailAddress("a@example.com") == "a@example.com");

	// NFD (e + combining grave) and NFC give the same domain
	assert(Email.validateEmailAddress("a@città.example") == "a@xn--citt-3na.example");

	assertThrown!PostinoException(new Email().addTo("andrè@example.com"));

	string message = new Email()
		.setFrom("info@città.example", "Città")
		.addTo("ufficio@bücher.example")
		.setPlainTextBody("Hi")
		.build();

	assert(headersOf(message).canFind("\r\nTo: ufficio@xn--bcher-kva.example\r\n"));
	assert(headersOf(message).canFind(" <info@xn--citt-3na.example>\r\n"));
	assert(headersOf(message).canFind("@xn--citt-3na.example>\r\n"));    // Message-ID
}

// Every error of postino is a PostinoException
unittest
{
	assertThrown!PostinoException(new Email().addTo("not an address"));
	assertThrown!PostinoException(new Email().addEmbeddedFile(cast(ubyte[])"x", "<id>", "image/png"));
	assertThrown!PostinoException(new Email().addAttachment(cast(ubyte[])"x", "png"));
	assertThrown!PostinoException(new Email().addTo("a@example.com").build());
	assertThrown!PostinoException(new Email().setFrom("a@example.com").addTo("b@example.com").attachFile("/nonexistent/file").build());
}

// The old names with a path still work, as deprecated aliases of attachFile and embedFile
deprecated unittest
{
	string path = tempFile("old.txt");
	write(path, "old api");
	scope(exit) remove(path);

	string message = new Email()
		.setFrom("a@example.com")
		.addTo("b@example.com")
		.setHtmlBody("<img src='cid:x'>")
		.addEmbeddedFile(path, "x", "image/png")
		.addAttachment(path)
		.build();

	assert(message.canFind("Content-ID: <x>"));
	assert(message.canFind("filename=\"" ~ baseName(path) ~ "\""));
	assert(message.canFind(Base64.encode(cast(ubyte[])"old api")));
}

// Audit 1: credentials in the URL are refused, never sent
unittest
{
	auto server = new FakeSmtpServer();
	scope(exit) server.stop();

	auto email = new Email().setFrom("a@example.com").addTo("b@example.com").setPlainTextBody("Hi");
	immutable port = server.port.to!string;

	foreach (url; ["smtp://user:secret@0.0.0.0:" ~ port, "smtp://user@localhost:" ~ port, "smtps://user:secret@smtp.example.com"])
		assert(collectExceptionMsg!PostinoException(email.send(url)).canFind("credentials"), url);

	assert(atomicLoad(server.connections) == 0);
}

// Audit 2: the host checked is the host libcurl connects to; only real loopback addresses are local
unittest
{
	auto server = new FakeSmtpServer("0.0.0.0");
	scope(exit) server.stop();

	auto email = new Email().setFrom("a@example.com").addTo("b@example.com").setPlainTextBody("Hi");
	immutable remote = "smtp://" ~ remoteTestHost() ~ ":" ~ server.port.to!string;

	// "?@localhost" and "#@localhost" used to make the host look local
	foreach (url; [remote ~ "?@localhost", remote ~ "#@localhost", remote ~ "/?x"])
		assertThrown!PostinoException(email.send(url, "user", "secret"), url);

	assert(atomicLoad(server.connections) == 0);

	// A remote server: STARTTLS is required, the fake server does not offer it.
	// The connection is made (EHLO), but the credentials are never sent
	assertThrown(email.send(remote, "user", "secret"));
	assert(atomicLoad(server.connections) == 1);
	assert(server.commands().any!(c => c.startsWith("EHLO")));
	assert(!server.commands().any!(c => c.startsWith("AUTH")));

	foreach (host; ["localhost", "127.0.0.1", "127.1.2.3", "::1"])
		assert(Email.isLoopback(host), host);

	foreach (host; ["127.evil.example", "127.0.0.1.example", "localhost.evil.example", "0.0.0.0", "10.0.0.1", "::ffff:127.0.0.1", "2001:db8::1", "example.com"])
		assert(!Email.isLoopback(host), host);

	assert(Email.requiresStartTls("smtp://127.evil.example:587"));

	foreach (url; ["http://example.com", "smtp://", "smtp://:25", "smtp://[::1", "smtp://exa mple.com", "smtp://example.com\r\n"])
		assertThrown!PostinoException(Email.smtpHost(url), url);
}

// Audit 3: data from memory is copied, clone() can't share it with the caller
unittest
{
	ubyte[] buffer = "alice-data".dup.representation;

	auto alice = new Email().setFrom("a@example.com").addTo("alice@example.com")
		.addAttachment(buffer, "text/plain", "data.txt")
		.addEmbeddedFile(buffer, "img", "image/png");

	auto copy = alice.clone();

	buffer[0 .. 5] = "bobby".representation;   // the caller reuses its buffer for the next recipient

	foreach (message; [alice.build(), copy.build()])
	{
		assert(message.canFind(Base64.encode("alice-data".representation)));
		assert(!message.canFind(Base64.encode("bobby-data".representation)));
	}
}

// Audit 4: attachFile and embedFile read files, addAttachment and addEmbeddedFile take data only
unittest
{
	auto email = new Email().setFrom("a@example.com").addTo("b@example.com");

	assertThrown!PostinoException(email.attachFile(""));
	assertThrown!PostinoException(email.embedFile("", "x"));

	// A directory or a missing file is a PostinoException at build time
	assertThrown!PostinoException(email.clone().attachFile(tempDir).build());
	assertThrown!PostinoException(email.clone().embedFile("/nonexistent/x.png", "x").build());

	// Text as data: the content is sent, no file is read
	string csv = "/etc/passwd";
	string message = email.clone().addAttachment(csv.representation, "text/csv", "a.csv").build();
	assert(message.canFind(Base64.encode("/etc/passwd".representation)));
}

// Audit 5: only CR and LF end a line, other separators are content
unittest
{
	assert(Email.encodeQuotedPrintable("a\u2028b") == "a=E2=80=A8b\r\n");
	assert(Email.encodeQuotedPrintable("a\u2029b\u0085c") == "a=E2=80=A9b=C2=85c\r\n");
	assert(Email.encodeQuotedPrintable("a\fb\vc") == "a=0Cb=0Bc\r\n");
	assert(Email.encodeQuotedPrintable("a\r\nb\nc\rd\n") == "a\r\nb\r\nc\r\nd\r\n");
	assert(Email.encodeQuotedPrintable("a\n\n") == "a\r\n\r\n");
	assert(Email.encodeQuotedPrintable("") == "");
}

// Audit 6: domains are mapped as browsers do, invisible characters are refused
unittest
{
	// Fullwidth letters and ideographic dots become plain ASCII
	assert(Email.validateEmailAddress("a@ｅｘａｍｐｌｅ.com") == "a@example.com");
	assert(Email.validateEmailAddress("a@example。com") == "a@example.com");
	assert(Email.validateEmailAddress("a@example．com") == "a@example.com");
	assert(Email.validateEmailAddress("a@città｡example") == "a@xn--citt-3na.example");

	// Invisible characters and symbols
	foreach (bad; ["a@exam\u00ADple.com", "a@exam\u200Bple.com", "a@exa\u200Dmple.com", "a@ex★ample.com", "a@exam＠ple.com", "a@exam（ple.com"])
		assertThrown!PostinoException(Email.validateEmailAddress(bad), bad);

	// Invalid UTF-8
	assertThrown!PostinoException(Email.validateEmailAddress("a@exam\xFFple.com"));

	// The length is checked after the conversion
	string longLabel = "è".replicate(30);
	assertThrown!PostinoException(Email.validateEmailAddress("a@" ~ [longLabel, longLabel, longLabel, longLabel, longLabel].join(".") ~ ".example"));
}

// Audit 7: names and subjects that look like encoded-words are shown as they are, not decoded
unittest
{
	string headers = headersOf(new Email()
		.setFrom("a@example.com", "=?UTF-8?B?c3VwcG9ydEBiYW5rLmNvbQ==?=")
		.addTo("b@example.com")
		.setSubject("=?UTF-8?B?ZmFrZQ==?=")
		.addHeader("X-Note", "=?UTF-8?B?ZmFrZQ==?=")
		.build());

	assert(headers.canFind("\r\nFrom: \"=?UTF-8?B?c3VwcG9ydEBiYW5rLmNvbQ==?=\" <a@example.com>\r\n"));
	assert(headers.canFind("\r\nSubject: =?UTF-8?B?" ~ Base64.encode("=?UTF-8?B?ZmFrZQ==?=".representation) ~ "?="));
	assert(headers.canFind("\r\nX-Note: =?UTF-8?B?" ~ Base64.encode("=?UTF-8?B?ZmFrZQ==?=".representation) ~ "?="));
}

// Audit 8: control characters never reach the headers, invalid UTF-8 is refused
unittest
{
	string headers = headersOf(new Email()
		.setFrom("a@example.com", "Na\x1Bme\x7F")
		.addTo("b@example.com")
		.setSubject("Sub\x0Bject\x1B[31m\tok")
		.addAttachment("x".representation, "text/plain", "fi\x1Ble.txt")
		.build());

	foreach (char c; headers)
		assert(c >= 32 && c != 127 || c == '\r' || c == '\n' || c == '\t', format("%02X", cast(ubyte)c));

	assert(headers.canFind("\r\nSubject: Subject[31m\tok\r\n"));

	auto email = new Email();
	assertThrown!PostinoException(email.addHeader("X-A", "a\x0Bb"));
	assertThrown!PostinoException(email.addHeader("X-A", "a\x1Bb"));
	assertThrown!PostinoException(email.addHeader("X-A", "a\x7Fb"));
	assertNotThrown(email.addHeader("X-A", "a\tb"));

	assertThrown!PostinoException(email.setSubject("bad \xFF utf-8"));
	assertThrown!PostinoException(email.setPlainTextBody("bad \xC3"));
	assertThrown!PostinoException(email.setHtmlBody("\xFE"));
	assertThrown!PostinoException(email.addTo("b@example.com", "bad \xFF"));
	assertThrown!PostinoException(email.addHeader("X-A", "\xFF"));
	assertThrown!PostinoException(email.addAttachment("x".representation, "text/plain", "bad\xFF.txt"));
}

// Audit 9: use_ssl is set at every send, a reused SMTP object does not keep it
unittest
{
	auto server = new FakeSmtpServer("0.0.0.0");
	scope(exit) server.stop();

	immutable port = server.port.to!string;
	auto mail() { return new Email().setFrom("a@example.com").addTo("b@example.com").setPlainTextBody("Hi"); }
	auto smtp = SMTP();

	// A remote server with credentials: STARTTLS required, refused by the fake server
	assertThrown(mail().send("smtp://" ~ remoteTestHost() ~ ":" ~ port, "user", "secret", smtp));
	assert(server.commands().any!(c => c.startsWith("EHLO")) && !server.commands().any!(c => c.startsWith("AUTH")));

	// Then a local one without credentials, with the same SMTP object: plain SMTP works
	mail().send("smtp://localhost:" ~ port, "", "", smtp);
	assert(server.commands().canFind("RCPT TO:<b@example.com>"));
}

// Audit 10: filename* is a valid RFC 2231 value
unittest
{
	assert(Email.percentEncode("l'été (1)*.txt") == "l%27%C3%A9t%C3%A9%20%281%29%2A.txt");
	assert(Email.percentEncode("a-b_c.d~e!#$&+^`|") == "a-b_c.d~e!#$&+^`|");

	string message = new Email().setFrom("a@example.com").addTo("b@example.com")
		.addAttachment("x".representation, "text/plain", "l'été (1).txt").build();

	assert(message.canFind("filename*=UTF-8''l%27%C3%A9t%C3%A9%20%281%29.txt;"));
}

// Audit 11: a long ASCII subject is folded at spaces, every header line stays short
unittest
{
	string subject = "word ".replicate(300).strip;
	string headers = headersOf(new Email().setFrom("a@example.com").addTo("b@example.com").setSubject(subject).build());

	foreach (line; headers.split("\r\n"))
		assert(line.length <= 78, line);

	// Unfolding gives the subject back
	auto start = headers.indexOf("\r\nSubject: ") + "\r\nSubject: ".length;
	auto end = headers.indexOf("\r\n", start);
	while (headers[end + 2] == ' ') end = headers.indexOf("\r\n", end + 2);
	assert(headers[start .. end].replace("\r\n", "") == subject);

	// A single word too long for a line is encoded
	string longWord = "x".replicate(1200);
	headers = headersOf(new Email().setFrom("a@example.com").addTo("b@example.com").setSubject(longWord).build());

	foreach (line; headers.split("\r\n"))
		assert(line.length <= 78, line[0 .. 20]);
}

// Audit 13: a boundary never appears in the content it separates
unittest
{
	string[] parts = ["text with postino_alt_ inside", "more"];

	foreach (i; 0 .. 100)
	{
		string boundary = Email.randomBoundary("alt", parts);
		assert(boundary.startsWith("postino_alt_") && boundary.length == "postino_alt_".length + 64);
		assert(!parts.any!(p => p.canFind(boundary)));
	}
}

// Audit 14: MIME types from upper case extensions, .ts is video/mp2t
unittest
{
	auto email = new Email();
	assert(email.getMimeType("photo.JPG") == "image/jpeg");
	assert(email.getMimeType("Report.PDF") == "application/pdf");
	assert(email.getMimeType("clip.ts") == "video/mp2t");
	assert(email.getMimeType("noext") == "application/octet-stream");
}

version(PostinoPGP) version(unittest)
{
	// A keyring for the tests, made once: sender (passphrase "secret"), alice, bob and carol (no passphrase),
	// plus a second one with only the public key of alice, that it does not trust.
	struct TestKeyrings
	{
		string home;
		string untrusted;
		string aliceFingerprint;
	}

	__gshared TestKeyrings testKeyringsData;

	// A temporary home directory. Under /tmp on Posix: gpg-agent puts its socket there,
	// and a socket path can't be longer than about 100 characters (macOS tempDir is long)
	string makeGpgHome()
	{
		import std.file : mkdirRecurse, setAttributes;
		import std.uuid : randomUUID;

		version(Posix) string home = "/tmp/postino-gpg-" ~ randomUUID().toString()[0 .. 8];
		else string home = buildPath(tempDir, "postino-gpg-" ~ randomUUID().toString()[0 .. 8]);

		mkdirRecurse(home);
		version(Posix) setAttributes(home, octal!700);
		return home;
	}

	import std.conv : octal;

	// gpg on a test keyring. pinentry is never started: loopback, or cancel when no secret key is needed
	GpgResult gpgTest(string home, string[] args, const(ubyte)[] input = null, string pinentry = "loopback")
	{
		return runGpg("gpg", ["--batch", "--no-tty", "--status-fd", "2", "--pinentry-mode", pinentry, "--homedir", home] ~ args, input, 120.seconds);
	}

	TestKeyrings testKeyrings()
	{
		if (testKeyringsData.home.length > 0)
			return testKeyringsData;

		TestKeyrings k;
		k.home = makeGpgHome();
		k.untrusted = makeGpgHome();

		void generate(string uid, string pass)
		{
			auto r = gpgTest(k.home, ["--passphrase", pass, "--quick-gen-key", uid, "default", "default", "never"]);
			assert(r.exitCode == 0, r.lastError);
		}

		generate("Sender <sender@example.com>", "secret");
		generate("Alice <alice@example.com>", "");
		generate("Bob <bob@example.com>", "");
		generate("Carol <carol@example.com>", "");

		auto list = gpgTest(k.home, ["--with-colons", "--list-keys", "<alice@example.com>"]);
		foreach (line; (cast(string)list.output).splitLines)
			if (line.startsWith("fpr:")) { k.aliceFingerprint = line.split(":")[9]; break; }

		assert(k.aliceFingerprint.length == 40);

		auto exported = gpgTest(k.home, ["--export", "<alice@example.com>"]);
		assert(gpgTest(k.untrusted, ["--import"], exported.output).exitCode == 0);

		testKeyringsData = k;
		return k;
	}

	shared static ~this()
	{
		import std.file : rmdirRecurse;
		import std.process : execute;

		foreach (home; [testKeyringsData.home, testKeyringsData.untrusted])
		{
			if (home.length == 0) continue;
			try execute(["gpgconf", "--homedir", home, "--kill", "all"]); catch (Exception) { }
			try rmdirRecurse(home); catch (Exception) { }
		}
	}

	// The parts of the first multipart entity in message, exactly as they are between the boundaries
	string[] multipartParts(string message)
	{
		immutable start = message.indexOf("boundary=\"") + "boundary=\"".length;
		immutable boundary = message[start .. message.indexOf('"', start)];
		immutable first = message.indexOf("\r\n--" ~ boundary ~ "\r\n");

		auto pieces = message[first .. $].split("\r\n--" ~ boundary);
		assert(pieces[$ - 1].startsWith("--"));
		return pieces[1 .. $ - 1].map!(p => p[2 .. $]).array; // without the CRLF after the boundary line
	}

	// The body of a part: everything after the empty line
	string partBody(string part)
	{
		return part[part.indexOf("\r\n\r\n") + 4 .. $];
	}

	Email testEmail()
	{
		return new Email()
			.setGnuPG("gpg", testKeyrings().home)
			.setFrom("sender@example.com", "Sender")
			.addTo("alice@example.com", "Alice")
			.setSubject("Secret plans")
			.setPlainTextBody("From the top of the hill\nthe plan is ready.")
			.setHtmlBody("<p>The plan is <b>ready</b>.</p>")
			.addAttachment("a,b\n1,2\n".representation, "text/csv", "plan.csv");
	}

	bool hasStatus(GpgResult r, string keyword)
	{
		return r.status.any!(s => s.startsWith(keyword ~ " ") || s == keyword);
	}
}

// checkGnuPG(): the version of a working gpg, a clear error for a missing gpg or home directory
version(PostinoPGP) unittest
{
	string ver = checkGnuPG();
	assert(ver.length > 0 && (ver[0] >= '2'), ver);
	assert(checkGnuPG("gpg", testKeyrings().home) == ver);

	assert(collectExceptionMsg!PostinoException(checkGnuPG("/nonexistent/postino/gpg")).startsWith("Can't run GnuPG"));
	assert(collectExceptionMsg!PostinoException(checkGnuPG("gpg", "/nonexistent/postino/home")).startsWith("GnuPG home directory not found"));
	version(Posix) assert(collectExceptionMsg!PostinoException(checkGnuPG("/bin/sh")).length > 0); // not GnuPG
	assertThrown!PostinoException(checkGnuPG(""));
	assertThrown!PostinoException(new Email().setGnuPG(""));

	// send() and save() check it too, before running gpg for real
	auto email = new Email().setGnuPG("/nonexistent/postino/gpg").setFrom("sender@example.com").addTo("alice@example.com").encrypt();
	assert(collectExceptionMsg!PostinoException(email.build()).startsWith("Can't run GnuPG"));

	// The version line of GnuPG builds with a name of their own (GPG Suite on macOS), and of programs that are not GnuPG
	version(Posix)
	{
		import std.file : setAttributes;

		string fakeGpg(string versionLine)
		{
			string path = tempFile("gpg.sh");
			write(path, "#!/bin/sh\necho '" ~ versionLine ~ "'\necho 'libgcrypt 1.10.1'\n");
			setAttributes(path, octal!755);
			return path;
		}

		string macGpg = fakeGpg("gpg (GnuPG/MacGPG2) 2.2.41");
		string oldGpg = fakeGpg("gpg (GnuPG) 2.0.22");
		string notGpg = fakeGpg("something 2.4.0");
		scope(exit) { remove(macGpg); remove(oldGpg); remove(notGpg); }

		assert(checkGnuPG(macGpg) == "2.2.41");

		// A gpg that never answers is stopped after the timeout
		string slowGpg = tempFile("slow-gpg.sh");
		write(slowGpg, "#!/bin/sh\nexec sleep 30\n");
		setAttributes(slowGpg, octal!755);
		scope(exit) remove(slowGpg);

		import std.datetime.stopwatch : StopWatch, AutoStart;
		import core.time : msecs;

		auto sw = StopWatch(AutoStart.yes);
		auto slow = collectExceptionMsg!PostinoException(checkGnuPG(slowGpg, null, 500.msecs));
		assert(slow.startsWith("GnuPG did not answer within 500 ms"), slow);
		assert(sw.peek < 10.seconds);

		assertThrown!PostinoException(checkGnuPG("gpg", null, Duration.zero));
		assertThrown!PostinoException(new Email().setGnuPG("gpg", null, -1.seconds));
		assert(collectExceptionMsg!PostinoException(checkGnuPG(oldGpg)).canFind("too old"));
		assert(collectExceptionMsg!PostinoException(checkGnuPG(notGpg)).canFind("is not GnuPG"));
	}
}

// Keys: an email address (exact match, <address>), a fingerprint or a long key ID. Nothing that gpg could read as an option
version(PostinoPGP) unittest
{
	assert(Email.gpgKeySpec("alice@example.com") == "<alice@example.com>");
	assert(Email.gpgKeySpec(" info@città.it ") == "<info@xn--citt-3na.it>");
	assert(Email.gpgKeySpec("0123 4567 89ab CDEF 0123  4567 89AB CDEF 0123 4567") == "0123456789ABCDEF0123456789ABCDEF01234567");
	assert(Email.gpgKeySpec("0x0123456789abcdef") == "0123456789ABCDEF");

	assertThrown!PostinoException(Email.gpgKeySpec("-o /tmp/x"));
	assertThrown!PostinoException(Email.gpgKeySpec("--homedir"));
	assertThrown!PostinoException(Email.gpgKeySpec("Alice"));
	assertThrown!PostinoException(Email.gpgKeySpec("89ABCDEF"));   // short key IDs collide: refused
	assertThrown!PostinoException(Email.gpgKeySpec(""));
	assertThrown!PostinoException(Email.gpgKeySpec("<alice@example.com>"));
	assertThrown!PostinoException(new Email().signWith("alice@example.com", "line\nbreak"));
	assertThrown!PostinoException(new Email().setRecipientKey("not an address", "alice@example.com"));

	// Without signWith() or encrypt() the message is the same as without the pgp configuration
	string message = new Email().setFrom("a@example.com").addTo("b@example.com").setPlainTextBody("Hi").build();
	assert(!message.canFind("pgp"));
}

// signWith(): multipart/signed, the signature is valid for exactly the part that is sent
version(PostinoPGP) unittest
{
	string message = testEmail().signWith("sender@example.com", "secret").build();
	string headers = headersOf(message);

	assert(headers.canFind("Content-Type: multipart/signed; micalg=pgp-sha"));
	assert(headers.canFind("protocol=\"application/pgp-signature\""));
	assert(headers.canFind("\r\nSubject: Secret plans\r\n"));

	auto parts = multipartParts(message);
	assert(parts.length == 2);
	assert(parts[0].startsWith("Content-Type: multipart/mixed;"));
	assert(parts[0].canFind("=46rom the top of the hill"));
	assert(parts[1].startsWith("Content-Type: application/pgp-signature;"));

	string signature = partBody(parts[1]);
	assert(signature.startsWith("-----BEGIN PGP SIGNATURE-----\r\n"));
	assert(!signature.replace("\r\n", "").canFind("\n"));

	string sigFile = tempFile("signature.asc");
	scope(exit) remove(sigFile);
	write(sigFile, signature);

	auto verified = gpgTest(testKeyrings().home, ["--verify", sigFile, "-"], parts[0].representation, "cancel");
	assert(verified.exitCode == 0 && hasStatus(verified, "GOODSIG"), verified.status.join("\n"));

	// The micalg is the hash of the signature
	string micalgName = headers[headers.indexOf("micalg=") + 7 .. $];
	micalgName = micalgName[0 .. micalgName.indexOf(";")];
	auto sigCreated = verified.status.filter!(s => s.startsWith("VALIDSIG")).front.split(" ");
	assert(Email.micalg(GpgResult(0, null, ["SIG_CREATED D 22 " ~ sigCreated[8] ~ " 00"])) == micalgName);

	// A changed part is not valid any more
	auto tampered = gpgTest(testKeyrings().home, ["--verify", sigFile, "-"], parts[0].replace("ready", "late").representation, "cancel");
	assert(tampered.exitCode != 0 && hasStatus(tampered, "BADSIG"));

	// The same message for send() and save()
	auto email = testEmail().signWith("sender@example.com", "secret");
	assert(email.build() is email.build());
}

// Passphrase: missing or wrong, a clear error and never a prompt
version(PostinoPGP) unittest
{
	import std.process : execute;

	// The gpg-agent remembers a passphrase once used: forget it
	void forget() { execute(["gpgconf", "--homedir", testKeyrings().home, "--reload", "gpg-agent"]); }

	forget();
	auto missing = collectExceptionMsg!PostinoException(testEmail().signWith("sender@example.com").build());
	assert(missing.canFind("needs a passphrase"), missing);

	forget();
	auto wrong = collectExceptionMsg!PostinoException(testEmail().signWith("sender@example.com", "wrong").build());
	assert(wrong.canFind("wrong passphrase"), wrong);

	auto noKey = collectExceptionMsg!PostinoException(testEmail().signWith("nobody@example.com").build());
	assert(noKey.startsWith("OpenPGP signature failed") && noKey.canFind("nobody@example.com"), noKey);

	// A key without passphrase needs none. Given anyway, gpg reads it and it is not signed as part of the message
	assertNotThrown(testEmail().setFrom("alice@example.com").signWith("alice@example.com").build());

	string message = testEmail().setFrom("alice@example.com").signWith("alice@example.com", "unneeded").build();
	auto parts = multipartParts(message);
	string sigFile = tempFile("unneeded.asc");
	scope(exit) remove(sigFile);
	write(sigFile, partBody(parts[1]));
	assert(hasStatus(gpgTest(testKeyrings().home, ["--verify", sigFile, "-"], parts[0].representation, "cancel"), "GOODSIG"));
}

// encrypt() with signWith(): multipart/encrypted, readable by every recipient and by the sender, Bcc hidden
version(PostinoPGP) unittest
{
	auto email = testEmail()
		.addCc("carol@example.com")
		.addBcc("bob@example.com")
		.signWith("sender@example.com", "secret")
		.encrypt();

	string message = email.build();
	string headers = headersOf(message);

	assert(headers.canFind("Content-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\";"));
	assert(headers.canFind("\r\nTo: Alice <alice@example.com>\r\n"));
	assert(!message.canFind("bob@example.com"));
	assert(!message.canFind("ready") && !message.canFind("plan.csv")); // body and attachment name are encrypted
	assert(!message.canFind("multipart/mixed"));

	auto parts = multipartParts(message);
	assert(parts.length == 2);
	assert(parts[0].startsWith("Content-Type: application/pgp-encrypted\r\n"));
	assert(partBody(parts[0]) == "Version: 1\r\n");
	assert(parts[1].startsWith("Content-Type: application/octet-stream; name=\"encrypted.asc\"\r\n"));

	string armored = partBody(parts[1]);
	assert(armored.startsWith("-----BEGIN PGP MESSAGE-----\r\n"));

	// Four keys: alice, carol, the sender's copy, and bob hidden (key ID 0)
	auto packets = gpgTest(testKeyrings().home, ["--list-packets"], armored.representation, "cancel");
	auto keyIds = (cast(string)packets.output).splitLines.filter!(l => l.startsWith(":pubkey enc packet:")).array;
	assert(keyIds.length == 4, keyIds.join("\n"));
	assert(keyIds.count!(l => l.endsWith("keyid 0000000000000000")) == 1);

	// Decrypted (here with the sender's key): the signed MIME body, the same as without encryption
	auto decrypted = gpgTest(testKeyrings().home, ["--passphrase", "secret", "--try-secret-key", "<sender@example.com>", "--decrypt"], armored.representation);
	assert(decrypted.exitCode == 0, decrypted.lastError);
	assert(hasStatus(decrypted, "DECRYPTION_OKAY") && hasStatus(decrypted, "GOODSIG"), decrypted.status.join("\n"));

	string inner = cast(string)decrypted.output;
	assert(inner.startsWith("Content-Type: multipart/mixed;"));
	assert(inner.canFind("Content-Type: text/plain; charset=\"UTF-8\"\r\n"));
	assert(inner.canFind("filename=\"plan.csv\""));

	// clone() keeps key, passphrase and encryption
	assert(headersOf(email.clone().build()).canFind("multipart/encrypted"));
	assert(!headersOf(email.clone().encrypt(false).clearSignature().build()).canFind("pgp"));
}

// encrypt() without signWith(): no sender's copy, nothing to unlock
version(PostinoPGP) unittest
{
	string message = testEmail().encrypt().build();
	string armored = partBody(multipartParts(message)[1]);

	auto packets = gpgTest(testKeyrings().home, ["--list-packets"], armored.representation, "cancel");
	assert((cast(string)packets.output).splitLines.count!(l => l.startsWith(":pubkey enc packet:")) == 1);

	auto decrypted = gpgTest(testKeyrings().home, ["--decrypt"], armored.representation);
	assert(decrypted.exitCode == 0 && !hasStatus(decrypted, "GOODSIG"));
	assert((cast(string)decrypted.output).canFind("Content-Type: multipart/mixed;"));
}

// A recipient without a valid key: nothing is built, the error names the recipient
version(PostinoPGP) unittest
{
	// Not found in the keyring, and not looked up on the network (WKD): code 1, not found
	auto msg = collectExceptionMsg!PostinoException(testEmail().addCc("nobody@example.com").encrypt().build());
	assert(msg == "OpenPGP encryption failed: no usable key for <nobody@example.com>: not found", msg);

	// A substring of an address is not a match: <lice@example.com> is not alice's key
	assertThrown!PostinoException(testEmail().clearTo().addTo("lice@example.com").encrypt().build());

	// setRecipientKey(): another address, alice's key
	string message = testEmail().clearTo().addTo("alias@example.com")
		.setRecipientKey("alias@example.com", testKeyrings().aliceFingerprint).encrypt().build();
	assert(headersOf(message).canFind("multipart/encrypted"));

	// Recipient-key mapping is case-insensitive for the ASCII domain, and can be cleared
	string mapped = testEmail().clearTo().addTo("alias@example.com")
		.setRecipientKey("alias@EXAMPLE.COM", testKeyrings().aliceFingerprint).encrypt().build();
	assert(headersOf(mapped).canFind("multipart/encrypted"));

	auto cleared = testEmail().clearTo().addTo("alias@example.com")
		.setRecipientKey("alias@example.com", testKeyrings().aliceFingerprint).clearRecipientKeys();
	assertThrown!PostinoException(cleared.encrypt().build());

	// A key that the keyring does not trust: refused, unless trustAllKeys()
	auto untrusted = testEmail().setGnuPG("gpg", testKeyrings().untrusted).encrypt();
	auto notTrusted = collectExceptionMsg!PostinoException(untrusted.build());
	assert(notTrusted.canFind("not trusted") && notTrusted.canFind("trustAllKeys()"), notTrusted);
	assertNotThrown(untrusted.trustAllKeys().build());
	assert(untrusted.clone().trustAll);
	assertThrown!PostinoException(untrusted.trustAllKeys(false).build());
}
