/**
 * JSON serialization source and sink.
 *
 * `JsonParser` is a source that parses JSON text and pushes events
 * into any sink. `JsonWriter` is a sink that receives events and
 * writes JSON text. Combined with the `Serializer` / `Deserializer`
 * from `ae.utils.serialization.serialization`, this provides full
 * JSON-to-D and D-to-JSON conversion.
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

module ae.utils.serialization.json;

import std.conv;
import std.exception;
import std.format;
import std.traits;
import std.typecons : isTuple;
import std.utf;

import ae.utils.text;
import ae.utils.textout;

import ae.utils.serialization.serialization;
import ae.utils.serialization.store;

// ---------------------------------------------------------------------------
// Backwards compatibility aliases for ae.utils.json migration
// ---------------------------------------------------------------------------

/// Alias for `SerializedName` (backwards compat with ae.utils.json.JSONName).
alias JSONName = SerializedName;

/// Alias for `Optional` (backwards compat with ae.utils.json.JSONOptional).
alias JSONOptional = Optional;

/// Alias for `Required`.
alias JSONRequired = Required;

/// Alias for `IgnoreUnknown` (backwards compat with ae.utils.json.JSONPartial).
alias JSONPartial = IgnoreUnknown;

/// Raw JSON whose character type determines whether re-parsing may retain slices.
/// A const fragment borrows its parse input. An immutable fragment copies
/// non-immutable input. Keep borrowed input valid while using the fragment
/// or any slices retained when re-parsing it.
struct JSONFragmentOf(C)
{
	C[] json; ///
	bool opCast(T)() const if (is(T == bool)) { return !!json; } ///

	enum isSerializationSource = true;
	enum isSerializationSink = true;

	void read(Sink)(Sink sink)
	{
		auto parser = JsonParser!C(json, 0);
		parser.read(sink);
	}

	void putRawJson(D)(D[] raw)
	{
		json = retainText!(C[])(raw);
	}

	void handle(V)(V v)
	{
		SerializedObject!(immutable(char)) temp;
		temp.handle(v);
		JsonWriter!StringBuilder writer;
		temp.read(&writer);
		putRawJson(writer.finish());
	}
}

/// Raw JSON fragment with immutable characters.
alias JSONFragment = JSONFragmentOf!(immutable(char));

/// Type for a field that collects unknown fields during deserialization.
/// During deserialization, any JSON key not matching another struct field is stored here.
/// During serialization, each entry in the map is emitted as a top-level key-value pair.
/// Values follow the retention rules of `JSONFragmentOf!C`. Const extras
/// borrow the parse input. Immutable extras copy non-immutable input.
struct JSONExtrasOf(C)
{
	JSONFragmentOf!C[string] _data;

	alias _data this;
}

/// Extras with immutable JSON fragments.
alias JSONExtras = JSONExtrasOf!(immutable(char));

/**
 * A template that designates fields which should not be serialized.
 *
 * Example:
 * ---
 * struct Point { int x, y, z; mixin NonSerialized!(x, z); }
 * assert(jsonParse!Point(toJson(Point(1, 2, 3))) == Point(0, 2, 0));
 * ---
 */
template NonSerialized(fields...)
{
	import ae.utils.meta : stringofArray;
	mixin(mixNonSerializedFields(stringofArray!fields()));
}

private string mixNonSerializedFields(string[] fields)
{
	string result;
	foreach (field; fields)
		result ~= "enum bool " ~ field ~ "_nonSerialized = 1;";
	return result;
}

// ---------------------------------------------------------------------------
// Escapes table
// ---------------------------------------------------------------------------

private struct Escapes
{
	string[256] chars;
	bool[256] escaped;

	void populate()
	{
		escaped[] = true;
		foreach (c; 0 .. 256)
			if (c == '\\')
				chars[c] = `\\`;
			else if (c == '\"')
				chars[c] = `\"`;
			else if (c == '\b')
				chars[c] = `\b`;
			else if (c == '\f')
				chars[c] = `\f`;
			else if (c == '\n')
				chars[c] = `\n`;
			else if (c == '\r')
				chars[c] = `\r`;
			else if (c == '\t')
				chars[c] = `\t`;
			else if (c < '\x20' || c == '\x7F' || c == '<' || c == '>' || c == '&')
				chars[c] = std.format.format(`\u%04x`, c);
			else
				chars[c] = [cast(char) c],
				escaped[c] = false;
	}
}

private immutable Escapes escapes = {
	Escapes e;
	e.populate();
	return e;
}();

package(ae) void enforceJsonStringChar(C)(C c)
{
	if (c < 0x20)
		throw new Exception("Unescaped control character in JSON string");
}

package(ae) void enforceJsonNumber(C)(const(C)[] number)
{
	import ae.utils.text.jsonnumber : jsonNumberError;
	auto error = jsonNumberError(number);
	enforce(error is null, error);
}

/// Lazily decodes the body of a JSON string, starting after its opening quote.
/// Yields decoded code units of Unqual!C, encoding Unicode escapes and surrogate
/// pairs to that width. Throws on invalid escapes, unescaped control characters,
/// or truncation. Unescaped code units are not checked for UTF validity.
/// C is a char, wchar, or dchar code unit with optional const, immutable, or
/// shared qualification.
struct JsonStringDecoder(C)
if (is(Unqual!C == char) || is(Unqual!C == wchar) || is(Unqual!C == dchar))
{
	private alias U = Unqual!C;

	private const(C)[] s;
	private size_t p;
	private U[4 / U.sizeof] buf;
	private ubyte bufPos, bufLen;

	/// Decodes the first code unit eagerly, so construction can throw.
	this(const(C)[] input)
	{
		s = input;
		fetch();
	}

	@property bool empty() const { return bufPos == bufLen; } ///
	@property U front() const { assert(!empty); return buf[bufPos]; } ///

	/// Advances to the next decoded code unit.
	void popFront()
	{
		assert(!empty);
		if (++bufPos == bufLen)
			fetch();
	}

	/// Offset in the input just past the closing quote. Requires that the range
	/// is empty. Foreach drains a copy, so call popFront or skipRest on this
	/// range before reading end.
	@property size_t end() const { assert(empty); return p; }

	pragma(inline, true) private U next()
	{
		enforce(p < s.length, "Unterminated JSON string");
		return s[p++];
	}

	pragma(inline, true) private dchar hex4()
	{
		enforce(s.length - p >= 4, "Unterminated JSON string");
		auto d = cast(dchar) fromHex!ushort(s[p .. p + 4]);
		p += 4;
		return d;
	}

	private void fetch()
	{
		bufPos = 0;
		U c = next();
		if (c == '"')
		{
			bufLen = 0;
			return;
		}
		bufLen = 1;
		if (c != '\\')
		{
			enforceJsonStringChar(c);
			buf[0] = c;
			return;
		}
		dchar d = escape();
		static if (U.sizeof == 4)
			buf[0] = d;
		else if (d < 0x80)
			buf[0] = cast(U) d;
		else
			bufLen = cast(ubyte) encode(buf, d);
	}

	private void decodeRestTo(B)(ref B buf)
	{
		if (empty)
			return;
		for (; bufPos < bufLen; bufPos++)
			buf ~= this.buf[bufPos];
		while (true)
		{
			U c = next();
			if (c == '"')
				break;
			if (c != '\\')
			{
				enforceJsonStringChar(c);
				buf ~= c;
				continue;
			}
			dchar d = escape();
			static if (U.sizeof == 4)
				buf ~= d;
			else if (d < 0x80)
				buf ~= cast(U) d;
			else
			{
				U[4 / U.sizeof] tmp;
				buf ~= tmp[0 .. encode(tmp, d)];
			}
		}
		bufPos = bufLen = 0;
	}

	/// Validates the rest of the string without producing output; afterwards `empty`.
	void skipRest()
	{
		if (empty)
			return;
		while (true)
		{
			U c = next();
			if (c == '"')
				break;
			if (c == '\\')
				escape();
			else
				enforceJsonStringChar(c);
		}
		bufPos = bufLen = 0;
	}

	// After a backslash: validates one escape sequence, returns its code point.
	pragma(inline, true) private dchar escape()
	{
		switch (next())
		{
		case '"':  return '"';
		case '/':  return '/';
		case '\\': return '\\';
		case 'b':  return '\b';
		case 'f':  return '\f';
		case 'n':  return '\n';
		case 'r':  return '\r';
		case 't':  return '\t';
		case 'u':
		{
			auto d = hex4();
			if (d >= 0xD800 && d <= 0xDBFF)
			{
				auto b = next();
				if (b != '\\')
					throw new Exception("Expected \\, got %s".format(b));
				auto u = next();
				if (u != 'u')
					throw new Exception("Expected u, got %s".format(u));
				auto low = hex4();
				enforce(low >= 0xDC00 && low <= 0xDFFF, "Expected low surrogate");
				d = 0x10000 + ((d - 0xD800) << 10) + (low - 0xDC00);
			}
			else
				enforce(d < 0xDC00 || d > 0xDFFF, "Unexpected low surrogate");
			return d;
		}
		default:
			throw new Exception("Unknown escape");
		}
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.meta : AliasSeq;

	enum Character : char { a = 'a' }
	static assert(!__traits(compiles, JsonStringDecoder!Character.init));
	static foreach (C; AliasSeq!(char, const char, immutable char, shared char, shared const char))
		static assert(__traits(compiles, JsonStringDecoder!C("")));

	foreach (C; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(C)[];
		alias Decoder = JsonStringDecoder!C;
		foreach (row; [
			[`\"\/\\\b\f\n\r\t"`, "\"/\\\b\f\n\r\t"],
			[`\u0041\u0000"`, "A\0"],
			[`\u00e9"`, "é"],
			[`\uD83D\uDE00"`, "😀"],
			["é😀\x7F\"", "é😀\x7F"],
			[`ab\"c"tail`, "ab\"c"],
			[`"`, ""],
			[`a\u00e9\uD83D\uDE00\"b"`, "aé😀\"b"],
		])
		{
			auto body = row[0].to!S;
			auto expected = row[1].to!S;
			auto end = row[0] == `ab\"c"tail` ? 6 : body.length;
			auto before = GC.stats().allocatedInCurrentThread;
			auto decoder = Decoder(body);
			assert(decoder.empty == (expected.length == 0));
			size_t i;
			for (; !decoder.empty; decoder.popFront(), i++)
			{
				assert(i < expected.length && decoder.front == expected[i]);
				auto skipper = decoder;
				skipper.skipRest();
				assert(skipper.empty && skipper.end == end);
			}
			assert(i == expected.length && decoder.end == end);
			decoder.skipRest();
			assert(decoder.empty && decoder.end == end);
			assert(GC.stats().allocatedInCurrentThread == before);
		}

		static if (!is(C == dchar))
		{
			enum invalid = cast(C) (is(C == char) ? 0xFF : 0xD800);
			const(C)[] opaque = [invalid, '"'];
			auto decoder = Decoder(opaque);
			assert(decoder.front == invalid);
			decoder.popFront();
			assert(decoder.empty && decoder.end == 2);
		}
	}}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	const string[2][] errors = [
		[`\q"`, "Unknown escape"],
		[`\u12zz"`, null], [`\u+123"`, null],
		[`\uD800"`, null], [`\uD800x"`, null], [`\uD800\n"`, null],
		[`\uDC00"`, "Unexpected low surrogate"],
		[`\uD800\u0041"`, "Expected low surrogate"],
	];

	foreach (C; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(C)[];
		alias Decoder = JsonStringDecoder!C;

		static void rejects(const(C)[] body, string message)
		{
			assertThrown!Exception({
				try
				{
					auto decoder = Decoder(body);
					while (!decoder.empty)
						decoder.popFront();
				}
				catch (Exception e)
				{
					assert(message is null || e.msg == message, e.msg);
					throw e;
				}
			}());
			auto input = cast(C) '"' ~ body;
			auto reader = JsonParser!(const C)(input, 1);
			assertThrown!Exception(reader.readWholeString());
			auto skipper = JsonParser!(const C)(input);
			assertThrown!Exception(skipper.skipValue());
		}

		foreach (ref row; errors)
			rejects(row[0].to!S, row[1]);
		foreach (unit; 0 .. 0x20)
			rejects([cast(C) unit, '"'], "Unescaped control character in JSON string");

		auto valid = `a\u00e9\uD83D\uDE00\"b"`.to!S;
		foreach (end; 0 .. valid.length)
			rejects(valid[0 .. end], "Unterminated JSON string");

		auto deferred = Decoder(`x\q"`.to!S);
		assert(deferred.front == 'x');
		assertThrown!Exception(deferred.popFront());
		deferred = Decoder(`x\q"`.to!S);
		assertThrown!Exception(deferred.skipRest());
	}}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	foreach (C; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(C)[];
		alias Parser = JsonParser!(immutable C);
		foreach (row; [
			["", ""],
			["é\x7F", "é\x7F"],
			[`\"\/\\\b\f\n\r\t`, "\"/\\\b\f\n\r\t"],
			[`\u0041\u0000\u00e9`, "A\0é"],
			["é" ~ `line\n\"quote\" \uD83E\uDD80`, "éline\n\"quote\" 🦀"],
		])
		{
			auto token = ('"' ~ row[0] ~ '"').to!S;
			auto input = token ~ "tail".to!S;
			auto parser = Parser(input, 1);
			assert(parser.readWholeString() == row[1].to!S);
			assert(parser.p == token.length);

			auto skipper = Parser(input);
			skipper.skipValue();
			assert(skipper.p == token.length);

			foreach (end; 1 .. token.length)
			{
				auto prefix = input[0 .. end];
				auto reader = Parser(prefix, 1);
				assertThrown!Exception(reader.readWholeString());
				skipper = Parser(prefix);
				assertThrown!Exception(skipper.skipValue());
			}
		}
	}}
}

