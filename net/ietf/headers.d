/**
 * HTTP / mail / etc. headers
 *
 * License:
 *   This Source Code Form is subject to the terms of
 *   the Mozilla Public License, v. 2.0. If a copy of
 *   the MPL was not distributed with this file, You
 *   can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * Authors:
 *   Vladimir Panteleev <ae@cy.md>
 */

module ae.net.ietf.headers;

import std.algorithm;
import std.string;
import std.ascii;
import std.exception;

import ae.net.ietf.rfc2047;
import ae.utils.text;
import ae.utils.aa;

/// AA-like structure for storing headers, allowing for case
/// insensitivity and multiple values per key.
struct Headers
{
	private struct Header { string name, value; }

	private Header[][CIAsciiString] headers;

	/// Initialize from a D associative array.
	this(string[string] aa)
	{
		foreach (k, v; aa)
			this.add(k, v);
	}

	/// ditto
	this(string[][string] aa)
	{
		foreach (k, vals; aa)
			foreach (v; vals)
				this.add(k, v);
	}

	/// If multiple headers with this name are present,
	/// only the first one is returned.
	ref inout(string) opIndex(string name) inout pure
	{
		return headers[CIAsciiString(name)][0].value;
	}

	/// Sets the given header to the given value, overwriting any previous values.
	string opIndexAssign(string value, string name) pure
	{
		headers[CIAsciiString(name)] = [Header(name, value)];
		return value;
	}

	/// If the given header exists, return a pointer to the first value.
	/// Otherwise, return null.
	inout(string)* opBinaryRight(string op)(string name) inout @nogc
	if (op == "in")
	{
		auto pvalues = CIAsciiString(name) in headers;
		if (pvalues && (*pvalues).length)
			return &(*pvalues)[0].value;
		return null;
	}

	/// Remove the given header.
	/// Does nothing if the header was not present.
	void remove(string name) pure
	{
		headers.remove(CIAsciiString(name));
	}

	/// Iterate over all headers, including multiple instances of the seame header.
	int opApply(int delegate(ref string name, ref string value) dg)
	{
		int ret;
		outer:
		foreach (key, values; headers)
			foreach (header; values)
			{
				ret = dg(header.name, header.value);
				if (ret)
					break outer;
			}
		return ret;
	}

	// Copy-paste because of https://issues.dlang.org/show_bug.cgi?id=7543
	/// ditto
	int opApply(int delegate(ref const(string) name, ref const(string) value) dg) const
	{
		int ret;
		outer:
		foreach (name, values; headers)
			foreach (header; values)
			{
				ret = dg(header.name, header.value);
				if (ret)
					break outer;
			}
		return ret;
	}

	/// Add a value for the given header.
	/// Adds a new instance of the header if one already existed.
	void add(string name, string value) pure
	{
		auto key = CIAsciiString(name);
		if (key !in headers)
			headers[key] = [Header(name, value)];
		else
			headers[key] ~= Header(name, value);
	}

	/// Retrieve the value of the given header if it is present, otherwise return `def`.
	string get(string key, string def) const pure nothrow @nogc
	{
		auto pvalue = key in this;
		return pvalue ? *pvalue : def;
	}

	/// Lazy version of `get`.
	string getLazy(string key, lazy string def) const pure /*nothrow*/ /*@nogc*/
	{
		auto pvalue = key in this;
		return pvalue ? *pvalue : def;
	}

	/// Retrieve all values of the given header.
	inout(string)[] getAll(string key) inout pure
	{
		inout(string)[] result;
		foreach (header; headers.get(CIAsciiString(key), null))
			result ~= header.value;
		return result;
	}

	/// If the given header is not yet present, add it with the given value.
	ref string require(string key, lazy string value) pure
	{
		return headers.require(CIAsciiString(key), [Header(key, value)])[0].value;
	}

	/// True-ish if any headers have been set.
	bool opCast(T)() const pure nothrow @nogc
		if (is(T == bool))
	{
		return !!headers;
	}

	/// Converts to a D associative array,
	/// with at most one value per header.
	/// Warning: discards repeating headers!
	string[string] opCast(T)() const
		if (is(T == string[string]))
	{
		string[string] result;
		foreach (key, value; this)
			result[key] = value;
		return result;
	}

	/// Converts to a D associative array.
	string[][string] opCast(T)() inout
		if (is(T == string[][string]))
	{
		string[][string] result;
		foreach (k, v; this)
			result[k] ~= v;
		return result;
	}

	/// Creates and returns a copy of this `Headers` instance.
	@property Headers dup() const
	{
		Headers c;
		foreach (k, v; this)
			c.add(k, v);
		return c;
	}

	/// Returns the number of headers and values (including duplicate headers).
	@property size_t length() const pure nothrow @nogc
	{
		return headers.length;
	}
}

debug(ae_unittest) unittest
{
	Headers headers;
	headers["test"] = "test";

	void test(T)(T headers)
	{
		assert("TEST" in headers);
		assert(headers["TEST"] == "test");

		foreach (k, v; headers)
			assert(k == "test" && v == "test");

		auto aas = cast(string[string])headers;
		assert(aas == ["test" : "test"]);

		auto aaa = cast(string[][string])headers;
		assert(aaa == ["test" : ["test"]]);
	}

	test(headers);

	const constHeaders = headers;
	test(constHeaders);
}

/// Attempts to normalize the capitalization of a header name to a
/// likely form.
/// This involves capitalizing all words, plus rules to uppercase
/// common acronyms used in header names, such as "IP" and "ETag".
string normalizeHeaderName(string header) pure
{
	alias std.ascii.toUpper toUpper;
	alias std.ascii.toLower toLower;

	auto s = header.dup;
	auto segments = s.split("-");
	foreach (segment; segments)
	{
		foreach (ref c; segment)
			c = cast(char)toUpper(c);
		switch (segment)
		{
			case "ID":
			case "IP":
			case "NNTP":
			case "TE":
			case "WWW":
				continue;
			case "ETAG":
				segment[] = "ETag";
				break;
			default:
				foreach (ref c; segment[1..$])
					c = cast(char)toLower(c);
				break;
		}
	}
	return s;
}

debug(ae_unittest) unittest
{
	assert(normalizeHeaderName("X-ORIGINATING-IP") == "X-Originating-IP");
}

