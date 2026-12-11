/**
 * RFC 2047 (MIME message header extensions for non-ASCII text) decoding,
 * and the quoted-printable and charset helpers it needs.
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

module ae.net.ietf.rfc2047;

import std.algorithm;
import std.array;
import std.ascii;
import std.base64;
import std.conv;
import std.string;

// TODO: Replace with logging?
debug(RFC850) import std.stdio : stderr;

import ae.utils.iconv;
import ae.utils.text;

/// Decodes one RFC 2047 encoded-word.
/// Returns false, leaving `decoded` unset, if `word` is not a well-formed
/// encoded-word. Unknown charsets are not malformed (see `decodeEncodedText`).
private bool decodeEncodedWord(string word, out string decoded)
{
	if (word.length < 4 || !word.startsWith("=?") || !word.endsWith("?="))
		return false;
	auto parts = word[2..$-2].split("?");
	if (parts.length != 3)
		return false;
	auto charset = parts[0];
	auto encoding = parts[1];
	auto text = parts[2];

	// encoded-text is printable ASCII, without "?" (RFC 2047 section 2)
	if (!charset.length || !text.length || !text.representation.all!(c => c > ' ' && c < 0x7F))
		return false;

	switch (encoding)
	{
		case "Q", "q":
			if (!isValidQEncoding(text))
				return false;
			text = decodeQuotedPrintable(text, true);
			break;
		case "B", "b":
			if (!isValidBase64(text))
				return false;
			text = cast(ascii)Base64.decode(text);
			break;
		default:
			return false;
	}

	decoded = decodeEncodedText(text, charset);
	return true;
}

/// Whether every "=" in `text` introduces a two-digit hexadecimal escape.
private bool isValidQEncoding(string text)
{
	for (size_t i = 0; i < text.length; i++)
		if (text[i] == '=')
		{
			if (text.length - i < 3 || !isHexDigit(text[i+1]) || !isHexDigit(text[i+2]))
				return false;
			i += 2;
		}
	return true;
}

/// Whether `text` is canonical padded base64.
private bool isValidBase64(string text)
{
	if (text.length % 4)
		return false;
	auto data = text.stripRight('=');
	return text.length - data.length <= 2 &&
		data.representation.all!(c => isAlphaNum(c) || c == '+' || c == '/');
}

/// Decode headers with international characters in them.
package(ae) string decodeRfc1522(string str)
{
	string result;
	string space; // Whitespace seen after the previous word, not yet emitted
	bool wasEncoded; // Whether the previous word was an encoded-word

	while (str.length)
	{
		size_t n = 0;
		while (n < str.length && (str[n] == ' ' || str[n] == '\t'))
			n++;
		if (n)
		{
			space = str[0..n];
			str = str[n..$];
			continue;
		}

		while (n < str.length && str[n] != ' ' && str[n] != '\t')
			n++;
		auto word = str[0..n];
		str = str[n..$];

		string decoded;
		bool isEncoded = decodeEncodedWord(word, decoded);
		if (isEncoded)
			word = decoded;

		// RFC 2047 section 6.2: linear whitespace between adjacent encoded-words is ignored.
		if (!(wasEncoded && isEncoded))
			result ~= space;
		space = null;
		result ~= word;
		wasEncoded = isEncoded;
	}
	result ~= space;

	try
	{
		import std.utf;
		validate(result);
	}
	catch (Exception e)
		result = toUtf8(cast(ascii)result, "ISO-8859-1", true);

	return result;
}

debug(ae_unittest) unittest
{
	// Whitespace between adjacent encoded-words is dropped, of any kind and amount
	assert(decodeRfc1522("=?UTF-8?Q?a?= =?UTF-8?Q?b?=") == "ab");
	assert(decodeRfc1522("=?UTF-8?Q?a?=  =?UTF-8?Q?b?=") == "ab");
	assert(decodeRfc1522("=?UTF-8?Q?a?=\t=?UTF-8?Q?b?=") == "ab");
	assert(decodeRfc1522("=?UTF-8?Q?a?= \t =?UTF-8?Q?b?=") == "ab");
	// ... but preserved next to ordinary text
	assert(decodeRfc1522("x  =?UTF-8?Q?a?=") == "x  a");
	assert(decodeRfc1522("=?UTF-8?Q?a?=\ty") == "a\ty");
	assert(decodeRfc1522("=?UTF-8?Q?a?=  y  =?UTF-8?Q?b?=") == "a  y  b");
}

package(ae) string decodeQuotedPrintable(string s, bool inHeaders)
{
	auto r = appender!string();
	for (size_t i=0; i<s.length; )
		if (s[i]=='=')
		{
			if (i+1 >= s.length || s[i+1] == '\n')
				i+=2; // escape newline
			else
				r.put(cast(char)to!ubyte(s[i+1..i+3], 16)), i+=3;
		}
		else
		if (s[i]=='_' && inHeaders)
			r.put(' '), i++;
		else
			r.put(s[i++]);
	return r.data;
}

// https://issues.dlang.org/show_bug.cgi?id=7016
static import ae.sys.cmd;

package(ae) string decodeEncodedText(ascii s, string textEncoding)
{
	try
		return toUtf8(s, textEncoding, false);
	catch (Exception e)
	{
		debug(RFC850) stderr.writefln("iconv fallback for %s (%s)", textEncoding, e.msg);
		try
		{
			import ae.sys.cmd;
			return iconv(s, textEncoding);
		}
		catch (Exception e)
		{
			debug(RFC850) stderr.writefln("ISO-8859-1 fallback (%s)", e.msg);
			return toUtf8(s, "ISO-8859-1", false);
		}
	}
}