// ---------------------------------------------------------------------------
// JsonParser -- source that parses JSON text
// ---------------------------------------------------------------------------

/// Serialization source which parses a JSON string.
struct JsonParser(C = immutable(char), JsonOptions options = JsonOptions.init)
{
	C[] s;
	size_t p;

	C next()
	{
		enforce(p < s.length, "Unexpected end of JSON input");
		return s[p++];
	}

	void skip()
	{
		p++;
	}

	C[] readN(size_t n)
	{
		auto end = p + n;
		enforce(end <= s.length, "Unexpected end of JSON input");
		C[] result = s[p .. end];
		p = end;
		return result;
	}

	C peek()
	{
		enforce(p < s.length, "Unexpected end of JSON input");
		return s[p];
	}

	size_t mark()
	{
		return p;
	}

	C[] slice(size_t a, size_t b)
	{
		return s[a .. b];
	}

	@property bool eof()
	{
		return p == s.length;
	}

	// ------------------------------------------------------------------

	static bool isWhite(C c)
	{
		return c == ' ' || c == '\t' || c == '\n' || c == '\r';
	}

	void skipWhitespace()
	{
		while (!eof && isWhite(peek()))
			skip();
	}

	void expect(C c)
	{
		auto n = next();
		enforce(n == c, "Expected %s, got %s".format(c, n));
	}

	// ------------------------------------------------------------------
	// Reader structs
	// ------------------------------------------------------------------

	/// Consume one JSON value without emitting any events.
	/// Used by callers that capture the source slice directly (e.g. raw-text sinks).
	void skipValue()
	{
		DrainSink ds;
		read(&ds);
	}

	/// Reads a JSON value and pushes events to a sink.
	/// Readers are single-use and borrow the parser for the duration of handle.
	/// The parser validates and skips values for readers the sink leaves unread.
	void read(Sink)(Sink sink)
	{
		skipWhitespace();

		static if (acceptsRawJson!(Sink, C))
		{
			auto start = mark();
			skipValue();
			sink.putRawJson(slice(start, mark()));
			return;
		}

		switch (peek())
		{
		case '[':
			skip();
			bool arrayRead;
			ArrayReader ar = {parser: &this, consumed: &arrayRead};
			sink.handle(Array!(typeof(ar))(ar));
			if (!arrayRead)
			{
				DrainSink ds;
				ar(&ds);
			}
			break;
		case '"':
			skip();
			readStringEvent(sink);
			break;
		case 't':
			skip();
			expect('r');
			expect('u');
			expect('e');
			sink.handle(Boolean(true));
			break;
		case 'f':
			skip();
			expect('a');
			expect('l');
			expect('s');
			expect('e');
			sink.handle(Boolean(false));
			break;
		case 'n':
			skip();
			expect('u');
			expect('l');
			expect('l');
			sink.handle(Null());
			break;
		case '-':
		case '0': .. case '9':
			auto num = readNumeric();
			sink.handle(Numeric!(typeof(num))(num));
			break;
		case '{':
			skip();
			bool objectRead;
			ObjectReader or_ = {parser: &this, consumed: &objectRead};
			sink.handle(Map!(typeof(or_))(or_));
			if (!objectRead)
			{
				DrainSink ds;
				or_(&ds);
			}
			break;
		default:
			throw new Exception("Unknown JSON symbol: %s".format(peek()));
		}
	}

	static struct ArrayReader
	{
		JsonParser* parser;
		bool* consumed;

		void opCall(Sink)(Sink sink)
		{
			assert(!*consumed);
			*consumed = true;
			parser.skipWhitespace();
			if (parser.peek() == ']')
			{
				parser.skip();
				return;
			}
			while (true)
			{
				parser.read(sink);
				parser.skipWhitespace();
				if (parser.peek() == ']')
				{
					parser.skip();
					return;
				}
				else
					parser.expect(',');
			}
		}
	}

	static struct ObjectReader
	{
		JsonParser* parser;
		bool* consumed;

		void opCall(Sink)(Sink sink)
		{
			import ae.utils.serialization.serialization : Field;

			assert(!*consumed);
			*consumed = true;
			parser.skipWhitespace();
			if (parser.peek() == '}')
			{
				parser.skip();
				return;
			}

			while (true)
			{
				// In standard JSON, object keys are always strings. Use
				// StringReader to avoid instantiating non-string sink methods.
				// NonStringKeys.asIs produces non-standard JSON with unquoted
				// keys, so fall back to ValueReader for that case.
				bool nameRead, valueRead;
				static if (options.nonStringKeys == JsonOptions.NonStringKeys.asIs)
					ValueReader nr = {parser: parser, consumed: &nameRead};
				else
					StringReader nr = {parser: parser, consumed: &nameRead};
				ObjectValueReader!(typeof(nr)) vr = {nameReader: nr, consumed: &valueRead};
				sink.handle(Field!(typeof(nr), typeof(vr))(nr, vr));
				DrainSink ds;
				if (!nameRead) nr(&ds);
				if (!valueRead) vr(&ds);

				parser.skipWhitespace();
				if (parser.peek() == '}')
				{
					parser.skip();
					return;
				}
				else
					parser.expect(',');
			}
		}
	}

	/// Reads a single JSON value.
	static struct ValueReader
	{
		JsonParser* parser;
		bool* consumed;

		void opCall(Sink)(Sink sink)
		{
			assert(!*consumed);
			*consumed = true;
			parser.read(sink);
		}
	}

	/// Reads a JSON string value. Used for object field names, which in
	/// standard JSON are always strings. Using this instead of ValueReader
	/// avoids instantiating non-string sink methods.
	static struct StringReader
	{
		JsonParser* parser;
		bool* consumed;

		void opCall(Sink)(Sink sink)
		{
			assert(!*consumed);
			*consumed = true;
			parser.skipWhitespace();
			parser.expect('"');
			parser.readStringEvent(sink);
		}
	}

	/// Reads ':' then a JSON value (used as value reader for object fields).
	static struct ObjectValueReader(NameReader)
	{
		NameReader nameReader;
		bool* consumed;

		void opCall(Sink)(Sink sink)
		{
			assert(!*consumed);
			*consumed = true;
			if (!*nameReader.consumed)
			{
				DrainSink ds;
				nameReader(&ds);
			}
			auto parser = nameReader.parser;
			parser.skipWhitespace();
			parser.expect(':');
			parser.read(sink);
		}
	}

	/// Holds the validated source slice including its closing quote.
	/// Accessing text decodes escapes each time.
	static struct StringEvent
	{
		enum isProtocolString = true;
		private C[] quotedTail;
		private bool escaped;

		@property C[] text()
		{
			if (!escaped)
				return quotedTail[0 .. $ - 1];
			auto parser = JsonParser(quotedTail, 0);
			return parser.readWholeString();
		}
	}

	private void readStringEvent(Sink)(Sink sink)
	{
		auto start = mark();
		auto escaped = scanString!false();
		sink.handle(StringEvent(slice(start, mark()), escaped));
	}

	/// Read a complete JSON string (after opening '"' is consumed).
	/// Returns the unescaped string content.
	C[] readWholeString()
	{
		return scanString!true();
	}

	private auto scanString(bool decode)()
	{
		// Fast path: try to find closing quote with no escapes
		auto start = mark();
		while (true)
		{
			enforce(p < s.length, "Unterminated JSON string");
			C c = s[p];
			if (c == '"')
			{
				// No escapes -- return slice directly (zero allocation)
				skip(); // consume closing quote
				static if (decode)
					return slice(start, mark() - 1);
				else
					return false;
			}
			else if (c == '\\')
			{
				// Has escape -- switch to slow path
				break;
			}
			else
			{
				enforceJsonStringChar(c);
				skip();
			}
		}

		static if (decode)
		{
			C[] buf;
			buf ~= slice(start, mark());
		}

		auto decoder = JsonStringDecoder!C(s[p .. $]);
		static if (decode)
			decoder.decodeRestTo(buf);
		else
			decoder.skipRest();
		p += decoder.end;
		static if (decode)
			return buf;
		else
			return true;
	}

	C[] readNumeric()
	{
		auto m = mark();

		static immutable bool[256] numeric = [
			'0': true, '1': true, '2': true, '3': true, '4': true,
			'5': true, '6': true, '7': true, '8': true, '9': true,
			'.': true, '-': true, '+': true, 'e': true, 'E': true,
		];

		while (!eof() && peek() < numeric.length && numeric[peek()])
			skip();
		auto number = slice(m, mark());
		enforceJsonNumber(number);
		return number;
	}
}

// ---------------------------------------------------------------------------
// JsonWriter -- sink that writes JSON text
// ---------------------------------------------------------------------------

/// JSON serialization/deserialization options.
struct JsonOptions
{
	/// What to do with associative arrays with non-string keys.
	enum NonStringKeys
	{
		/// Fail compilation (default).
		error,
		/// Write keys as-is (numeric keys become unquoted JSON numbers).
		/// Note: produces non-standard JSON.
		asIs,
		/// Serialize key to JSON, then use that string as the JSON object key.
		/// E.g., int key 3 becomes the string key "3".
		stringify,
	}
	NonStringKeys nonStringKeys = NonStringKeys.error; /// ditto
}

/// Serialization sink which writes JSON output.
struct JsonWriter(Output = StringBuilder, JsonOptions options = JsonOptions.init)
{
	Output output;
	bool needComma;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap;