/// Result of `decodeTokenHeader` and `extractMimeType`:
/// a leading value followed by named parameters.
struct TokenHeader
{
	string value; /// The leading value (see the producing function for its normalization).
	string[string] properties; /// Parameters by lower-case name. Duplicates resolved by the producing function.
}

private struct MailHeaderScanner
{
	string rest;

	static bool isFws(char c) nothrow
	{
		return c == ' ' || c == '\t' || isLineBreak(c);
	}

	static bool isLineBreak(char c) nothrow
	{
		return c == '\r' || c == '\n';
	}

	void skipComment() nothrow
	{
		size_t depth = 1;
		rest = rest[1..$];
		while (rest.length && depth)
		{
			char c = rest[0];
			rest = rest[1..$];
			switch (c)
			{
				case '(':
					depth++;
					break;
				case ')':
					depth--;
					break;
				case '\\':
					if (rest.length)
						rest = rest[1..$];
					break;
				default:
					break;
			}
		}
	}

	void skipCfws() nothrow
	{
		while (rest.length)
		{
			if (isFws(rest[0]))
				rest = rest[1..$];
			else if (rest[0] == '(')
				skipComment();
			else
				break;
		}
	}

	string takeQuoted(bool decode) nothrow
	{
		string value = decode ? null : `"`;
		rest = rest[1..$];
		while (rest.length)
		{
			char c = rest[0];
			rest = rest[1..$];
			if (c == '"')
			{
				if (!decode)
					value ~= c;
				break;
			}
			if (c == '\\' && rest.length)
			{
				if (!decode)
					value ~= c;
				c = rest[0];
				rest = rest[1..$];
			}
			else if (isLineBreak(c))
				continue;
			value ~= c;
		}
		return value;
	}

	// Collect unfolded text without comments up to a delimiter outside quotes.
	string take(char extraDelimiter = ';')() nothrow
	{
		string value;
		auto start = rest;
		while (rest.length && rest[0] != ';' && rest[0] != extraDelimiter)
		{
			char c = rest[0];
			if (c == '(' || c == '"' || isLineBreak(c))
			{
				value ~= start[0..start.length - rest.length];
				if (c == '(')
					skipComment();
				else if (c == '"')
					value ~= takeQuoted(false);
				else
					rest = rest[1..$];
				start = rest;
			}
			else
				rest = rest[1..$];
		}
		return value ~ start[0..start.length - rest.length];
	}

	static string stripFws(string s) nothrow
	{
		string result;
		foreach (char c; s)
			if (!isFws(c))
				result ~= c;
		return result;
	}
}

private struct MailParameterSection
{
	string value;
	bool extended;

	static bool parseName(string name, out string base, out uint number, out bool extended) nothrow
	{
		auto suffix = name.representation.find(cast(ubyte)'*');
		if (!suffix.length || suffix.length == name.length)
			return false;
		base = name[0..$ - suffix.length];
		suffix = suffix[1..$];
		if (!suffix.length)
		{
			extended = true;
			return true;
		}

		extended = suffix[$-1] == '*';
		if (extended)
			suffix = suffix[0..$-1];
		if (!suffix.length)
			return false;

		foreach (c; suffix)
		{
			if (c < '0' || c > '9')
				return false;
			uint digit = c - '0';
			if (number > (uint.max - digit) / 10)
				return false;
			number = number * 10 + digit;
		}
		return true;
	}

	static string assemble(MailParameterSection[uint] sections)
	{
		import ae.utils.iconv : toUtf8;

		string result, charset, bytes;
		auto numbers = sections.keys;
		numbers.sort();
		foreach (i, number; numbers)
		{
			auto section = sections[number];
			auto value = section.value;
			if (!section.extended)
			{
				result ~= value;
				continue;
			}

			if (number == 0)
			{
				auto language = value.representation.find(cast(ubyte)'\'');
				auto data = language.length ? language[1..$].find(cast(ubyte)'\'') : null;
				if (data.length)
				{
					charset = value[0..$ - language.length];
					value = value[$ - data.length + 1..$];
				}
			}

			for (size_t pos; pos < value.length; pos++)
			{
				char c = value[pos];
				if (c == '%' && value.length - pos >= 3 &&
					isHexDigit(value[pos+1]) && isHexDigit(value[pos+2]))
				{
					c = cast(char)(parseHexDigit(value[pos+1]) * 16 + parseHexDigit(value[pos+2]));
					pos += 2;
				}
				bytes ~= c;
			}

			if (i + 1 == numbers.length || !sections[numbers[i+1]].extended)
			{
				try
					result ~= toUtf8(bytes, charset.length ? charset : "utf-8");
				catch (Exception)
					result ~= toUtf8(bytes, "iso-8859-1");
				bytes = null;
			}
		}
		return result;
	}
}

/// Parse mail parameters per RFC 2045, RFC 2183 and RFC 5322.
/// Comments may nest and quoted-pairs escape the next byte. Unclosed quotes
/// and comments end at end of input.
///
/// The leading value preserves case.
/// Comments and folding whitespace are removed from the leading value and
/// parameter names. Empty names are ignored, bare names have an empty value,
/// and the first occurrence of a lower-cased name wins.
///
/// After a quoted value, text up to the next parameter is ignored. Unquoted
/// values run to the next separator, with comments and edge whitespace
/// removed. Values retain internal spaces and tabs. Unfolding removes only
/// unescaped CR and LF.
///
/// RFC 2047 encoded-words in plain parameter values are decoded, as mail
/// clients write non-ASCII file names this way even though RFC 2047 does
/// not allow it inside quoted strings. Any other invalid UTF-8 in plain
/// values is interpreted as Windows-1252.
///
/// RFC 2231 sections are joined in numeric order, even across gaps. The first
/// section at each number wins. Extended sections are percent-decoded together
/// in runs, leaving malformed escapes literal. The charset from extended
/// section zero defaults to UTF-8 if absent, and the language is discarded.
/// Unknown charsets and invalid encoded data fall back to Windows-1252.
/// Assembled values replace plain parameters of the same name, and are not
/// subject to RFC 2047 decoding. Recognized section keys are consumed. Other
/// names, including section numbers outside the range of uint, stay literal.
///
/// For HTTP Content-Type, use $(LREF extractMimeType).
TokenHeader decodeTokenHeader(string s)
{
	auto scanner = MailHeaderScanner(s);
	TokenHeader result;
	MailParameterSection[uint][string] continuations;
	result.value = MailHeaderScanner.stripFws(scanner.take!());

	while (scanner.rest.length)
	{
		scanner.rest = scanner.rest[1..$];
		auto rawName = scanner.take!'='();
		string name;
		foreach (char c; rawName)
			if (!MailHeaderScanner.isFws(c))
				name ~= std.ascii.toLower(c);

		string value;
		if (scanner.rest.length && scanner.rest[0] == '=')
		{
			scanner.rest = scanner.rest[1..$];
			scanner.skipCfws();
			if (scanner.rest.length && scanner.rest[0] == '"')
			{
				value = scanner.takeQuoted(true);
				scanner.take!();
			}
			else
			{
				value = scanner.take!();
				while (value.length && (value[$-1] == ' ' || value[$-1] == '\t'))
					value = value[0..$-1];
			}
		}

		if (!name.length)
			continue;

		string base;
		uint number;
		bool extended;
		if (MailParameterSection.parseName(name, base, number, extended))
		{
			auto sections = &continuations.require(base);
			if (number !in *sections)
				(*sections)[number] = MailParameterSection(value, extended);
		}
		else if (name !in result.properties)
			result.properties[name] = decodeRfc1522(value);
	}

	foreach (base, sections; continuations)
		result.properties[base] = MailParameterSection.assemble(sections);

	return result;
}

