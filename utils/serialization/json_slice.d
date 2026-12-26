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
 * as it is consumed. $(D JsonSlice) iteration skips keys opaquely and
 * provides each value before skipping it. Reading the key or value in a
 * callback may therefore scan its text a second time. A break stops before
 * skipping that value.
 *
 * For a single pass, use $(D JsonSliceReader). Its handles share a position
 * and consume values when a callback reads or walks them. Keys are skipped
 * opaquely. Reading an unescaped key returns its span without further
 * checks, while escaped keys are checked as they are decoded. A complete
 * walk checks each separator, colon, value start, and the matching closer.
 * Untouched values are skipped as described below. A walk that breaks out
 * resumes opaque bracket counting from the depth where it stopped if the
 * enclosing loop continues. Getters and $(D raw) make the same checks as
 * their $(D JsonSlice) counterparts.
 *
 * Allocation is limited to string getters that decode escapes, copy, or
 * transcode, long floating-point tokens, one-time numeric locale
 * initialization, conversions performed by $(D std.conv.to), and exceptions.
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
	/// Numeric conversions parse the spelling. String targets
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
			static if (isFloatingPoint!T)
			{
				import ae.utils.text.jsonnumber : parseJsonFloat;
				return parseJsonFloat!T(raw);
			}
			else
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

