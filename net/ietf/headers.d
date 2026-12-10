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

/// Decodes headers of the form
/// `"main-value; param1=value1; param2=value2"`
struct TokenHeader
{
	string value; /// The main header value.
	string[string] properties; /// Following properties, as a D associative array.
}

/// ditto
TokenHeader decodeTokenHeader(string s)
{
	string take(char until)
	{
		string result;
		auto p = s.indexOf(until);
		if (p < 0)
			result = s,
			s = null;
		else
			result = s[0..p],
			s = asciiStrip(s[p+1..$]);
		return result;
	}

	TokenHeader result;
	result.value = take(';');

	while (s.length)
	{
		string name = take('=').toLower();
		string value;
		if (s.length && s[0] == '"')
		{
			s = s[1..$];
			value = take('"');
			take(';');
		}
		else
			value = take(';');
		result.properties[name] = value;
	}

	return result;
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