debug(ae_unittest) unittest
{
	struct Case
	{
		string field, value;
		string[string] properties;
	}

	foreach (test; [
		Case(`text/plain ; charset = "a\"b;c"`, "text/plain", ["charset": `a"b;c`]),
		Case("text/plain; charset=us-ascii (Plain text)", "text/plain", ["charset": "us-ascii"]),
		Case("attachment; filename=my file.txt", "attachment", ["filename": "my file.txt"]),
		Case("attachment; filename=\"long\r\n name.txt\"", "attachment", ["filename": "long name.txt"]),
		Case("attachment; filename=long\r\n name.txt", "attachment", ["filename": "long name.txt"]),
		Case("attachment; filename=\"a\\\rb\"", "attachment", ["filename": "a\rb"]),
		Case("attachment; filename=\"a\\\nb\"", "attachment", ["filename": "a\nb"]),
		Case(`attachment; filename="unterminated`, "attachment", ["filename": "unterminated"]),
		Case("a; x=1; X=2", "a", ["x": "1"]),
		Case("a; (c;omment) b=2", "a", ["b": "2"]),
		Case("a; flag", "a", ["flag": ""]),
		Case("text (comment) / plain", "text/plain", null),
		Case("TeXt\r\n\t/ Plain", "TeXt/Plain", null),
		Case(`a; (outer(inner\);still inner)=;outer) B=2`, "a", ["b": "2"]),
		Case(`a; x="value" ignored; y=2`, "a", ["x": "value", "y": "2"]),
		Case("a; (empty)=ignored; x=1 (unterminated; y=2", "a", ["x": "1"]),
		Case("a; x=\xFF", "a", ["x": "ÿ"]),
		Case("a; x=\xC3\xA9", "a", ["x": "é"]),
	])
	{
		auto header = decodeTokenHeader(test.field);
		assert(header.value == test.value && header.properties == test.properties, test.field);
	}
}

debug(ae_unittest) unittest
{
	struct Case
	{
		string field;
		string[string] properties;
	}

	foreach (test; [
		Case(`message/external-body; access-type=URL; URL*0="ftp://"; ` ~
			`URL*1="cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar"`,
			["access-type": "URL", "url": "ftp://cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar"]),
		Case("application/x-stuff; title*=us-ascii'en-us'This%20is%20%2A%2A%2Afun%2A%2A%2A",
			["title": "This is ***fun***"]),
		Case("application/x-stuff; title*0*=us-ascii'en'This%20is%20even%20more%20; " ~
			`title*1*=%2A%2A%2Afun%2A%2A%2A%20; title*2="isn't it!"`,
			["title": "This is even more ***fun*** isn't it!"]),
		Case(`attachment; filename="fallback.txt"; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf`,
			["filename": "résumé.pdf"]),
		Case("attachment; filename*0*=UTF-8''%E2%82; filename*1*=%AC", ["filename": "€"]),
		Case("attachment; filename*=ISO-8859-1''caf%E9", ["filename": "café"]),
		Case("attachment; filename*=x-unknown''caf%E9", ["filename": "café"]),
		Case("attachment; filename*=x-unknown''%80", ["filename": "€"]),
		Case("attachment; filename*=UTF-8''%FF", ["filename": "ÿ"]),
		Case("attachment; filename*=noquotes%41", ["filename": "noquotesA"]),
		Case("attachment; filename*10=c; filename*1=b; filename*0=a", ["filename": "abc"]),
		Case("attachment; filename*0=a; filename*0*=UTF-8''b; filename*1=c", ["filename": "ac"]),
		Case("attachment; filename*=UTF-8''100%25%G0%", ["filename": "100%%G0%"]),
		Case("attachment; filename*0*=UTF-8''r%C3%A9; filename*1=sumé", ["filename": "résumé"]),
		Case("a; name*99999999999=x", ["name*99999999999": "x"]),
		Case(`attachment; filename="=?UTF-8?B?w6k=?= =?UTF-8?Q?=C3=A9?="`, ["filename": "éé"]),
		Case(`attachment; filename==?UTF-8?Q?=C3=A9?=`, ["filename": "é"]),
		Case(`attachment; filename*=UTF-8''%3D%3FUTF-8%3FQ%3Fa%3F%3D`, ["filename": "=?UTF-8?Q?a?="]),
		Case(`attachment; filename="=?UTF-8?Q?a?="; filename*=UTF-8''%3D%3FUTF-8%3FQ%3Fb%3F%3D`,
			["filename": "=?UTF-8?Q?b?="]),
	])
	{
		auto header = decodeTokenHeader(test.field);
		assert(header.properties == test.properties, test.field);
	}
}

/// Thrown when a header field value does not match the list grammar
/// accepted by `parseHeaderList`.
package(ae) class HeaderListException : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__)
	{
		super(msg, file, line);
	}
}

