/**
 * Intermediary, abstract format for serialization.
 *
 * `SerializedObject` is a discriminated union that acts as both a
 * serialization sink and source. It can capture any structured data
 * tree (from a JSON parser, a D struct serializer, etc.) and replay
 * it into any other sink.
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

module ae.utils.serialization.store;

import std.conv;
import std.exception;
import std.format;
import std.traits;


// -----------------------------------------------------------------------
// Reader helpers for the source interface (module-level to avoid
// nested-struct context pointer issues with DMD templates)
// -----------------------------------------------------------------------

private struct SOArrayReader(SO)
{
	SO* self;

	void opCall(Sink)(Sink sink)
	{
		foreach (ref el; self._array)
			el.read(sink);
	}
}

private struct SOObjectReader(SO)
{
	SO* self;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Field;
		foreach (name; self._object.keyOrder)
		{
			SOStringReader!(SO.S) nr = {s: name};
			SOValueReader!SO vr = {p: &self._object.aa[name]};
			sink.handle(Field!(typeof(nr), typeof(vr))(nr, vr));
		}
	}
}

private struct SOStringReader(S)
{
	S s;
	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : String;
		sink.handle(String!(typeof(s))(s));
	}
}

private struct SOValueReader(SO)
{
	SO* p;
	void opCall(Sink)(Sink sink)
	{
		p.read(sink);
	}
}

// Provenance affects replay, but is not part of the captured value.
private struct StringProvenance
{
	bool untyped;

	bool opEquals(ref const StringProvenance) const pure nothrow @safe @nogc
	{
		return true;
	}

	size_t toHash() const pure nothrow @safe @nogc
	{
		return 0;
	}
}

// Whether an empty array or object stands for a null D value. (Strings carry
// this in their text.) Affects replay, but is not part of the captured value.
private struct NullProvenance
{
	bool isNull;

	bool opEquals(ref const NullProvenance) const pure nothrow @safe @nogc
	{
		return true;
	}

	size_t toHash() const pure nothrow @safe @nogc
	{
		return 0;
	}
}

/// A discriminated union type which can be used as both a serialization
/// sink and source. Similar to `std.json.JSONValue`.
///
/// Qualifier-compatible text may borrow its source backing storage. Keep that
/// storage valid while the object or replay results use it. Borrowed keys
/// must remain byte-stable while hashed.
///
/// Uses separate fields rather than a D `union` because the GC cannot
/// reliably scan union members that hold pointers (string, arrays, AAs).
struct SerializedObject(C = immutable(char))
{
	alias S = C[];

	enum Type
	{
		none,
		null_,
		boolean,
		numeric,
		string_,
		array,
		object,
	}

	Type type;

	// Separate fields (not a union) -- the GC must be able to see
	// all pointer-bearing fields so it can trace them properly.
	private bool _boolean;
	private StringProvenance _stringProvenance;
	private NullProvenance _nullProvenance;
	private S _numeric;
	private S _string;
	package SerializedObject[] _array;
	package OrderedAA _object;

	/// An AA that also remembers insertion order.
	///
	/// TODO: Replace with `OrderedMap!(S, SerializedObject)` from `ae.utils.aa`.
	/// Currently blocked by a DMD bug: `OrderedMap` is a template
	/// (`HashCollection!(S, SerializedObject, ...)`), and DMD tries to resolve
	/// all its template methods at instantiation time. Since `SerializedObject`
	/// contains the `OrderedMap` which contains `SerializedObject`, this creates
	/// a recursive template expansion cycle that triggers an internal compiler
	/// error. This non-template wrapper sidesteps the issue because its fields
	/// are concrete types (a built-in AA, which is an opaque pointer, and a
	/// dynamic array slice) with no template methods to eagerly expand.
	package struct OrderedAA
	{
		SerializedObject[S] aa;
		S[] keyOrder;

		ref SerializedObject opIndex(K)(K key)
			if (is(typeof(aa[key])))
		{
			return aa[key];
		}

		void opIndexAssign(SerializedObject value, S key)
		{
			if (key !in aa)
				keyOrder ~= key;
			aa[key] = value;
		}

		inout(SerializedObject)* opBinaryRight(string op : "in", K)(K key) inout
			if (op == "in")
		{
			return key in aa;
		}

		bool remove(S key)
		{
			auto removed = aa.remove(key);
			if (removed)
			{
				import std.algorithm : remove;
				keyOrder = keyOrder.remove!(k => k == key);
			}
			return removed;
		}

		void opAssign(typeof(null) _)
		{
			aa = null;
			keyOrder = null;
		}

		@property size_t length() const
		{
			return aa.length;
		}

		/// Iterate in insertion order.
		int opApply(scope int delegate(S key, ref SerializedObject value) dg)
		{
			foreach (key; keyOrder)
			{
				if (auto r = dg(key, aa[key]))
					return r;
			}
			return 0;
		}
	}

	// ===== Convenience constructors / assignment =====

	/// Null strings, arrays and AAs become empty values that remember being
	/// null, as with `from`.
	this(T)(T v)
		if (is(typeof(this = v)))
	{
		this = v;
	}

	void opAssign(T)(T v)
		if (isNumeric!T)
	{
		import ae.utils.text : numberToString;
		type = Type.numeric;
		_numeric = numberToString(v).to!S;
	}

	void opAssign(T)(T v)
		if (isSomeString!T)
	{
		import ae.utils.array : mapNull;
		type = Type.string_;
		static if (isSomeString!S)
			_string = v.mapNull!(to!S);
		else
			_string = v.to!S;
		_stringProvenance.untyped = false;
	}

	void opAssign(typeof(null) _)
	{
		type = Type.null_;
	}

	void opAssign(T)(T v)
		if (is(T == bool))
	{
		type = Type.boolean;
		_boolean = v;
	}

	void opAssign(T)(T v)
		if (is(T U : U[]) && !isSomeString!T)
	{
		type = Type.array;
		_nullProvenance.isNull = v is null;
		import std.range, std.array;
		import std.algorithm.iteration : map;
		_array = v.map!(e => SerializedObject!C(e)).array;
	}

	void opAssign(T)(T aa)
		if (is(T K : V[K], V) && isSomeString!K)
	{
		import ae.utils.array : mapNull;
		type = Type.object;
		_nullProvenance.isNull = aa is null;
		_object = null;
		foreach (k, ref v; aa)
		{
			static if (isSomeString!S)
				auto key = k.mapNull!(to!S);
			else
				auto key = k.to!S;
			_object[key] = SerializedObject!C(v);
		}
	}

	ref SerializedObject opIndex(size_t i)
	{
		enforce(type == Type.array, format("SerializedObject is %s, not array", type));
		enforce(i < _array.length, format("SerializedObject array index %d out of bounds (0..%d)", i, _array.length));
		return _array[i];
	}

	ref SerializedObject opIndex(S s)
	{
		enforce(type == Type.object, format("SerializedObject is %s, not object", type));
		return _object[s];
	}

	/// Remove a key from an object. Returns true if the key was present.
	bool remove(S key)
	{
		enforce(type == Type.object, format("SerializedObject is %s, not object", type));
		return _object.remove(key);
	}

	/// Check if an object contains a key.
	bool opBinaryRight(string op : "in")(S key) const
	{
		enforce(type == Type.object, format("SerializedObject is %s, not object", type));
		return (key in _object) !is null;
	}

	/// True when this object contains a value (type is not `none`).
	bool opCast(T : bool)() const { return type != Type.none; }

	/// Number of elements in an array, or entries in an object.
	@property size_t length() const
	{
		if (type == Type.array) return _array.length;
		if (type == Type.object) return _object.length;
		assert(false, format("SerializedObject is %s, not array or object", type));
	}

	void opAssign(SerializedObject[] v)
	{
		type = Type.array;
		_nullProvenance.isNull = v is null;
		_array = v;
	}

	/// True if this is an empty string, array or object which stands for a
	/// null D value. Does not include `Type.null_`.
	package @property bool isNullValue() const
	{
		switch (type)
		{
			case Type.string_: return !_stringProvenance.untyped && _string is null;
			// Storage is allocated by the first addition, and stays
			// allocated if all contents are later removed.
			case Type.array  : return _nullProvenance.isNull && _array is null;
			case Type.object : return _nullProvenance.isNull && _object.aa is null;
			default: return false;
		}
	}

	/// Serialize a D value into a SerializedObject.
	/// Null strings, arrays and AAs become empty values that remember being
	/// null; equality ignores this.
	static SerializedObject from(T)(auto ref T value)
	{
		import ae.utils.serialization.serialization : Serializer;
		SerializedObject result;
		Serializer.Impl!Object.read(&result, value);
		return result;
	}

	/// Deserialize this object into a D value.
	T deserializeTo(T)()
	{
		import ae.utils.serialization.serialization : deserializer;
		T result;
		this.read(deserializer(&result));
		return result;
	}

	// ===== Sink interface =====

	enum isSerializationSink = true;
	enum isSerializationSource = true;

	// Keep capture sinks independent of the event type so recursive reader
	// wrappers can reuse the same filter instantiations at each depth.
	private static struct ArraySink
	{
		SerializedObject[]* arr;

		void handle(U)(U u)
		{
			SerializedObject obj;
			obj.handle(u);
			*arr ~= obj;
		}
	}

	private static struct ObjectSink
	{
		OrderedAA* obj;

		void handle(U)(U u)
		{
			import ae.utils.serialization.serialization : isProtocolField;

			static if (isProtocolField!U)
			{
				StringSink nameSink;
				u.nameReader(&nameSink);
				SerializedObject value;
				u.valueReader(&value);
				(*obj)[nameSink.s] = value;
			}
			else
				static assert(false, "ObjectSink expects Field, got " ~ U.stringof);
		}
	}

	private static struct StringSink
	{
		S s;

		void handle(W)(W w)
		{
			import ae.utils.serialization.serialization : isProtocolString, retainText;

			static if (isProtocolString!W)
				s = retainText!S(w.text);
			else
				throw new Exception("String expected");
		}
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap,
			retainText, stringIsUntyped, isNullOf;

		static if (isProtocolNull!V)
		{
			assert(type == Type.none);
			type = Type.null_;
		}
		else static if (isProtocolBoolean!V)
		{
			assert(type == Type.none);
			type = Type.boolean;
			_boolean = v.value;
		}
		else static if (isProtocolNumeric!V)
		{
			assert(type == Type.none);
			type = Type.numeric;
			_numeric = retainText!S(v.text);
		}
		else static if (isProtocolString!V)
		{
			assert(type == Type.none);
			type = Type.string_;
			_string = retainText!S(v.text);
			_stringProvenance.untyped = stringIsUntyped!V;
		}
		else static if (isProtocolArray!V)
		{
			assert(type == Type.none);
			type = Type.array;
			_nullProvenance.isNull = isNullOf!V;
			v.reader(ArraySink(&_array));
		}
		else static if (isProtocolMap!V)
		{
			assert(type == Type.none);
			type = Type.object;
			_nullProvenance.isNull = isNullOf!V;
			v.reader(ObjectSink(&_object));
		}
		else
			static assert(false, "SerializedObject.handle: unsupported type " ~ V.stringof);
	}

	// ===== Source interface =====

	void read(Sink)(Sink sink)
	{
		readImpl(&this, sink);
	}

	static void readImpl(Sink)(SerializedObject* self, Sink sink)
	{
		import ae.utils.serialization.serialization : Null, Boolean, Numeric,
			UntypedString, Array, Map, EmptyReader, nullOf, handleText;

		final switch (self.type)
		{
			case Type.none:
				assert(false, "Uninitialized SerializedObject");
			case Type.numeric:
				sink.handle(Numeric!(typeof(self._numeric))(self._numeric));
				break;
			case Type.string_:
				if (self._stringProvenance.untyped)
					sink.handle(UntypedString!(typeof(self._string))(self._string));
				else
					handleText(sink, self._string);
				break;
			case Type.null_:
				sink.handle(Null());
				break;
			case Type.boolean:
				sink.handle(Boolean(self._boolean));
				break;
			case Type.array:
				if (self.isNullValue)
				{
					sink.handle(nullOf(Array!EmptyReader()));
					break;
				}
				SOArrayReader!(SerializedObject) ar = {self: self};
				sink.handle(Array!(typeof(ar))(ar));
				break;
			case Type.object:
				if (self.isNullValue)
				{
					sink.handle(nullOf(Map!EmptyReader()));
					break;
				}
				SOObjectReader!(SerializedObject) or_ = {self: self};
				sink.handle(Map!(typeof(or_))(or_));
				break;
		}
	}
}

// ==========================================================================
// Unit tests
// ==========================================================================


debug(ae_unittest) unittest
{
	SerializedObject!(immutable(char)) s1, s2;
	s1 = "aoeu";
	s1.read(&s2);
	assert(s2.type == s2.Type.string_);
	assert(s2._string == "aoeu");
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable(char));

	{
		SO s;
		s = null;
		assert(s.type == SO.Type.null_);
		SO s2;
		s.read(&s2);
		assert(s2.type == SO.Type.null_);
	}
	{
		SO s;
		s = true;
		assert(s.type == SO.Type.boolean);
		SO s2;
		s.read(&s2);
		assert(s2.type == SO.Type.boolean);
		assert(s2._boolean == true);
	}
	{
		SO s;
		s = 42;
		assert(s.type == SO.Type.numeric);
		SO s2;
		s.read(&s2);
		assert(s2.type == SO.Type.numeric);
		assert(s2._numeric == "42");
	}
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : testFieldSkipping;
	alias SO = SerializedObject!();

	static void readInto(Sink)(Sink sink)
	{
		SO source;
		source.type = SO.Type.object;
		source._object["skipped"] = SO([SO(1)]);
		source._object["nameOnly"] = SO(["nested": SO(2)]);
		source._object["valueOnly"] = SO("v");
		source._object["kept"] = SO("k");
		source._object["after"] = SO("a");
		source.read(sink);
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : testElementSkipping;
	alias SO = SerializedObject!();

	static void readInto(Sink)(Sink sink)
	{
		SO source;
		source = [SO([SO(1)]), SO(["nested": SO(2)]), SO("s")];
		source.read(sink);
	}

	testElementSkipping!readInto();
}

// Full round-trip: D struct -> Serializer -> SerializedObject -> Deserializer -> D struct
debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization;

	static struct Inner
	{
		int x;
		string s;
	}

	static struct Outer
	{
		int a;
		string name;
		Inner inner;
	}

	Outer original;
	original.a = 42;
	original.name = "hello";
	original.inner.x = 7;
	original.inner.s = "world";

	alias SO = SerializedObject!(immutable(char));
	SO store;
	Serializer.Impl!Object.read(&store, original);
	assert(store.type == SO.Type.object);

	Outer result;
	auto sink = deserializer(&result);
	store.read(sink);

	assert(result.a == 42);
	assert(result.name == "hello");
	assert(result.inner.x == 7);
	assert(result.inner.s == "world");
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.utils.serialization.serialization;

	static struct Source { int n; char c; }
	static struct Destination { int n; const(char)[] c; }

	SerializedObject!(const(char)) s;
	Serializer.Impl!Object.read(&s, Source(42, 'x'));

	auto storedNumber = s._object["n"]._numeric;
	auto storedCharacter = s._object["c"]._string;
	assert(GC.addrOf(storedNumber.ptr) !is null);
	assert(GC.addrOf(storedCharacter.ptr) !is null);
	assert(storedNumber == "42");
	assert(storedCharacter == "x");

	Destination d;
	Serializer.Impl!Object.read(deserializer(&d), s);
	assert(GC.addrOf(d.c.ptr) !is null);
	assert(d.n == 42);
	assert(d.c == "x");
	assert(d.c.ptr is storedCharacter.ptr);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization;

	static struct S { int[] arr; }

	S original;
	original.arr = [1, 2, 3];

	alias SO = SerializedObject!(immutable(char));
	SO store;
	Serializer.Impl!Object.read(&store, original);

	S result;
	auto sink = deserializer(&result);
	store.read(sink);

	assert(result.arr == [1, 2, 3]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization;

	static struct S { string[string] map; }

	S original;
	original.map = ["key1": "val1", "key2": "val2"];

	alias SO = SerializedObject!(immutable(char));
	SO store;
	Serializer.Impl!Object.read(&store, original);

	S result;
	auto sink = deserializer(&result);
	store.read(sink);

	assert(result.map == ["key1": "val1", "key2": "val2"]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization;

	static struct A { int x; }
	static struct B { A a; string name; }
	static struct C_ { B b; int[] nums; }

	C_ original;
	original.b.a.x = 99;
	original.b.name = "deep";
	original.nums = [10, 20];

	alias SO = SerializedObject!(immutable(char));
	SO store;
	Serializer.Impl!Object.read(&store, original);

	C_ result;
	auto sink = deserializer(&result);
	store.read(sink);

	assert(result.b.a.x == 99);
	assert(result.b.name == "deep");
	assert(result.nums == [10, 20]);
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;
	import ae.utils.serialization.csv : parseCsv;
	import ae.utils.serialization.serialization : StringMarkerProbe, UntypedString;
	import ae.utils.serialization.sini : parseSiniString;
	import ae.utils.serialization.xml : parseXml;

	alias SO = SerializedObject!(immutable(char));
	SO object;
	object.handle(UntypedString!string("42"));
	assert(object.type == SO.Type.string_);

	StringMarkerProbe probe;
	object.read(&probe);
	assert(probe.events == [tuple("42", true)]);

	auto typed = SO("42");
	assert(object == typed);
	assert(object != SO("43"));
	assert(object != SO(42));
	assert([object] == [typed]);
	assert(["count": object] == ["count": typed]);
	assert(SO([object]) == SO([typed]));
	assert(SO(["count": object]) == SO(["count": typed]));
	assert(hashOf(object) == hashOf(typed));
	assert(hashOf(SO([object])) == hashOf(SO([typed])));
	assert(hashOf(SO(["count": object])) == hashOf(SO(["count": typed])));
	auto keyed = [object: "found"];
	assert(keyed[typed] == "found");
	assert(parseCsv!(SO[])("count\n42\n")[0]["count"] == typed);
	assert(parseXml!SO("<count>42</count>") == typed);
	assert(parseSiniString!SO("count=42")["count"] == typed);

	object = "42";
	probe = StringMarkerProbe.init;
	object.read(&probe);
	assert(probe.events == [tuple("42", false)]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : String, UntypedString;

	SerializedObject!() number, flag, typed;
	number.handle(UntypedString!string("42"));
	flag.handle(UntypedString!string("true"));
	typed.handle(String!string("42"));
	assert(number.type == number.Type.string_);
	assert(number.deserializeTo!int == 42);
	assert(flag.deserializeTo!bool);
	auto typedError = collectException(typed.deserializeTo!int);
	assert(typedError && typedError.msg == "Can't parse int from string");

	number = "42";
	auto assignedError = collectException(number.deserializeTo!int);
	assert(assignedError && assignedError.msg == "Can't parse int from string");
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : Field, Map, Numeric, String;

	import core.memory : GC;
	alias SO = SerializedObject!(const char);
	char[2] digits = "42";
	SO text, number, object;
	text.handle(String!(char[2])(digits));
	number.handle(Numeric!(char[2])(digits));
	assert(text._string == "42");
	assert(number._numeric == "42");
	assert(GC.addrOf(text._string.ptr) !is null && GC.addrOf(number._numeric.ptr) !is null);

	static struct ObjectReader
	{
		void opCall(Sink)(Sink sink)
		{
			SOStringReader!(char[3]) name = {s: "key"};
			SOStringReader!string value = {s: "value"};
			sink.handle(Field!(typeof(name), typeof(value))(name, value));
		}
	}

	object.handle(Map!ObjectReader.init);
	assert(object["key"]._string == "value");
	assert(GC.addrOf(object._object.keyOrder[0].ptr) !is null);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;
	import std.format : format;

	alias SO = SerializedObject!(const char);
	const(char)[] input = `{"":""}`.dup;
	auto object = jsonParse!SO(input);
	assert(object.type == SO.Type.object && object._object.keyOrder.length == 1);
	auto key = object._object.keyOrder[0];
	auto value = object[key];
	assert(key.length == 0 && value.type == SO.Type.string_ && value._string.length == 0);
	assert(key !is null && value._string !is null,
		format!"SerializedObject empty slices: key is null = %s, value is null = %s"(
			key is null, value._string is null));
}

debug(ae_unittest) unittest
{
	import std.format : format;

	alias SO = SerializedObject!(immutable char);
	const(char)[] empty = "x".dup[0 .. 0];
	assert(empty !is null);
	SO text = empty;
	auto parsed = text.deserializeTo!string;
	SO object = [empty: 1];
	auto key = object._object.keyOrder[0];
	assert(parsed.length == 0 && key.length == 0);
	assert(parsed !is null && key !is null,
		format!"Assignment produced null text = %s, null key = %s"(parsed is null, key is null));
	assert(object[""].deserializeTo!int == 1);
	auto nullText = SO(string.init);
	assert(nullText.type == SO.Type.string_ && nullText._string is null);

	SerializedObject!(const(ubyte)) bytes;
	assertThrown!ConvException(bytes.opAssign(string.init));
	assertThrown!ConvException(bytes.opAssign([string.init: "[]"]));
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.utils.serialization.json : jsonParse;

	const(char)[] objectInput = `{"key":"value","number":42}`.dup;
	alias SO = SerializedObject!(const(char));
	auto tree = jsonParse!SO(objectInput);
	auto block = GC.addrOf(objectInput.ptr);
	assert(GC.addrOf(tree._object.aa.keys[0].ptr) is block);
	assert(tree._object["key"]._string == "value");
	assert(GC.addrOf(tree._object["key"]._string.ptr) is block);
	assert(tree._object["number"]._numeric == "42");
	assert(GC.addrOf(tree._object["number"]._numeric.ptr) is block);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	alias SO = SerializedObject!(const char);
	auto retained = SO.from(42);
	assert(retained._numeric == "42");
	assert(GC.addrOf(retained._numeric.ptr) !is null);
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable char);

	assert(SO([1, 2]).deserializeTo!(int[]) == [1, 2]);

	SO assigned;
	assigned = [1, 2];
	assert(assigned.deserializeTo!(int[]) == [1, 2]);

	assert(SO(["a": [1, 2]]).deserializeTo!(int[][string]) == ["a": [1, 2]]);

	auto empty = SO((new int[1])[0 .. 0]);
	assert(empty.type == SO.Type.array && empty.length == 0);
}

// Null values remember being null, but compare equal to empty ones.
debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;
	import ae.utils.serialization.serialization : recordEvents;

	alias SO = SerializedObject!(immutable char);

	static void check(T)(T nullValue, T emptyValue)
	{
		auto a = SO.from(nullValue), b = SO.from(emptyValue);
		assert(recordEvents(a) != recordEvents(b));
		assert(a == b);
		assert(hashOf(a) == hashOf(b));
	}

	int[string] emptyMap = ["k": 1];
	emptyMap.remove("k");
	check(string.init, "");
	check((int[]).init, (new int[1])[0 .. 0]);
	check((int[string]).init, emptyMap);
	assert(SO.from(string.init) == SO(""));
}

// Assigning is the same as SO.from.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : recordEvents;

	alias SO = SerializedObject!(immutable char);

	static void check(T)(T value, string expected)
	{
		auto from = SO.from(value);
		assert(recordEvents(from) == expected, recordEvents(from));
		auto constructed = SO(value);
		assert(recordEvents(constructed) == expected, recordEvents(constructed));
		SO assigned;
		assigned = value;
		assert(recordEvents(assigned) == expected, recordEvents(assigned));
	}

	int[string] emptyMap = ["k": 1];
	emptyMap.remove("k");

	check(string.init, `N"" `);
	check("", `"" `);
	check((int[]).init, "N[] ");
	check((new int[1])[0 .. 0], "[] ");
	check((SO[]).init, "N[] ");
	check((new SO[1])[0 .. 0], "[] ");
	check((int[string]).init, "N{} ");
	check(emptyMap, "{} ");
}

// Assigning a non-null value clears the mark.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : recordEvents;

	alias SO = SerializedObject!(immutable char);

	static void check(T)(T nullValue, T emptyValue, string expected)
	{
		auto object = SO.from(nullValue);
		object = emptyValue;
		assert(recordEvents(object) == expected, recordEvents(object));
	}

	int[string] emptyMap = ["k": 1];
	emptyMap.remove("k");

	check((int[]).init, (new int[1])[0 .. 0], "[] ");
	check((SO[]).init, (new SO[1])[0 .. 0], "[] ");
	check((int[string]).init, emptyMap, "{} ");
}

// A null value which had contents is just empty.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.serialization : recordEvents;

	alias SO = SerializedObject!(immutable char);

	auto array = SO.from((int[]).init);
	array._array ~= SO(1);
	array._array = array._array[0 .. 0];
	assert(recordEvents(array) == "[] ", recordEvents(array));

	auto object = SO.from((int[string]).init);
	object._object["k"] = SO(1);
	object._object.remove("k");
	assert(recordEvents(object) == "{} ", recordEvents(object));
}

// Null values in CTFE.
debug(ae_unittest) unittest
{
	alias SO = SerializedObject!(immutable char);

	static assert(SO.from((int[]).init).deserializeTo!(int[]) is null);
	static assert(SO.from(string.init).deserializeTo!string is null);
	static assert(SO.from("").deserializeTo!string !is null);
	static assert(() { return SO.from((int[string]).init).deserializeTo!(int[string]) is null; }());
}