/// Single-pass reader over JSON input. Values passed to iteration callbacks
/// are handles that share the reader's position: reading, walking, or
/// taking the raw spelling of a value consumes it, so each code unit is scanned once.
/// After a member's callback returns, iteration skips only what the callback
/// left unconsumed. A break stops reading at once.
///
/// Handles cannot be copied. A handle is usable only while the reader stands
/// at its value; using it after it or a parent moved on fails an assertion,
/// also in release builds. Use $(D slice) to keep a value for later.
/// A kind mismatch throws without consuming. Malformed input detected by a
/// consuming operation throws and makes the reader unusable. Conversion
/// failures throw after consuming. The reader uses constant memory and
/// allocates only where JsonSlice does. C is as for JsonSlice.
struct JsonSliceReader(C)
if (is(Unqual!C == char) || is(Unqual!C == wchar) || is(Unqual!C == dchar))
{
	private alias View = JsonSlice!C;
	private alias Parser = JsonParser!C;
	private alias Decoder = JsonStringDecoder!C;

	private Parser parser;
	// Brackets opened by walks that have not reached their closer.
	private size_t arrays, objects;
	// Id of the handle standing at the current position, none, or broken.
	private size_t live, lastId;
	// Each id needs an input code unit, so lastId cannot reach broken.
	private enum size_t none = 0, broken = size_t.max;

	@disable this(this);

	/// Skips leading whitespace and requires a valid value start.
	this(C[] input)
	{
		parser = Parser(input);
		parser.skipWhitespace();
		View.kind(parser.peek());
		live = lastId = 1;
	}

	/// Handle of the root value. Usable until the root is consumed.
	@property Value root() return
	{
		return Value(&this, 1, false);
	}

	/// Object key scanned for termination during iteration. It remains valid
	/// while the input does. Getting an unescaped key returns its content
	/// without checking for control characters. Getting an escaped key
	/// checks it during decoding, and chars checks as it advances.
	struct Key
	{
		private C[] span;
		private bool escaped;

		/// Exact source spelling, including quotes.
		@property C[] raw() { return span; }

		/// Lazily decodes the key's code units.
		@property Decoder chars() { return Decoder(span[1 .. $]); }

		/// Decoded key as a string, borrowed if unescaped and convertible.
		T get(T)()
		if (isSomeString!T && !is(T == enum))
		{
			if (!escaped)
				return to!T(span[1 .. $ - 1]).nonNull;
			auto parser = Parser(span, 1);
			return to!T(parser.readWholeString()).nonNull;
		}

		@disable bool opEquals(ref const Key other) const { assert(false); }
	}

	/// Handle of the value at the reader's position.
	struct Value
	{
		private JsonSliceReader* reader;
		private size_t id;
		private bool nested;

		@disable this(this);
		@disable bool opEquals(ref const Value other) const { assert(false); }

		/// Classifies the value by its first code unit in O(1). Does not consume.
		@property JsonKind type()
		{
			check();
			return View.kind(reader.parser.s[reader.parser.p]);
		}

		/// Independent view of the value, valid while the input is. Does not
		/// consume, so iteration skips the value afterwards.
		@property View slice()
		{
			check();
			View view;
			view.text = reader.parser.s[reader.parser.p .. $];
			view.nested = nested;
			return view;
		}

		/// Consumes the value and returns its exact source spelling.
		@property C[] raw()
		{
			check();
			auto r = reader;
			r.live = broken;
			auto start = r.parser.p;
			View.skipValue(r.parser, nested);
			r.live = none;
			return r.parser.s[start .. r.parser.p];
		}

		/// As JsonSlice.get, and consumes the value. Kind mismatches throw
		/// without consuming. Conversion failures throw after consuming.
		T get(T)()
		if (is(T == bool) || ((isIntegral!T || isFloatingPoint!T || isSomeString!T) && !is(T == enum)))
		{
			static if (isSomeString!T)
			{
				requireKind(JsonKind.string);
				auto r = reader;
				r.live = broken;
				r.parser.skip();
				auto s = r.parser.readWholeString();
				r.live = none;
				return to!T(s).nonNull;
			}
			else static if (is(T == bool))
			{
				requireKind(JsonKind.boolean);
				return raw[0] == 't';
			}
			else
			{
				requireKind(JsonKind.number);
				static if (isFloatingPoint!T)
				{
					import ae.utils.text.jsonnumber : parseJsonFloat;
					return parseJsonFloat!T(raw);
				}
				else
					return to!T(raw);
			}
		}

		/// Walks members in source order, consuming the object.
		int opApply(scope int delegate(Key key, Value value) visit)
		{
			requireKind(JsonKind.object);
			auto r = reader;
			r.live = broken;
			r.parser.skip();
			r.objects++;
			auto arrays0 = r.arrays, objects0 = r.objects;
			auto done = r.open('}');
			while (!done)
			{
				auto key = r.key();
				auto opener = r.parser.peek();
				View.kind(opener);
				auto child = r.live = ++r.lastId;
				if (auto result = visit(key, Value(r, child, true)))
					return result;
				r.finish(child, opener, arrays0, objects0);
				done = r.separator('}');
			}
			r.objects--;
			r.live = none;
			return 0;
		}

		/// Walks elements in source order, consuming the array.
		int opApply(scope int delegate(Value value) visit)
		{
			requireKind(JsonKind.array);
			auto r = reader;
			r.live = broken;
			r.parser.skip();
			r.arrays++;
			auto arrays0 = r.arrays, objects0 = r.objects;
			auto done = r.open(']');
			while (!done)
			{
				auto opener = r.parser.peek();
				View.kind(opener);
				auto child = r.live = ++r.lastId;
				if (auto result = visit(Value(r, child, true)))
					return result;
				r.finish(child, opener, arrays0, objects0);
				done = r.separator(']');
			}
			r.arrays--;
			r.live = none;
			return 0;
		}

		private void check()
		{
			if (reader is null || reader.live != id)
				assert(false, "JSON reader handle used after its value was consumed");
		}

		private void requireKind(JsonKind expected)
		{
			auto actual = type;
			if (actual != expected)
				throw new Exception("Expected JSON %s, found %s".format(
					expected, actual == JsonKind.null_ ? "null" : actual.to!string));
		}
	}

	private bool open(C closing)
	{
		parser.skipWhitespace();
		if (parser.peek() != closing)
			return false;
		parser.skip();
		return true;
	}

	private Key key()
	{
		enforce(parser.peek() == '"', "Expected JSON object key");
		auto start = parser.p;
		auto escaped = View.skipString(parser);
		auto key = Key(parser.s[start .. parser.p], escaped);
		parser.skipWhitespace();
		enforce(parser.next() == ':', "Expected colon after JSON key");
		parser.skipWhitespace();
		return key;
	}

	// Skip whatever the callback left of the child value.
	private void finish(size_t child, C opener, size_t arrays0, size_t objects0)
	{
		if (live == child)
		{
			live = broken;
			View.skipValue(parser, true);
			return;
		}
		if (live == broken)
			assert(false, "JSON reader used after a reading error");
		live = broken;
		if (arrays != arrays0 || objects != objects0)
		{
			View.skipContainer(parser, opener, arrays - arrays0, objects - objects0);
			arrays = arrays0;
			objects = objects0;
		}
	}

	private bool separator(C closing)
	{
		parser.skipWhitespace();
		auto c = parser.next();
		if (c == closing)
			return true;
		enforce(c == ',', "Expected JSON container separator");
		parser.skipWhitespace();
		return false;
	}
}