/// One parameter of a `HeaderElement`.
package(ae) struct HeaderParameter
{
	string name; /// Parameter name, as written (not case-folded).

	/// Parameter value, with any quoted-string unquoted and unescaped.
	/// Empty if `hasValue` is false.
	string value;

	/// Whether the parameter was written with a value (`name=value`
	/// or `name=""`), as opposed to bare `name`.
	/// A bare `name=` is accepted and yields `hasValue` with an empty `value`.
	bool hasValue;
}

/// One element of a comma-separated header list:
/// `value *( OWS ";" OWS name [ "=" value ] )`.
package(ae) struct HeaderElement
{
	string value; /// The leading token.
	HeaderParameter[] parameters; /// Parameters, in order of appearance (duplicates preserved).
}

private string collectHttpQuotedString(string input, ref size_t pos, bool extractValue)
{
	import std.array : appender;

	assert(input[pos] == '"');
	auto start = pos++;
	auto value = appender!string();
	while (pos < input.length)
	{
		char c = input[pos++];
		if (c == '"')
			break;
		if (c == '\\' && pos < input.length)
			c = input[pos++];
		if (extractValue)
			value.put(c);
	}
	return extractValue ? value.data : input[start..pos];
}

private bool parseMimeType(string input, out HeaderElement result)
{
	bool isHttpWhitespace(char c)
	{
		return c == ' ' || c == '\t' || c == '\r' || c == '\n';
	}

	string trimEnd(string s)
	{
		while (s.length && isHttpWhitespace(s[$-1]))
			s = s[0..$-1];
		return s;
	}

	string lowerAscii(string s)
	{
		auto lower = s.dup;
		foreach (ref char c; lower)
			c = std.ascii.toLower(c);
		return lower.assumeUnique;
	}

	while (input.length && isHttpWhitespace(input[0]))
		input = input[1..$];
	input = trimEnd(input);

	size_t pos;
	while (pos < input.length && isTokenChar(input[pos]))
		pos++;
	if (!pos || pos == input.length || input[pos] != '/')
		return false;
	auto subtypeStart = ++pos;
	while (pos < input.length && input[pos] != ';')
		pos++;
	auto subtype = trimEnd(input[subtypeStart..pos]);
	if (!subtype.length || !subtype.representation.all!(c => isTokenChar(cast(char)c)))
		return false;
	result.value = lowerAscii(input[0..subtypeStart + subtype.length]);

	bool[string] seen;
	while (pos < input.length)
	{
		pos++;
		while (pos < input.length && isHttpWhitespace(input[pos]))
			pos++;
		auto start = pos;
		while (pos < input.length && input[pos] != ';' && input[pos] != '=')
			pos++;
		auto name = input[start..pos];
		if (pos == input.length)
			break;
		if (input[pos] == ';')
			continue;
		if (++pos == input.length)
			break;
		string value;
		if (input[pos] == '"')
		{
			value = collectHttpQuotedString(input, pos, true);
			while (pos < input.length && input[pos] != ';')
				pos++;
		}
		else
		{
			start = pos;
			while (pos < input.length && input[pos] != ';')
				pos++;
			value = trimEnd(input[start..pos]);
			if (!value.length)
				continue;
		}
		if (!name.length || !name.representation.all!(c => isTokenChar(cast(char)c))
		 || !value.representation.all!(c => c == '\t' || (c >= 0x20 && c != 0x7F)))
			continue;
		name = lowerAscii(name);
		if (name !in seen)
		{
			seen[name] = true;
			result.parameters ~= HeaderParameter(name, value, true);
		}
	}
	return true;
}

private string[] getDecodeSplit(const(string)[] values)
{
	import std.array : join;

	if (!values.length)
		return null;

	auto input = values.join(", ");
	string[] parts;
	size_t pos;
	while (true)
	{
		auto start = pos;
		while (pos < input.length && input[pos] != ',')
		{
			if (input[pos] == '"')
				collectHttpQuotedString(input, pos, false);
			else
				pos++;
		}
		auto end = pos;
		while (start < end && (input[start] == ' ' || input[start] == '\t'))
			start++;
		while (start < end && (input[end-1] == ' ' || input[end-1] == '\t'))
			end--;
		parts ~= input[start..end];
		if (pos == input.length)
			return parts;
		pos++;
	}
}

private bool extractMimeTypeRecord(const(string)[] values, out HeaderElement result)
{
	HeaderParameter[] charset;
	foreach (value; getDecodeSplit(values))
	{
		HeaderElement record;
		if (!parseMimeType(value, record) || record.value == "*/*")
			continue;
		auto parameter = record.parameters.find!(p => p.name == "charset");
		if (record.value != result.value)
			charset = parameter.length ? parameter[0..1] : null;
		else if (!parameter.length)
			record.parameters ~= charset;
		result = record;
	}
	return result.value !is null;
}

/// Extract a MIME type from Content-Type field lines per WHATWG Fetch
/// and MIME Sniffing. Non-ASCII header octets pass through unchanged.
/// The essence and parameter names are ASCII lowercase. Parameter values
/// keep their case and the first occurrence of each parameter wins.
/// Failure yields a null value. Treat failure or an unexpected essence
/// as fatal for the format. Unknown parameters can generally be ignored.
/// See_Also: https://fetch.spec.whatwg.org/#concept-header-extract-mime-type
/// and https://mimesniff.spec.whatwg.org/#parse-a-mime-type
TokenHeader extractMimeType(const(string)[] values)
{
	HeaderElement record;
	if (!extractMimeTypeRecord(values, record))
		return TokenHeader.init;
	TokenHeader result;
	result.value = record.value;
	foreach (parameter; record.parameters)
		result.properties[parameter.name] = parameter.value;
	return result;
}

