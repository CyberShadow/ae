/**
 * Flat SAX-style event protocol for serialization.
 *
 * Alternative to the reader/callback pattern in serialization.d.
 * Instead of nested callbacks (handleArray(reader)), uses flat
 * start/end events that can be driven by a pure state machine.
 *
 * Provides bidirectional adapters between the two protocols:
 * - `FlatToCallbackAdapter` — receives flat events, emits callback protocol
 * - `CallbackToFlatAdapter` — receives callback protocol, emits flat events
 * Untyped strings become ordinary strings when passing through the flat API.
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

module ae.utils.serialization.flat;

import std.conv;
import std.exception;
import std.format;

import ae.utils.array : mapNull;
import ae.utils.serialization.serialization;

// ===========================================================================
// Flat Event Types
// ===========================================================================

private enum FlatEventType
{
	null_, boolean, numeric, string_,
	startArray, endArray,
	startObject, endObject,
	key,
}

private struct FlatEvent
{
	FlatEventType type;
	const(char)[] strData;
	bool boolData;
}

// ===========================================================================
// Flat-to-Callback Adapter
// ===========================================================================

/// Converts flat events into the reader/callback protocol.
/// Buffer flat events for composites, then replay them as
/// reader callbacks when the composite closes.
///
/// Flat callbacks may supply scratch slices. Root scalars copy their text
/// before entering the callback protocol and preserve its element qualifier.
/// Null strings are kept, null arrays and AAs become empty.
struct FlatToCallbackAdapter(CallbackSink)
{
	CallbackSink sink;

	FlatEvent[][] bufferStack;
	int compositeDepth;

	/// Unified protocol entry point (callback protocol).
	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap;

		static if (isProtocolNull!V)
			handleNull();
		else static if (isProtocolBoolean!V)
			handleBoolean(v.value);
		else static if (isProtocolNumeric!V)
		{
			handleNumeric(v.text[]);
		}
		else static if (isProtocolString!V)
		{
			handleString(v.text[]);
		}
		else static if (isProtocolArray!V)
		{
			startArray();
			v.reader(&this);
			endArray();
		}
		else static if (isProtocolMap!V)
		{
			startObject();
			FlatFieldAdapter fa = {adapter: &this};
			v.reader(&fa);
			endObject();
		}
		else
			static assert(false, "FlatToCallbackAdapter: unsupported type " ~ V.stringof);
	}

	private static struct FlatFieldAdapter
	{
		FlatToCallbackAdapter* adapter;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField;
			import ae.utils.serialization.filter : NameCaptureSink;

			static if (isProtocolField!V)
			{
				NameCaptureSink ns;
				v.nameReader(&ns);
				adapter.key(ns.name);
				v.valueReader(adapter);
			}
			else
				static assert(false, "FlatFieldAdapter: expected Field, got " ~ V.stringof);
		}
	}

	/// Flat API: text slices need only remain valid during the call.
	void handleNull()
	{
		import ae.utils.serialization.serialization : Null;
		if (compositeDepth > 0)
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.null_);
		else
			sink.handle(Null());
	}

	void handleBoolean(bool v)
	{
		import ae.utils.serialization.serialization : Boolean;
		if (compositeDepth > 0)
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.boolean, null, v);
		else
			sink.handle(Boolean(v));
	}

	void handleNumeric(CC)(CC[] v)
	{
		import ae.utils.serialization.serialization : Numeric;
		if (compositeDepth > 0)
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.numeric, v.idup);
		else
			sink.handle(Numeric!(typeof(v))(snapshotRootText(v)));
	}

	void handleString(CC)(CC[] v)
	{
		import ae.utils.serialization.serialization : handleText;
		if (compositeDepth > 0)
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.string_, v.mapNull!(s => s.idup));
		else
			handleText(sink, snapshotRootText(v));
	}

	private static CC[] snapshotRootText(CC)(CC[] v)
	{
		static if (is(CC == immutable))
			return v.mapNull!(s => s.idup);
		else
			return v.mapNull!(s => s.dup);
	}

	void startArray()
	{
		if (compositeDepth > 0)
		{
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.startArray);
			compositeDepth++;
			return;
		}
		bufferStack ~= (FlatEvent[]).init;
		compositeDepth = 1;
	}

	void endArray()
	{
		import ae.utils.serialization.serialization : Array;
		if (compositeDepth > 1)
		{
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.endArray);
			compositeDepth--;
			return;
		}
		auto events = bufferStack[$ - 1];
		bufferStack = bufferStack[0 .. $ - 1];
		compositeDepth = cast(int) bufferStack.length;

		FlatArrayReplayReader reader = {events: events};
		sink.handle(Array!(typeof(reader))(reader));
	}

	void startObject()
	{
		if (compositeDepth > 0)
		{
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.startObject);
			compositeDepth++;
			return;
		}
		bufferStack ~= (FlatEvent[]).init;
		compositeDepth = 1;
	}

	void endObject()
	{
		import ae.utils.serialization.serialization : Map;
		if (compositeDepth > 1)
		{
			bufferStack[$ - 1] ~= FlatEvent(FlatEventType.endObject);
			compositeDepth--;
			return;
		}
		auto events = bufferStack[$ - 1];
		bufferStack = bufferStack[0 .. $ - 1];
		compositeDepth = cast(int) bufferStack.length;

		FlatObjectReplayReader reader = {events: events};
		sink.handle(Map!(typeof(reader))(reader));
	}

	void key(CC)(CC[] k)
	{
		bufferStack[$ - 1] ~= FlatEvent(FlatEventType.key, k.mapNull!(s => s.idup));
	}
}

/// Create a FlatToCallbackAdapter wrapping a callback-style sink.
auto flatToCallback(S)(S sink)
{
	return FlatToCallbackAdapter!S(sink);
}

// ===========================================================================
// Callback-to-Flat Adapter
// ===========================================================================

/// Converts callback protocol events to flat events.
/// Wraps a flat sink to present the callback protocol interface.
/// Null strings are kept, null arrays and AAs become empty.
struct CallbackToFlatAdapter(FlatSink)
{
	FlatSink sink;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap;

		static if (isProtocolNull!V)
			sink.handleNull();
		else static if (isProtocolBoolean!V)
			sink.handleBoolean(v.value);
		else static if (isProtocolNumeric!V)
		{
			sink.handleNumeric(v.text[]);
		}
		else static if (isProtocolString!V)
		{
			sink.handleString(v.text[]);
		}
		else static if (isProtocolArray!V)
		{
			sink.startArray();
			auto elementSink = CallbackToFlatAdapter!FlatSink(sink);
			v.reader(&elementSink);
			sink.endArray();
		}
		else static if (isProtocolMap!V)
		{
			sink.startObject();
			FieldAdapter!FlatSink fieldSink = {sink: sink};
			v.reader(&fieldSink);
			sink.endObject();
		}
		else
			static assert(false, "CallbackToFlatAdapter: unsupported type " ~ V.stringof);
	}

	static struct FieldAdapter(FS)
	{
		FS sink;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField, isProtocolNull,
				isProtocolBoolean, isProtocolNumeric, isProtocolString;

			static if (isProtocolField!V)
			{
				static struct NameSink
				{
					FS sink;
					void handle(VV)(VV vv)
					{
						import ae.utils.serialization.serialization : isProtocolString,
							isProtocolNull, isProtocolBoolean, isProtocolNumeric;
						static if (isProtocolString!VV)
						{
							sink.key(vv.text[]);
						}
						else static if (isProtocolNull!VV)
							sink.key("null");
						else static if (isProtocolBoolean!VV)
							sink.key(vv.value ? "true" : "false");
						else static if (isProtocolNumeric!VV)
						{
							sink.key(vv.text[]);
						}
						else
							static assert(false, "NameSink: unsupported key type " ~ VV.stringof);
					}
				}

				NameSink ns = {sink: sink};
				v.nameReader(&ns);

				auto valueSink = CallbackToFlatAdapter!FS(sink);
				v.valueReader(&valueSink);
			}
			else
				static assert(false, "FieldAdapter: expected Field, got " ~ V.stringof);
		}
	}
}

/// Create a CallbackToFlatAdapter wrapping a flat sink.
auto callbackToFlat(S)(S sink)
{
	return CallbackToFlatAdapter!S(sink);
}

// ===========================================================================
// Flat Event Collector (for testing)
// ===========================================================================

/// Collects flat events as strings for testing.
struct FlatEventCollector
{
	string[] events;

	void handleNull() { events ~= "null"; }
	void handleBoolean(bool v) { events ~= v ? "true" : "false"; }
	void handleNumeric(CC)(CC[] v) { events ~= "num:" ~ v.idup; }
	void handleString(CC)(CC[] v) { events ~= "str:" ~ v.idup; }
	void startArray() { events ~= "["; }
	void endArray() { events ~= "]"; }
	void startObject() { events ~= "{"; }
	void endObject() { events ~= "}"; }
	void key(CC)(CC[] k) { events ~= "key:" ~ k.idup; }
}

// ===========================================================================
// Replay helpers (module-level to avoid template nesting issues)
// ===========================================================================

private void replayValue(Sink)(FlatEvent[] events, ref size_t i, Sink sink)
{
	import ae.utils.serialization.serialization : Null, Boolean, Numeric,
		Array, Map, handleText;

	auto ev = events[i];
	i++;
	final switch (ev.type)
	{
	case FlatEventType.null_:
		sink.handle(Null());
		break;
	case FlatEventType.boolean:
		sink.handle(Boolean(ev.boolData));
		break;
	case FlatEventType.numeric:
		sink.handle(Numeric!(typeof(ev.strData))(ev.strData));
		break;
	case FlatEventType.string_:
		handleText(sink, ev.strData);
		break;
	case FlatEventType.startArray:
	{
		auto subEvents = collectUntilEnd(events, i, FlatEventType.endArray, FlatEventType.startArray);
		FlatArrayReplayReader reader = {events: subEvents};
		sink.handle(Array!(typeof(reader))(reader));
		break;
	}
	case FlatEventType.startObject:
	{
		auto subEvents = collectUntilEnd(events, i, FlatEventType.endObject, FlatEventType.startObject);
		FlatObjectReplayReader reader = {events: subEvents};
		sink.handle(Map!(typeof(reader))(reader));
		break;
	}
	case FlatEventType.endArray:
	case FlatEventType.endObject:
	case FlatEventType.key:
		assert(false, "Unexpected event in value position");
	}
}

private FlatEvent[] collectUntilEnd(FlatEvent[] events, ref size_t i, FlatEventType endType, FlatEventType startType)
{
	auto start = i;
	int depth = 1;
	while (depth > 0)
	{
		if (events[i].type == startType)
			depth++;
		else if (events[i].type == endType)
			depth--;
		if (depth > 0)
			i++;
	}
	auto result = events[start .. i];
	i++; // skip the end event
	return result;
}

private struct FlatArrayReplayReader
{
	FlatEvent[] events;

	void opCall(Sink)(Sink sink)
	{
		size_t i;
		while (i < events.length)
			replayValue(events, i, sink);
	}
}

private struct FlatObjectReplayReader
{
	FlatEvent[] events;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Field, DrainSink;

		size_t i;
		while (i < events.length)
		{
			enforce(events[i].type == FlatEventType.key);
			auto keyStr = events[i].strData;
			i++;

			FlatStringEmitter nameReader = {str: keyStr};
			bool valueRead;
			FlatValueReplayReader valueReader = {events: events, pos: &i, consumed: &valueRead};
			sink.handle(Field!(typeof(nameReader), typeof(valueReader))(nameReader, valueReader));
			if (!valueRead)
			{
				DrainSink ds;
				valueReader(&ds);
			}
		}
	}
}

private struct FlatStringEmitter
{
	const(char)[] str;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : String;
		sink.handle(String!(typeof(str))(str));
	}
}

private struct FlatValueReplayReader
{
	FlatEvent[] events;
	size_t* pos;
	bool* consumed;

	void opCall(Sink)(Sink sink)
	{
		assert(!*consumed);
		*consumed = true;
		replayValue(events, *pos, sink);
	}
}

// ===========================================================================
// Unit Tests
// ===========================================================================


debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.utils.serialization.serialization : isProtocolNumeric;

	static struct Sink
	{
		const(char)[] number, text;

		void handle(V)(V v)
		{
			static if (isProtocolNumeric!V)
				number = v.text;
			else
				text = v.text;
		}
	}

	Sink sink;
	auto adapter = FlatToCallbackAdapter!(Sink*)(&sink);
	{
		immutable(char)[2] number = "42";
		immutable(char)[2] text = "ok";
		adapter.handleNumeric(number[]);
		adapter.handleString(text[]);
	}
	assert(sink.number == "42" && GC.addrOf(sink.number.ptr) !is null);
	assert(sink.text == "ok" && GC.addrOf(sink.text.ptr) !is null);

	const(char)[] input = "p";
	auto empty = input[0 .. 0];
	adapter.handleNumeric(empty);
	adapter.handleString(empty);
	assert(sink.number !is null && sink.number.length == 0);
	assert(sink.text !is null && sink.text.length == 0);

	adapter.handleNumeric((const(char)[]).init);
	adapter.handleString((const(char)[]).init);
	assert(sink.number is null && sink.text is null);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	static struct Select
	{
		const(char)[] text;
		bool usedMutable;

		this(char[] text) { this.text = text; usedMutable = true; }
		this(const(char)[] text) { this.text = text; }
		@disable this(string text);
	}

	Select number, text;
	auto numeric = flatToCallback(deserializer(&number));
	auto string_ = flatToCallback(deserializer(&text));
	{
		char[2] digits = "42";
		const(char)[] input = digits[];
		char[2] letters = "ok";
		numeric.handleNumeric(input);
		string_.handleString(letters[]);
		digits[] = 'z';
		letters[] = 'z';
	}
	assert(number.text == "42" && !number.usedMutable);
	assert(text.text == "ok" && text.usedMutable);
	assert(GC.addrOf(number.text.ptr) !is null && GC.addrOf(text.text.ptr) !is null);
}

// Flat-to-Callback: simple struct
debug(ae_unittest) unittest
{
	static struct S { int x; string name; }

	S result;
	auto cbSink = deserializer(&result);
	auto adapter = flatToCallback(cbSink);

	adapter.startObject();
	adapter.key("x");
	adapter.handleNumeric("42");
	adapter.key("name");
	adapter.handleString("hello");
	adapter.endObject();

	assert(result.x == 42);
	assert(result.name == "hello");
}

// Flat-to-Callback: nested struct
debug(ae_unittest) unittest
{
	static struct Inner { int v; }
	static struct Outer { string name; Inner inner; int[] arr; }

	Outer result;
	auto cbSink = deserializer(&result);
	auto adapter = flatToCallback(cbSink);

	adapter.startObject();
	adapter.key("name");
	adapter.handleString("test");
	adapter.key("inner");
	adapter.startObject();
	adapter.key("v");
	adapter.handleNumeric("7");
	adapter.endObject();
	adapter.key("arr");
	adapter.startArray();
	adapter.handleNumeric("1");
	adapter.handleNumeric("2");
	adapter.handleNumeric("3");
	adapter.endArray();
	adapter.endObject();

	assert(result.name == "test");
	assert(result.inner.v == 7);
	assert(result.arr == [1, 2, 3]);
}

// Callback-to-Flat: struct -> flat events
debug(ae_unittest) unittest
{
	static struct S { int x; string name; }

	S original = S(42, "hello");
	FlatEventCollector collector;
	auto adapter = callbackToFlat(&collector);
	Serializer.Impl!Object.read(&adapter, original);

	assert(collector.events == [
		"{",
		"key:x", "num:42",
		"key:name", "str:hello",
		"}"
	], format("%s", collector.events));
}

// Callback-to-Flat: arrays
debug(ae_unittest) unittest
{
	FlatEventCollector collector;
	auto adapter = callbackToFlat(&collector);
	Serializer.Impl!Object.read(&adapter, [1, 2, 3]);

	assert(collector.events == [
		"[", "num:1", "num:2", "num:3", "]"
	]);
}

// Round-trip: Callback -> Flat -> Callback, and Callback -> Callback
// through FlatToCallbackAdapter
debug(ae_unittest) unittest
{
	static struct Inner { int x; string s; }
	static struct Rec { int x; Rec[] kids; Rec[string] m; string s; }
	static struct Outer
	{
		int a;
		string name;
		Inner inner;
		int[] arr;
		int[][] nested;
		string[][string] lists;
		string[string] strings;
		Rec rec;
	}

	Outer original;
	original.a = 42;
	original.name = "hello";
	original.inner.x = 7;
	original.inner.s = "world";
	original.arr = [1, 2, 3];
	original.nested = [[1], [], [2, 3]];
	original.lists = ["l": [null, ""], "e": []];
	original.strings = ["n": null, "e": ""];
	original.rec = Rec(1, [Rec(2, [Rec(3)])], ["k": Rec(4, null, null, "")], null);

	static void check(ref Outer result)
	{
		assert(result.a == 42);
		assert(result.name == "hello");
		assert(result.inner.x == 7);
		assert(result.inner.s == "world");
		assert(result.arr == [1, 2, 3]);
		assert(result.nested == [[1], [], [2, 3]]);
		assert(result.lists.length == 2 && result.lists["e"].length == 0);
		assert(result.lists["l"].length == 2);
		assert(result.lists["l"][0] is null);
		assert(result.lists["l"][1] == "" && result.lists["l"][1] !is null);
		assert(result.strings.length == 2);
		assert(result.strings["n"] is null);
		assert(result.strings["e"] == "" && result.strings["e"] !is null);
		assert(result.rec.x == 1 && result.rec.s is null);
		assert(result.rec.kids.length == 1 && result.rec.kids[0].x == 2);
		assert(result.rec.kids[0].kids.length == 1 && result.rec.kids[0].kids[0].x == 3);
		assert(result.rec.m.length == 1 && result.rec.m["k"].x == 4);
		assert(result.rec.m["k"].s == "" && result.rec.m["k"].s !is null);
	}

	{
		Outer result;
		auto flat2cb = flatToCallback(deserializer(&result));
		auto cb2flat = callbackToFlat(&flat2cb);
		Serializer.Impl!Object.read(&cb2flat, original);
		check(result);
	}

	{
		Outer result;
		auto flat2cb = flatToCallback(deserializer(&result));
		Serializer.Impl!Object.read(&flat2cb, original);
		check(result);
	}
}

// FlatToCallbackAdapter receives composite events into its own sink
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store : SerializedObject;

	SerializedObject!() so;
	auto flat = flatToCallback(&so);
	Serializer.Impl!Object.read(&flat, [1, 2]);
	assert(so.deserializeTo!(int[]) == [1, 2]);
}

debug(ae_unittest) unittest
{
	static struct Fields
	{
		string[][string] skipped;
		string[string][] nameOnly;
		string valueOnly;
		string kept;
		string after;
	}

	static void readInto(Sink)(Sink sink)
	{
		auto replay = flatToCallback(sink);
		auto writer = callbackToFlat(&replay);
		Serializer.Impl!Object.read(&writer, Fields(
			["nested": ["a"]], [["nested": "b"]], "v", "k", "a"));
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;

	static void readInto(Sink)(Sink sink)
	{
		auto replay = flatToCallback(sink);
		auto writer = callbackToFlat(&replay);
		Serializer.Impl!Object.read(&writer, tuple([["nested": "a"]], ["nested": ["b"]], "s"));
	}

	testElementSkipping!readInto();
}

debug(ae_unittest) unittest
{
	string result;
	auto flat = flatToCallback(deserializer(&result));
	auto callbacks = callbackToFlat(&flat);
	callbacks.handle(UntypedString!string("42"));
	assert(result == "42");

	import std.typecons : tuple;
	StringMarkerProbe probe;
	auto probeFlat = flatToCallback(&probe);
	auto probeCallbacks = callbackToFlat(&probeFlat);
	probeCallbacks.handle(UntypedString!string("42"));
	assert(probe.events == [tuple("42", false)]);
}

debug(ae_unittest) unittest
{
	string[string] result;
	auto adapter = flatToCallback(deserializer(&result));
	adapter.startObject();
	adapter.key("");
	adapter.handleString("");
	adapter.endObject();
	assert(result.keys[0] !is null);
	assert(result[""] !is null);

	string[] array;
	auto arrayAdapter = flatToCallback(deserializer(&array));
	arrayAdapter.startArray();
	arrayAdapter.handleString("");
	arrayAdapter.handleString(string.init);
	arrayAdapter.endArray();
	assert(array[0] !is null);
	assert(array[1] is null);
}

// The flat adapters keep null strings, but not null arrays and AAs.
debug(ae_unittest) unittest
{
	static struct S { string s; int[] a; int[string] m; string[] strings; }

	EventRecorder recorder;
	auto inner = flatToCallback(&recorder);
	auto outer = callbackToFlat(&inner);
	Serializer.Impl!Object.read(&outer, S(null, null, null, [null, ""]));
	assert(recorder.log == `{s=N"" a=[] m={} strings=[N"" "" ] } `, recorder.log);

	static void check(T)(T value, string expected)
	{
		EventRecorder recorder;
		auto flat = flatToCallback(&recorder);
		Serializer.Impl!Object.read(&flat, value);
		assert(recorder.log == expected, recorder.log);
	}

	check(string.init, `N"" `);
	check((int[]).init, "[] ");
	check((int[string]).init, "{} ");
	check([1, 2], "[1 2 ] ");
	check(["a": 1], "{a=1 } ");
	check([[1], [2, 3]], "[[1 ] [2 3 ] ] ");
	check(["a": ["b": 1]], "{a={b=1 } } ");
	check(["a": [1, 2]], "{a=[1 2 ] } ");
	check(S(null, null, null, [null, ""]), `{s=N"" a=[] m={} strings=[N"" "" ] } `);
	check(S("", [1], ["k": 2], null), `{s="" a=[1 ] m={k=2 } strings=[] } `);
	check([null, ""], `[N"" "" ] `);
}