///
debug(ae_unittest) unittest
{
	alias Reader = JsonSliceReader!(immutable char);

	struct Event
	{
		string type;
		bool pending;
		JsonSlice!(immutable char) input;
		string ownerId;
	}

	static void readOwner(ref Reader.Value owner, ref Event e)
	{
		foreach (key, value; owner)
			if (key.get!string == "id")
				e.ownerId = value.get!string;
	}

	static Event readEnvelope(string raw)
	{
		Event e;
		auto reader = Reader(raw);
		foreach (key, outer; reader.root)
			if (key.get!string == "event")
				foreach (key2, value; outer)
					switch (key2.get!string)
					{
						case "type": e.type = value.get!string; break;
						case "pending": e.pending = value.get!bool; break;
						case "input": e.input = value.slice; break; // Keep for later.
						case "owner": readOwner(value, e); break;
						default: break; // Unread members are skipped.
					}
		return e;
	}

	auto e = readEnvelope(`{"seq":1,"event":{"type":"t","input":{"a":[1]},"owner":{"kind":"k","id":"7"},"pending":true}}`);
	assert(e.type == "t" && e.pending && e.ownerId == "7" && e.input.raw == `{"a":[1]}`);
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
private string walkJsonSliceTestValue(bool includeRawLength = false, V)(auto ref V v)
{
	import std.conv : text, to;

	string result;
	final switch (v.type)
	{
		case JsonKind.missing: return "missing";
		case JsonKind.null_: return v.raw.to!string;
		case JsonKind.boolean: return text(v.get!bool);
		case JsonKind.number: return text(v.get!double);
		case JsonKind.string: return text("string:", v.get!string);
		case JsonKind.array:
			result = "[";
			foreach (value; v)
				result ~= walkJsonSliceTestValue!includeRawLength(value) ~ ";";
			result ~= "]";
			break;
		case JsonKind.object:
			result = "{";
			foreach (key, value; v)
				result ~= key.get!string ~ "=" ~ walkJsonSliceTestValue!includeRawLength(value) ~ ";";
			result ~= "}";
			break;
	}
	static if (includeRawLength)
		result ~= text(v.raw.length);
	return result;
}

version (unittest) debug (ae_unittest)
private string walkJsonSliceReaderTestInput(C)(C[] input)
{
	auto reader = JsonSliceReader!C(input);
	return walkJsonSliceTestValue(reader.root);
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
				case 2: return walkJsonSliceTestValue!true(v);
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
			assert(walkJsonSliceReaderTestInput(full) == walkJsonSliceTestValue(root));
			checkJsonSliceReaderPartialWalks(full);

			foreach (end; 0 .. full.length)
			{
				assertThrown!Exception(J(full[0 .. end]).raw);
				assertThrown!Exception(walkJsonSliceTestValue!true(J(full[0 .. end])));
				assertThrown!Exception(walkJsonSliceTestValue(J(full[0 .. end])));
				assertThrown!Exception(walkJsonSliceReaderTestInput(full[0 .. end]));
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
				string expected, actual;
				Exception sliceError, readerError;
				try
					expected = walkJsonSliceTestValue(JsonSlice!(immutable W)(input));
				catch (Exception e)
					sliceError = e;
				try
					actual = walkJsonSliceReaderTestInput(input);
				catch (Exception e)
					readerError = e;
				assert((sliceError is null) == (readerError is null) && expected == actual,
					text("Mutation at ", i, " with code unit ", cast(int) unit, ": ", input));
				assert(!valid || readerError is null, text("Valid mutation rejected: ", input));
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

	alias R = JsonSliceReader!(immutable char);
	foreach (deep; [array, object])
		foreach (partial; [false, true])
		{
			auto reader = R(`{"a":` ~ deep ~ `,"b":1}`);
			bool readSibling;
			foreach (key, value; reader.root)
				if (key.get!string == "b")
					readSibling = value.get!int == 1;
				else if (partial)
				{
					size_t visited;
					static void descend(ref R.Value value, ref size_t visited, uint remaining)
					{
						if (value.type == JsonKind.array)
						{
							foreach (child; value)
							{
								visited++;
								if (remaining > 1)
									descend(child, visited, remaining - 1);
								break;
							}
						}
						else
							foreach (key, child; value)
							{
								visited++;
								if (remaining > 1)
									descend(child, visited, remaining - 1);
								break;
							}
					}
					descend(value, visited, 3);
					assert(visited == 3);
				}
			assert(readSibling);
		}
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

			auto reader = JsonSliceReader!C(input);
			size_t seen;
			foreach (key, child; reader.root)
			{
				switch (key.get!string)
				{
					case "a":
						assert(equal(key.chars, "a".to!S));
						assert(equal(child.slice.chars, "😀".to!S));
						assert(child.get!string == "😀");
						break;
					case "n": assert(child.get!int == 1); break;
					case "b": assert(child.get!bool); break;
					default: assert(false);
				}
				seen++;
			}
			assert(seen == 3);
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

version (unittest) debug (ae_unittest)
private void checkJsonSliceReaderPartialWalks(C)(C[] input)
{
	alias J = JsonSlice!C;
	alias R = JsonSliceReader!C;

	static J[] children(J container)
	{
		J[] result;
		if (container.type == JsonKind.object)
			foreach (key, child; container)
				result ~= child;
		else
			foreach (child; container)
				result ~= child;
		return result;
	}

	auto expected = children(J(input));
	foreach (target, member; expected)
	{
		if (member.type != JsonKind.object && member.type != JsonKind.array)
			continue;

		auto firstLevel = children(member);
		foreach (stop; 0 .. firstLevel.length)
			foreach (consumeScalar; [false, true])
			{
				auto reader = R(input);
				size_t index, visited;

				void checkMember(ref R.Value value)
				{
					auto current = index++;
					if (current == target)
					{
						bool stopAfter(ref R.Value child)
						{
							auto currentChild = visited++;
							auto kind = child.type;
							assert(kind == firstLevel[currentChild].type);
							if (currentChild != stop)
								return false;
							if (consumeScalar && kind != JsonKind.object && kind != JsonKind.array)
								assert(walkJsonSliceTestValue(child) == walkJsonSliceTestValue(firstLevel[currentChild]));
							return true;
						}
						if (value.type == JsonKind.object)
						{
							foreach (key, child; value)
								if (stopAfter(child))
									break;
						}
						else
							foreach (child; value)
								if (stopAfter(child))
									break;
					}
					else if (current > target)
						assert(walkJsonSliceTestValue(value) == walkJsonSliceTestValue(expected[current]));
				}

				if (J(input).type == JsonKind.object)
				{
					foreach (key, value; reader.root)
						checkMember(value);
				}
				else
					foreach (value; reader.root)
						checkMember(value);

				assert(visited == stop + 1);
				assert(index == expected.length);
			}
	}
}

debug(ae_unittest) unittest
{
	alias R = JsonSliceReader!(immutable char);
	auto reader = R(`{"walk":{"number":4,"opaque":{"x":[1,2]}},"skip":[[0]],"object":{},"array":[],"last":7}`);
	size_t seen;
	foreach (key, value; reader.root)
	{
		seen++;
		switch (key.get!string)
		{
			case "walk":
				size_t fields;
				foreach (name, child; value)
				{
					fields++;
					if (name.get!string == "number")
						assert(child.get!int == 4);
					else
						assert(child.raw == `{"x":[1,2]}`);
				}
				assert(fields == 2);
				break;
			case "skip": break;
			case "object":
				foreach (name, child; value)
					assert(false);
				break;
			case "array":
				foreach (child; value)
					assert(false);
				break;
			case "last": assert(value.get!int == 7); break;
			default: assert(false);
		}
	}
	assert(seen == 5);
}

debug(ae_unittest) unittest
{
	alias R = JsonSliceReader!(immutable char);

	static int firstValue(string input)
	{
		auto reader = R(input);
		foreach (key, value; reader.root)
			return value.get!int;
		assert(false);
	}
	assert(firstValue(`{"a":1,"b":[`) == 1);

	auto reader = R(`{"a":{"b":[1,"unfinished`);
	size_t visited;
	outer:
	foreach (key, value; reader.root)
		foreach (name, nested; value)
			foreach (element; nested)
			{
				assert(element.get!int == 1);
				visited++;
				break outer;
			}
	assert(visited == 1);
}

debug(ae_unittest) unittest
{
	alias J = JsonSlice!(immutable char);
	alias R = JsonSliceReader!(immutable char);
	enum input = `{"object":{"x":1},"array":[true],"string":"s","number":42,"last":9}`;
	auto expected = J(input);
	J object, array, str, number;
	bool readLast;
	{
		auto reader = R(input);
		foreach (key, value; reader.root)
			switch (key.get!string)
			{
				case "object": object = value.slice; break;
				case "array": array = value.slice; break;
				case "string":
					str = value.slice;
					assert(value.get!string == "s");
					break;
				case "number": number = value.slice; break;
				case "last": readLast = value.get!int == 9; break;
				default: assert(false);
			}
	}
	assert(readLast);
	assert(object.raw == expected["object"].raw && object["x"].get!int == expected["object"]["x"].get!int);
	assert(array.raw == expected["array"].raw && array[0].get!bool == expected["array"][0].get!bool);
	assert(str.raw == expected["string"].raw && str.get!string == expected["string"].get!string);
	assert(number.raw == expected["number"].raw && number.get!int == expected["number"].get!int);
}

debug(ae_unittest) unittest
{
	import std.algorithm : equal;
	import std.conv : to;
	import std.exception : assertThrown;
	import std.meta : AliasSeq;

	foreach (W; AliasSeq!(char, wchar, dchar))
	{{
		alias S = immutable(W)[];
		alias R = JsonSliceReader!(immutable W);
		auto input = `{"plain":0,"\u0061":1,"x\"y":2,"\uD83D\uDE00":3,"\u00e9":4,"":5}`.to!S;
		auto spellings = [`"plain"`, `"\u0061"`, `"x\"y"`, `"\uD83D\uDE00"`, `"\u00e9"`, `""`];
		auto names = ["plain", "a", "x\"y", "😀", "é", ""];
		auto reader = R(input);
		size_t seen;
		foreach (key, value; reader.root)
		{
			auto name = key.get!S;
			assert(key.raw == spellings[seen].to!S);
			assert(name == names[seen].to!S && equal(key.chars, name));
			if (seen == 0)
				assert(name.ptr is input.ptr + 2);
			if (name.length == 0)
				assert(key.get!string !is null);
			assert(value.get!int == seen);
			seen++;
		}
		assert(seen == names.length);

		foreach (spelling; [`"\q"`, `"\uD800"`, `"\uDC00"`])
		{
			auto bad = R(("{" ~ spelling ~ ":1}").to!S);
			size_t unread;
			foreach (key, value; bad.root)
				unread++;
			assert(unread == 1);

			auto decoded = R(("{" ~ spelling ~ ":1}").to!S);
			assertThrown!Exception({
				foreach (key, value; decoded.root)
					key.get!S;
			}());
		}
		auto truncated = R(`{"unfinished`.to!S);
		assertThrown!Exception({ foreach (key, value; truncated.root) assert(false); }());

		// A control character in an unescaped key is accepted only by the reader.
		auto control = "{\"a\x01\":1}".to!S;
		assertThrown!Exception(walkJsonSliceTestValue(JsonSlice!(immutable W)(control)));
		assert(walkJsonSliceReaderTestInput(control) == "{a\x01=1;}");
		auto badKey = R(control);
		foreach (key, value; badKey.root)
			assertThrown!Exception({
				auto chars = key.chars;
				while (!chars.empty)
					chars.popFront();
			}());
	}}
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown, collectException;

	alias R = JsonSliceReader!(immutable char);
	foreach (doc; [`{"a":1,"b" 2}`, `{"a":1,}`, `{"a":1]`, "[1 2]", "[01]", "[tru]", `["x`, `{"a":"x"y}`])
		assertThrown!Exception(walkJsonSliceReaderTestInput(doc), doc);

	enum crossed = "[[[{]}],1]";
	foreach (stopEarly; [false, true])
	{
		auto reader = R(crossed);
		auto error = collectException({
			foreach (value; reader.root)
				foreach (child; value)
					foreach (nested; child)
						if (stopEarly)
							break;
		}());
		assert(error !is null);
		assert(error.msg == (stopEarly ? "Mismatched outer JSON bracket" : "Mismatched JSON bracket"), error.msg);
	}

	foreach (walkFirst; [false, true])
	{
		auto doc = walkFirst ? "[[[[{]}]],1]" : crossed;
		auto reader = R(doc);
		size_t seen;
		foreach (value; reader.root)
		{
			if (seen++ == 0)
			{
				if (walkFirst)
					foreach (child; value)
						break;
			}
			else
				assert(value.get!int == JsonSlice!(immutable char)(doc)[1].get!int);
		}
		assert(seen == 2);
	}
}

version (assert) debug(ae_unittest) unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	alias R = JsonSliceReader!(immutable char);
	auto reader = R(`{"a":[1],"b":[2],"c":3,"d":4}`);
	foreach (key, value; reader.root)
		switch (key.get!string)
		{
			case "a":
				foreach (child; value)
					assertThrown!AssertError(value.type);
				assertThrown!AssertError(value.type);
				break;
			case "b":
				foreach (child; value)
					break;
				assertThrown!AssertError(value.type);
				break;
			case "c":
				assert(value.get!int == 3);
				assertThrown!AssertError(value.get!int);
				break;
			case "d":
				assert(value.raw == "4");
				assertThrown!AssertError(value.type);
				break;
			default: assert(false);
		}
	assertThrown!AssertError(reader.root.type);
	assertThrown!AssertError(R.Value.init.type);

	auto malformed = R(`{"a":[01],"c":1}`);
	assertThrown!AssertError({
		foreach (key, value; malformed.root)
			assertThrown!Exception({ foreach (child; value) child.get!int; }());
	}());
}

debug(ae_unittest) unittest
{
	import std.conv : ConvException;
	import std.exception : assertThrown;

	alias R = JsonSliceReader!(immutable char);
	auto reader = R(`{"string":"s","overflow":300,"last":7}`);
	bool readLast;
	foreach (key, value; reader.root)
		switch (key.get!string)
		{
			case "string":
				assertThrown!Exception(value.get!int);
				assertThrown!Exception({ foreach (child; value) assert(false); }());
				assert(value.get!string == "s");
				break;
			case "overflow":
				assertThrown!ConvException(value.get!ubyte);
				version (assert)
				{
					import core.exception : AssertError;
					assertThrown!AssertError(value.type);
				}
				break;
			case "last": readLast = value.get!int == 7; break;
			default: assert(false);
		}
	assert(readLast);
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	enum Character : char { a = 'a' }
	enum Number : int { one = 1 }
	static foreach (W; AliasSeq!(char, wchar, dchar))
		static foreach (C; AliasSeq!(W, const W, immutable W, shared W, shared const W,
			inout W, inout const W, shared inout W))
			static assert(__traits(compiles, JsonSliceReader!C.init) == __traits(compiles, JsonSlice!C.init));
	static assert(!__traits(compiles, JsonSliceReader!Character.init));

	alias R = JsonSliceReader!(immutable char);
	struct Holder { R.Value value; }
	R.Value value;
	R.Key key;
	Holder holder;
	static assert(!__traits(compiles, { auto copy = value; }));
	static assert(!__traits(compiles, holder.value = value));
	static assert(!__traits(compiles, value == value));
	static assert(!__traits(compiles, key == key));
	static foreach (T; AliasSeq!(bool, int, double))
	{
		static assert(__traits(compiles, value.get!T()));
		static assert(!__traits(compiles, key.get!T()));
	}
	static foreach (T; AliasSeq!(char[], const(char)[], string, wstring, dstring))
	{
		static assert(__traits(compiles, value.get!T()));
		static assert(__traits(compiles, key.get!T()));
	}
	static foreach (T; AliasSeq!(char, Character, Number))
	{
		static assert(!__traits(compiles, value.get!T()));
		static assert(!__traits(compiles, key.get!T()));
	}

	alias Shared = JsonSliceReader!(shared char);
	static foreach (Handle; AliasSeq!(Shared.Key, Shared.Value))
	{
		static assert(__traits(compiles, Handle.init.get!string()));
		static assert(__traits(compiles, Handle.init.get!(const(char)[])()));
		static assert(!__traits(compiles, Handle.init.get!(char[])()));
	}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	enum input = `{"plain":"text"}`;
	foreach (C; AliasSeq!(immutable char, const char, char))
	{{
		static if (is(C == immutable char))
			auto text = input;
		else
			C[] text = input.dup;
		auto reader = JsonSliceReader!C(text);
		foreach (key, value; reader.root)
		{
			assert(key.get!(C[]).ptr is text.ptr + 2);
			assert(value.get!(C[]).ptr is text.ptr + 10);
		}

		static if (is(C == const char))
		{
			auto copyingReader = JsonSliceReader!C(text);
			foreach (key, value; copyingReader.root)
			{
				auto name = key.get!string;
				auto str = value.get!string;
				assert(name == "plain" && name.ptr !is text.ptr + 2);
				assert(str == "text" && str.ptr !is text.ptr + 10);
			}
		}
	}}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.conv : to;
	import std.meta : AliasSeq;

	foreach (W; AliasSeq!(char, wchar, dchar))
		foreach (C; AliasSeq!(W, const W, immutable W))
		{{
			alias S = C[];
			alias R = JsonSliceReader!C;
			auto input = `{"plain":"text","walk":[true],"skip":{"x":[0]},"last":false}`.to!S;
			auto plain = "plain".to!S, str = "text".to!S;
			auto before = GC.stats().allocatedInCurrentThread;
			auto reader = R(input);
			size_t seen;
			foreach (key, value; reader.root)
			{
				switch (seen++)
				{
					case 0:
						auto name = key.get!S;
						auto stored = value.slice;
						auto content = value.get!S;
						assert(name == plain && name.ptr is input.ptr + 2);
						assert(content == str && content.ptr is input.ptr + 10);
						assert(stored.type == JsonKind.string);
						break;
					case 1:
						size_t elements;
						foreach (child; value)
						{
							assert(child.get!bool);
							elements++;
						}
						assert(elements == 1);
						break;
					case 2: assert(value.slice.type == JsonKind.object); break;
					case 3: assert(!value.get!bool); break;
					default: assert(false);
				}
			}
			assert(seen == 4);
			assert(GC.stats().allocatedInCurrentThread == before);
		}}
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	static foreach (text; AliasSeq!("0.00116", "0.00116"w, "0.00116"d))
	{{
		alias C = typeof(text[0]);
		immutable input = text.idup;
		double view = JsonSlice!C(input).get!double;
		auto reader = JsonSliceReader!C(input);
		double streamed = reader.root.get!double;
		assert(view is 0.00116);
		assert(streamed is 0.00116);
	}}

	static double readSlice(string text) @safe pure
	{
		return JsonSlice!(immutable char)(text).get!double;
	}

	static double readSliceReader(string text) @safe pure
	{
		auto reader = JsonSliceReader!(immutable char)(text);
		return reader.root.get!double;
	}

	enum double view = readSlice("1.5");
	enum double streamed = readSliceReader("1.5");
	static assert(view is 1.5 && streamed is 1.5);
}