debug(ae_unittest) unittest
{
	string serializeMimeType(HeaderElement record)
	{
		auto result = record.value;
		foreach (parameter; record.parameters)
		{
			result ~= ";" ~ parameter.name ~ "=";
			if (parameter.value.length && parameter.value.representation.all!(c => isTokenChar(cast(char)c)))
				result ~= parameter.value;
			else
			{
				result ~= '"';
				foreach (char c; parameter.value)
				{
					if (c == '"' || c == '\\')
						result ~= '\\';
					result ~= c;
				}
				result ~= '"';
			}
		}
		return result;
	}

	void check(string input, string expected)
	{
		HeaderElement record;
		assert(parseMimeType(input, record) == (expected !is null), input);
		if (expected !is null)
			assert(serializeMimeType(record) == expected, input);
	}

	// WPT mime-types.json. Skip the >Latin1 and Ā/Ā cases: each HTTP byte
	// represents one Latin-1 code point, unlike WPT's JS string inputs.
	static immutable string[2][] mimeTypes = [
		["text/html;charset=gbk", "text/html;charset=gbk"],
		["TEXT/HTML;CHARSET=GBK", "text/html;charset=GBK"],
		["text/html;charset=gbk(", "text/html;charset=\"gbk(\""],
		["text/html;x=(;charset=gbk", "text/html;x=\"(\";charset=gbk"],
		["text/html;charset=gbk;charset=windows-1255", "text/html;charset=gbk"],
		["text/html;charset=();charset=GBK", "text/html;charset=\"()\""],
		["text/html;charset =gbk", "text/html"],
		["text/html ;charset=gbk", "text/html;charset=gbk"],
		["text/html; charset=gbk", "text/html;charset=gbk"],
		["text/html;charset= gbk", "text/html;charset=\" gbk\""],
		["text/html;charset= \"gbk\"", "text/html;charset=\" \\\"gbk\\\"\""],
		["text/html;charset=\x0Bgbk", "text/html"],
		["text/html;charset=\x0Cgbk", "text/html"],
		["text/html;\x0Bcharset=gbk", "text/html"],
		["text/html;\x0Ccharset=gbk", "text/html"],
		["text/html;charset='gbk'", "text/html;charset='gbk'"],
		["text/html;charset='gbk", "text/html;charset='gbk"],
		["text/html;charset=gbk'", "text/html;charset=gbk'"],
		["text/html;charset=';charset=GBK", "text/html;charset='"],
		["text/html;test;charset=gbk", "text/html;charset=gbk"],
		["text/html;test=;charset=gbk", "text/html;charset=gbk"],
		["text/html;';charset=gbk", "text/html;charset=gbk"],
		["text/html;\";charset=gbk", "text/html;charset=gbk"],
		["text/html ; ; charset=gbk", "text/html;charset=gbk"],
		["text/html;;;;charset=gbk", "text/html;charset=gbk"],
		["text/html;charset= \"\x7F;charset=GBK", "text/html;charset=GBK"],
		["text/html;charset=\"\x7F;charset=foo\";charset=GBK", "text/html;charset=GBK"],
		["text/html;charset=\"gbk\"", "text/html;charset=gbk"],
		["text/html;charset=\"gbk", "text/html;charset=gbk"],
		["text/html;charset=gbk\"", "text/html;charset=\"gbk\\\"\""],
		["text/html;charset=\" gbk\"", "text/html;charset=\" gbk\""],
		["text/html;charset=\"gbk \"", "text/html;charset=\"gbk \""],
		["text/html;charset=\"\\ gbk\"", "text/html;charset=\" gbk\""],
		["text/html;charset=\"\\g\\b\\k\"", "text/html;charset=gbk"],
		["text/html;charset=\"gbk\"x", "text/html;charset=gbk"],
		["text/html;charset=\"\";charset=GBK", "text/html;charset=\"\""],
		["text/html;charset=\";charset=GBK", "text/html;charset=\";charset=GBK\""],
		["text/html;charset={gbk}", "text/html;charset=\"{gbk}\""],
		["text/html;0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789=x;charset=gbk", "text/html;0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789=x;charset=gbk"],
		["0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789/0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789", "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789/0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"],
		["text/html;a]=bar;b[=bar;c=bar", "text/html;c=bar"],
		["text/html;valid=\";\";foo=bar", "text/html;valid=\";\";foo=bar"],
		["text/html;in]valid=\";asd=foo\";foo=bar", "text/html;foo=bar"],
		["!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz/!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz;!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz=!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz/!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz;!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz=!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"],
		["x/x;x=\"\x09 !\\\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\\\]^_`abcdefghijklmnopqrstuvwxyz{|}~\x80\x81\x82\x83\x84\x85\x86\x87\x88\x89\x8A\x8B\x8C\x8D\x8E\x8F\x90\x91\x92\x93\x94\x95\x96\x97\x98\x99\x9A\x9B\x9C\x9D\x9E\x9F\xA0\xA1\xA2\xA3\xA4\xA5\xA6\xA7\xA8\xA9\xAA\xAB\xAC\xAD\xAE\xAF\xB0\xB1\xB2\xB3\xB4\xB5\xB6\xB7\xB8\xB9\xBA\xBB\xBC\xBD\xBE\xBF\xC0\xC1\xC2\xC3\xC4\xC5\xC6\xC7\xC8\xC9\xCA\xCB\xCC\xCD\xCE\xCF\xD0\xD1\xD2\xD3\xD4\xD5\xD6\xD7\xD8\xD9\xDA\xDB\xDC\xDD\xDE\xDF\xE0\xE1\xE2\xE3\xE4\xE5\xE6\xE7\xE8\xE9\xEA\xEB\xEC\xED\xEE\xEF\xF0\xF1\xF2\xF3\xF4\xF5\xF6\xF7\xF8\xF9\xFA\xFB\xFC\xFD\xFE\xFF\"", "x/x;x=\"\x09 !\\\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\\\]^_`abcdefghijklmnopqrstuvwxyz{|}~\x80\x81\x82\x83\x84\x85\x86\x87\x88\x89\x8A\x8B\x8C\x8D\x8E\x8F\x90\x91\x92\x93\x94\x95\x96\x97\x98\x99\x9A\x9B\x9C\x9D\x9E\x9F\xA0\xA1\xA2\xA3\xA4\xA5\xA6\xA7\xA8\xA9\xAA\xAB\xAC\xAD\xAE\xAF\xB0\xB1\xB2\xB3\xB4\xB5\xB6\xB7\xB8\xB9\xBA\xBB\xBC\xBD\xBE\xBF\xC0\xC1\xC2\xC3\xC4\xC5\xC6\xC7\xC8\xC9\xCA\xCB\xCC\xCD\xCE\xCF\xD0\xD1\xD2\xD3\xD4\xD5\xD6\xD7\xD8\xD9\xDA\xDB\xDC\xDD\xDE\xDF\xE0\xE1\xE2\xE3\xE4\xE5\xE6\xE7\xE8\xE9\xEA\xEB\xEC\xED\xEE\xEF\xF0\xF1\xF2\xF3\xF4\xF5\xF6\xF7\xF8\xF9\xFA\xFB\xFC\xFD\xFE\xFF\""],
		["x/x;test", "x/x"],
		["x/x;test=\"\\", "x/x;test=\"\\\\\""],
		["x/x;x= ", "x/x"],
		["x/x;x=\x09", "x/x"],
		["x/x\x0A\x0D\x09 ;x=x", "x/x;x=x"],
		["\x0A\x0D\x09 x/x;x=x\x0A\x0D\x09 ", "x/x;x=x"],
		["x/x;\x0A\x0D\x09 x=x\x0A\x0D\x09 ;x=y", "x/x;x=x"],
		["text/html;test=\xFF;charset=gbk", "text/html;test=\"\xFF\";charset=gbk"],
		["\x0Bx/x", null],
		["\x0Cx/x", null],
		["x/x\x0B", null],
		["x/x\x0C", null],
		["", null],
		["\x09", null],
		["/", null],
		["bogus", null],
		["bogus/", null],
		["bogus/ ", null],
		["bogus/bogus/;", null],
		["</>", null],
		["(/)", null],
		["\xFF/\xFF", null],
		["text/html(;doesnot=matter", null],
		["{/}", null],
		["text /html", null],
		["text/ html", null],
		["\"text/html\"", null],
		["text/html;charset=gbk;CHARSET=windows-1255", "text/html;charset=gbk"],
		["x/x;x= ;x=x", "x/x;x=x"],
		["x/x;x=\x09;x=x", "x/x;x=x"],
	];
	static assert(mimeTypes.length == 75);
	foreach (test; mimeTypes)
		check(test[0], test[1]);

	// WPT generated-mime-types.py, with independent token criteria.
	size_t count;
	foreach (cp; 0 .. 256)
	{
		auto c = cast(char)cp;
		if (std.ascii.isAlphaNum(c) || (cp < 128 && "!#$%&'*+-.^_`|~".indexOf(c) >= 0))
			continue;
		if (c != '/')
		{
			check(c ~ "/x", null);
			check("x/" ~ c, null);
			count += 2;
		}
		if (c != ';' && c != '=')
		{
			check("x/x;" ~ c ~ "=x;bonus=x", "x/x;bonus=x");
			count++;
		}
		if (c != '\t' && c != ' ' && c != '"' && c != ';' && c != '\\')
		{
			auto expected = cp >= 0x20 && cp != 0x7F ? "x/x;x=\"" ~ c ~ "\";bonus=x" : "x/x;bonus=x";
			check("x/x;x=" ~ c ~ ";bonus=x", expected);
			check("x/x;x=\"" ~ c ~ "\";bonus=x", expected);
			count += 2;
		}
	}
	assert(count == 881);

	// WPT content-types.json.
	void checkContentType(string[] values, string expected)
	{
		HeaderElement record;
		assert(extractMimeTypeRecord(values, record));
		assert(serializeMimeType(record) == expected, expected);
	}

	checkContentType(["", "text/plain"], "text/plain");
	checkContentType(["text/plain", ""], "text/plain");
	checkContentType(["text/html", "text/plain"], "text/plain");
	checkContentType(["text/plain;charset=gbk", "text/html"], "text/html");
	checkContentType(["text/plain;charset=gbk", "text/html;charset=windows-1254"], "text/html;charset=windows-1254");
	checkContentType(["text/plain;charset=gbk", "text/plain"], "text/plain;charset=gbk");
	checkContentType(["text/plain;charset=gbk", "text/plain;charset=windows-1252"], "text/plain;charset=windows-1252");
	checkContentType(["text/html;charset=gbk", "text/html;x=\",text/plain"], "text/html;x=\",text/plain\";charset=gbk");
	checkContentType(["text/plain;charset=gbk;x=foo", "text/plain"], "text/plain;charset=gbk");
	checkContentType(["text/html;charset=gbk", "text/plain", "text/html"], "text/html");
	checkContentType(["text/plain", "*/*"], "text/plain");
	checkContentType(["text/html", "*/*"], "text/html");
	checkContentType(["*/*", "text/html"], "text/html");
	checkContentType(["text/plain", "*/*;charset=gbk"], "text/plain");
	checkContentType(["text/html", "*/*;charset=gbk"], "text/html");
	checkContentType(["text/html;x=\"", "text/plain"], "text/html;x=\", text/plain\"");
	checkContentType(["text/html;\"", "text/plain"], "text/html");
	checkContentType(["text/html;\"", "\\\"", "text/plain"], "text/html");
	checkContentType(["text/html;\"", "\\\"", "text/plain", "\";charset=GBK"], "text/html;charset=GBK");
	checkContentType(["text/html;\"", "\"", "text/plain"], "text/plain");

	auto extracted = extractMimeType(["TEXT/HTML ; Charset=\"utf-8\""]);
	assert(extracted == TokenHeader("text/html", ["charset": "utf-8"]));
	assert(extractMimeType([]).value is null);
	assert(extractMimeType(["bogus"]).value is null);
	assert(extractMimeType(["text/plain;x=\xFF"]).properties["x"] == "\xFF");
}