		static if (isProtocolNull!V)
			output.put("null");
		else static if (isProtocolBoolean!V)
			output.put(v.value ? "true" : "false");
		else static if (isProtocolNumeric!V)
		{
			output.put(v.text[]);
		}
		else static if (isProtocolString!V)
		{
			writeString(v.text[]);
		}
		else static if (isProtocolArray!V)
		{
			auto outerComma = needComma;
			needComma = false;
			output.put('[');
			ArrayElementSink as = {writer: &this};
			v.reader(&as);
			output.put(']');
			needComma = outerComma;
		}
		else static if (isProtocolMap!V)
		{
			auto outerComma = needComma;
			needComma = false;
			output.put('{');
			ObjectFieldSink os = {writer: &this};
			v.reader(&os);
			output.put('}');
			needComma = outerComma;
		}
		else
			static assert(false, "JsonWriter: unsupported type " ~ V.stringof);
	}

	private void writeString(CC)(CC[] str)
	{
		import std.utf : byChar;
		output.put('"');
		static if (is(CC == char))
			writeStringFragment(str);
		else
		{
			foreach (char c; str.byChar)
			{
				if (escapes.escaped[c])
					output.put(escapes.chars[c]);
				else
					output.put(c);
			}
		}
		output.put('"');
	}

	private void writeStringFragment(CC)(CC[] s)
	{
		auto start = s.ptr, p_ = start, end = start + s.length;

		while (p_ < end)
		{
			auto c = *p_++;
			if (escapes.escaped[c])
				output.put(start[0 .. p_ - start - 1], escapes.chars[c]),
				start = p_;
		}

		output.put(start[0 .. p_ - start]);
	}

	/// Sink for array elements -- inserts commas between elements.
	static struct ArrayElementSink
	{
		JsonWriter* writer;

		void handle(V)(V v)
		{
			if (writer.needComma)
				writer.output.put(',');
			writer.handle(v);
			writer.needComma = true;
		}

		void putRawJson(C)(C[] raw)
		{
			if (writer.needComma) writer.output.put(',');
			writer.output.put(raw);
			writer.needComma = true;
		}
	}

	/// Sink for object fields -- handles key:value pairs with commas.
	static struct ObjectFieldSink
	{
		JsonWriter* writer;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField;

			static if (isProtocolField!V)
				handleFieldImpl(v.nameReader, v.valueReader);
			else
				static assert(false, "ObjectFieldSink: expected Field, got " ~ V.stringof);
		}

		// Independent of the event type, so that filters over recursive
		// sources reuse the same instantiations at each depth.
		static struct ValueSink
		{
			JsonWriter* w;
			void handle(VV)(VV vv) { w.handle(vv); }
			void putRawJson(C)(C[] raw) { w.output.put(raw); }
		}

		void handleFieldImpl(NameReader, ValueReader)(NameReader nameReader, ValueReader valueReader)
		{
			if (writer.needComma)
				writer.output.put(',');

			writeName(nameReader);
			writer.output.put(':');

			ValueSink vs = {w: writer};
			valueReader(&vs);

			writer.needComma = true;
		}

		private void writeName(NameReader)(NameReader nameReader)
		{
			static if (options.nonStringKeys == JsonOptions.NonStringKeys.error)
			{
				static struct KeySink
				{
					JsonWriter* writer;
					void handle(V)(V v)
					{
						import ae.utils.serialization.serialization : isProtocolNull, isProtocolString;
						static if (isProtocolString!V)
						{
							writer.writeString(v.text[]);
						}
						else static if (isProtocolNull!V)
							writer.writeString("");
						else
							static assert(false, "Non-string key type not supported (use JsonOptions.NonStringKeys)");
					}
				}
				KeySink ks = { writer: writer };
				nameReader(&ks);
			}
			else static if (options.nonStringKeys == JsonOptions.NonStringKeys.asIs)
				nameReader(writer);
			else static if (options.nonStringKeys == JsonOptions.NonStringKeys.stringify)
			{
				static struct StringifyKeySink
				{
					JsonWriter* writer;
					void handle(V)(V v)
					{
						import ae.utils.serialization.serialization : isProtocolNull,
							isProtocolBoolean, isProtocolNumeric, isProtocolString;
						static if (isProtocolString!V)
						{
							writer.writeString(v.text[]);
						}
						else static if (isProtocolNumeric!V)
						{
							writer.output.put('"');
							writer.output.put(v.text[]);
							writer.output.put('"');
						}
						else static if (isProtocolBoolean!V)
						{
							writer.output.put('"');
							writer.output.put(v.value ? "true" : "false");
							writer.output.put('"');
						}
						else static if (isProtocolNull!V)
							writer.output.put(`"null"`);
					}
				}
				StringifyKeySink ks = { writer: writer };
				nameReader(&ks);
			}
		}
	}

	/// Finish and return the JSON output.
	auto finish()
	{
		return output.finish();
	}

	/// Write a pre-rendered JSON value verbatim (zero-copy raw-text path).
	void putRawJson(C)(C[] raw) { output.put(raw); }
}

/// JSON sink with pretty-printing (indentation and newlines).
struct PrettyJsonWriter(Output = StringBuilder, char indent = '\t', string newLine = "\n", string preColon = " ", string postColon = preColon)
{
	Output output;
	bool needComma;

	private uint indentLevel;
	private bool indentPending;

	private void putIndent()
	{
		if (indentPending)
		{
			foreach (_; 0 .. indentLevel)
				output.put(indent);
			indentPending = false;
		}
	}

	private void putNewline()
	{
		if (!indentPending)
		{
			output.put(newLine);
			indentPending = true;
		}
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap;

		static if (isProtocolNull!V)
		{
			putIndent();
			output.put("null");
		}
		else static if (isProtocolBoolean!V)
		{
			putIndent();
			output.put(v.value ? "true" : "false");
		}
		else static if (isProtocolNumeric!V)
		{
			putIndent();
			output.put(v.text[]);
		}
		else static if (isProtocolString!V)
		{
			putIndent();
			output.put('"');
			writeStringFragment(v.text[]);
			output.put('"');
		}
		else static if (isProtocolArray!V)
		{
			auto outerComma = needComma;
			needComma = false;
			putIndent();
			output.put('[');
			indentLevel++;
			putNewline();
			ArrayElementSink as = {writer: &this};
			v.reader(&as);
			indentLevel--;
			putNewline();
			putIndent();
			output.put(']');
			needComma = outerComma;
		}
		else static if (isProtocolMap!V)
		{
			auto outerComma = needComma;
			needComma = false;
			putIndent();
			output.put('{');
			indentLevel++;
			putNewline();
			ObjectFieldSink os = {writer: &this};
			v.reader(&os);
			indentLevel--;
			putNewline();
			putIndent();
			output.put('}');
			needComma = outerComma;
		}
		else
			static assert(false, "PrettyJsonWriter: unsupported type " ~ V.stringof);
	}

	private void writeStringFragment(CC)(CC[] s)
	{
		auto start = s.ptr, p_ = start, end = start + s.length;
		while (p_ < end)
		{
			auto c = *p_++;
			if (escapes.escaped[c])
				output.put(start[0 .. p_ - start - 1], escapes.chars[c]),
				start = p_;
		}
		output.put(start[0 .. p_ - start]);
	}

	static struct ArrayElementSink
	{
		PrettyJsonWriter* writer;

		void handle(V)(V v)
		{
			if (writer.needComma)
			{
				writer.output.put(',');
				writer.putNewline();
			}

			writer.handle(v);
			writer.needComma = true;
		}
	}

	static struct ObjectFieldSink
	{
		PrettyJsonWriter* writer;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField;

			static if (isProtocolField!V)
			{
				if (writer.needComma)
				{
					writer.output.put(',');
					writer.putNewline();
				}

				v.nameReader(writer);
				writer.output.put(preColon);
				writer.output.put(':');
				writer.output.put(postColon);
				// Value should not add its own indent (it follows the key on the same line)
				writer.indentPending = false;
				v.valueReader(writer);

				writer.needComma = true;
			}
			else
				static assert(false, "ObjectFieldSink: expected Field, got " ~ V.stringof);
		}
	}

	auto finish()
	{
		return output.finish();
	}
}

/// Serialize a D value to a pretty-printed JSON string.
string toPrettyJson(T)(auto ref T v)
{
	PrettyJsonWriter!StringBuilder writer;
	JsonCustomSerializer.Impl!Object.read(&writer, v);
	return writer.finish();
}

// ---------------------------------------------------------------------------
// JSON-specific transforms (toJSON / fromJSON hooks)
// ---------------------------------------------------------------------------

/// Detect raw JSON fragment types.
private enum isJSONFragment(T) = is(T == JSONFragmentOf!C, C);

/// Serialization transform: detects `toJSON` on user types and JSONFragment.
///
/// Supports:
///   - Value-returning: `auto toJSON() const` — returns a replacement value
///   - Callback: `void toJSON(F)(F f)` — calls `f(replacement)` with the value
///   - JSONFragment: emits `.json` content by parsing and replaying through the sink
template JsonSerializeTransform(alias read, T)
{
	static if (isJSONFragment!T)
	{
		enum hasTransform = true;
		static void serialize(Sink)(Sink sink, auto ref T v)
		{
			static if (is(typeof(sink.putRawJson(v.json))))
				sink.putRawJson(v.json);
			else
			{
				auto parser = JsonParser!(typeof(v.json[0]))(v.json, 0);
				parser.read(sink);
			}
		}
	}
	else static if (__traits(hasMember, T, "toJSON") && is(typeof(T.init.toJSON())))
	{
		// Value-returning form
		enum hasTransform = true;
		static void serialize(Sink)(Sink sink, auto ref T v)
		{
			auto tmp = v.toJSON();
			read(sink, tmp);
		}
	}
	else static if (__traits(hasMember, T, "toJSON"))
	{
		// Callback form: void toJSON(F)(F f) where F accepts a value
		enum hasTransform = true;
		static void serialize(Sink)(Sink sink, auto ref T v)
		{
			static struct PutCallback
			{
				Sink* sink;
				void opCall(V)(auto ref V j)
				{
					read(*sink, j);
				}
			}
			PutCallback cb = { sink: &sink };
			v.toJSON(cb);
		}
	}
	else
	{
		enum hasTransform = false;
	}
}

/// Deserialization transform: detects `fromJSON` on user types.
///
/// `static T fromJSON(P)` where P is the parameter type that determines
/// what intermediate form to deserialize first (e.g., `string`, `SerializedObject`).
template JsonDeserializeTransform(T)
{
	static if (isJSONFragment!T)
	{
		enum hasTransform = true;

		static auto makeSink(T* p)
		{
			static struct FragmentSink
			{
				T* target;

				void putRawJson(C)(C[] raw) { target.putRawJson(raw); }
				void handle(V)(V v) { target.handle(v); }
			}

			return FragmentSink(p);
		}
	}
	else static if (__traits(hasMember, T, "fromJSON"))
	{
		enum hasTransform = true;

		alias Q = Parameters!(T.fromJSON)[0];

		static auto makeSink(T* p)
		{
			// Wrapper sink: deserialize into intermediate type Q using the
			// JSON-aware deserializer, then apply T.fromJSON to produce T.
			static struct TransformSink
			{
				T* target;
				Q temp;

				void handle(V)(V v)
				{
					auto s_ = JsonCustomDeserializer!Object.makeSink!Q(&temp);
					s_.handle(v);
					static if (is(typeof(*target = T.fromJSON(temp))))
						*target = T.fromJSON(temp);
					else
					{
						import core.lifetime : move;
						auto converted = T.fromJSON(temp);
						move(converted, *target);
					}
				}
			}

			return TransformSink(p);
		}
	}
	else
	{
		enum hasTransform = false;
	}
}

