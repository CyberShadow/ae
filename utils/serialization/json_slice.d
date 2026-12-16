/**
 * Lazy, borrowed views of JSON values. Navigation uses constant memory and
 * allocates nothing. For example, $(D o["a"].get!int) reads an integer
 * member without parsing the entire document or building a tree.
 *
 * A view stores the input suffix from the value's start and a flag indicating
 * whether the value is nested. The end of the input bounds reads. The
 * value's end is found on demand.
 *
 * Views, key views, raw slices, chars ranges, and borrowed strings are valid
 * while the input stays alive and unchanged. For $(D ae.sys.data.Data), use
 * them inside $(D enter) and keep them within that callback. Immutable inputs
 * yield immutable borrowed strings. Mutable input can yield a borrowed
 * $(D get!(char[])) into the input.
 *
 * Construction scans leading whitespace. $(D type) is O(1). Lookups start
 * at the container's beginning, skip preceding siblings, and stop at the
 * target value's first code unit. Object lookup compares keys as they are
 * decoded and skips the undecoded suffix of a mismatching key opaquely.
 * Repeated lookups rescan the container. Iteration visits all members in one
 * pass and uses constant stack space regardless of nesting depth.
 *
 * $(D raw) rescans a value to find its extent. Numeric and boolean getters
 * scan the token, string getters scan and decode, and $(D chars) decodes
 * as it is consumed. Iteration skips keys opaquely and provides each value
 * before skipping it. Reading the key or value in a callback may therefore
 * scan its text a second time. A break stops before skipping that value.
 * Allocation is limited to string getters that decode escapes, copy, or
 * transcode, other conversions performed by $(D std.conv.to), and exceptions.
 *
 * Navigation checks traversed value starts, colons, separators, and skipped
 * scalar syntax and delimiters. It checks key termination and validates the
 * escapes, surrogates, and control characters decoded during key comparison.
 * Skipped containers are checked for quotes, bracket underflow, the outer
 * closer, and truncation. Their inner grammar, including the ordering of
 * inner brackets, is left unchecked.
 *
 * String getters check escapes, surrogates, and control characters. The
 * $(D chars) range checks these as it advances. Opaquely skipped keys and
 * strings, including strings returned by $(D raw), are only scanned for
 * termination. Lookups leave content after the target unchecked. Trailing
 * data and UTF validity are left unchecked. A prefix of a container document
 * or a self-delimiting string or literal either yields the same value as the
 * full input or throws. At EOF, a top-level number can also be the valid prefix
 * of a longer number. Malformed input detected during reading raises
 * $(D Exception), including with bounds checks disabled.
 * Lookup returns the first duplicate key. Iteration yields every occurrence.
 * Missing values and JSON null have distinct kinds.
 *
 * For full grammar and escape validation, run $(D JsonParser) with a
 * recursion-limited $(D DrainSink) and check for trailing data as shown below.
 * This walks the whole input without building a tree. The depth limit bounds
 * the parser's stack use. Use this before navigating untrusted input when
 * every byte must be well-formed.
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

module ae.utils.serialization.json_slice;

import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.traits : Unqual, isFloatingPoint, isIntegral, isSomeString;

import ae.utils.array : nonNull;
import ae.utils.serialization.json : JsonParser, JsonStringDecoder;

/// Kind of value a JSON view refers to, judged by its first code unit.
enum JsonKind : ubyte
{
	missing, /// No value, including JsonSlice.init.
	null_,   /// JSON null.
	boolean, /// JSON true or false.
	number,  /// JSON number.
	string,  /// JSON string or object key.
	array,   /// JSON array.
	object,  /// JSON object.
}

/// Borrowed view of a JSON value or object key.
/// C is a char, wchar, or dchar code unit with optional const, immutable, or
/// shared qualification.
struct JsonSlice(C)
if (is(Unqual!C == char) || is(Unqual!C == wchar) || is(Unqual!C == dchar))
{
	private alias Parser = JsonParser!C;
	private alias View = typeof(this);
	private alias Decoder = JsonStringDecoder!C;

	private C[] text;
	private bool nested;

	/// Skips leading whitespace and requires a valid value start.
	this(C[] input)
	{
		auto parser = Parser(input);
		parser.skipWhitespace();
		kind(parser.peek());
		text = input[parser.p .. $];
	}

	/// Classifies the value by its first code unit in O(1), without validating it.
	@property JsonKind type()
	{
		return text.length ? kind(text[0]) : JsonKind.missing;
	}

	/// Exact source spelling, including quotes for strings and keys.
	/// Scans the value on each call and throws if missing or malformed while scanning.
	@property C[] raw()
	{
		requireValue();
		auto parser = Parser(text);
		skipValue(parser, nested);
		return text[0 .. parser.p];
	}

	/// Use raw to compare value spellings.
	@disable bool opEquals(ref const View other) const { assert(false); }

	/// Lazily decodes the code units of a string value or key without allocating.
	/// Throws on a missing or non-string value. Stopping early leaves the rest unchecked.
	@property Decoder chars()
	{
		requireKind(JsonKind.string);
		return Decoder(text[1 .. $]);
	}

	/// Converts a scalar to a boolean, number, or string of the requested type.
	/// Numeric conversions use std.conv.to on the spelling. String targets
	/// require a JSON string and a conversion supported by std.conv.to.
	/// Unescaped input is borrowed when the slice converts implicitly to T.
	/// Escape decoding, transcoding, and qualifier changes that require copying
	/// allocate the result. Missing values and kind mismatches throw.
	T get(T)()
	if (is(T == bool) || ((isIntegral!T || isFloatingPoint!T || isSomeString!T) && !is(T == enum)))
	{
		static if (isSomeString!T)
		{
			requireKind(JsonKind.string);
			auto parser = Parser(text, 1);
			return to!T(parser.readWholeString()).nonNull;
		}
		else static if (is(T == bool))
		{
			requireKind(JsonKind.boolean);
			return raw[0] == 't';
		}
		else
		{
			requireKind(JsonKind.number);
			return to!T(raw);
		}
	}

	/// First member with the given decoded key, or a missing view. Requires an object.
	View opIndex(const(C)[] key)
	{
		auto cursor = Cursor(this, JsonKind.object, '}');
		while (!cursor.done)
		{
			if (cursor.matchKey(key))
				return cursor.child();
			cursor.advance();
		}
		return View.init;
	}

	/// Zero-based element or a missing view. Requires an array.
	View opIndex(size_t index)
	{
		auto cursor = Cursor(this, JsonKind.array, ']');
		while (!cursor.done)
		{
			if (index == 0)
				return cursor.child();
			index--;
			cursor.advance();
		}
		return View.init;
	}

	/// Visits members in source order, including duplicates. Keys are string views.
	int opApply(scope int delegate(View key, View value) visit)
	{
		auto cursor = Cursor(this, JsonKind.object, '}');
		while (!cursor.done)
		{
			auto key = cursor.key();
			if (auto result = visit(key, cursor.child()))
				return result;
			cursor.advance();
		}
		return 0;
	}

	/// Visits elements in source order.
	int opApply(scope int delegate(View value) visit)
	{
		auto cursor = Cursor(this, JsonKind.array, ']');
		while (!cursor.done)
		{
			if (auto result = visit(cursor.child()))
				return result;
			cursor.advance();
		}
		return 0;
	}

	private struct Cursor
	{
		Parser parser;
		C closing;
		bool done;

		this(View container, JsonKind expected, C closing)
		{
			container.requireKind(expected);
			this.closing = closing;
			parser = Parser(container.text, 1);
			parser.skipWhitespace();
			done = parser.peek() == closing;
		}

		View key()
		{
			enforce(parser.peek() == '"', "Expected JSON object key");
			View view;
			view.text = parser.s[parser.p .. $];
			view.nested = true;
			skipString(parser);
			colon();
			return view;
		}

		bool matchKey(const(C)[] name)
		{
			auto start = parser.p;
			enforce(parser.next() == '"', "Expected JSON object key");
			auto decoder = Decoder(parser.s[parser.p .. $]);
			size_t i;
			while (!decoder.empty && i < name.length && decoder.front == name[i])
			{
				decoder.popFront();
				i++;
			}
			bool match = decoder.empty && i == name.length;
			if (match)
				parser.p += decoder.end;
			else
			{
				parser.p = start;
				skipString(parser);
			}
			colon();
			return match;
		}

		void colon()
		{
			parser.skipWhitespace();
			enforce(parser.next() == ':', "Expected colon after JSON key");
			parser.skipWhitespace();
		}

		View child()
		{
			kind(parser.peek());
			View value;
			value.text = parser.s[parser.p .. $];
			value.nested = true;
			return value;
		}

		void advance()
		{
			skipValue(parser, true);
			separator();
		}

		void separator()
		{
			parser.skipWhitespace();
			auto c = parser.next();
			done = c == closing;
			if (!done)
			{
				enforce(c == ',', "Expected JSON container separator");
				parser.skipWhitespace();
			}
		}
	}

	private void requireValue()
	{
		enforce(text.length != 0, "JSON value is missing");
	}

	private void requireKind(JsonKind expected)
	{
		requireValue();
		auto actual = type;
		if (actual != expected)
			throw new Exception("Expected JSON %s, found %s".format(
				expected, actual == JsonKind.null_ ? "null" : actual.to!string));
	}

	private static JsonKind kind(C c)
	{
		switch (c)
		{
			case 'n': return JsonKind.null_;
			case 't', 'f': return JsonKind.boolean;
			case '"': return JsonKind.string;
			case '[': return JsonKind.array;
			case '{': return JsonKind.object;
			case '-':
			case '0': .. case '9': return JsonKind.number;
			default: throw new Exception("Unexpected character at start of JSON value");
		}
	}

	private static void skipValue(ref Parser parser, bool nested)
	{
		auto c = parser.peek();
		switch (kind(c))
		{
			case JsonKind.object, JsonKind.array:
				skipContainer(parser, c);
				return;
			case JsonKind.string:
				skipString(parser);
				return;
			case JsonKind.null_:
				parser.skip();
				foreach (letter; "ull")
					parser.expect(letter);
				break;
			case JsonKind.boolean:
				parser.skip();
				foreach (letter; c == 't' ? "rue" : "alse")
					parser.expect(letter);
				break;
			case JsonKind.number:
				parser.readNumeric();
				break;
			default:
				assert(0);
		}
		enforce(!(nested && parser.eof), "Unexpected end of JSON input");
		if (!parser.eof)
		{
			auto delimiter = parser.peek();
			enforce(Parser.isWhite(delimiter) || delimiter == ',' || delimiter == ']' || delimiter == '}',
				"Unexpected character after JSON scalar");
		}
	}

	// Skip a quoted span without decoding it and report whether it contains escapes.
	private static bool skipString(ref Parser parser)
	{
		auto s = parser.s;
		bool escaped;
		for (auto i = parser.p + 1; i < s.length; i++)
		{
			auto c = s[i];
			if (c == '"')
			{
				parser.p = i + 1;
				return escaped;
			}
			if (c == '\\')
			{
				escaped = true;
				i++;
			}
		}
		throw new Exception("Unterminated JSON string");
	}

	// Count both bracket kinds and ignore brackets inside strings. Counters
	// catch underflow and a wrong outer closer, but cannot remember nesting order.
	// Resuming inside a container passes the counts of brackets already open
	// within it, including the outer opening bracket.
	private static void skipContainer(ref Parser parser, C opening, size_t arrays = 0, size_t objects = 0)
	{
		while (!parser.eof)
		{
			auto c = parser.peek();
			switch (c)
			{
				case '[': arrays++; break;
				case '{': objects++; break;
				case ']':
					enforce(arrays != 0, "Mismatched JSON bracket");
					arrays--;
					break;
				case '}':
					enforce(objects != 0, "Mismatched JSON bracket");
					objects--;
					break;
				case '"': skipString(parser); continue;
				default: break;
			}
			parser.skip();
			if (arrays == 0 && objects == 0)
			{
				enforce(c == (opening == '[' ? ']' : '}'), "Mismatched outer JSON bracket");
				return;
			}
		}
		throw new Exception("Unterminated JSON container");
	}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	enum Character : char { a = 'a' }
	enum Number : int { one = 1 }
	static foreach (W; AliasSeq!(char, wchar, dchar))
	{
		static foreach (C; AliasSeq!(W, const W, immutable W, shared W, shared const W))
			static assert(__traits(compiles, JsonSlice!C.init));
		static foreach (C; AliasSeq!(inout W, inout const W, shared inout W))
			static assert(!__traits(compiles, JsonSlice!C.init));
	}
	static assert(!__traits(compiles, JsonSlice!Character.init));

	alias View = JsonSlice!(immutable char);
	static foreach (T; AliasSeq!(bool, int, double, char[], const(char)[], string, wstring, dstring))
		static assert(__traits(compiles, View.init.get!T()));
	static foreach (T; AliasSeq!(char, Character, Number))
		static assert(!__traits(compiles, View.init.get!T()));

	alias SharedView = JsonSlice!(shared char);
	static assert(__traits(compiles, SharedView.init.get!string()));
	static assert(__traits(compiles, SharedView.init.get!(const(char)[])()));
	static assert(__traits(compiles, SharedView.init.get!(wchar[])()));
	static assert(!__traits(compiles, SharedView.init.get!(char[])()));
}

///
debug(ae_unittest) unittest
{
	alias J = JsonSlice!(immutable char);
	auto o = J(`{"a":1, "b":2}`);
	assert(o["a"].get!int == 1);
	assert(o["b"].raw == "2");
	assert(o["c"].type == JsonKind.missing);
	assert(J("null").type == JsonKind.null_);
}

///
debug(ae_unittest) unittest
{
	import std.algorithm : equal;

	auto o = JsonSlice!(immutable char)(`{"\u006eame":"Ada","age":37}`);
	string name;
	foreach (key, value; o)
		if (equal(key.chars, "name"))
			name = value.get!string;
	assert(name == "Ada");
}

// Validate grammar and escapes with a bounded recursion depth before navigating
// when the entire document must be well-formed.
version (unittest) debug (ae_unittest)
private void validateJsonSliceTestInput(C)(C[] input, uint maxDepth = 128)
{
	import ae.utils.serialization.filter : DrainSink, recursionLimiter;
	import std.exception : enforce;

	auto parser = JsonParser!C(input);
	auto sink = recursionLimiter(DrainSink(), maxDepth);
	parser.read(&sink);
	parser.skipWhitespace();
	enforce(parser.eof, "Unexpected trailing data after JSON value");
}

///
debug(ae_unittest) unittest
{
	import ae.utils.serialization.filter : DrainSink, recursionLimiter;
	import std.exception : enforce;

	string input = `{"a":[1,"\u0062"]}`;
	auto parser = JsonParser!(immutable char)(input);
	auto sink = recursionLimiter(DrainSink(), 128);
	parser.read(&sink);
	parser.skipWhitespace();
	enforce(parser.eof, "Unexpected trailing data after JSON value");
}

///
debug(ae_unittest) unittest
{
	import ae.sys.data : Data;

	auto data = Data(cast(const(ubyte)[]) `{"a":[true,42]}`);
	data.enter((bytes) {
		auto o = JsonSlice!(const char)(cast(const(char)[]) bytes);
		assert(o["a"][0].get!bool);
		assert(o["a"][1].get!int == 42);
	});
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.algorithm : equal;
	import std.conv : to;
	import std.meta : AliasSeq;

	foreach (W; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(W)[];
		alias J = JsonSlice!(immutable W);

		foreach (row; [
			[`{"a":1,"a":2}`, "a"],
			[`{"\u0061":1,"a":2}`, "a"],
			[`{"x\"\\y":1}`, "x\"\\y"],
			[`{"\uD83D\uDE00":1}`, "😀"],
			[`{"":1}`, ""],
			[" \t\r\n{ \t\r\n\"x\" \t\r\n: \t\r\n[ \t\r\n0 \t\r\n] , \t\r\n\"a\" \t\r\n: \t\r\n1 \t\r\n} \t\r\n", "a"],
		])
			assert(J(row[0].to!S)[row[1].to!S].get!int == 1);

		foreach (row; [
			[`{"ab":1}`, "a"], [`{"a":1}`, "ab"], [`{"\u0061b":1}`, "a"], ["{}", "a"],
		])
			assert(J(row[0].to!S)[row[1].to!S].type == JsonKind.missing);
		assert(J("[]".to!S)[0].type == JsonKind.missing);
		assert(J("[1]".to!S)[1].type == JsonKind.missing);
		assert(J("-1.5e2".to!S).get!double == -150);
		assert(J(`"😀"`.to!S).raw == `"😀"`.to!S);
		assert(J(`"\uD83D\uDE00"`.to!S).get!S == "😀".to!S);
		auto accented = J(`"\u00e9"`.to!S);
		assert(equal(accented.chars, "é".to!S));

		auto input = `{"plain":1,"\u0061\n":2,"x\"y":3,"\uD83D\uDE00":4,"\u00e9t\u00e9":5,"arr":[true,"s"]}`.to!S;
		S[] keys = ["plain".to!S, "a\n".to!S, "x\"y".to!S, "😀".to!S, "été".to!S, "arr".to!S];
		auto absent = "absent".to!S;
		auto quoted = `"s"`.to!S;
		auto before = GC.stats().allocatedInCurrentThread;
		auto o = J(input);
		foreach (i; 0 .. 5)
			assert(o[keys[i]].get!int == i + 1);
		assert(o[absent].type == JsonKind.missing);
		assert(o[keys[5]][0].get!bool);
		assert(o[keys[5]][1].raw == quoted);
		auto borrowed = o[keys[5]][1].get!S;
		assert(borrowed.length == 1 && borrowed[0] == 's');
		assert(borrowed.ptr is input.ptr + input.length - 4);
		size_t n;
		foreach (k, v; o)
		{
			assert(n < keys.length && equal(k.chars, keys[n]));
			n++;
		}
		assert(n == keys.length);
		assert(GC.stats().allocatedInCurrentThread == before);
	}}
}

debug(ae_unittest) unittest
{
	import std.algorithm : equal;
	import std.exception : assertThrown;

	alias J = JsonSlice!(immutable char);
	string input = `{"\u0061":1,"a":2,"b":[true,false]}`;
	auto o = J(input);
	size_t members;
	foreach (k, v; o)
	{
		assert(members < 3 && k.type == JsonKind.string);
		assert(k.raw == [`"\u0061"`, `"a"`, `"b"`][members]);
		auto name = k.get!string;
		assert(equal(k.chars, name));
		if (members < 2)
		{
			assert(name == "a" && v.get!int == members + 1);
			if (members == 0)
				assert(name.ptr < input.ptr || name.ptr >= input.ptr + input.length);
			else
				assert(name.ptr is input.ptr + 13);
		}
		else
		{
			assert(name == "b");
			size_t elements;
			foreach (e; v)
			{
				assert(e.get!bool == (elements == 0));
				elements++;
			}
			assert(elements == 2);
		}
		members++;
	}
	assert(members == 3);

	static int firstArrayValue(J array)
	{
		foreach (v; array)
			return v.get!int;
		return -1;
	}

	static int firstObjectValue(J object)
	{
		foreach (k, v; object)
			return v.get!int;
		return -1;
	}

	assert(firstArrayValue(J("[7,")) == 7);
	assert(firstObjectValue(J(`{"a":7,`)) == 7);
	size_t early;
	foreach (v; J("[["))
	{
		assert(v.type == JsonKind.array);
		early++;
		break;
	}
	foreach (k, v; J(`{"a":[`))
	{
		assert(k.get!string == "a" && v.type == JsonKind.array);
		early++;
		break;
	}
	assert(early == 2);

	foreach (v; [J.init, J("1"), J("{}"), J("null")])
		assertThrown!Exception(v.chars);
	auto deferred = J(`"x\q"`).chars;
	assert(deferred.front == 'x');
	assertThrown!Exception(deferred.popFront());
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;
	import std.meta : AliasSeq;
	import std.traits : isSomeString;

	alias J = JsonSlice!(immutable char);
	foreach (T; AliasSeq!(bool, int, long, uint, ubyte, double, float, string, wstring, dstring, const(char)[]))
	{{
		foreach (v; [J.init, J("null"), J("true"), J("42"), J(`"x"`), J("[]"), J("{}")])
		{
			static if (is(T == bool))
				enum expectedKind = JsonKind.boolean;
			else static if (isSomeString!T)
				enum expectedKind = JsonKind.string;
			else
				enum expectedKind = JsonKind.number;
			if (v.type != expectedKind)
				assertThrown!Exception(v.get!T);
			else static if (is(T == bool))
				assert(v.get!T);
			else static if (isSomeString!T)
				assert(v.get!T == "x");
			else
				assert(v.get!T == 42);
		}
	}}
	assert(!J("false").get!bool);
	assert(J("-1.5").get!float == -1.5);
	assertThrown!Exception(J("1.5").get!int);
	assertThrown!Exception(J("300").get!ubyte);
	assertThrown!Exception(J("-1").get!uint);

	string plain = `"plain"`;
	assert(J(plain).get!string.ptr is plain.ptr + 1);
	string escaped = `"\u0061"`;
	auto decoded = J(escaped).get!string;
	assert(decoded == "a" && (decoded.ptr < escaped.ptr || decoded.ptr >= escaped.ptr + escaped.length));
	const(char)[] readOnly = plain.dup;
	auto readOnlyView = JsonSlice!(const char)(readOnly);
	assert(readOnlyView.get!(const(char)[]).ptr is readOnly.ptr + 1);
	auto copied = readOnlyView.get!string;
	assert(copied == "plain" && (copied.ptr < readOnly.ptr || copied.ptr >= readOnly.ptr + readOnly.length));
	auto mutableInput = plain.dup;
	assert(JsonSlice!char(mutableInput).get!(char[]).ptr is mutableInput.ptr + 1);

	foreach (W; AliasSeq!(char, wchar))
	{{
		enum invalid = cast(W) (is(W == char) ? 0xFF : 0xD800);
		immutable(W)[] units = ['"', invalid, '"'];
		auto view = JsonSlice!(immutable W)(units);
		assert(view.get!(immutable(W)[]) == units[1 .. 2]);
		auto chars = view.chars;
		assert(chars.front == invalid);
		chars.popFront();
		assert(chars.empty);
	}}
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	alias J = JsonSlice!(immutable char);
	auto missing = J.init;
	assert(missing.type == JsonKind.missing);
	assert(J("{}")["absent"].type == JsonKind.missing);
	assertThrown!Exception({
		try
			missing.raw;
		catch (Exception e)
		{
			assert(e.msg == "JSON value is missing", e.msg);
			throw e;
		}
	}());
	assertThrown!Exception(missing.chars);
	assertThrown!Exception(missing.get!int);
	assertThrown!Exception(missing.get!string);
	assertThrown!Exception(missing["k"]);
	assertThrown!Exception(missing[0]);
	assertThrown!Exception({ foreach (k, v; missing) {} }());
	assertThrown!Exception({ foreach (v; missing) {} }());
	assertThrown!Exception(J("{}")["absent"]["x"]);

	assertThrown!Exception({
		try
			J("[]")["k"];
		catch (Exception e)
		{
			assert(e.msg == "Expected JSON object, found array", e.msg);
			throw e;
		}
	}());
	foreach (doc; ["1", "null"])
		assertThrown!Exception(J(doc)["k"]);
	foreach (doc; ["{}", `"x"`])
		assertThrown!Exception(J(doc)[0]);
	assertThrown!Exception({ foreach (k, v; J("[]")) {} }());
	assertThrown!Exception({ foreach (v; J("{}")) {} }());

	foreach (doc; ["", "  ", "x", "'a'", "+1", ".5", "\uFEFF{}"])
		assertThrown!Exception(J(doc));
	assert(J(" \t\r\n{}").type == JsonKind.object);
	assert(J("{} x").raw == "{}");
	assertThrown!Exception(validateJsonSliceTestInput("{} x"));

	enum E { one = 1 }
	static assert(!__traits(compiles, J("1").get!char));
	static assert(!__traits(compiles, J("1").get!E));
	static assert(!__traits(compiles, J("1") == J("1")));
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	alias J = JsonSlice!(immutable char);

	static size_t visit(J v)
	{
		size_t count;
		if (v.type == JsonKind.object)
			foreach (key, value; v)
				count++;
		else
			foreach (value; v)
				count++;
		return count;
	}

	foreach (row; [
		[`{"a":1,"b" 2,"c":3}`, "a", "c"], // Missing colon.
		[`{"a":1,}`, "a", "zz"],           // Trailing comma.
		[`{"a":1]`, "a", "zz"],           // Wrong closer.
		[`{"a":1, ###`, "a", "b"],        // Garbage after the target.
	])
	{
		auto o = J(row[0]);
		assert(o[row[1]].get!int == 1);
		assertThrown!Exception(o[row[2]], row[0]);
		assertThrown!Exception(visit(o), row[0]);
	}
	auto missingColon = J(`{"a":1,"b" 2,"c":3}`);
	assertThrown!Exception(missingColon["zz"]);
	size_t seen;
	assertThrown!Exception({
		foreach (key, value; missingColon)
		{
			assert(key.get!string == "a");
			seen++;
		}
	}());
	assert(seen == 1);

	foreach (doc; ["[1 2,3]", "[1,]", "[1}", "[1,&]"])
	{
		auto o = J(doc);
		assert(o[0].get!int == 1);
		assertThrown!Exception(o[1], doc);
		assertThrown!Exception(visit(o), doc);
	}
	assertThrown!Exception(J("[1}").raw);
	assertThrown!Exception(J(`{"a":1]`).raw);

	foreach (doc; [`{,}`, `{a:1}`, `{1:1}`, `{"a",1}`])
	{
		auto o = J(doc);
		assertThrown!Exception(o["a"], doc);
		assertThrown!Exception({
			foreach (key, value; o)
				assert(false, doc);
		}(), doc);
	}
	auto leadingComma = J("[,1]");
	assertThrown!Exception(leadingComma[0]);
	assertThrown!Exception({
		foreach (value; leadingComma)
			assert(false);
	}());

	foreach (doc; ["[01,2]", "[1.,2]", "[-,2]", "[1e,2]", "[1x,2]"])
	{
		auto o = J(doc);
		assertThrown!Exception(o[1], doc);
		assertThrown!Exception(o[0].get!int, doc);
		assertThrown!Exception(o[0].raw, doc);
	}
	auto numberInside = J("[[01],2]");
	assert(numberInside[1].get!int == 2);
	assert(numberInside[0].raw == "[01]");
	assertThrown!Exception(numberInside[0][0].get!int);

	foreach (doc; ["[tru,1]", "[nul]", "[truex]"])
	{
		auto o = J(doc);
		assert(o[0].type == (doc == "[nul]" ? JsonKind.null_ : JsonKind.boolean));
		assertThrown!Exception(o[1], doc);
		assertThrown!Exception(o[0].get!bool, doc);
		assertThrown!Exception(o[0].raw, doc);
	}
	auto literalInside = J("[[tru],1]");
	assert(literalInside[1].get!int == 1);
	assertThrown!Exception(literalInside[0][0].raw);

	auto crossed = J("[[[{]}],1]");
	assert(crossed[1].get!int == 1);
	assert(crossed[0].raw == "[[{]}]");
	assertThrown!Exception(validateJsonSliceTestInput("[[[{]}],1]"));
	foreach (doc; ["[[}],1]", "[[1},2]", "[[{]},1]"])
	{
		auto o = J(doc);
		assertThrown!Exception(o[1], doc);
		assertThrown!Exception(o[0].raw, doc);
	}

	auto garbage = J(`{"a":"x"y,"b":1}`);
	assert(garbage["a"].get!string == "x");
	assertThrown!Exception(garbage["b"]);
	assertThrown!Exception(visit(garbage));

	string trailing = `{"a":1} x`;
	assert(J(trailing)["a"].get!int == 1);
	assert(visit(J(trailing)) == 1);
	assert(J("1 2").get!int == 1);
	assertThrown!Exception(validateJsonSliceTestInput(trailing));
	assertThrown!Exception(validateJsonSliceTestInput("1 2"));
}

debug(ae_unittest) unittest
{
	import std.conv : to;
	import std.exception : assertThrown;
	import std.meta : AliasSeq;

	alias J = JsonSlice!(immutable char);
	static void drain(R)(R chars)
	{
		while (!chars.empty)
			chars.popFront();
	}

	static void checkKeys(J o, size_t count, size_t bad)
	{
		size_t seen;
		foreach (key, value; o)
		{
			if (seen == bad)
			{
				assertThrown!Exception(key.get!string);
				assertThrown!Exception(drain(key.chars));
			}
			assert(value.get!int == seen + 1);
			seen++;
		}
		assert(seen == count);
	}

	foreach (doc; [`{"a":1,"\q":2,"b":3}`, `{"a":1,"\uD800":2,"b":3}`])
	{
		auto o = J(doc);
		assert(o["a"].get!int == 1);
		assertThrown!Exception(o["b"], doc);
		assertThrown!Exception(o["zz"], doc);
		checkKeys(o, 3, 1);
	}
	foreach (doc; [`{"a":1,"x\q":2,"b":3}`, `{"a":1,"bb\uDC00":2,"b":3}`])
	{
		auto o = J(doc);
		assert(o["b"].get!int == 3);
		checkKeys(o, 3, 1);
	}
	foreach (doc; [`{"a\uD800":1}`, `{"a\q":1}`, "{\"a\x01\":1}"])
	{
		auto o = J(doc);
		assert(o["b"].type == JsonKind.missing);
		assertThrown!Exception(o["a"], doc);
		assertThrown!Exception(o["ab"], doc);
		checkKeys(o, 1, 0);
	}

	foreach (doc; [`{"\u0061":1}`, `{"a\u0062":1}`])
	{
		auto o = J(doc[0 .. $ - 4]);
		foreach (key; ["", "a", "ab", "z"])
			assertThrown!Exception(o[key], doc);
		assertThrown!Exception({
			foreach (key, value; o)
				assert(false, doc);
		}());
	}

	foreach (spelling; [`"\q"`, `"\uDC00"`, "\"a\x01\""])
	{
		auto o = J("[" ~ spelling ~ ",1]");
		assert(o[1].get!int == 1);
		assert(o[0].raw == spelling);
		assertThrown!Exception(o[0].get!string, spelling);
		assertThrown!Exception(drain(o[0].chars), spelling);
	}
	assertThrown!Exception(validateJsonSliceTestInput(`["\q",1]`));

	foreach (W; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(W)[];
		foreach (spelling; [`"\q"`, `"\u12"`, `"\u12zz"`, `"\uD800"`, `"\uD800\u0041"`, `"\uDC00"`, "\"\x01\""])
		{
			auto input = spelling.to!S;
			auto o = JsonSlice!(immutable W)(input);
			assert(o.raw == input);
			assertThrown!Exception(o.get!S, spelling);
			assertThrown!Exception(drain(o.chars), spelling);
		}
	}}
}

version (unittest) debug (ae_unittest)
private string walkJsonSliceTestInput(C)(JsonSlice!C v)
{
	import std.conv : text, to;

	final switch (v.type)
	{
		case JsonKind.missing: return "missing";
		case JsonKind.null_: return v.raw.to!string;
		case JsonKind.boolean: return text(v.get!bool);
		case JsonKind.number: return text(v.get!double);
		case JsonKind.string: return text("string:", v.get!(immutable(C)[]).to!string);
		case JsonKind.array:
		{
			string result = "[";
			foreach (value; v)
				result ~= walkJsonSliceTestInput(value) ~ ";";
			return result ~ "]" ~ text(v.raw.length);
		}
		case JsonKind.object:
		{
			string result = "{";
			foreach (key, value; v)
				result ~= key.get!(immutable(C)[]).to!string ~ "=" ~ walkJsonSliceTestInput(value) ~ ";";
			return result ~ "}" ~ text(v.raw.length);
		}
	}
}

debug(ae_unittest) unittest
{
	import std.ascii : isDigit;
	import std.conv : text, to;
	import std.exception : assertThrown;
	import std.meta : AliasSeq;

	string[] documents = [
		` {"\u0061" : 123, "bc":[-1.5e3,"x\"y",true,null,{"d":[]}],"e":{"f":"g","f":0},"z":12}`,
		`[false,{"\u0061":"\uD83D\uDE00","b":{}},-17,[]]`,
		`{"outer":{"inner":[-2.5e+2,"é",false,[]]},"\u007a":9}`,
	];
	string[][][] paths = [
		[[], ["a"], ["bc"], ["bc","0"], ["bc","1"], ["bc","2"], ["bc","3"], ["bc","4","d"], ["bc","9"], ["e","f"], ["z"], ["nope"]],
		[[], ["0"], ["1","a"], ["1","b"], ["2"], ["3"], ["4"]],
		[[], ["outer","inner"], ["outer","inner","0"], ["outer","inner","1"], ["outer","inner","3"], ["z"], ["absent"]],
	];

	foreach (W; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(W)[];
		alias J = JsonSlice!(immutable W);
		static string probe(J v, string[] path, int op)
		{
			foreach (part; path)
				v = part[0].isDigit ? v[part.to!size_t] : v[part.to!S];
			switch (op)
			{
				case 0: return text(v.type);
				case 1: return v.type == JsonKind.missing ? "missing" : v.raw.to!string;
				case 2: return walkJsonSliceTestInput(v);
				default: assert(0);
			}
		}

		foreach (i, document; documents)
		{
			auto full = document.to!S;
			auto root = J(full);
			foreach (path; paths[i])
				foreach (op; 0 .. 3)
				{
					auto expected = probe(root, path, op);
					foreach (end; 0 .. full.length)
					{
						try
						{
							auto got = probe(J(full[0 .. end]), path, op);
							assert(got == expected, text("prefix ", end, " path ", path, " probe ", op, " of ", document, ": ", got, " vs ", expected));
						}
						catch (Exception) {}
					}
				}
			foreach (end; 0 .. full.length)
			{
				assertThrown!Exception(J(full[0 .. end]).raw);
				assertThrown!Exception(walkJsonSliceTestInput(J(full[0 .. end])));
			}
		}
	}}

	alias J = JsonSlice!(immutable char);
	foreach (doc; [`"abc"`, `"\u0041"`])
		assertThrown!Exception(J(doc[0 .. (doc == `"abc"` ? 4 : 5)]).get!string);
	string number = "[123]";
	assertThrown!Exception(J(number[0 .. 3])[0].get!int);
	string literal = `{"a":true}`;
	assertThrown!Exception(J(literal[0 .. 7])["a"].get!bool);
	string key = `{"\u0061":1}`;
	assertThrown!Exception(J(key[0 .. 6])["a"]);
}

debug(ae_unittest) unittest
{
	import std.conv : text, to;
	import std.meta : AliasSeq;

	foreach (W; AliasSeq!(char, wchar))
	{{
		alias S = immutable(W)[];
		auto document = `{"\u0061":[1,-2.5e1,"x\\\"é",true,false,null,{}],"b":{"c":[[]]}}`.to!S;
		foreach (i; 0 .. document.length)
			foreach (unit; `"\{}[],:x0 -.eu`)
			{
				auto changed = document.dup;
				changed[i] = cast(W) unit;
				S input = changed.idup;
				bool valid;
				try
				{
					validateJsonSliceTestInput(input);
					valid = true;
				}
				catch (Exception) {}
				try
					walkJsonSliceTestInput(JsonSlice!(immutable W)(input));
				catch (Throwable e)
				{
					assert(cast(Exception) e !is null);
					assert(!valid, text("Valid mutation rejected at ", i, " with code unit ", cast(int) unit, ": ", e.msg));
				}
			}
	}}
}

debug(ae_unittest) unittest
{
	import std.array : replicate;
	import std.exception : assertThrown;

	alias J = JsonSlice!(immutable char);
	enum depth = 100_000;
	auto array = "[".replicate(depth) ~ "0" ~ "]".replicate(depth);
	auto object = `{"a":`.replicate(depth) ~ "0" ~ "}".replicate(depth);
	auto a = J(array);
	auto o = J(object);
	assert(a.raw.length == array.length);
	assert(o.raw.length == object.length);
	foreach (i; 0 .. depth)
	{
		a = a[0];
		o = o["a"];
	}
	assert(a.get!int == 0 && o.get!int == 0);
	assertThrown!Exception(validateJsonSliceTestInput(array));
	assertThrown!Exception(validateJsonSliceTestInput(object));
}

debug(ae_unittest) unittest
{
	import std.algorithm : equal;
	import std.meta : AliasSeq;

	foreach (W; AliasSeq!(char, wchar, dchar))
		foreach (C; AliasSeq!(shared W, shared const W))
		{{
			alias S = immutable(W)[];
			auto input = cast(C[]) `{"\u0061":"\uD83D\uDE00","n":1,"b":true}`.to!(W[]);
			auto view = JsonSlice!C(input);
			auto value = view["a".to!S];
			assert(equal(value.chars, "😀".to!S));
			assert(value.get!string == "😀");
			assert(view["n".to!S].get!int == 1);
			assert(view["b".to!S].get!bool);
		}}
}

debug(ae_unittest) unittest
{
	assert(JsonSlice!(immutable char)("\"\"").get!string !is null);
	assert(JsonSlice!char("\"\"".dup).get!string !is null);
	assert(JsonSlice!(immutable char)("\"\"").get!wstring !is null);

	static assert({
		auto text = JsonSlice!char(`""`.dup).get!string;
		return text !is null && text.length == 0;
	}());
}