private struct HeaderScanner
{
	string s;
	size_t i;

	void fail(string what)
	{
		import std.conv : to;
		throw new HeaderListException("Malformed header list: " ~ what ~ " at offset " ~ i.to!string);
	}

	void skipOWS()
	{
		while (i < s.length && (s[i] == ' ' || s[i] == '\t'))
			i++;
	}

	string takeToken()
	{
		auto start = i;
		while (i < s.length && isTokenChar(s[i]))
			i++;
		return s[start .. i];
	}

	string takeQuotedString()
	{
		assert(s[i] == '"');
		i++;
		auto start = i;
		string unescaped; // Only allocated if there are escapes.
		bool escaped;
		for (; ; i++)
		{
			if (i == s.length)
				fail("unterminated quoted-string");
			char c = s[i];
			if (c == '"')
				break;
			if (c == '\\')
			{
				if (!escaped)
					unescaped = s[start .. i].dup, escaped = true;
				i++;
				if (i == s.length)
					fail("unterminated quoted-string");
				c = s[i];
			}
			if ((c < ' ' && c != '\t') || c == 0x7F)
				fail("control character in quoted-string");
			if (escaped)
				unescaped ~= c;
		}
		auto result = escaped ? unescaped : s[start .. i];
		i++; // closing quote
		return result;
	}
}