/// JSON-aware serializer (handles toJSON hooks).
/// Null strings in D values become `null`, matching the old `ae.utils.json`
/// behavior. Those captured in a `SerializedObject` stay marked as `NullOf`,
/// which `JsonWriter` writes as `""`.
alias JsonCustomSerializer = CustomSerializer!(JsonSerializeTransform, jsonSerializerOptions);

/// Default null handling of the high-level JSON functions.
enum jsonSerializerOptions = SerializerOptions(SerializerOptions.NullHandling.asNull);

/// JSON-aware deserializer (handles fromJSON hooks).
template JsonCustomDeserializer(alias anchor)
{
	alias JsonCustomDeserializer = CustomDeserializer!(JsonDeserializeTransform, anchor);
}

alias jsonCustomDeserializer = JsonCustomDeserializer!Object.makeSink;

// ---------------------------------------------------------------------------
// Convenience wrappers
// ---------------------------------------------------------------------------

package(ae) void parseJsonDocument(JsonOptions options = JsonOptions.init, T, C)(C[] s, ref T result)
{
	auto parser = JsonParser!(C, options)(s, 0);
	static if (isTuple!T)
		static if (T.expand.length == 0)
		{
			// The writer emits no value for a zero-field tuple.
			parser.skipWhitespace();
			if (parser.eof)
				return;
		}
	auto sink = jsonCustomDeserializer(&result);
	parser.read(sink);
	parser.skipWhitespace();
	enforce(parser.eof, "Unexpected trailing data after JSON value");
}

/// Parse a complete JSON document into a D type.
template jsonParse(T, JsonOptions options = JsonOptions.init)
{
	T jsonParse(C)(C[] s)
	{
		T result;
		parseJsonDocument!options(s, result);
		return result;
	}
}

/// Serialize a D value to a JSON string.
string toJson(JsonOptions options = JsonOptions.init, SerializerOptions serOptions = jsonSerializerOptions, T)(auto ref T v)
{
	JsonWriter!(StringBuilder, options) writer;
	CustomSerializer!(JsonSerializeTransform, serOptions).Impl!Object.read(&writer, v);
	return writer.finish();
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------


private struct Inner
{
	int x;
	string s;
}

private struct TestStruct
{
	int a;
	string name;
	bool flag;
	Inner inner;
	int[] arr;
	string[string] map;
}

private TestStruct testValue()
{
	TestStruct t;
	t.a = 42;
	t.name = "hello";
	t.flag = true;
	t.inner = Inner(7, "world");
	t.arr = [1, 2, 3];
	t.map = ["key1": "val1", "key2": "val2"];
	return t;
}

// JSON string -> D struct
debug(ae_unittest) unittest
{
	auto result = jsonParse!Inner(`{"x":7,"s":"world"}`);
	assert(result.x == 7);
	assert(result.s == "world");
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	foreach (C; AliasSeq!(shared char, shared const char))
	{{
		foreach (row; [
			[`"ab\nxyz"tail`, "ab\nxyz"],
			[`"ab\u00e9"tail`, "abé"],
		])
		{
			auto input = cast(C[]) row[0].dup;
			auto reader = JsonParser!C(input, 1);
			auto result = reader.readWholeString();
			assert(result.length == row[1].length);
			foreach (i, unit; row[1])
				assert(result[i] == unit);
			auto end = input.length - "tail".length;
			assert(reader.mark() == end);

			auto skipper = JsonParser!C(input);
			skipper.skipValue();
			assert(skipper.mark() == end);
		}
	}}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	static struct S { string text; }

	auto input = `{"text":"hello"}`.idup;
	auto result = jsonParse!S(input);
	assert(result.text == "hello");
	assert(GC.addrOf(result.text.ptr) !is null);
	assert(result.text.ptr >= input.ptr && result.text.ptr < input.ptr + input.length);
}

// D struct -> JSON string
debug(ae_unittest) unittest
{
	auto json = toJson(Inner(7, "world"));
	assert(json == `{"x":7,"s":"world"}`, json);
}

// Round-trip
debug(ae_unittest) unittest
{
	struct S
	{
		int i;
		string s;
	}

	auto json = toJson(S(42, "foo"));
	assert(json == `{"i":42,"s":"foo"}`, json);

	auto parsed = jsonParse!S(`{"i":42,"s":"foo"}`);
	assert(parsed.i == 42);
	assert(parsed.s == "foo");
}

// Basic JSON values
debug(ae_unittest) unittest
{
	assert(toJson("Hello \"world\"") == `"Hello \"world\""`, toJson("Hello \"world\""));
	assert(toJson(["Hello", "world"]) == `["Hello","world"]`);
	assert(toJson([true, false]) == `[true,false]`);
	assert(toJson([4, 2]) == `[4,2]`);
	assert(toJson((int[]).init) == `[]`);
}

// Parse basic values
debug(ae_unittest) unittest
{
	assert(jsonParse!(int[])(`[4,2]`) == [4, 2]);
	assert(jsonParse!(string[])(`["Hello","world"]`) == ["Hello", "world"]);
	assert(jsonParse!bool(`true`) == true);
	assert(jsonParse!bool(`false`) == false);
	assert(jsonParse!int(`42`) == 42);
	assert(jsonParse!string(`"hello"`) == "hello");
}

debug(ae_unittest) unittest
{
	auto stringJson = `"\uD83E\uDD40"`;
	auto wstringJson = stringJson.to!wstring;
	auto dstringJson = stringJson.to!dstring;

	assert(jsonParse!string(stringJson) == "🥀");
	assert(jsonParse!wstring(stringJson) == "🥀"w);
	assert(jsonParse!dstring(stringJson) == "🥀"d);

	assert(jsonParse!string(wstringJson) == "🥀");
	assert(jsonParse!wstring(wstringJson) == "🥀"w);
	assert(jsonParse!dstring(wstringJson) == "🥀"d);

	assert(jsonParse!string(dstringJson) == "🥀");
	assert(jsonParse!wstring(dstringJson) == "🥀"w);
	assert(jsonParse!dstring(dstringJson) == "🥀"d);
}

debug(ae_unittest) unittest
{
	assertThrown!Exception(jsonParse!string(`"\uD83E"`));
	assertThrown!Exception(jsonParse!string(`"\uDD40"`));
	assertThrown!Exception(jsonParse!string(`"\uD83E\n"`));
	assertThrown!Exception(jsonParse!string(`"\uD83E\u0041"`));
}

// Non-ASCII code unit after a number
debug(ae_unittest) unittest
{
	assertThrown!Exception(jsonParse!int("42🥀"w));
	assertThrown!Exception(jsonParse!int("42🥀"d));
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	static struct StringSink(Event)
	{
		Event value;

		void handle(T)(T event)
		{
			static if (is(T == Event))
				value = event;
			else
				assert(0, "Expected a JSON string event");
		}
	}

	static foreach (C; AliasSeq!(immutable(char), immutable(wchar), immutable(dchar)))
	{{
		alias Parser = JsonParser!C;
		alias Event = Parser.StringEvent;
		StringSink!Event sink;

		auto escaped = `"line\n\"quote\" \uD83E\uDD40"`.to!(C[]);
		auto escapedParser = Parser(escaped, 0);
		escapedParser.read(&sink);
		assert(sink.value.text == "line\n\"quote\" 🥀".to!(C[]));

		auto plain = `"plain"`.to!(C[]);
		auto plainParser = Parser(plain, 0);
		plainParser.read(&sink);
		auto plainText = sink.value.text;
		assert(plainText == "plain".to!(C[]));
		assert(plainText.ptr == plain[1 .. $].ptr);

		Event copied;
		{
			auto input = `"first\tsecond"`.to!(C[]);
			auto parser = Parser(input, 0);
			StringSink!Event localSink;
			parser.read(&localSink);
			copied = localSink.value;
		}
		assert(copied.text == "first\tsecond".to!(C[]));
	}}
}

debug(ae_unittest) unittest
{
	foreach (input; [`"\q"`, `"\u012z"`, `"\uDC00"`, `"\uD800a"`, `"\uD800"`])
	{
		JsonParser!() parser = {s: input};
		assertThrown!Exception(parser.skipValue(), input);
	}
}

debug(ae_unittest) unittest
{
	foreach (row; [
		[`"text`, "Unterminated JSON string"],
		[`"\u00`, "Unterminated JSON string"],
		["tru", "Unexpected end of JSON input"],
		["[12", "Unexpected end of JSON input"],
		[`{"a":1`, "Unexpected end of JSON input"],
	])
	{
		auto parser = JsonParser!()(row[0]);
		assertThrown!Exception({
			try
				parser.skipValue();
			catch (Exception e)
			{
				assert(e.msg == row[1], e.msg);
				throw e;
			}
		}(), row[0]);
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	JsonParser!() parser = {s: `{"line\nbreak":["escaped \"quote\"","é 😀","\u00e9 \uD83D\uDE00"]}`};
	auto before = GC.stats().allocatedInCurrentThread;
	parser.skipValue();
	auto after = GC.stats().allocatedInCurrentThread;
	assert(parser.eof);
	assert(after == before);
}

// AA serialization/parse
debug(ae_unittest) unittest
{
	auto json = toJson(["a": 1, "b": 2]);
	auto parsed = jsonParse!(int[string])(json);
	assert(parsed["a"] == 1);
	assert(parsed["b"] == 2);
}

// Null handling
debug(ae_unittest) unittest
{
	struct S
	{
		string s;
	}

	auto result = jsonParse!S(`{"s":null}`);
	assert(result.s is null);
}

// SerializedObject integration -- all 6 composition paths
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	auto original = testValue();

	// Path 3: JSON string -> SerializedObject
	auto jsonStr = `{"a":42,"name":"hello","flag":true,"inner":{"x":7,"s":"world"},"arr":[1,2,3],"map":{"key1":"val1","key2":"val2"}}`;
	SO store;
	auto parser = JsonParser!(immutable(char))(jsonStr, 0);
	parser.read(&store);
	assert(store.type == SO.Type.object);

	// Path 4: SerializedObject -> JSON string
	JsonWriter!StringBuilder writer;
	store.read(&writer);
	auto jsonOut = writer.finish();
	auto reparsed = jsonParse!TestStruct(jsonOut);
	assert(reparsed.a == 42);
	assert(reparsed.name == "hello");
	assert(reparsed.flag == true);
	assert(reparsed.inner.x == 7);
	assert(reparsed.inner.s == "world");
	assert(reparsed.arr == [1, 2, 3]);

	// Path 5: D struct -> SerializedObject
	SO store2;
	Serializer.Impl!Object.read(&store2, original);
	assert(store2.type == SO.Type.object);

	// Path 6: SerializedObject -> D struct
	TestStruct result;
	auto sink = deserializer(&result);
	store2.read(sink);
	assert(result.a == 42);
	assert(result.name == "hello");
	assert(result.flag == true);
	assert(result.inner.x == 7);
	assert(result.inner.s == "world");
	assert(result.arr == [1, 2, 3]);
	assert(result.map == ["key1": "val1", "key2": "val2"]);
}

// JSON -> SerializedObject -> D struct (no string round-trip)
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	auto jsonStr = `{"a":42,"name":"hello","flag":true,"inner":{"x":7,"s":"world"},"arr":[1,2,3],"map":{"key1":"val1","key2":"val2"}}`;
	SO store;
	auto parser = JsonParser!(immutable(char))(jsonStr, 0);
	parser.read(&store);

	TestStruct result;
	auto sink = deserializer(&result);
	store.read(sink);

	assert(result.a == 42);
	assert(result.name == "hello");
	assert(result.flag == true);
	assert(result.inner.x == 7);
	assert(result.inner.s == "world");
	assert(result.arr == [1, 2, 3]);
	assert(result.map == ["key1": "val1", "key2": "val2"]);
}