/**
	Parses a header field value consisting of a comma-separated list
	of elements, following the RFC 9110 §5.6 grammar:

	---
	element   = token *( OWS ";" OWS name [ "=" ( token / quoted-string ) ] )
	list      = [ element ] *( OWS "," OWS [ element ] )
	---

	Elements and parameters are returned in order, with duplicates
	preserved. Empty list elements are skipped (RFC 9110 §5.6.1).
	Quoted-strings are unquoted and their backslash escapes resolved,
	so commas and semicolons inside them do not split anything.
	Whitespace (OWS) is allowed around `,` and `;`, but not around `=`.
	Names and values are not case-folded; interpreting them is up to
	the caller.

	Input which does not match the grammar (an unterminated quoted-string,
	a missing element value or parameter name, a non-token character,
	or anything other than `;` or `,` after an element or parameter)
	is rejected by throwing `HeaderListException`
	instead of being interpreted on a best-effort basis.

	The overload taking an array parses each header field line separately
	(so a quoted-string cannot span lines) and concatenates the results,
	which is how multiple instances of a list header
	(e.g. from `Headers.getAll`) are combined.
*/
package(ae) HeaderElement[] parseHeaderList(string s)
{
	HeaderElement[] elements;
	auto scanner = HeaderScanner(s);

	while (true)
	{
		scanner.skipOWS();
		if (scanner.i == s.length)
			break;
		if (s[scanner.i] == ',')
		{
			scanner.i++;
			continue;
		}

		HeaderElement element;
		element.value = scanner.takeToken();
		if (!element.value.length)
			scanner.fail("expected token");

		while (true)
		{
			scanner.skipOWS();
			if (scanner.i == s.length || s[scanner.i] == ',')
				break;
			if (s[scanner.i] != ';')
				scanner.fail("expected ';' or ','");
			scanner.i++;
			scanner.skipOWS();

			HeaderParameter parameter;
			parameter.name = scanner.takeToken();
			if (!parameter.name.length)
				scanner.fail("expected parameter name");
			if (scanner.i < s.length && s[scanner.i] == '=')
			{
				scanner.i++;
				parameter.hasValue = true;
				parameter.value = scanner.i < s.length && s[scanner.i] == '"' ? scanner.takeQuotedString() : scanner.takeToken();
			}
			element.parameters ~= parameter;
		}
		elements ~= element;
	}
	return elements;
}

/// ditto
package(ae) HeaderElement[] parseHeaderList(const(string)[] fields)
{
	HeaderElement[] elements;
	foreach (field; fields)
		elements ~= parseHeaderList(field);
	return elements;
}

/// One element of an RFC 9110 weighted list.
package(ae) struct WeightedElement
{
	string value; /// Leading token or media range, as written.
	HeaderParameter[] parameters; /// Parameters before the weight, in order (all have values).
	ushort q = 1000; /// Weight in thousandths (RFC 9110 §12.4.2).
}

/// Parses an RFC 9110 weighted list in field-line order.
/// Throws HeaderListException if any field line is malformed.
package(ae) WeightedElement[] parseWeightedList(const(string)[] fields)
{
	WeightedElement[] elements;
	foreach (s; fields)
	{
		auto scanner = HeaderScanner(s);
		while (true)
		{
			scanner.skipOWS();
			if (scanner.i == s.length)
				break;
			if (s[scanner.i] == ',')
			{
				scanner.i++;
				continue;
			}

			WeightedElement element;
			auto start = scanner.i;
			element.value = scanner.takeToken();
			if (!element.value.length)
				scanner.fail("expected token");
			if (scanner.i < s.length && s[scanner.i] == '/')
			{
				scanner.i++;
				auto subtype = scanner.takeToken();
				if (!subtype.length || (element.value == "*" && subtype != "*"))
					scanner.fail("invalid media range");
				element.value = s[start .. scanner.i];
			}

			bool hasWeight;
			while (true)
			{
				scanner.skipOWS();
				if (scanner.i == s.length || s[scanner.i] == ',')
					break;
				if (s[scanner.i] != ';')
					scanner.fail("expected ';' or ','");
				scanner.i++;
				scanner.skipOWS();
				if (scanner.i == s.length || s[scanner.i] == ';' || s[scanner.i] == ',')
					continue;
				if (hasWeight)
					scanner.fail("parameter after weight");

				auto name = scanner.takeToken();
				if (!name.length || scanner.i == s.length || s[scanner.i] != '=')
					scanner.fail("expected parameter assignment");
				scanner.i++;
				if (name == "q" || name == "Q")
				{
					element.q = parseWeight(scanner);
					hasWeight = true;
				}
				else
				{
					bool quoted = scanner.i < s.length && s[scanner.i] == '"';
					auto value = quoted ? scanner.takeQuotedString() : scanner.takeToken();
					if (!quoted && !value.length)
						scanner.fail("expected parameter value");
					element.parameters ~= HeaderParameter(name, value, true);
				}
			}
			elements ~= element;
		}
	}
	return elements;
}

private ushort parseWeight(ref HeaderScanner scanner)
{
	auto value = scanner.takeToken();
	if (!value.length || (value[0] != '0' && value[0] != '1') ||
		value.length > 5 || (value.length > 1 && value[1] != '.'))
		scanner.fail("invalid weight");

	ushort q = cast(ushort)((value[0] - '0') * 1000);
	if (value.length == 1)
		return q;
	int place = 100;
	foreach (char digit; value[2 .. $])
	{
		if (!isDigit(digit) || (value[0] == '1' && digit != '0'))
			scanner.fail("invalid weight");
		q += (digit - '0') * place;
		place /= 10;
	}
	return q;
}

private bool isTokenChar(char c) pure nothrow @nogc
{
	// RFC 9110 §5.6.2 tchar
	return isAlphaNum(c) || (c < 0x80 && "!#$%&'*+-.^_`|~".indexOf(c) >= 0);
}