// D struct -> SerializedObject -> JSON string
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	auto original = testValue();

	SO store;
	Serializer.Impl!Object.read(&store, original);

	JsonWriter!StringBuilder writer;
	store.read(&writer);
	auto jsonOut = writer.finish();

	auto result = jsonParse!TestStruct(jsonOut);
	assert(result.a == 42);
	assert(result.name == "hello");
	assert(result.flag == true);
	assert(result.inner.x == 7);
	assert(result.inner.s == "world");
	assert(result.arr == [1, 2, 3]);
}

// JSON-to-JSON round-trip (parser -> writer)
debug(ae_unittest) unittest
{
	auto input = `{"i":42,"s":"foo"}`;
	auto parser = JsonParser!(immutable(char))(input, 0);
	JsonWriter!StringBuilder writer;
	parser.read(&writer);
	auto result = writer.finish();
	assert(result == input, result);
}

// Float handling
debug(ae_unittest) unittest
{
	assert(toJson(4.5) == `4.5`);
	assert(jsonParse!double(`4.5`) == 4.5);
}

// SerializedObject as a field type (JSONFragment replacement)
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	// --- Round-trip: JSON-RPC-like struct with SO fields ---
	static struct JsonRpcRequest
	{
		string jsonrpc;
		string method;
		@Optional SO params;
		@Optional SO id;
	}

	// Deserialize from JSON
	auto req = jsonParse!JsonRpcRequest(`{"jsonrpc":"2.0","method":"add","params":[2,3],"id":1}`);
	assert(req.jsonrpc == "2.0");
	assert(req.method == "add");
	assert(req.id.type == SO.Type.numeric);

	// Re-serialize to JSON
	auto json = toJson(req);
	assert(json == `{"jsonrpc":"2.0","method":"add","params":[2,3],"id":1}`, json);

	// Deserialize the params further into a typed value
	int[] params;
	auto sink = deserializer(&params);
	req.params.read(sink);
	assert(params == [2, 3]);

	// --- SO with object value ---
	auto req2 = jsonParse!JsonRpcRequest(`{"jsonrpc":"2.0","method":"add","params":{"a":1,"b":2},"id":"abc"}`);
	assert(req2.params.type == SO.Type.object);
	assert(req2.id.type == SO.Type.string_);

	// Round-trip
	auto json2 = toJson(req2);
	auto reparsed = jsonParse!JsonRpcRequest(json2);
	assert(reparsed.method == "add");
	assert(reparsed.id.type == SO.Type.string_);

	// --- SO with null/boolean/missing values ---
	auto req3 = jsonParse!JsonRpcRequest(`{"jsonrpc":"2.0","method":"notify"}`);
	assert(req3.params.type == SO.Type.none);  // @Optional, not present
	assert(req3.id.type == SO.Type.none);

	// Notification round-trip (no params, no id)
	auto json3 = toJson(req3);
	assert(json3 == `{"jsonrpc":"2.0","method":"notify"}`, json3);

	// --- SO as AA key substitute (codec pattern) ---
	// Use toJson of SO for canonical key form
	auto id1 = jsonParse!SO(`1`);
	auto id2 = jsonParse!SO(`"abc"`);
	assert(toJson(id1) == "1");
	assert(toJson(id2) == `"abc"`);

	// --- Nested SO in arrays/objects ---
	auto arrJson = `[1,"hello",true,null,[1,2],{"a":3}]`;
	auto arr = jsonParse!(SO[])(arrJson);
	assert(arr.length == 6);
	assert(arr[0].type == SO.Type.numeric);
	assert(arr[1].type == SO.Type.string_);
	assert(arr[2].type == SO.Type.boolean);
	assert(arr[3].type == SO.Type.null_);
	assert(arr[4].type == SO.Type.array);
	assert(arr[5].type == SO.Type.object);
	assert(toJson(arr) == arrJson, toJson(arr));

	// --- Map of SO (like JSONFragment[string]) ---
	auto objJson = `{"a":1,"b":"hello","c":true}`;
	auto obj = jsonParse!(SO[string])(objJson);
	assert(obj["a"].type == SO.Type.numeric);
	assert(obj["b"].type == SO.Type.string_);
	assert(obj["c"].type == SO.Type.boolean);
}

// toJSON / fromJSON hooks via JsonSerializeTransform / JsonDeserializeTransform
debug(ae_unittest) unittest
{
	import std.conv : to;

	// Value-returning toJSON + fromJSON
	static struct Wrapper
	{
		int value;
		string toJSON() const { return to!string(value); }
		static Wrapper fromJSON(string s) { return Wrapper(to!int(s)); }
	}

	// Serialize: toJSON returns string "42", so JSON output is `"42"`
	assert(toJson(Wrapper(42)) == `"42"`);

	// Deserialize: fromJSON receives "42", constructs Wrapper(42)
	auto w = jsonParse!Wrapper(`"42"`);
	assert(w.value == 42);

	// Round-trip
	auto json = toJson(Wrapper(99));
	assert(jsonParse!Wrapper(json).value == 99);
}

debug(ae_unittest) unittest
{
	import ae.utils.json : compatJsonParse = jsonParse;

	static struct Node
	{
		immutable string name;
		JSONFragment extra;
		Node*[] children;
		static int fromJSONCalls;

		struct Form
		{
			string name;
			JSONFragment extra;
			Node*[] children;
		}

		Form toJSON()
		{
			return Form(name, extra, children);
		}

		static Node fromJSON(ref Form form)
		{
			fromJSONCalls++;
			return Node(form.name, form.extra, form.children);
		}
	}

	enum input = `{"name":"root","extra":{"k": [1]},"children":[{"name":"a","extra":0,"children":[]},{"name":"b","extra":0,"children":[{"name":"c","extra":0,"children":[]}]}]}`;

	Node.fromJSONCalls = 0;
	auto root = jsonParse!(Node*)(input);
	assert(Node.fromJSONCalls == 4);
	assert(root.name == "root" && root.children.length == 2);
	assert(root.children[0].name == "a" && root.children[0].children.length == 0);
	assert(root.children[1].name == "b" && root.children[1].children.length == 1);
	assert(root.children[1].children[0].name == "c");
	assert(root.extra.json == `{"k": [1]}`);
	assert(root.children[0].extra.json == `0`);
	assert(root.children[1].extra.json == `0`);
	assert(root.children[1].children[0].extra.json == `0`);
	assert(toJson(root) == input);

	Node.fromJSONCalls = 0;
	auto compatRoot = compatJsonParse!(Node*)(input);
	assert(Node.fromJSONCalls == 4);
	assert(compatRoot.name == "root" && compatRoot.children.length == 2);
	assert(compatRoot.children[0].name == "a");
	assert(compatRoot.children[1].name == "b");
	assert(compatRoot.children[1].children[0].name == "c");
	assert(compatRoot.extra.json == `{"k": [1]}`);
	assert(compatRoot.children[0].extra.json == `0`);
	assert(compatRoot.children[1].extra.json == `0`);
	assert(compatRoot.children[1].children[0].extra.json == `0`);
	assert(toJson(compatRoot) == input);
}

// A null pointer to a type with toJSON must serialize as null, not call toJSON.
debug(ae_unittest) unittest
{
	static struct Node
	{
		int value;
		Node*[] children;

		struct Form
		{
			int value;
			Node*[] children;
		}

		Form toJSON() { return Form(value, children); }
		static Node fromJSON(ref Form form) { return Node(form.value, form.children); }
	}

	enum input = `{"value":1,"children":[null,{"value":2,"children":[]}]}`;
	auto root = jsonParse!(Node*)(input);
	assert(root.children.length == 2);
	assert(root.children[0] is null);
	assert(root.children[1].value == 2);
	assert(toJson(root) == input);

	Node* none = null;
	assert(toJson(none) == `null`);
}

// Callback form of toJSON
debug(ae_unittest) unittest
{
	static struct CallbackWrapper
	{
		int x, y;
		void toJSON(F)(F f) { f([x, y]); }
	}

	assert(toJson(CallbackWrapper(3, 4)) == `[3,4]`);
}

// Nested struct with toJSON fields
debug(ae_unittest) unittest
{
	import std.conv : to;

	static struct Wrapper
	{
		int value;
		string toJSON() const { return to!string(value); }
		static Wrapper fromJSON(string s) { return Wrapper(to!int(s)); }
	}

	static struct Outer
	{
		string name;
		Wrapper w;
	}

	auto json = toJson(Outer("hello", Wrapper(7)));
	assert(json == `{"name":"hello","w":"7"}`, json);

	auto parsed = jsonParse!Outer(`{"name":"hello","w":"7"}`);
	assert(parsed.name == "hello");
	assert(parsed.w.value == 7);
}

// Verify plain Serializer does NOT invoke toJSON (layering test)
debug(ae_unittest) unittest
{
	import std.conv : to;

	static struct Wrapper
	{
		int value;
		string toJSON() const { return to!string(value); }
	}

	// Plain Serializer serializes the struct fields, ignoring toJSON
	JsonWriter!StringBuilder writer;
	Serializer.Impl!Object.read(&writer, Wrapper(42));
	auto result = writer.finish();
	assert(result == `{"value":42}`, result);
}

// JSONFragment support
debug(ae_unittest) unittest
{
	// Serialize: emits raw JSON verbatim
	assert(toJson(JSONFragment(`42`)) == `42`);
	assert(toJson(JSONFragment(`"hello"`)) == `"hello"`);
	assert(toJson(JSONFragment(`[1,2,3]`)) == `[1,2,3]`);
	assert(toJson(JSONFragment(`{"a":1}`)) == `{"a":1}`);
	assert(toJson(JSONFragment(`true`)) == `true`);
	assert(toJson(JSONFragment(`null`)) == `null`);

	// Deserialize: captures raw JSON
	auto f1 = jsonParse!JSONFragment(`42`);
	assert(f1.json == `42`, f1.json);

	auto f2 = jsonParse!JSONFragment(`"hello"`);
	assert(f2.json == `"hello"`, f2.json);

	auto f3 = jsonParse!JSONFragment(`[1,2,3]`);
	assert(f3.json == `[1,2,3]`, f3.json);

	auto f4 = jsonParse!JSONFragment(`{"a":1}`);
	assert(f4.json == `{"a":1}`, f4.json);

	auto f5 = jsonParse!JSONFragment(`true`);
	assert(f5.json == `true`, f5.json);

	auto f6 = jsonParse!JSONFragment(`null`);
	assert(f6.json == `null`, f6.json);

	// Round-trip
	auto fArr = jsonParse!(JSONFragment[])(`[1,true,"foo",[55]]`);
	assert(fArr.length == 4);
	assert(fArr[0].json == `1`);
	assert(fArr[1].json == `true`);
	assert(fArr[2].json == `"foo"`);
	assert(fArr[3].json == `[55]`);
	assert(toJson(fArr) == `[1,true,"foo",[55]]`);

	// JSONFragment in a struct field
	static struct Msg
	{
		string method;
		@Optional JSONFragment params;
	}

	auto msg = jsonParse!Msg(`{"method":"add","params":[2,3]}`);
	assert(msg.method == "add");
	assert(msg.params.json == `[2,3]`, msg.params.json);
	assert(toJson(msg) == `{"method":"add","params":[2,3]}`, toJson(msg));
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable(char));

	auto f1 = jsonParse!SO(`"hello"`).deserializeTo!JSONFragment;
	assert(f1 == JSONFragment(`"hello"`), f1.json);

	auto f2 = jsonParse!SO(`42`).deserializeTo!JSONFragment;
	assert(f2 == JSONFragment(`42`), f2.json);

	auto f3 = jsonParse!SO(`true`).deserializeTo!JSONFragment;
	assert(f3 == JSONFragment(`true`), f3.json);

	auto f4 = jsonParse!SO(`null`).deserializeTo!JSONFragment;
	assert(f4 == JSONFragment(`null`), f4.json);

	auto f5 = jsonParse!SO(`[1, 2]`).deserializeTo!JSONFragment;
	assert(f5 == JSONFragment(`[1,2]`), f5.json);

	auto f6 = jsonParse!SO(`{"a" : 1}`).deserializeTo!JSONFragment;
	assert(f6 == JSONFragment(`{"a":1}`), f6.json);
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable(char));

	auto so = SO.from(JSONFragment(`{"a" : 1}`));
	assert(so.type == SO.Type.object);
	assert(toJson(so) == `{"a":1}`, toJson(so));
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable(char));

	auto so = SO.from(JSONFragment(`"hello"`));
	assert(so.type == SO.Type.string_);
	assert(toJson(so) == `"hello"`, toJson(so));
}