debug(ae_unittest) unittest
{
	import std.array : array;

	// Empty input and empty elements
	assert(parseHeaderList("") is null);
	assert(parseHeaderList(" \t ") is null);
	assert(parseHeaderList(" , ,\t,").length == 0);
	assert(parseHeaderList(",a,, b ,").map!(e => e.value).array == ["a", "b"]);

	// Simple element, and OWS handling
	{
		auto list = parseHeaderList("  foo \t; \t a=1 ;b ;\tc=\"x\" \t");
		assert(list.length == 1);
		assert(list[0].value == "foo");
		assert(list[0].parameters == [
			HeaderParameter("a", "1", true),
			HeaderParameter("b", null, false),
			HeaderParameter("c", "x", true),
		]);
	}

	// Order and duplicates are preserved
	{
		auto list = parseHeaderList("x;a=1;a=2;b;a=3, y, x;a=4");
		assert(list.map!(e => e.value).array == ["x", "y", "x"]);
		assert(list[0].parameters.map!(p => p.name ~ "=" ~ p.value).array == ["a=1", "a=2", "b=", "a=3"]);
		assert(list[1].parameters.length == 0);
		assert(list[2].parameters == [HeaderParameter("a", "4", true)]);
	}

	// name / name= / name=""
	{
		auto p = parseHeaderList("x;a;b=;c=\"\"")[0].parameters;
		assert(p == [
			HeaderParameter("a", "", false),
			HeaderParameter("b", "", true),
			HeaderParameter("c", "", true),
		]);
	}

	// Quoted-strings: separators, escapes
	{
		auto list = parseHeaderList(`a;p="x, y; z=1", b;q="\"\\\a"`);
		assert(list.length == 2);
		assert(list[0].value == "a");
		assert(list[0].parameters == [HeaderParameter("p", "x, y; z=1", true)]);
		assert(list[1].parameters == [HeaderParameter("q", `"\a`, true)]);
		assert(parseHeaderList(`a;p="1\5"`)[0].parameters[0].value == "15");
		assert(parseHeaderList("a;p=\"\\\t\"")[0].parameters[0].value == "\t");
		// Unescaped result must not alias a stale prefix
		assert(parseHeaderList(`a;p="ab\cd\ef"`)[0].parameters[0].value == "abcdef");
	}

	// Names and values are not case-folded
	assert(parseHeaderList("Foo;Bar=Baz")[0] == HeaderElement("Foo", [HeaderParameter("Bar", "Baz", true)]));

	// Multiple field lines
	{
		auto list = parseHeaderList(["a;x=1, b", "", "c;y"]);
		assert(list.map!(e => e.value).array == ["a", "b", "c"]);
		assert(list[2].parameters == [HeaderParameter("y", null, false)]);
		assert(parseHeaderList(cast(string[])[]) is null);
		// A quoted-string cannot span field lines
		assertThrown!HeaderListException(parseHeaderList([`a;p="x`, `y"`]));
	}

	// Malformed input
	foreach (bad; [
		`a;p="x`,          // unterminated quoted-string
		`a;p="x\`,         // unterminated escape
		`a;p="x\"`,        // escaped closing quote
		`a;p=x"y"`,        // quote inside token
		`a;p="x"y`,        // garbage after quoted-string
		`a;p="x" y`,       // garbage after quoted-string
		`a b`,             // garbage after element
		`a;p=x y`,         // garbage after value
		`a;`,              // missing parameter name
		`a;;b`,            // empty parameter
		`a; ;b`,           // empty parameter
		`a;=b`,            // missing parameter name
		`a;p =x`,          // whitespace before '='
		`a;p= x`,          // whitespace after '='
		`a;p=x=y`,         // second '='
		`;a`,              // missing element value
		`a, ;b`,           // missing element value
		`=a`,              // missing element value
		`a/b`,             // non-token character
		`a;p=x/y`,         // non-token character in value
		`a;p=x@y`,
		"a;p=\"x\ny\"",    // control character in quoted-string
		"a;p=\"x\\\ny\"",  // control character in quoted-pair
		"a\x00",
		"é",          // non-ASCII
	])
		assertThrown!HeaderListException(parseHeaderList(bad), bad);
}

debug(ae_unittest) unittest
{
	auto list = parseWeightedList(["text/html;level=1;q=0.5, */*;Q=0"]);
	assert(list.length == 2, "Expected two weighted media ranges");
	assert(list[0].value == "text/html" && list[0].q == 500,
		"Expected text/html with weight 500");
	assert(list[0].parameters == [HeaderParameter("level", "1", true)],
		"Expected the level parameter to be preserved");
	assert(list[1].value == "*/*" && list[1].q == 0,
		"Expected */* with weight 0 from uppercase Q");
	assert(list[1].parameters.length == 0, "Q must not appear in the media parameters");
}

debug(ae_unittest) unittest
{
	foreach (value, expected; ["0": 0, "0.": 0, "0.5": 500, "0.123": 123,
		"1": 1000, "1.": 1000, "1.000": 1000])
	{
		auto field = "a;q=" ~ value;
		auto list = parseWeightedList([field]);
		assert(list.length == 1 && list[0].q == expected, "Incorrect weight for " ~ field);
	}
}

debug(ae_unittest) unittest
{
	import std.array : array;

	auto list = parseWeightedList([",a;;b=1,,", "", " , c; ,"]);
	assert(list.map!(e => e.value).array == ["a", "c"],
		"Expected nonempty members in field-line order");
	assert(list[0].parameters == [HeaderParameter("b", "1", true)],
		"Expected b=1 after an empty parameter");
	assert(list[1].parameters.length == 0, "Expected a trailing semicolon to add no parameter");
	assert(list[0].q == 1000 && list[1].q == 1000, "Expected omitted weights to default to 1000");
}

debug(ae_unittest) unittest
{
	foreach (bad; ["a;q=.5", "a;q=1.5", "a;q=1.001", "a;q=0.1234", "a;q=2",
		`a;q="0.5"`, "a;q=", "a;b", "*/html", "a/", "/a", "a/b/c",
		"a;q=1;x=y", `a;p="x`])
		assertThrown!HeaderListException(parseWeightedList([bad]), "Expected rejection of " ~ bad);
}