// JSONFragment zero-copy fast path
debug(ae_unittest) unittest
{
	// Slice into source: captured .json must point into the original buffer
	string src = `[1,2,3]`;
	auto frag = jsonParse!JSONFragment(src);
	assert(frag.json == src);
	assert(frag.json.ptr == src.ptr);     // zero-copy
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.meta : AliasSeq;

	static struct S(C) { JSONFragmentOf!C fragment; }

	auto input = `{"fragment":{"id":"hello"}}`.idup;
	auto inputBlock = GC.addrOf(input.ptr);
	assert(inputBlock !is null);
	const(char)[] constInput = input;
	auto mutableInput = input.dup;

	foreach (C; AliasSeq!(immutable(char), const(char), char))
	{
		auto immutableFragment = jsonParse!(S!C)(input).fragment;
		auto constFragment = jsonParse!(S!C)(constInput).fragment;
		auto mutableFragment = jsonParse!(S!C)(mutableInput).fragment;
		assert(immutableFragment.json == `{"id":"hello"}`);
		assert(constFragment == immutableFragment);
		assert(mutableFragment == immutableFragment);
		assert((GC.addrOf(immutableFragment.json.ptr) is inputBlock) == !is(C == char));
		assert((GC.addrOf(constFragment.json.ptr) is inputBlock) == is(C == const(char)));
		assert((GC.addrOf(mutableFragment.json.ptr) is GC.addrOf(mutableInput.ptr)) == !is(C == immutable(char)));
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.meta : AliasSeq;

	static struct Payload { string id; string[string] aa; }
	alias SO = SerializedObject!(immutable(char));

	auto input = `  {"id":"hello","aa":{"key":"value"}}  `.idup;
	auto immutableFragment = jsonParse!JSONFragment(input);
	auto immutablePayload = jsonParse!Payload(immutableFragment.json);
	assert(immutablePayload.id == "hello");
	assert(GC.addrOf(immutablePayload.id.ptr) is GC.addrOf(immutableFragment.json.ptr));

	const(char)[] constInput = input;
	foreach (C; AliasSeq!(const(char), char))
	{
		auto fragment = jsonParse!(JSONFragmentOf!C)(constInput);
		auto fragmentBlock = GC.addrOf(fragment.json.ptr);
		assert(fragmentBlock !is null);

		auto parsed = jsonParse!Payload(fragment.json);
		auto tree = jsonParse!SO(fragment.json);
		auto treePayload = tree.deserializeTo!Payload;
		Payload readPayload;
		fragment.read(deserializer(&readPayload));

		foreach (payload; [parsed, treePayload, readPayload])
		{
			assert(payload.id == "hello");
			assert(payload.aa == ["key": "value"]);
			assert(GC.addrOf(payload.id.ptr) !is fragmentBlock);
			assert(GC.addrOf(payload.aa.keys[0].ptr) !is fragmentBlock);
			assert(GC.addrOf(payload.aa["key"].ptr) !is fragmentBlock);
		}
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	static struct S { JSONExtrasOf!(const char) extras; }

	const(char)[] input = `{"unknown":"hello"}`.dup;
	auto inputBlock = GC.addrOf(input.ptr);
	assert(inputBlock !is null);

	auto parsed = jsonParse!S(input);
	assert(parsed.extras.length == 1);
	auto fragment = parsed.extras["unknown"];
	assert(fragment.json == `"hello"`);
	assert(GC.addrOf(parsed.extras.keys[0].ptr) !is inputBlock);
	auto fragmentBlock = GC.addrOf(fragment.json.ptr);
	assert(fragmentBlock is inputBlock);

	auto value = jsonParse!string(fragment.json);
	assert(value == "hello");
	assert(GC.addrOf(value.ptr) !is fragmentBlock);
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	static struct S(C)
	{
		JSONFragmentOf!C fragment;
		JSONExtrasOf!C extras;
	}

	enum input = `{"fragment":{ "n" : 42 },"extra":[ true,  false ]}`;
	foreach (C; AliasSeq!(const(char), char))
	{
		auto parsed = jsonParse!(S!C)(input);
		assert(toJson(parsed) == input);
	}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	foreach (C; AliasSeq!(immutable(char), const(char)))
	{
		static struct S { @Optional JSONFragmentOf!C fragment; }

		auto absent = jsonParse!S(`{}`).fragment;
		auto emptyString = jsonParse!S(`{"fragment":""}`).fragment;
		auto nullValue = jsonParse!S(`{"fragment":null}`).fragment;
		assert(absent.json is null && !absent);
		assert(emptyString.json == `""` && cast(bool) emptyString);
		assert(nullValue.json == `null` && cast(bool) nullValue);
	}
}

debug(ae_unittest) unittest
{
	static struct S { int n; JSONFragment f; }
	auto s = jsonParse!S(`{"n":7,"f":{"a":[1,2],"b":"hi"}}`);
	assert(s.n == 7);
	assert(s.f.json == `{"a":[1,2],"b":"hi"}`);
}

debug(ae_unittest) unittest
{
	auto f = jsonParse!JSONFragment(` { "a" : 1 } `);
	assert(f.json == `{ "a" : 1 }`);     // leading/trailing trimmed by skipWhitespace
}

debug(ae_unittest) unittest
{
	JSONFragment[] arr = [JSONFragment(`{"a":1}`), JSONFragment(`[2,3]`), JSONFragment(`"x"`)];
	assert(toJson(arr) == `[{"a":1},[2,3],"x"]`);
}

debug(ae_unittest) unittest
{
	static struct S { JSONFragment f; }
	assert(toJson(S(JSONFragment(`{"x":1}`))) == `{"f":{"x":1}}`);
}

debug(ae_unittest) unittest
{
	assert(toJson(JSONFragment(`[1,2,3]`)) == `[1,2,3]`);
}

// Mutable input: slice must be idup'd into JSONFragment.json (no aliasing).
debug(ae_unittest) unittest
{
	char[] buf = `[1,2,3]`.dup;
	auto frag = jsonParse!JSONFragment(buf);
	assert(frag.json == "[1,2,3]");
	// Mutate the original buffer; the captured fragment must be unaffected.
	buf[1] = '9';
	assert(frag.json == "[1,2,3]");
}

// JsonOptions: non-string keys
debug(ae_unittest) unittest
{
	// stringify mode: int keys become quoted strings
	{
		enum opts = JsonOptions(JsonOptions.NonStringKeys.stringify);
		auto json = toJson!opts(["a": 1, "b": 2]);
		auto parsed = jsonParse!(int[string])(json);
		assert(parsed["a"] == 1);
		assert(parsed["b"] == 2);
	}

	// stringify mode with int[int]
	{
		enum opts = JsonOptions(JsonOptions.NonStringKeys.stringify);
		auto json = toJson!opts([3: 4, 5: 6]);
		// Keys should be quoted strings: {"3":4,"5":6}
		auto parsed = jsonParse!(int[string])(json);
		assert(parsed["3"] == 4 || parsed["3"] == 4);
		assert(parsed["5"] == 6 || parsed["5"] == 6);
	}

	// asIs mode: int keys written unquoted
	{
		enum opts = JsonOptions(JsonOptions.NonStringKeys.asIs);
		JsonWriter!(StringBuilder, opts) writer;
		JsonCustomSerializer.Impl!Object.read(&writer, [3: 4]);
		auto json = writer.finish();
		// Non-standard JSON: {3:4}
		assert(json == `{3:4}`, json);
	}

	// error mode (default): non-string keys are a compile error
	static assert(!__traits(compiles, toJson([3: 4])));
}

// Pretty printing
debug(ae_unittest) unittest
{
	static struct X { int a; string b; int[] c; }
	X x = {17, "aoeu", [1, 2, 3]};
	assert(toPrettyJson(x) ==
`{
	"a" : 17,
	"b" : "aoeu",
	"c" : [
		1,
		2,
		3
	]
}`, toPrettyJson(x));
}

debug(ae_unittest) unittest
{
	// Nested objects
	static struct Inner { int x; }
	static struct Outer { string name; Inner inner; }
	auto json = toPrettyJson(Outer("hello", Inner(42)));
	assert(json ==
`{
	"name" : "hello",
	"inner" : {
		"x" : 42
	}
}`, json);
}

debug(ae_unittest) unittest
{
	// Simple values
	assert(toPrettyJson(42) == `42`);
	assert(toPrettyJson("hello") == `"hello"`);
	assert(toPrettyJson(true) == `true`);
}

// SerializerOptions: null handling
debug(ae_unittest) unittest
{
	static struct S
	{
		string name;
		int[] arr;
		string[string] map;
	}

	// Default: null string -> null, null array -> [], null AA -> {}
	{
		S s;
		auto json = toJson(s);
		assert(json == `{"name":null,"arr":[],"map":{}}`, json);
	}

	// All asEmpty: null string -> "", null array -> [], null AA -> {}
	{
		enum serOpts = SerializerOptions(
			SerializerOptions.NullHandling.asEmpty,
			SerializerOptions.NullHandling.asEmpty,
			SerializerOptions.NullHandling.asEmpty);
		S s;
		auto json = toJson!(JsonOptions.init, serOpts)(s);
		assert(json == `{"name":"","arr":[],"map":{}}`, json);
	}

	// All asNull: null string -> null, null array -> null, null AA -> null
	{
		enum serOpts = SerializerOptions(
			SerializerOptions.NullHandling.asNull,
			SerializerOptions.NullHandling.asNull,
			SerializerOptions.NullHandling.asNull);
		S s;
		auto json = toJson!(JsonOptions.init, serOpts)(s);
		assert(json == `{"name":null,"arr":null,"map":null}`, json);
	}

	// Empty-but-non-null values are still emitted as empty under asNull.
	{
		enum serOpts = SerializerOptions(
			SerializerOptions.NullHandling.asNull,
			SerializerOptions.NullHandling.asNull,
			SerializerOptions.NullHandling.asNull);
		// Slice into a non-null pointer to get a non-null empty array/string.
		static immutable char[1] charBuf = "x";
		static int[1] intBuf = [0];
		S s;
		s.name = charBuf[0..0];
		s.arr  = intBuf[0..0];
		s.map[""] = "";
		s.map.remove("");
		assert(s.name !is null);
		assert(s.arr  !is null);
		assert(s.map  !is null);
		auto json = toJson!(JsonOptions.init, serOpts)(s);
		assert(json == `{"name":"","arr":[],"map":{}}`, json);
	}
}

// SerializerOptions: asNull does not apply to static arrays, which cannot be null
debug(ae_unittest) unittest
{
	static struct S { int[1] x; }
	enum serOpts = SerializerOptions(
		SerializerOptions.NullHandling.asNull,
		SerializerOptions.NullHandling.asNull,
		SerializerOptions.NullHandling.asNull);
	auto json = toJson!(JsonOptions.init, serOpts)(S());
	assert(json == `{"x":[0]}`, json);
}

// Static arrays cannot be read from null
debug(ae_unittest) unittest
{
	import std.exception : collectExceptionMsg;

	auto msg = collectExceptionMsg(jsonParse!(int[1])("null"));
	assert(msg == "Can't parse int[1] from null", msg);
}

debug(ae_unittest) unittest
{
	static void readInto(Sink)(Sink sink)
	{
		auto parser = JsonParser!()(
			`{"skip\u0070ed": {"nested": ["\n", "\uD83E\uDD40"]}, "nameOnly": [{"nested": "\t\uD83E\uDD40"}], "valueOnly": "v", "kept": "k", "after": "a"}`, 0);
		parser.read(sink);
		assert(parser.eof);
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	static void readInto(Sink)(Sink sink)
	{
		enum opts = JsonOptions(JsonOptions.NonStringKeys.asIs);
		auto parser = JsonParser!(immutable(char), opts)(
			`{0: {12: ["\n", "\uD83E\uDD40"]}, "nameOnly": [{34: "\t\uD83E\uDD40"}], 2: "v", "kept": "k", "after": "a"}`, 0);
		parser.read(sink);
		assert(parser.eof);
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	static void readInto(Sink)(Sink sink)
	{
		auto parser = JsonParser!()(
			`[["\n", {"nested": "\uD83E\uDD40"}], {"nested": ["\t", "\uD83E\uDD40"]}, "s"]`, 0);
		parser.read(sink);
		assert(parser.eof);
	}

	testElementSkipping!readInto();
}

debug(ae_unittest) unittest
{
	static struct Sink
	{
		int count;

		void handle(V)(V v)
		{
			static if (isProtocolMap!V)
				v.reader(&this);
			else static if (isProtocolField!V)
			{
				switch (count++)
				{
				case 0: break;
				case 1: v.nameReader(&this); break;
				case 2: v.valueReader(&this); break;
				default: assert(0, "Unexpected field");
				}
			}
			else static if (isProtocolString!V)
				assert(v.text == "kept name");
			else static if (isProtocolNumeric!V)
				assert(v.text == "42");
			else
				assert(0, "Unexpected event");
		}
	}

	auto parser = JsonParser!()(
		`{"skip both": {"nested": ["\n", "\uD83E\uDD40"]}, "kept\u0020name": [{"nested": "\t\uD83E\uDD40"}], "skip name": 42}`, 0);
	Sink sink;
	parser.read(&sink);
	assert(parser.eof && sink.count == 3);
}

debug(ae_unittest) unittest
{
	enum opts = JsonOptions(JsonOptions.NonStringKeys.asIs);
	auto parser = JsonParser!(immutable(char), opts)(
		`{12: {"\u0061": [ "\uD83E\uDD40", {34: "\n"} ]}, 56: [ ]} 789`, 0);
	DrainSink sink;
	parser.read(&sink);

	int second;
	parser.read(deserializer(&second));
	assert(second == 789);
	assert(parser.eof);
}

debug(ae_unittest) unittest
{
	auto parser = JsonParser!()(`[ ]`, 0);
	int[] result = [1];
	parser.read(deserializer(&result));
	assert(result.length == 0);
	assert(parser.eof);
}

debug(ae_unittest) unittest
{
	static struct Sink
	{
		string raw;

		void handle(V)(V v)
		{
			assert(0, "Expected raw JSON");
		}

		void putRawJson(string value)
		{
			raw = value;
		}
	}

	enum value = `{ "nested": [ "\n", "\uD83E\uDD40", [ ] ] }`;
	immutable string input = " " ~ value ~ " 789";
	auto parser = JsonParser!()(input, 0);
	Sink sink;
	parser.read(&sink);
	assert(sink.raw == value);
	assert(sink.raw.ptr == input.ptr + 1);

	int second;
	parser.read(deserializer(&second));
	assert(second == 789);
	assert(parser.eof);
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	// The text constructor retains number text, so it also exercises grammar
	// validation for spellings that numeric conversion would reject.
	foreach (number; ["-", "01", "-01", "00", "1.", ".5", "1e", "1e+", "1E-",
		"1-2", "1+2", "1.2.3", "1e5e5", "+1", "--1", "1.e5", "-.5"])
	{
		assertThrown(jsonParse!NumberSpelling(number), number);
		assertThrown(jsonParse!double(number), number);
	}
}

debug(ae_unittest) unittest
{
	import std.math : isClose;

	auto spellings = ["0", "-0", "1", "-12", "0.5", "-0.5", "1e5", "1E+5",
		"1e-05", "12.34e+56"];
	auto values = [0.0, -0.0, 1.0, -12.0, 0.5, -0.5, 1e5, 1e5, 1e-5, 12.34e56];
	foreach (i, number; spellings)
	{
		assert(jsonParse!NumberSpelling(number).text == number, number);
		assert(isClose(jsonParse!double(number), values[i]), number);
	}
}

debug(ae_unittest) unittest
{
	alias N = NumberSpelling;
	auto result = jsonParse!(N[][string])(`{"a":[-0,1E+5],"b":[1e-05 ,-0.5]}`);
	assert(result == ["a": [N("-0"), N("1E+5")], "b": [N("1e-05"), N("-0.5")]]);
	assert(jsonParse!(N[string])(`{"a":0,"b":1e-05}`) == ["a": N("0"), "b": N("1e-05")]);
}

debug(ae_unittest) unittest
{
	auto parser = JsonParser!()("01");
	assertThrown!Exception(parser.readNumeric());

	parser = JsonParser!()("1E+5,");
	assert(parser.readNumeric() == "1E+5");
	assert(parser.peek() == ',');
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	@IgnoreUnknown static struct Partial { int kept; }

	static struct IgnoreString
	{
		void handle(T)(T event) {}
	}

	IgnoreString sink;
	static foreach (S; AliasSeq!(string, wstring, dstring))
	{{
		alias Parser = JsonParser!(typeof(S.init[0]));

		foreach (i; 0 .. 0x20)
		{
			auto c = cast(char) i;
			foreach (input; ["\"x" ~ c ~ "y\"", "\"\\n" ~ c ~ '"'])
			{
				auto wide = input.to!S;
				assertThrown(jsonParse!string(wide));
				auto decoder = Parser(wide[1 .. $]);
				assertThrown(decoder.readWholeString());
				auto skipper = Parser(wide);
				assertThrown(skipper.skipValue());
				auto reader = Parser(wide);
				assertThrown(reader.read(&sink));
				assertThrown(jsonParse!Partial(("{\"kept\":1,\"ignored\":" ~ input ~ "}").to!S));
				assertThrown(jsonParse!(int[string])(("{" ~ input ~ ":1}").to!S));
			}
		}

		auto input = ("\"\\t\\n\\r\\b\\f\\u0000\\u001f" ~ "\x7Fé🥀\"").to!S;
		auto expected = "\t\n\r\b\f\0\x1f\x7Fé🥀".to!S;
		assert(jsonParse!S(input) == expected);
		auto decoder = Parser(input[1 .. $]);
		assert(decoder.readWholeString() == expected);
		auto reader = Parser(input);
		reader.read(&sink);
		assert(reader.eof());
		auto skipper = Parser(input);
		skipper.skipValue();
		assert(skipper.eof());
		assert(jsonParse!Partial(("{\"kept\":1,\"ignored\":" ~ input.to!string ~ "}").to!S).kept == 1);
		assert(jsonParse!(int[S])(("{" ~ input.to!string ~ ":1}").to!S)[expected] == 1);
	}}
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;

	StringMarkerProbe probe;
	auto parser = JsonParser!()(`"42"`);
	parser.read(&probe);
	assert(probe.events == [tuple("42", false)]);
}

debug(ae_unittest) unittest
{
	import std.math : isNaN;

	enum Choice { first, second }

	auto stringError = collectException(jsonParse!string("1"));
	assert(stringError && stringError.msg == "Can't parse string from numeric");
	auto charError = collectException(jsonParse!char("1"));
	assert(charError && charError.msg == "Can't parse char from numeric");
	auto enumError = collectException(jsonParse!Choice("1"));
	assert(enumError && enumError.msg == "Can't parse Choice from numeric");
	auto intError = collectException(jsonParse!int(`"42"`));
	assert(intError && intError.msg == "Can't parse int from string");
	auto finiteError = collectException(jsonParse!double(`"42.5"`));
	assert(finiteError && finiteError.msg == "Can't parse double from string");
	assertThrown!ConvException(jsonParse!double(`"text"`));
	auto boolError = collectException(jsonParse!bool(`"true"`));
	assert(boolError && boolError.msg == "Can't parse bool from string");

	assert(isNaN(jsonParse!double(`"nan"`)));
	assert(jsonParse!double(`"inf"`) == double.infinity);
	assert(jsonParse!double(`"-inf"`) == -double.infinity);
	assert(jsonParse!Choice(`"second"`) == Choice.second);
	assert(jsonParse!char(`"x"`) == 'x');

	enum digits = "123456789012345678901234567890";
	assert(jsonParse!NumberSpelling(digits).text == digits);
	assert(jsonParse!NumberSpelling('"' ~ digits ~ '"').text == digits);

	string result;
	auto nativeError = collectException(Serializer.Impl!Object.read(deserializer(&result), 1));
	assert(nativeError && nativeError.msg == stringError.msg);
}

// String-backed enums are (de)serialized by member name, like other enums
debug(ae_unittest) unittest
{
	enum GitChangeStatus : string { added = "A", modified = "M", deleted = "D", renamed = "R" }

	static struct Change
	{
		GitChangeStatus status;
		GitChangeStatus[] history;
	}

	assert(toJson(GitChangeStatus.added) == `"added"`);
	assert(jsonParse!GitChangeStatus(`"added"`) == GitChangeStatus.added);

	auto change = Change(GitChangeStatus.renamed, [GitChangeStatus.added, GitChangeStatus.modified]);
	auto json = toJson(change);
	assert(json == `{"status":"renamed","history":["added","modified"]}`, json);
	assert(jsonParse!Change(json) == change);

	auto valueError = collectException(jsonParse!GitChangeStatus(`"A"`));
	assert(valueError && valueError.msg == "GitChangeStatus does not have a member named 'A'", valueError.msg);
	auto arrayError = collectException(jsonParse!GitChangeStatus(`["added"]`));
	assert(arrayError && arrayError.msg == "Can't parse GitChangeStatus from array");
}

debug(ae_unittest) unittest
{
	assert(jsonParse!(string[int])(`{"3":"three"}`) == [3: "three"]);
	assert(jsonParse!(int[bool])(`{"true":1,"false":0}`) == [true: 1, false: 0]);

	enum asIs = JsonOptions(JsonOptions.NonStringKeys.asIs);
	enum stringify = JsonOptions(JsonOptions.NonStringKeys.stringify);
	auto ints = [3: "three"];
	auto bools = [true: 1, false: 0];
	static foreach (opts; [asIs, stringify])
	{
		assert(jsonParse!(typeof(ints), opts)(toJson!opts(ints)) == ints);
		assert(jsonParse!(typeof(bools), opts)(toJson!opts(bools)) == bools);
	}
	auto keyError = collectException(jsonParse!(string[string], asIs)(`{3:"three"}`));
	assert(keyError && keyError.msg == "Can't parse string from numeric");

	immutable input = `{"\u0061":1}`;
	auto rawKeys = jsonParse!(int[JSONFragment], asIs)(input);
	assert(rawKeys[JSONFragment(`"\u0061"`)] == 1);
	assert(rawKeys.keys[0].json.ptr == input.ptr + 1);
}

debug(ae_unittest) @system unittest
{
	import core.memory : GC;

	auto json = toJson("small!");
	assert(json == `"small!"`);
	auto block = GC.addrOf(json.ptr);
	assert(block == json.ptr);
	assert(GC.getAttr(block) & GC.BlkAttr.NO_SCAN);
	auto bytes = GC.sizeOf(block);
	assert(bytes >= json.length && bytes <= 2 * json.length);
}

debug(ae_unittest) @system unittest
{
	import core.memory : GC;

	auto input = new char[9000];
	input[] = 'x';
	auto json = toJson(input);
	assert(json.length == input.length + 2);
	assert(json[0] == '"' && json[$ - 1] == '"');
	assert(json[1..$ - 1] == input);
	auto block = GC.addrOf(json.ptr);
	assert(block == json.ptr);
	assert(GC.getAttr(block) & GC.BlkAttr.NO_SCAN);
	auto bytes = GC.sizeOf(block);
	assert(bytes >= json.length && bytes < json.length + 4096);

	JsonWriter!StringBuilder writer;
	writer.output.preallocate(16384);
	JsonCustomSerializer.Impl!Object.read(&writer, input);
	const before = GC.sizeOf(writer.output.peek().ptr);
	assert(before >= json.length + 4096);

	auto compacted = writer.finish();
	assert(compacted == json);
	auto compactedBlock = GC.addrOf(compacted.ptr);
	assert(GC.getAttr(compactedBlock) & GC.BlkAttr.NO_SCAN);
	const after = GC.sizeOf(compactedBlock);
	assert(after == bytes);
	assert(before - after >= 4096);
}

debug(ae_unittest) unittest
{
	import std.array : join;
	import std.meta : AliasSeq;

	static struct Payload(S)
	{
		S field;
		S[string] entries;
	}

	enum document = `{"field":"","entries":{"":""}}`;
	auto mutableInput = document.dup;
	const(char)[] constInput = mutableInput;
	string[] lost;
	foreach (input; AliasSeq!(constInput, mutableInput))
		foreach (S; AliasSeq!(string, const(char)[], char[]))
		{
			auto parsed = jsonParse!(Payload!S)(input);
			assert(parsed.entries.length == 1 && "" in parsed.entries);
			assert(parsed.field.length == 0 && parsed.entries[""].length == 0);
			enum context = typeof(input).stringof ~ " -> " ~ S.stringof;
			if (parsed.field is null)
				lost ~= context ~ " field";
			if (parsed.entries.keys[0] is null)
				lost ~= context ~ " AA key";
			if (parsed.entries[""] is null)
				lost ~= context ~ " AA value";
		}
	assert(lost.length == 0, "Empty text became null in: " ~ lost.join(", "));
}

debug(ae_unittest) unittest
{
	alias Fragment = JSONFragmentOf!(const char);

	const(char)[] quoted = `""`.dup;
	auto fragment = jsonParse!Fragment(quoted);
	assert(fragment.json == `""`, "Quoted empty JSON token must retain both quotes");

	auto empty = quoted[1 .. 1];
	assert(empty !is null && empty.length == 0);
	fragment.putRawJson(empty);
	assert(fragment.json !is null && fragment.json.length == 0,
		"putRawJson lost the non-null empty raw slice");
}

debug(ae_unittest) unittest
{
	import std.typecons : Nullable;

	string input = `""`;
	auto narrow = jsonParse!string(input);
	assert(narrow !is null && narrow.length == 0);
	assert(jsonParse!wstring(`"é"`) == "é"w);
	auto wide = jsonParse!wstring(input);
	assert(wide !is null && wide.length == 0,
		"Empty string became null during conversion from immutable UTF-8 to wstring");

	static assert({ auto v = jsonParse!wstring(`""`); return v !is null && v.length == 0; }());
	static assert({
		auto v = jsonParse!(Nullable!wstring)(`""`);
		return !v.isNull && v.get !is null && v.get.length == 0;
	}());
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : String, deserializer;

	char[3] letters = "abc";
	string text;
	deserializer(&text).handle(String!(char[3])(letters));
	assert(text == "abc");

	char[0] empty;
	deserializer(&text).handle(String!(char[0])(empty));
	assert(text !is null && text.length == 0);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : retainText;
	import std.conv : to;
	import std.exception : collectException;
	import std.meta : AliasSeq;

	foreach (S; AliasSeq!(string, const(char)[], char[], wstring))
	{
		assert(retainText!S((const(char)[]).init) is null);
		assert(retainText!S(string.init) is null);
		assert(jsonParse!S("null") is null);
	}

	// Only character-array sources take part in identity normalization.
	assert(retainText!string((int[]).init) == to!string((int[]).init));
	assert(retainText!string((int*).init) == to!string((int*).init));
	assert(retainText!string((int[string]).init) == to!string((int[string]).init));

	enum E : string
	{
		a = "",
		b = "x",
	}
	assert(jsonParse!E(`"a"`.dup) == E.a);
	assert(jsonParse!E(`"b"`.dup) == E.b);
	assert(collectException(jsonParse!E(`""`.dup)).msg == "E does not have a member named ''");
	assert(collectException(jsonParse!E(`"x"`.dup)).msg == "E does not have a member named 'x'");

	static struct Text
	{
		string value;
		this(const(char)[] text)
		{
			value = text.idup;
		}
	}
	assert(jsonParse!char(`"x"`.dup) == 'x');
	assert(jsonParse!int("42".dup) == 42);
	assert(jsonParse!double("1.5".dup) == 1.5);
	assert(jsonParse!double(`"inf"`.dup) == double.infinity);
	assert(jsonParse!Text(`"text"`.dup).value == "text");

	static struct Fields
	{
		string immutableText;
		const(char)[] constText;
	}
	const(char)[] input = `{"immutableText":"first","constText":"second"}`.dup;
	auto parsed = jsonParse!Fields(input);
	assert(parsed.immutableText == "first" && parsed.constText == "second");
	assert(input[18 .. 23] == "first" && input[38 .. 44] == "second");
	assert(parsed.immutableText.ptr !is input[18 .. $].ptr);
	assert(parsed.constText.ptr is input[38 .. $].ptr);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	static struct Fields
	{
		char[] mutableText;
		const(char)[] constText;
		string immutableText;
	}
	auto input = `{"mutableText":"same","constText":"borrow","immutableText":"copy"}`.dup;
	auto parsed = jsonParse!Fields(input);
	assert(parsed.mutableText == "same" && GC.addrOf(parsed.mutableText.ptr) is GC.addrOf(input.ptr));
	assert(parsed.constText == "borrow" && GC.addrOf(parsed.constText.ptr) is GC.addrOf(input.ptr));
	assert(parsed.immutableText == "copy");
	auto immutableBlock = GC.addrOf(parsed.immutableText.ptr);
	assert(immutableBlock !is null && immutableBlock !is GC.addrOf(input.ptr));

	const(char)[] escaped = `"hello\nworld"`.dup;
	auto decoded = jsonParse!(const(char)[])(escaped);
	assert(decoded == "hello\nworld");
	auto decodedBlock = GC.addrOf(decoded.ptr);
	assert(decodedBlock !is null && decodedBlock !is GC.addrOf(escaped.ptr));

	const(char)[] empty = `""`.dup;
	assert(jsonParse!(const(char)[])(empty) !is null);
	assert(jsonParse!(const(char)[])("null".dup) is null);
}

// Writing null strings, arrays and AAs
debug(ae_unittest) unittest
{
	import std.algorithm.iteration : filter;
	import std.array : array;
	import std.ascii : isWhite;
	import std.utf : byCodeUnit;
	import ae.utils.serialization.store : SerializedObject;
	static import ae.utils.json;

	auto fixture = NullFixture.make();

	enum written = `{"s":"","e":"","a":[],"ea":[],"m":{},"em":{},"p":null,"n":null,"ns":"",`
		~ `"x":{"s":"","a":[],"m":{},"p":null,"n":null,"ns":""}}`;
	JsonWriter!StringBuilder writer;
	Serializer.Impl!Object.read(&writer, fixture);
	auto result = writer.finish();
	assert(result == written, result);
	assert(toJson(SerializedObject!(immutable char).from(fixture)) == written);

	// The high-level functions write null strings as null.
	enum expected = `{"s":null,"e":"","a":[],"ea":[],"m":{},"em":{},"p":null,"n":null,"ns":null,`
		~ `"x":{"s":null,"a":[],"m":{},"p":null,"n":null,"ns":null}}`;
	assert(toJson(fixture) == expected, toJson(fixture));
	assert(ae.utils.json.toJson(fixture) == expected, ae.utils.json.toJson(fixture));
	auto pretty = toPrettyJson(fixture).byCodeUnit.filter!(c => !isWhite(c)).array;
	assert(pretty == expected, pretty);
}

// SerializerOptions built by assignment only change what is assigned
debug(ae_unittest) unittest
{
	static struct S { string s; int[] a; }
	enum options = ()
	{
		SerializerOptions o;
		o.nullArrayHandling = SerializerOptions.NullHandling.asNull;
		return o;
	}();
	auto json = toJson!(JsonOptions.init, options)(S());
	assert(json == `{"s":"","a":null}`, json);
}

debug(ae_unittest) unittest
{
	import ae.utils.json : compatJsonParse = jsonParse;
	import ae.utils.serialization.json_lexer : tokenize, TokenToEventConverter;
	import ae.utils.serialization.json_streaming : StreamingJsonParser;
	import ae.utils.serialization.store : SerializedObject;
	import std.format : format;

	static void checkBits(double value, string path)
	{
		union DoubleBits
		{
			double value;
			ulong bits;
		}

		enum expected = 0x3f530164840e171aUL;
		DoubleBits actual;
		actual.value = value;
		assert(actual.bits == expected,
			format("%s: expected %016x, got %016x", path, expected, actual.bits));
	}

	// Supply runtime text so these checks exercise the runtime conversion.
	immutable text = "0.00116".idup;
	checkBits(jsonParse!double(text), "serialization.jsonParse");
	checkBits(compatJsonParse!double(text), "utils.jsonParse");

	double lexed;
	auto converter = TokenToEventConverter(tokenize(text));
	converter.read(deserializer(&lexed));
	checkBits(lexed, "token replay");

	double streamed;
	auto parser = new StreamingJsonParser!(immutable char);
	parser.start(deserializer(&streamed));
	parser.feed(text[0 .. 4]);
	parser.feed(text[4 .. $]);
	parser.endInput();
	assert(parser.done);
	checkBits(streamed, "streaming parser");

	auto stored = jsonParse!(SerializedObject!())(text);
	checkBits(stored.deserializeTo!double, "SerializedObject");

	auto map = jsonParse!(int[double])(`{"0.00116":1}`);
	assert(map.length == 1);
	checkBits(map.keys[0], "associative array key");
}

debug(ae_unittest) unittest
{
	foreach (index, text; ["0.42", "0.7", "0.715", "42.00005"])
	{
		immutable double[4] expected = [0.42, 0.7, 0.715, 42.00005];
		double actual = jsonParse!double(text);
		assert(actual is expected[index], text);
	}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	static foreach (text; AliasSeq!("0.00116"w, "0.00116"d))
	{{
		double actual = jsonParse!double(text.idup);
		assert(actual is 0.00116);
	}}
}

debug(ae_unittest) unittest
{
	import ae.utils.json : compatJsonParse = jsonParse;

	enum double direct = jsonParse!double("1.5");
	enum double compat = compatJsonParse!double("1.5");
	static assert(direct is 1.5 && compat is 1.5);
}
