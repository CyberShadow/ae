/**
 * Type serializer and deserializer.
 *
 * Defines a source/sink protocol for format-agnostic serialization.
 * A source pushes structured data events (null, boolean, numeric,
 * string, array, object) into a sink. Any source can connect to any
 * sink, enabling composable serialization paths:
 *
 * $(UL
 *   $(LI `Serializer`  — source that walks a D type and emits events)
 *   $(LI `Deserializer` — sink factory that receives events and builds a D type)
 *   $(LI `JsonParser`   — source that parses JSON text (in `ae.utils.serialization.json`))
 *   $(LI `JsonWriter`   — sink that writes JSON text (in `ae.utils.serialization.json`))
 *   $(LI `SerializedObject` — both source and sink; in-memory tree (in `ae.utils.serialization.store`))
 * )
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

module ae.utils.serialization.serialization;

import std.conv;
import std.format;
import std.traits;
import std.typecons;

import core.lifetime : copyEmplace;

import ae.utils.meta : rangeTuple;
import ae.utils.text;
import ae.utils.textout : StaticBuf;

// ---------------------------------------------------------------------------
// Generic serialization UDAs
// ---------------------------------------------------------------------------

/// Rename a field in serialized form.
struct SerializedName { string name; }

/// Skip serializing this field if it has the same value as in the struct's .init.
/// Values are compared structurally (see `isSameValue`), so e.g. equal strings
/// or arrays in different storage are the same value.
enum Optional;

/// Fail deserialization if this field is absent from the input.
enum Required;

/// On a struct type: silently skip unknown fields during deserialization.
enum IgnoreUnknown;

/// Exclude this field from serialization entirely.
enum Exclude;

/// Mark a struct field to receive positional (unnamed) values.
/// During deserialization from a Map, the empty-string key ("") is
/// routed to this field. Formats like SDL and XML use positional values
/// for tag values / text content.
enum Positional;

/// Additional name accepted during deserialization (not used for serialization).
/// Allows a single struct field to match multiple source names — e.g.,
/// "dependencies" from JSON and "dependency" from SDL.
struct SerializedAlias { string name; }

/// Mark a `SerializedObject[string]` field to collect unknown fields during
/// deserialization. During serialization, entries are emitted as top-level
/// fields alongside regular struct fields.
enum Extras;

/// Check whether symbol `D` has a UDA of type `Attr`.
template hasUDA(Attr, alias D)
{
	enum bool hasUDA = {
		bool result = false;
		foreach (a; __traits(getAttributes, D))
		{
			static if (is(typeof(a) == Attr))
				result = true;
			else static if (is(a == Attr))
				result = true;
		}
		return result;
	}();
}

/// Retrieve the value of a UDA of type `Attr` attached to symbol `D`.
template getUDA(Attr, alias D)
{
	enum Attr getUDA = {
		foreach (a; __traits(getAttributes, D))
		{
			static if (is(typeof(a) == Attr))
				return a;
		}
		assert(false);
	}();
}

/// Whether `a` and `b` are the same value, for the purposes of `Optional`.
/// Enums, `Nullable`, arrays, associative arrays and structs are compared
/// structurally: the storage of equal contents, struct padding and the payload
/// of a null `Nullable` do not matter. Null and empty arrays differ.
/// `opEquals` is not called on values.
/// Everything else is compared with `isIdentical`: floating-point values
/// bitwise (NaN is the same as itself, -0.0 differs from 0.0), and pointers,
/// classes, delegates, unions and structs with overlapping fields
/// deliberately by identity.
private bool isSameValue(T)(auto ref T a, auto ref T b)
{
	static if (is(T == enum))
		return isSameValue(cast(OriginalType!T) a, cast(OriginalType!T) b);
	else static if (is(Unqual!T == Nullable!V, V))
	{
		if (a.isNull || b.isNull)
			return a.isNull == b.isNull;
		return isSameValue(a.get, b.get);
	}
	else static if (isDynamicArray!T || isStaticArray!T)
	{
		static if (isDynamicArray!T)
			if ((a is null) != (b is null) || a.length != b.length)
				return false;
		static if (is(Unqual!(typeof(a[0])) == void))
		{
			static if (isStaticArray!T)
				return a[] == b[]; // bytes
			else
				return a is b;
		}
		else
		{
			foreach (i; 0 .. a.length)
				if (!isSameValue(a[i], b[i]))
					return false;
			return true;
		}
	}
	else static if (isAssociativeArray!T)
	{
		if ((a is null) != (b is null) || a.length != b.length)
			return false;
		foreach (ref key, ref value; a)
		{
			auto other = key in b;
			if (!other || !isSameValue(value, *other))
				return false;
		}
		return true;
	}
	else
	{
		static if (is(T == struct))
			enum isStructural = !hasOverlappingFields!T;
		else
			enum isStructural = false;

		static if (isStructural)
		{
			foreach (i, ref field; a.tupleof)
				if (!isSameValue(field, b.tupleof[i]))
					return false;
			return true;
		}
		else
		{
			import ae.utils.array : isIdentical;
			return isIdentical(a, b);
		}
	}
}

/// Whether any two fields of the struct `T` share storage (e.g. anonymous unions).
private template hasOverlappingFields(T)
{
	enum bool hasOverlappingFields = {
		bool result = false;
		static foreach (i; 0 .. T.tupleof.length)
			static foreach (j; 0 .. i)
				if (T.tupleof[i].offsetof < T.tupleof[j].offsetof + T.tupleof[j].sizeof &&
					T.tupleof[j].offsetof < T.tupleof[i].offsetof + T.tupleof[i].sizeof)
					result = true;
		return result;
	}();
}

/// Detect if a type is an extras-collecting type (has a JSONFragment[string]-like _data member).
private template isExtrasType(T)
{
	static if (is(T == struct) && is(typeof(T._data) : V[string], V))
		enum isExtrasType = true;
	else
		enum isExtrasType = false;
}

/// Find the index of the @Extras field in a struct, or -1 if none.
/// Detects both the @Extras UDA and the JSONExtras type pattern.
template extrasIndex(T)
{
	enum int extrasIndex = compute();
	static int compute()
	{
		int result = -1;
		static foreach (i; 0 .. T.tupleof.length)
			static if (hasUDA!(Extras, T.tupleof[i]) || isExtrasType!(typeof(T.tupleof[i])))
				result = cast(int) i;
		return result;
	}
}

/// Check if a field is marked as non-serialized via the NonSerialized mixin pattern.
/// The NonSerialized mixin generates a `fieldName_nonSerialized` enum member.
template isNonSerialized(T, string member)
{
	enum bool isNonSerialized = __traits(hasMember, T, member ~ "_nonSerialized");
}

/// Detect struct types that behave like associative arrays (have .keys, .values, and
/// support foreach with key-value pairs). Used for types like OrderedMap.
template isMapLike(T)
{
	enum isMapLike = is(T == struct) && !is(T V : V[K], K) && is(typeof(T.init.keys)) && is(typeof(T.init.values));
}

/// Get the serialized name for a field: use @SerializedName if present, else the D identifier.
template getSerializedName(T, string dFieldName)
{
	static if (hasUDA!(SerializedName, __traits(getMember, T, dFieldName)))
		enum getSerializedName = getUDA!(SerializedName, __traits(getMember, T, dFieldName)).name;
	else
		enum getSerializedName = dFieldName;
}

// ---------------------------------------------------------------------------
// Protocol value types
// ---------------------------------------------------------------------------

/// Protocol value types for the unified `handle(V)` sink method.
/// Every sink implements a single `void handle(V)(V v)` and dispatches
/// on V using `static if`. Sources emit these types via `sink.handle(...)`.

/// Reader rules:
/// R1. Invoke readers synchronously inside the handle call that delivers
/// them. Do not retain readers or invoke them after that call.
/// R2. Invoke each reader at most once. Cursor-based sources assert this.
/// R3. Read the name before the value when reading both parts of a field.
/// Reading the value first gives up the name. Cursor-based sources assert
/// on a subsequent name read.
/// R4. After handle returns normally, the source consumes exactly one
/// value, skipping any unread parts. If handle throws, the source state
/// is unspecified.
/// R5. A filter forwarding a wrapper reader calls the wrapped reader
/// only inside the wrapper's invocation. A filter can also read eagerly
/// inside its own handle call.

/// The absence of a value: a null pointer, an empty `Nullable`, or a null in
/// a parsed document. Null D strings, arrays and associative arrays are
/// values, and use `NullOf`.
struct Null {}

/// Wraps an empty string, array or map event, to say that it stands for a
/// null D value. Sinks which don't look for the wrapper see the empty event.
/// A wrapped string event must be a `String` with null text:
/// `SerializedObject` and the flat adapters recognise null strings by their
/// text. An `UntypedString` never counts as null, and `SerializedObject`
/// drops the mark on it.
struct NullOf(Event)
{
	Event event;
	alias event this;

	// DMD before 2.097 does not look through `alias this` in `is(V : Array!R, R)`.
	enum isProtocolString = .isProtocolString!Event;
	enum isProtocolArray = .isProtocolArray!Event; /// ditto
	enum isProtocolMap = .isProtocolMap!Event; /// ditto
}

/// ditto
NullOf!Event nullOf(Event)(Event event)
{
	return NullOf!Event(event);
}

/// Reader of empty containers.
struct EmptyReader
{
	void opCall(Sink)(Sink sink) {}
}

/// Emit `text` as a string event, wrapped in `NullOf` if it is null.
package void handleText(Sink, C)(Sink sink, C[] text)
{
	if (text is null)
		sink.handle(nullOf(String!(C[])(text)));
	else
		sink.handle(String!(C[])(text));
}

struct Boolean { bool value; }
struct Numeric(S) { S text; }

/// UTF-8 scalar text with storage owned by the value.
/// Slices borrow the value's storage. Consume slices of temporaries within
/// the same expression. Enable -preview=dip1000 for lifetime checks in @safe code.
struct InlineText(size_t capacity, C = char) if (is(C == char) || is(C == const(char)))
{
	private StaticBuf!(char, capacity) storage;

	this(const(char)[] text)
	{
		storage.put(text);
	}

	/// View the initialized bytes with character qualifier C.
	C[] opSlice() return
	{
		return storage.buf[0 .. storage.pos];
	}

	/// View the initialized bytes of a const value.
	const(char)[] opSlice() const return
	{
		return storage.buf[0 .. storage.pos];
	}
}

/// A native number whose text is formatted into an inline value on demand.
/// Floating-point values must be finite.
struct NativeNumeric(N) if (isIntegral!N || isFloatingPoint!N)
{
	N value;
	enum isProtocolNumeric = true;

	@property auto text() const
	{
		static if (isIntegral!N)
		{
			InlineText!(decimalSize!N, const(char)) result;
			auto digits = toDec(value, result.storage.buf);
			// toDec right-aligns the digits. Move them to the front.
			foreach (i; 0 .. digits.length)
				result.storage.buf[i] = digits[i];
			result.storage.pos = digits.length;
		}
		else
		{
			InlineText!(66, const(char)) result;
			putFP(result.storage, value);
			foreach (c; result.storage.buf[0 .. result.storage.pos])
				if (c == '.' || c == 'e' || c == 'E')
					return result;
			result.storage.put('.');
			result.storage.put('0');
		}
		return result;
	}
}

struct String(S) { S text; }

/// Scalar text from a format that does not identify scalar kinds.
struct UntypedString(S)
{
	S text;
	enum isProtocolString = true;
	enum untyped = true;
}
struct Array(Reader) { Reader reader; }
struct Map(Reader) { Reader reader; }
struct Field(NR, VR) { NR nameReader; VR valueReader; }

// ---------------------------------------------------------------------------
// Protocol concept templates (Design by Introspection)
// ---------------------------------------------------------------------------

/// True if V is a null protocol value.
enum bool isProtocolNull(V) = is(V == Null);

/// True if V is an empty string, array or map event standing for a null D value.
enum bool isNullOf(V) = is(V == NullOf!Event, Event);

/// True if V is a boolean protocol value.
/// Required: `.value` of type `bool`.
enum bool isProtocolBoolean(V) = is(V == Boolean) || isCustomProtocolBoolean!V;

private template isCustomProtocolBoolean(V)
{
	static if (is(typeof(V.init.value) : bool) && __traits(hasMember, V, "isProtocolBoolean"))
		enum bool isCustomProtocolBoolean = V.isProtocolBoolean;
	else
		enum bool isCustomProtocolBoolean = false;
}

// Character arrays preserve the distinction between null and present-empty.
private enum isCharArray(S) = isSomeString!S || (isStaticArray!S && isSomeString!(typeof(S.init[])));
private enum isInlineBuffer(S) = is(S : InlineText!(N, C), size_t N, C);
private enum isProtocolText(S) = isCharArray!S || isInlineBuffer!S;

private alias TextView(S) = typeof(S.init[]);

private enum isAggregate(T) = is(T == struct) || is(T == class) || is(T == union);

// std.conv can initialize struct fields directly from one argument.
// Require an explicit constructor for aggregate targets in the default sink.
private enum acceptsAggregateText(T, S) =
	isAggregate!T && is(typeof(to!T(TextView!S.init)))
	&& is(typeof((TextView!S text) { T value = void; value.__ctor(text); }));

// Static arrays can be initialized from null, but it fails at run time.
private enum acceptsNull(T) = !isStaticArray!T && is(typeof({T tv = null;}));

private enum isNumericDestination(T) = isNumeric!T && !is(T == enum);

package T retainText(T, S)(S text) if (!isProtocolText!S)
{
	return to!T(text);
}

package T retainText(T, S)(S text) if (isProtocolText!S)
{
	import ae.utils.array : mapNull;
	auto view = text[];
	static if (!isDynamicArray!S && ((isDynamicArray!T && is(typeof(view) : T)) || isAggregate!T))
	{
		static if (is(typeof(view[0]) == immutable))
			view = view.mapNull!(s => s.idup);
		else
			view = view.mapNull!(s => s.dup);
	}
	static if (isSomeString!T && !is(T == enum))
		return view.mapNull!(s => to!T(s));
	else
	{
		static if (isFloatingPoint!T && !is(T == enum))
		{
			import ae.utils.text.jsonnumber : jsonNumberError, parseJsonFloat;
			if (jsonNumberError(view) is null)
				return parseJsonFloat!T(view);
		}
		return to!T(view);
	}
}

/// True if V is a numeric protocol value.
/// Required: `.text` is character text in a slice, static array or InlineText.
/// Slice text stays valid as long as the source backing storage does.
/// Sources must carry scratch text by value in a static array or InlineText.
/// Optional: integral or floating-point `.value` holding the native number.
template isProtocolNumeric(V)
{
	static if (is(V : Numeric!S, S))
		enum bool isProtocolNumeric = isProtocolText!S;
	else static if (__traits(hasMember, V, "isProtocolNumeric") && is(typeof(V.init.text) S) && isProtocolText!S)
		enum bool isProtocolNumeric = V.isProtocolNumeric;
	else
		enum bool isProtocolNumeric = false;
}

/// True if V is a string protocol value.
/// Required: `.text` follows the same storage contract as numeric text.
/// Optional: `untyped = true` permits numeric and bool destinations.
template isProtocolString(V)
{
	static if (is(V : String!S, S))
		enum bool isProtocolString = isProtocolText!S;
	else static if (__traits(hasMember, V, "isProtocolString") && is(typeof(V.init.text) S) && isProtocolText!S)
		enum bool isProtocolString = V.isProtocolString;
	else
		enum bool isProtocolString = false;
}

/// True if V is an array protocol value.
/// Required: `.reader` callable as `v.reader(&sink)`.
enum bool isProtocolArray(V) = is(V : Array!R, R) || isCustomProtocolArray!V;

private template isCustomProtocolArray(V)
{
	static if (__traits(hasMember, V, "reader") && __traits(hasMember, V, "isProtocolArray"))
		enum bool isCustomProtocolArray = V.isProtocolArray;
	else
		enum bool isCustomProtocolArray = false;
}

/// True if V is a map protocol value.
/// Required: `.reader` callable as `v.reader(&sink)`.
/// Optional properties (checked via mapAllowRepeatedKeys, mapAllowBlankKeys):
///   - `allowRepeatedKeys` (default: false)
///   - `allowBlankKeys` (default: false)
enum bool isProtocolMap(V) = is(V : Map!R, R) || isCustomProtocolMap!V;

private template isCustomProtocolMap(V)
{
	static if (__traits(hasMember, V, "reader") && __traits(hasMember, V, "isProtocolMap"))
		enum bool isCustomProtocolMap = V.isProtocolMap;
	else
		enum bool isCustomProtocolMap = false;
}

/// True if V is a field protocol value.
/// Required: `.nameReader`, `.valueReader` callables.
enum bool isProtocolField(V) = is(V : Field!(NR, VR), NR, VR) || isCustomProtocolField!V;

private template isCustomProtocolField(V)
{
	static if (__traits(hasMember, V, "nameReader") && __traits(hasMember, V, "valueReader")
		&& __traits(hasMember, V, "isProtocolField"))
		enum bool isCustomProtocolField = V.isProtocolField;
	else
		enum bool isCustomProtocolField = false;
}

// ---------------------------------------------------------------------------
// Property accessor templates
// ---------------------------------------------------------------------------

/// Whether a string protocol value represents an untyped scalar.
template stringIsUntyped(V)
{
	static if (isProtocolString!V && __traits(hasMember, V, "untyped"))
		enum bool stringIsUntyped = V.untyped;
	else
		enum bool stringIsUntyped = false;
}

/// Whether a map protocol value allows repeated keys (e.g., SDL repeated tags).
template mapAllowRepeatedKeys(V)
{
	static if (__traits(hasMember, V, "allowRepeatedKeys"))
		enum bool mapAllowRepeatedKeys = V.allowRepeatedKeys;
	else
		enum bool mapAllowRepeatedKeys = false;
}

/// Whether a map protocol value allows blank (empty-string) keys for positional values.
template mapAllowBlankKeys(V)
{
	static if (__traits(hasMember, V, "allowBlankKeys"))
		enum bool mapAllowBlankKeys = V.allowBlankKeys;
	else
		enum bool mapAllowBlankKeys = false;
}

/// Extract the text type from a Numeric or String protocol value.
template ProtocolTextType(V) if (isProtocolNumeric!V || isProtocolString!V)
{
	static if (is(V : Numeric!S, S) || is(V : String!S, S))
		alias ProtocolTextType = S;
	else
		alias ProtocolTextType = typeof(V.init.text);
}

// ---------------------------------------------------------------------------
// Rewrap helpers for filters
// ---------------------------------------------------------------------------

/// Construct an array protocol value with the same properties as the original,
/// but with a different reader.
auto rewrapArray(OrigArray, NewReader)(OrigArray orig, NewReader newReader)
{
	static if (isNullOf!OrigArray)
		return nullOf(rewrapArray(orig.event, newReader));
	else static if (is(OrigArray : Array!R, R))
		return Array!NewReader(newReader);
	else
	{
		static struct RewrappedArray
		{
			enum isProtocolArray = true;
			NewReader reader;
		}
		return RewrappedArray(newReader);
	}
}

/// Construct a map protocol value with the same properties as the original,
/// but with a different reader.
auto rewrapMap(OrigMap, NewReader)(OrigMap orig, NewReader newReader)
{
	static if (isNullOf!OrigMap)
		return nullOf(rewrapMap(orig.event, newReader));
	else static if (is(OrigMap : Map!R, R))
		return Map!NewReader(newReader);
	else
	{
		static struct RewrappedMap
		{
			enum isProtocolMap = true;
			static if (__traits(hasMember, OrigMap, "allowRepeatedKeys"))
				enum allowRepeatedKeys = OrigMap.allowRepeatedKeys;
			static if (__traits(hasMember, OrigMap, "allowBlankKeys"))
				enum allowBlankKeys = OrigMap.allowBlankKeys;
			NewReader reader;
		}
		return RewrappedMap(newReader);
	}
}

// ---------------------------------------------------------------------------
// Functor helpers
// ---------------------------------------------------------------------------

/// Wraps a struct pointer + method alias into a callable (templated opCall).
private struct Bound(alias method, Ctx)
{
	Ctx ctx;
	// Not `auto`: sources over recursive types instantiate this recursively.
	void opCall(Args...)(auto ref Args args)
	{
		__traits(child, ctx, method)(args);
	}
}

private auto bound(alias method, C)(C ctx)
{
	Bound!(method, C) r = {ctx: ctx};
	return r;
}

/// Wraps a free function (template) as a zero-size callable struct.
private struct Unbound(alias f)
{
	alias opCall = f;
}

// ---------------------------------------------------------------------------
// Serializer (source)
// ---------------------------------------------------------------------------

/// Default serializer transform: no custom type handling.
template NoSerializeTransform(alias read, T)
{
	enum hasTransform = false;
}

/// Default deserializer transform: no custom type handling.
template NoDeserializeTransform(T)
{
	enum hasTransform = false;
}

/// Options controlling serialization behavior.
struct SerializerOptions
{
	/// How to serialize a null D value when emitting an event.
	enum NullHandling
	{
		/// Emit a null event.
		asNull,
		/// Emit an empty event of the value's natural shape
		/// (an empty string for strings, an empty array for arrays,
		/// an empty map for AAs), wrapped in `NullOf`.
		/// Sinks may still tell the value apart from an empty one; see
		/// `ae.utils.serialization.filter.nullsAsNull`.
		asEmpty,
	}
	/// How to serialize null strings.
	NullHandling nullStringHandling = NullHandling.asEmpty;
	/// How to serialize null non-string arrays. Defaults to `asEmpty`,
	/// since most JSON consumers treat a missing array and `[]`
	/// interchangeably but choke on `null`.
	NullHandling nullArrayHandling = NullHandling.asEmpty;
	/// How to serialize null associative arrays. Defaults to `asEmpty`,
	/// since most JSON consumers treat a missing object and `{}`
	/// interchangeably but choke on `null`.
	NullHandling nullMapHandling = NullHandling.asEmpty;
}

/// Serialization source which walks a D value and pushes events into a sink.
///
/// Parameterized on a `Transform` template for format-specific type hooks
/// (e.g., `toJSON`). The default `NoTransform` is format-agnostic.
/// `Transform!(read, T)` must provide:
///   - `enum hasTransform` — true if this type is handled
///   - `static void serialize(Sink)(Sink sink, auto ref T v)` — serialize the value
/// The `read` alias lets the transform call back into the same serializer
/// for replacement values.
struct CustomSerializer(alias Transform = NoSerializeTransform, SerializerOptions options = SerializerOptions.init)
{
	static template Impl(alias anchor)
	{
		static void read(Sink, T)(Sink sink, auto ref T v)
		{
			// typeof(null) also matches the pointer pattern below, but
			// dereferencing it yields noreturn, so it must be handled first.
			static if (is(T == typeof(null)))
			{
				sink.handle(Null());
			}
			else
			// Keep pointers before Transform: hasMember sees through pointers,
			// and the transform must not be invoked on a null pointee.
			// Before DMD 2.097, Nullable's `alias get this` makes a
			// Nullable pointer match this pattern too.
			static if (is(T U : U*) && !is(T N == Nullable!N))
			{
				if (v is null)
					sink.handle(Null());
				else
					read(sink, *v);
			}
			else
			// Custom transform hook (format-specific, e.g. toJSON)
			static if (Transform!(read, T).hasTransform)
			{
				Transform!(read, T).serialize(sink, v);
			}
			else
			static if (is(T X == Nullable!X))
			{
				if (v.isNull)
					sink.handle(Null());
				else
					read(sink, v.get);
			}
			else
			static if (is(T == enum))
				sink.handle(String!string(to!string(v)));
			else
			static if (is(T : bool))
				sink.handle(Boolean(v));
			else
			static if (isSomeChar!T)
			{
				InlineText!4 text;
				import std.utf : encode;
				text.storage.pos = encode(text.storage.buf, v);
				sink.handle(String!(typeof(text))(text));
			}
			else
			static if (is(T : ulong))
				sink.handle(NativeNumeric!T(v));
			else
			static if (isNumeric!T) // floating point
			{
				import std.math : isFinite;
				if (v.isFinite)
					sink.handle(NativeNumeric!T(v));
				else
					sink.handle(String!string(to!string(v)));
			}
			else
			static if (isTuple!T)
			{
				enum N = T.expand.length;
				static if (N == 0)
					return;
				else
				static if (N == 1)
					read(sink, v.expand[0]);
				else
				{
					alias Reader = TupleReader!T;
					auto reader = Reader(&v);
					auto b = bound!(Reader.readArray)(&reader);
					sink.handle(Array!(typeof(b))(b));
				}
			}
			else
			static if (is(T == struct) && is(typeof(T.isSerializationSource)))
			{
				v.read(sink);
			}
			else
			static if (isMapLike!T)
			{
				alias K = typeof(T.init.keys[0]);
				alias V = typeof(T.init.values[0]);
				alias Reader = MapLikeReader!(T, K, V);
				auto reader = Reader(&v);
				auto b = bound!(Reader.read)(&reader);
				sink.handle(Map!(typeof(b))(b));
			}
			else
			static if (is(T == struct))
			{
				auto reader = StructReader!T(&v);
				auto b = bound!(StructReader!T.read)(&reader);
				sink.handle(Map!(typeof(b))(b));
			}
			else
			static if (is(T V : V[K], K))
			{
				static if (is(typeof(v is null)))
					if (v is null)
					{
						static if (options.nullMapHandling == SerializerOptions.NullHandling.asEmpty)
						{
							sink.handle(nullOf(Map!EmptyReader()));
						}
						else
							sink.handle(Null());
						return;
					}
				alias Reader = AAReader!(T, K, V);
				auto reader = Reader(v);
				auto b = bound!(Reader.read)(&reader);
				sink.handle(Map!(typeof(b))(b));
			}
			else
			static if (isSomeString!T)
			{
				if (v is null)
				{
					static if (options.nullStringHandling == SerializerOptions.NullHandling.asEmpty)
						sink.handle(nullOf(String!T(v)));
					else
						sink.handle(Null());
				}
				else
					sink.handle(String!T(v));
			}
			else
			static if (is(T U : U[]))
			{
				static if (!isStaticArray!T && is(typeof(v is null)))
					if (v is null)
					{
						static if (options.nullArrayHandling == SerializerOptions.NullHandling.asEmpty)
							sink.handle(nullOf(Array!EmptyReader()));
						else
							sink.handle(Null());
						return;
					}
				alias Reader = ArrayReader!T;
				auto reader = Reader(v);
				auto b = bound!(Reader.readArray)(&reader);
				sink.handle(Array!(typeof(b))(b));
			}
			else
				static assert(false, "Don't know how to serialize " ~ T.stringof);
		}

		static struct StructReader(T)
		{
			T* p;
			void read(Sink)(Sink sink)
			{
				foreach (i, ref field; p.tupleof)
				{
					enum dName = __traits(identifier, T.tupleof[i]);

					// @Exclude or NonSerialized mixin: skip entirely
					static if (hasUDA!(Exclude, T.tupleof[i]) || isNonSerialized!(T, dName))
						continue;
					else
					// @Extras: handled after regular fields
					static if (hasUDA!(Extras, T.tupleof[i]) || isExtrasType!(typeof(T.tupleof[i])))
						continue;
					else
					{
						// @Optional: skip if same value as in .init
						static if (hasUDA!(Optional, T.tupleof[i]))
						{
							if (isSameValue(field, __traits(getMember, T.init, dName)))
								continue;
						}

						enum sName = getSerializedName!(T, dName);

						alias ValueReader = Reader!(typeof(field));
						auto reader = ValueReader(&field);
						auto nr = Unbound!(stringReader!sName).init;
						auto vr = bound!(ValueReader.readValue)(&reader);
						sink.handle(Field!(typeof(nr), typeof(vr))(nr, vr));
					}
				}

				// Emit @Extras entries as additional top-level fields
				extrasLoop: foreach (i, ref field; p.tupleof)
				{
					static if (hasUDA!(Extras, T.tupleof[i]) || isExtrasType!(typeof(T.tupleof[i])))
					{
						foreach (string key, ref value; field)
						{
							alias V = typeof(value);
							alias VR = Reader!V;
							auto vr = VR(&value);
							static struct KeyReader(size_t j)
							{
								string key;
								void opCall(KSink)(KSink ksink)
								{
									ksink.handle(String!string(key));
								}
							}
							KeyReader!i kr = { key: key };
							auto vrb = bound!(VR.readValue)(&vr);
							sink.handle(Field!(KeyReader!i, typeof(vrb))(kr, vrb));
						}
					}
				}
			}
		}

		// Null keys become empty strings (matching old behavior), and no null
		// handling is instantiated, so sinks need not handle null events in key
		// position. A transform of the key type applies to keys too.
		static struct StringKeyReader(K)
		{
			K key;

			void readValue(Sink)(Sink sink)
			{
				import ae.utils.array : nonNull;
				auto text = key.nonNull;
				static if (Transform!(read, typeof(text)).hasTransform)
					Transform!(read, typeof(text)).serialize(sink, text);
				else
					sink.handle(String!(typeof(text))(text));
			}
		}

		static struct AAReader(T, K, V)
		{
			T aa;
			void read(Sink)(Sink sink)
			{
				foreach (K k, ref V v; aa)
				{
					static if (isSomeString!K)
					{
						alias KeyReader   = StringKeyReader!K;
						auto keyReader   = KeyReader  (k);
					}
					else
					{
						alias KeyReader   = Reader!K;
						auto keyReader   = KeyReader  (&k);
					}
					alias ValueReader = Reader!V;
					auto valueReader = ValueReader(&v);
					auto knr = bound!(KeyReader  .readValue)(&keyReader  );
					auto vnr = bound!(ValueReader.readValue)(&valueReader);
					sink.handle(Field!(typeof(knr), typeof(vnr))(knr, vnr));
				}
			}
		}

		static struct MapLikeReader(T, K, V)
		{
			T* p;
			void read(Sink)(Sink sink)
			{
				foreach (key, value; *p)
				{
					auto k = key;
					static if (isSomeString!(typeof(k)))
					{
						alias KeyReader   = StringKeyReader!(typeof(k));
						auto keyReader   = KeyReader  (k);
					}
					else
					{
						alias KeyReader   = Reader!(typeof(k));
						auto keyReader   = KeyReader  (&k);
					}
					auto v = value;
					alias ValueReader = Reader!(typeof(v));
					auto valueReader = ValueReader(&v);
					auto knr = bound!(KeyReader  .readValue)(&keyReader  );
					auto vnr = bound!(ValueReader.readValue)(&valueReader);
					sink.handle(Field!(typeof(knr), typeof(vnr))(knr, vnr));
				}
			}
		}

		static struct ArrayReader(T)
		{
			T arr;
			void readArray(Sink)(Sink sink)
			{
				foreach (ref v; arr)
					read(sink, v);
			}
		}

		static struct TupleReader(T)
		{
			T* p;
			void readArray(Sink)(Sink sink)
			{
				foreach (n; rangeTuple!(T.expand.length))
					read(sink, p.expand[n]);
			}
		}

		static template stringReader(string name)
		{
			static void stringReader(Sink)(Sink sink)
			{
				sink.handle(String!string(name));
			}
		}

		static struct Reader(T)
		{
			T* p;

			void readValue(Sink)(Sink sink)
			{
				read(sink, *p);
			}
		}
	}
}

/// Default Serializer with no format-specific transforms.
alias Serializer = CustomSerializer!NoSerializeTransform;

// ---------------------------------------------------------------------------
// Drain sink: discards any value
// ---------------------------------------------------------------------------

/// Discards events. The source skips unread values.
struct DrainSink
{
	void handle(V)(V v) {}
}

debug(ae_unittest) unittest
{
	static assert(DrainSink.tupleof.length == 0);

	static struct UnreadArray
	{
		void opCall(Sink)(Sink sink)
		{
			assert(0, "DrainSink called the array reader");
		}
	}

	DrainSink sink;
	sink.handle(Array!UnreadArray(UnreadArray.init));
}

debug(ae_unittest) package void testFieldSkipping(alias readInto)(
	string[] fieldOrder = ["skipped", "nameOnly", "valueOnly", "kept", "after"])
{
	static struct TextSink
	{
		string text;

		void handle(V)(V v)
		{
			static if (isProtocolString!V || isProtocolNumeric!V)
				text = retainText!string(v.text);
			else
				assert(0, "Expected scalar text");
		}
	}

	static struct Probe
	{
		string[] fieldOrder;
		size_t fields;

		void handle(V)(V v)
		{
			static if (isProtocolMap!V)
				v.reader(&this);
			else static if (isProtocolField!V)
			{
				TextSink name, value;
				assert(fields < fieldOrder.length, "Unexpected field");
				switch (fieldOrder[fields++])
				{
				case "skipped":
					break;
				case "nameOnly":
					v.nameReader(&name);
					assert(name.text == "nameOnly");
					break;
				case "valueOnly":
					v.valueReader(&value);
					assert(value.text == "v");
					break;
				case "kept":
					v.nameReader(&name);
					v.valueReader(&value);
					assert(name.text == "kept" && value.text == "k");
					break;
				case "after":
					v.nameReader(&name);
					v.valueReader(&value);
					assert(name.text == "after" && value.text == "a");
					break;
				default:
					assert(0, "Unexpected fixture key");
				}
			}
			else
				assert(0, "Expected map or field");
		}
	}

	DrainSink drain;
	readInto(&drain);
	Probe probe = {fieldOrder: fieldOrder};
	readInto(&probe);
	assert(probe.fields == 5);
}

// Lets parser tests observe numeric spelling before numeric conversion.
debug(ae_unittest) package struct NumberSpelling
{
	string text;
	this(const(char)[] text) { this.text = text.idup; }
}

/// Asserts that `parseFloat(value)`, which deserializes a native `double`
/// event into a `float`, produces the same result or conversion exception
/// as converting the event's text.
debug(ae_unittest) package void testNarrowingFollowsText(alias parseFloat)(double value)
{
	import std.exception : assertThrown, collectException;

	float expected;
	if (collectException!ConvException(expected = retainText!float(NativeNumeric!double(value).text)))
		assertThrown!ConvException(parseFloat(value));
	else
		assert(parseFloat(value) == expected);
}

debug(ae_unittest) package void testElementSkipping(alias readInto)()
{
	static struct Elements
	{
		size_t count;

		void handle(V)(V v)
		{
			++count;
			static if (isProtocolArray!V || isProtocolMap!V)
				assert(count <= 2);
			else static if (isProtocolString!V)
				assert(count == 3 && retainText!string(v.text) == "s");
			else
				assert(0, "Expected container or string");
		}
	}

	static struct Probe
	{
		void handle(V)(V v)
		{
			static if (isProtocolArray!V)
			{
				Elements elements;
				v.reader(&elements);
				assert(elements.count == 3);
			}
			else
				assert(0, "Expected array");
		}
	}

	Probe probe;
	readInto(&probe);
}

// ---------------------------------------------------------------------------
// Deserializer (sink)
// ---------------------------------------------------------------------------

// Map keys can be spelled as strings even when their D key type is numeric or bool.
private struct MapKeySink(Sink)
{
	Sink sink;
	alias sink this; // Keep source-specific hooks such as putRawJson available.

	void handle(V)(V v)
	{
		static if (isProtocolString!V)
			sink.handle(UntypedString!(ProtocolTextType!V)(v.text));
		else
			sink.handle(v);
	}
}

/// Sink factory which creates sinks that deserialize events into D types.
///
/// Parameterized on a `Transform` template for format-specific type hooks
/// (e.g., `fromJSON`). The default `NoDeserializeTransform` is format-agnostic.
/// `Transform!(T)` must provide:
///   - `enum hasTransform` — true if this type is handled
///   - `static auto makeSink(T* p)` — return a sink that deserializes into `*p`
///
/// Scalar conversion: Null requires a destination that accepts `null`.
/// Boolean events fill bool destinations, numeric events fill numeric
/// destinations, and string events fill strings, characters and enums.
/// At runtime, string events preserve the nullness of their text: present
/// empty text yields a non-null empty string.
/// Qualifier-compatible backing text may be retained by reference. Keep it
/// valid while results use it, and keep borrowed associative-array keys stable.
/// Aggregates with a text constructor accept numeric and string events.
/// Floating-point destinations also accept string spellings of non-finite
/// values. Untyped string events also fill numeric and bool destinations.
/// String keys for associative arrays and map-like types are treated as
/// untyped. Struct field names must be strings.
/// Array and map events produce non-null empty dynamic arrays and built-in
/// associative arrays (excluding enums and wrappers based on them).
/// Null events produce null. This also holds during CTFE, but compilers may
/// emit an empty slice or associative array as null when a CTFE result is
/// materialized as an `enum` or `static immutable` constant.
/// Empty events marked `NullOf` produce null if the destination accepts it,
/// and are otherwise read as the empty value.
template CustomDeserializer(alias Transform, alias anchor)
{
	alias C = immutable(char); // TODO

	mixin template SinkHandlers(T)
	{
		void putRawJson(C)(C[] raw)
		if (acceptsRawJson!(typeof(makeSink(cast(T*) null)), C))
		{
			T tv;
			auto sink = makeSink(&tv);
			sink.putRawJson(raw[0..$]);
			handleValue(tv);
		}

		mixin EventHandlers!T;
	}

	mixin template EventHandlers(T)
	{
		// When T implements the sink protocol, forward all events to a
		// temporary T instance, then pass it to handleValue.
		static if (is(typeof(T.isSerializationSink)))
		{
			void handle(V)(V v)
			{
				T tv;
				tv.handle(v);
				handleValue(tv);
			}
		}
		else
		static if (is(T U : U*) || is(T X == Nullable!X))
		{
			void handle(V)(V v)
			{
				T tv;
				auto s = makeSink!T(&tv);
				s.handle(v);
				handleValue(tv);
			}
		}
		else
		static if (Transform!T.hasTransform)
		{
			// Transform handles this type — forward all events through
			// the transform's makeSink, which deserializes into T.
			void handle(V)(V v)
			{
				T tv;
				auto s = Transform!T.makeSink(&tv);
				s.handle(v);
				handleValue(tv);
			}
		}
		else
		{

		void handle(V)(V v)
		{
			static if (isProtocolNull!V || (isNullOf!V && acceptsNull!T))
			{
				static if (acceptsNull!T)
				{
					T tv = null;
					handleValue(tv);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, "null"));
			}
			else
			static if (isProtocolBoolean!V)
			{
				static if (is(T : bool))
				{
					auto bv = v.value;
					handleValue(bv);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, "boolean"));
			}
			else
			static if (isProtocolNumeric!V)
			{
				static if (isNumericDestination!T && is(typeof(v.value) N)
					&& (isIntegral!N || (isFloatingPoint!N && isFloatingPoint!T && N.sizeof <= T.sizeof)))
				{
					T t = to!T(v.value);
					handleValue(t);
				}
				else static if (isNumericDestination!T || acceptsAggregateText!(T, typeof(v.text)))
				{
					T t = retainText!T(v.text);
					handleValue(t);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, "numeric"));
			}
			else
			static if (isProtocolString!V)
			{
				alias S = ProtocolTextType!V;
				static if (isSomeString!T || isSomeChar!T || is(T == enum) || acceptsAggregateText!(T, S))
				{
					T t = retainText!T(v.text);
					handleValue(t);
				}
				else static if (stringIsUntyped!V && (isNumericDestination!T || is(T : bool)))
				{
					T t = retainText!T(v.text);
					handleValue(t);
				}
				else static if (isFloatingPoint!T && isNumericDestination!T)
				{
					import std.exception : enforce;
					import std.math : isFinite;
					// Serializer emits non-finite floating-point values as strings.
					T t = retainText!T(v.text);
					enforce(!t.isFinite, "Can't parse %s from %s".format(T.stringof, S.stringof));
					handleValue(t);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, S.stringof));
			}
			else
			static if (isProtocolArray!V)
			{
				static if (is(T U : U[]) && !isStaticArray!T && !isSomeString!T && !is(T == enum))
				{
					import ae.utils.array : nonNull;
					ArraySink!U sink;
					v.reader(&sink);
					sink.arr = sink.arr.nonNull;
					handleValue(sink.arr);
				}
				else
				static if (isStaticArray!T)
				{
					StaticArraySink!T sink;
					v.reader(&sink);
					handleValue(sink.arr);
				}
				else
				static if (isTuple!T)
				{
					TupleSink!T sink;
					v.reader(&sink);
					handleValue(sink.tup);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, "array"));
			}
			else
			static if (isProtocolMap!V)
			{
				static if (is(T VV : VV[K], K) || isMapLike!T)
				{
					static if (isMapLike!T)
					{
						alias K = typeof(T.init.keys[0]);
						alias VV = typeof(T.init.values[0]);
					}
					static struct AAFieldSink
					{
						T aa;

						void handle(FV)(FV fv)
						{
							static if (isProtocolField!FV)
							{
								K k;
								VV fvv;
								auto keySink = makeSink!K(&k);
								fv.nameReader (MapKeySink!(typeof(keySink))(keySink));
								fv.valueReader(makeSink!VV(&fvv));
								aa[k] = fvv;
							}
						}
					}

					AAFieldSink sink;
					v.reader(&sink);
					// Only built-in associative arrays: enums based on them, map-like
					// structs and alias-this wrappers keep their storage behavior.
					static if (is(T == VV[K]))
					{
						import ae.utils.aa : nonNull;
						sink.aa = sink.aa.nonNull;
					}
					handleValue(sink.aa);
				}
				else
				static if (is(T == struct) && !isTuple!T && !is(T X == Nullable!X))
				{
					// Indices of @Required fields in T.tupleof
					enum size_t[] requiredFields = {
						size_t[] result;
						static foreach (i; 0 .. T.tupleof.length)
							static if (hasUDA!(Required, T.tupleof[i]))
								result ~= i;
						return result;
					}();
					static foreach (i; requiredFields)
						static assert(!hasUDA!(Optional, T.tupleof[i]) && !hasUDA!(Exclude, T.tupleof[i])
							&& !hasUDA!(Extras, T.tupleof[i])
							&& !isNonSerialized!(T, __traits(identifier, T.tupleof[i]))
							&& !isExtrasType!(typeof(T.tupleof[i])),
							"@Required conflicts with other attributes of " ~ T.stringof ~ "." ~ __traits(identifier, T.tupleof[i]));

					static struct StructFieldSink
					{
						T s;
						bool[requiredFields.length] seen; // indexed like requiredFields

						void markSeen(size_t i)()
						{
							static foreach (slot, field; requiredFields)
								static if (field == i)
									seen[slot] = true;
						}

						void handle(FV)(FV fv)
						{
							static if (isProtocolField!FV)
							{
								alias N = const(C)[];
								N name;
								fv.nameReader(makeSink!N(&name));

								// Blank key → @Positional field (SDL/XML positional values)
								if (name.length == 0)
								{
									foreach (i, field; s.tupleof)
									{
										static if (hasUDA!(Positional, T.tupleof[i]))
										{
											alias FVT = typeof(field);
											fv.valueReader(makeSink!FVT(&s.tupleof[i]));
											markSeen!i();
											return;
										}
									}
									// No @Positional — fall through to @Extras / @IgnoreUnknown
								}
								else
								{
									// Named field lookup
									foreach (i, field; s.tupleof)
									{
										// Skip @Exclude, @Extras, NonSerialized, @Positional, and JSONExtras-type fields during matching
										static if (!hasUDA!(Exclude, T.tupleof[i]) && !hasUDA!(Extras, T.tupleof[i])
											&& !hasUDA!(Positional, T.tupleof[i])
											&& !isNonSerialized!(T, __traits(identifier, T.tupleof[i]))
											&& !isExtrasType!(typeof(T.tupleof[i])))
										{
											enum fieldName = to!N(getSerializedName!(T, __traits(identifier, T.tupleof[i])));
											if (name == fieldName)
											{
												alias FVT = typeof(field);
												// allowRepeatedKeys: append to array fields instead of overwriting
												static if (mapAllowRepeatedKeys!V
													&& is(FVT : E[], E) && !isSomeString!FVT && !is(FVT == enum))
												{
													E elem;
													fv.valueReader(makeSink!E(&elem));
													s.tupleof[i] ~= elem;
												}
												else
													fv.valueReader(makeSink!FVT(&s.tupleof[i]));
												markSeen!i();
												return;
											}
											// Check @SerializedAlias
											static if (hasUDA!(SerializedAlias, T.tupleof[i]))
											{
												enum aliasName = to!N(getUDA!(SerializedAlias, T.tupleof[i]).name);
												if (name == aliasName)
												{
													alias FVT2 = typeof(field);
													static if (mapAllowRepeatedKeys!V
														&& is(FVT2 : E2[], E2) && !isSomeString!FVT2 && !is(FVT2 == enum))
													{
														E2 elem;
														fv.valueReader(makeSink!E2(&elem));
														s.tupleof[i] ~= elem;
													}
													else
														fv.valueReader(makeSink!FVT2(&s.tupleof[i]));
													markSeen!i();
													return;
												}
											}
										}
									}
								}
								// @Extras: store unknown fields
								enum extrasFieldIndex = extrasIndex!T;
								static if (extrasFieldIndex != -1)
								{
									alias EV = typeof(s.tupleof[extrasFieldIndex].init[""]);
									EV val;
									fv.valueReader(makeSink!EV(&val));
									s.tupleof[extrasFieldIndex][name] = val;
								}
								else
								static if (!hasUDA!(IgnoreUnknown, T))
									throw new Exception("Unknown field %s".format(name));
							}
						}
					}

					StructFieldSink sink;
					static if (is(typeof(p) == T*))
						sink.s = *p;
					v.reader(&sink);
					static foreach (slot, i; requiredFields)
						if (!sink.seen[slot])
							throw new Exception("Missing required field %s".format(
								getSerializedName!(T, __traits(identifier, T.tupleof[i]))));
					handleValue(sink.s);
				}
				else
					throw new Exception("Can't parse %s from %s".format(T.stringof, "object"));
			}
			else
				static assert(false, "Unhandled protocol type " ~ V.stringof);
		}

		} // end else (non-sink T)
	}

	static struct ArraySink(T)
	{
		T[] arr;

		void handleValue(ref T v) { arr ~= v; }

		mixin SinkHandlers!T;
	}

	static struct StaticArraySink(T)
	if (isStaticArray!T)
	{
		alias U = typeof(T.init[0]);
		enum N = T.length;
		T arr;
		size_t idx;

		void handleValue(ref U v)
		{
			if (idx >= N)
				throw new Exception("Too many elements for static array of length %d".format(N));
			arr[idx++] = v;
		}

		mixin SinkHandlers!U;
	}

	static struct TupleSink(T)
	if (isTuple!T)
	{
		enum N = T.expand.length;
		T tup;
		size_t idx;

		void handle(V)(V v)
		{
			foreach (n; rangeTuple!N)
			{
				if (idx == n)
				{
					alias E = typeof(T.expand[n]);
					auto s = makeSink!E(&tup.expand[n]);
					s.handle(v);
					idx++;
					return;
				}
			}
			throw new Exception("Too many elements for tuple of length %d".format(N));
		}
	}

	static auto makeSink(T)(T* p)
	{
		static if (is(typeof(p.isSerializationSink)))
			return p;
		else
		static if (is(T X == Nullable!X))
		{
			// Special sink for Nullable: intercepts Null, delegates rest to inner type
			static struct NullableSink
			{
				T* p;

				void handle(V)(V v)
				{
					static if (isProtocolNull!V)
						*p = T.init;
					else
					{
						// Forward to inner sink for X
						X xv;
						auto inner = makeSink!X(&xv);
						inner.handle(v);
						*p = T(xv);
					}
				}
			}

			return NullableSink(p);
		}
		else
		static if (isTuple!T)
		{
			enum N = T.expand.length;

			static if (N == 0)
			{
				static struct EmptyTupleSink
				{
					T* p;
					void handleValue(ref T v) { *p = v; }
					void handle(V)(V v) {}
				}
				return EmptyTupleSink(p);
			}
			else
			static if (N == 1)
			{
				// 1-element tuple: serialized bare, delegate to inner type
				alias E = typeof(T.expand[0]);
				static struct SingleTupleSink
				{
					T* p;

					void handleValue(ref E v) { p.expand[0] = v; }

					mixin SinkHandlers!E;
				}

				return SingleTupleSink(p);
			}
			else
			{
				// N >= 2: serialized as array, use TupleSink
				static struct MultiTupleSink
				{
					T* p;

					void handleValue(ref T v) { *p = v; }

					void handle(V)(V v)
					{
						static if (isProtocolArray!V)
						{
							TupleSink!T sink;
							v.reader(&sink);
							*p = sink.tup;
						}
						else
							throw new Exception("Can't parse %s from %s".format(T.stringof, V.stringof));
					}
				}

				return MultiTupleSink(p);
			}
		}
		else
		static if (is(T == typeof(null)))
		{
			static struct NullTypeSink
			{
				T* p;
				void handleValue(ref T v) { *p = v; }
				void handle(V)(V v)
				{
					static if (isProtocolNull!V)
						*p = null;
				}
			}
			return NullTypeSink(p);
		}
		else
		static if (is(T U : U*))
		{
			// Keep pointers before Transform: hasMember sees through pointers.
			// Pointer sink: Null -> leave null, others -> allocate and deserialize
			static struct PointerSink
			{
				T* p;

				// `new U[1]` because `new U` is not valid, or does not give a
				// `U*`, for arrays, associative arrays and other types.
				void handleValue(ref U v)
				{
					*p = (new U[1]).ptr;
					copyEmplace(v, **p);
				}

				void handle(V)(V v)
				{
					static if (isProtocolNull!V)
						*p = null;
					else
					{
						*p = (new U[1]).ptr;
						auto inner = makeSink!U(*p);
						inner.handle(v);
					}
				}
			}

			return PointerSink(p);
		}
		else
		static if (Transform!T.hasTransform)
		{
			return Transform!T.makeSink(p);
		}
		else
		{
			static struct Sink
			{
				T* p;

				// TODO: avoid redundant copying for large types
				void handleValue(ref T v) { *p = v; }

				auto traverse(CC, size_t N, Reader)(CC[N] name, Reader reader)
					if (isCharArray!(CC[N]) && is(T K : V[K], V))
				{
					alias Key = typeof(T.init.keys[0]);
					return traverseKey(retainText!Key(name), reader);
				}

				private auto traverseKey(K, Reader)(K key, Reader reader)
				{
					auto pv = key in *p;
					if (!pv)
					{
						(*p)[key] = typeof(*pv).init;
						pv = key in *p;
					}
					return reader(makeSink(pv));
				}

				auto traverse(CC, Reader)(CC[] name, Reader reader)
				{
					static if (is(T K : V[K], V))
					{
						static if (isCharArray!(typeof(name)) && isSomeString!K && !is(K == enum))
							return traverseKey(retainText!K(name), reader);
						else
							return traverseKey(name.to!K(), reader);
					}
					else
					static if (is(T == struct))
					{
						static immutable T dummy; // https://issues.dlang.org/show_bug.cgi?id=12319
						foreach (i, ref field; p.tupleof)
						{
							// TODO: Name customization UDAs
							enum fieldName = to!(CC[])(__traits(identifier, dummy.tupleof[i]));
							if (name == fieldName)
								return reader(makeSink(&field));
						}
						throw new Exception("No such field in %s: %s".format(T.stringof, name));
					}
					else
					{
						if (false) // coerce return value
							return reader(this);
						else
							throw new Exception("Can't traverse %s".format(T.stringof));
					}
				}

				// The generic sink is the end of the factory lookup for raw hooks.
				mixin EventHandlers!T;
			}

			return Sink(p);
		}
	}
}

package(ae) enum acceptsRawJson(Sink, C) = is(typeof((ref Sink sink, ref C[] raw) {
	sink.putRawJson(raw[0..0]);
}));

/// Default Deserializer with no format-specific transforms.
template Deserializer(alias anchor)
{
	alias Deserializer = CustomDeserializer!(NoDeserializeTransform, anchor);
}

alias deserializer = Deserializer!Object.makeSink;

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

debug(ae_unittest) unittest
{
	// Test struct with nested struct, array, and AA fields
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
		int[] arr;
		string[string] map;
	}

	// Build test value
	Outer original;
	original.a = 42;
	original.name = "hello";
	original.inner.x = 7;
	original.inner.s = "world";
	original.arr = [1, 2, 3];
	original.map = ["key1": "val1", "key2": "val2"];

	// Round-trip: Serializer -> Deserializer
	Outer result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);

	assert(result.a == 42);
	assert(result.name == "hello");
	assert(result.inner.x == 7);
	assert(result.inner.s == "world");
	assert(result.arr == [1, 2, 3]);
	assert(result.map == ["key1": "val1", "key2": "val2"]);
}

debug(ae_unittest) unittest
{
	// Test with simple types
	{
		int result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, 123);
		assert(result == 123);
	}
	{
		string result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, "test");
		assert(result == "test");
	}
	{
		bool result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, true);
		assert(result == true);
	}
}

// Test enums
debug(ae_unittest) unittest
{
	enum Color { red, green, blue }

	Color original = Color.green;
	Color result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result == Color.green);
}

// Test Nullable
debug(ae_unittest) unittest
{
	{
		Nullable!int original = Nullable!int(42);
		Nullable!int result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(!result.isNull);
		assert(result.get == 42);
	}
	{
		Nullable!int original;
		assert(original.isNull);
		Nullable!int result = Nullable!int(99);
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result.isNull);
	}
}

// An empty Nullable of a pointer serializes as null
debug(ae_unittest) unittest
{
	static void check(T)()
	{
		T value;
		EventRecorder recorder;
		Serializer.Impl!Object.read(&recorder, value);
		assert(recorder.log == "null ", recorder.log);
	}

	check!(Nullable!(string*))();
	check!(Nullable!(int*))();
}

// Test pointers
debug(ae_unittest) unittest
{
	{
		int val = 42;
		int* original = &val;
		int* result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result !is null);
		assert(*result == 42);
	}
	{
		int* original = null;
		int* result = new int;
		*result = 99;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result is null);
	}
}

// Test static arrays
debug(ae_unittest) unittest
{
	int[3] original = [10, 20, 30];
	int[3] result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result == [10, 20, 30]);
}

debug(ae_unittest) unittest
{
	static struct Fields
	{
		int[] skipped;
		int[string] nameOnly;
		string valueOnly;
		string kept;
		string after;
	}

	static void readInto(Sink)(Sink sink)
	{
		Serializer.Impl!Object.read(sink, Fields([1], ["nested": 2], "v", "k", "a"));
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;

	static void readInto(Sink)(Sink sink)
	{
		Serializer.Impl!Object.read(sink, tuple([1], ["nested": 2], "s"));
	}

	testElementSkipping!readInto();
}

// Test Tuples
debug(ae_unittest) unittest
{
	import std.typecons : Tuple, tuple;

	{
		alias T = Tuple!(int, string);
		T original = T(42, "hello");
		T result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result[0] == 42);
		assert(result[1] == "hello");
	}
	{
		alias T = Tuple!(int);
		T original = T(42);
		T result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result[0] == 42);
	}
}

// Test toJSON / fromJSON hooks — DISABLED: toJSON moved out of generic Serializer
// (see spike_tojson_layering.d for the new approach)
version(none) debug(ae_unittest) unittest
{
	static struct Wrapper
	{
		int value;

		string toJSON() const { return to!string(value); }
		static Wrapper fromJSON(string s) { return Wrapper(to!int(s)); }
	}

	Wrapper original = Wrapper(42);
	Wrapper result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.value == 42);
}

// Test enum inside struct
debug(ae_unittest) unittest
{
	enum Dir { north, south, east, west }

	static struct S
	{
		Dir dir;
		int speed;
	}

	S original = S(Dir.east, 5);
	S result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.dir == Dir.east);
	assert(result.speed == 5);
}

// Test string-backed enum
debug(ae_unittest) unittest
{
	enum Kind : string { file = "f", directory = "d" }

	static struct S
	{
		Kind kind;
		const(Kind)[] kinds;
	}

	S original = S(Kind.directory, [Kind.file]);
	S result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result == original);
}

// Test Nullable inside struct
debug(ae_unittest) unittest
{
	static struct S
	{
		Nullable!int x;
		string name;
	}

	{
		S original;
		original.x = 42;
		original.name = "test";
		S result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(!result.x.isNull);
		assert(result.x.get == 42);
		assert(result.name == "test");
	}
	{
		S original;
		original.name = "test";
		S result;
		auto sink = deserializer(&result);
		Serializer.Impl!Object.read(sink, original);
		assert(result.x.isNull);
		assert(result.name == "test");
	}
}

// Test pointer deserialization
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;

	static struct S
	{
		immutable string name;
		int value;

		static struct Form
		{
			string name;
			int value;
		}

		Form toJSON() { return Form(name, value); }
		static S fromJSON(ref Form f) { return S(f.name, f.value); }
	}

	auto result = jsonParse!(S*)(`{"name":"test","value":7}`);
	assert(result !is null);
	assert(result.name == "test");
	assert(result.value == 7);

	S* nullResult = jsonParse!(S*)(`null`);
	assert(nullResult is null);

	static struct Plain { int value; }
	auto plainResult = jsonParse!(Plain*)(`{"value":3}`);
	assert(plainResult !is null);
	assert(plainResult.value == 3);

	auto intResult = jsonParse!(int*)(`4`);
	assert(intResult !is null);
	assert(*intResult == 4);

	static struct Node
	{
		int v;
		Node* next;
	}

	auto nodeResult = jsonParse!(Node*)(
		`{"v":1,"next":{"v":2,"next":null}}`);
	assert(nodeResult !is null);
	assert(nodeResult.v == 1);
	assert(nodeResult.next !is null);
	assert(nodeResult.next.v == 2);
}

// Test special types nested in arrays and a single-element tuple
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;
	import std.typecons : Nullable, Tuple;

	static struct Inner { int x; }
	static struct Holder
	{
		Inner* single;
		Inner*[] many;
		Nullable!Inner[] opt;
	}

	auto single = jsonParse!Holder(`{"single":{"x":7},"many":[]}`);
	assert(single.single !is null && single.single.x == 7);
	assert(single.many.length == 0);

	auto many = jsonParse!Holder(`{"single":null,"many":[{"x":1},{"x":2}],"opt":[]}`);
	assert(many.single is null);
	assert(many.many.length == 2);
	assert(many.many[0] !is null && many.many[0].x == 1);
	assert(many.many[1] !is null && many.many[1].x == 2);
	assert(many.opt.length == 0);

	auto opt = jsonParse!Holder(`{"single":null,"many":[],"opt":[{"x":1},null]}`);
	assert(opt.single is null);
	assert(opt.many.length == 0);
	assert(opt.opt.length == 2);
	assert(!opt.opt[0].isNull && opt.opt[0].get.x == 1);
	assert(opt.opt[1].isNull);

	auto nestedNull = jsonParse!Holder(`{"single":null,"many":[{"x":3},null,{"x":4}],"opt":[]}`);
	assert(nestedNull.many.length == 3);
	assert(nestedNull.many[0] !is null && nestedNull.many[0].x == 3);
	assert(nestedNull.many[1] is null);
	assert(nestedNull.many[2] !is null && nestedNull.many[2].x == 4);

	auto fixed = jsonParse!(Inner*[2])(`[{"x":5},{"x":6}]`);
	assert(fixed[0] !is null && fixed[0].x == 5);
	assert(fixed[1] !is null && fixed[1].x == 6);

	auto tuple = jsonParse!(Tuple!(Inner*))(`{"x":8}`);
	assert(tuple[0] !is null && tuple[0].x == 8);
}

// Test @SerializedName
debug(ae_unittest) unittest
{
	static struct S
	{
		int a;
		@SerializedName("renamed_b") int b;
	}

	S original = S(1, 2);

	int[string] asAA;
	auto aaSink = deserializer(&asAA);
	Serializer.Impl!Object.read(aaSink, original);
	assert("a" in asAA);
	assert("renamed_b" in asAA);
	assert("b" !in asAA);

	S result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result == original);
}

// Test isSameValue
debug(ae_unittest) unittest
{
	import std.typecons : Nullable;

	auto a = "a".idup, b = "b".idup;

	int[string] one = [a: 1], otherOne = ["a": 1], two = ["a": 2], empty = ["a": 1];
	empty.remove("a");
	assert(isSameValue(one, otherOne));
	assert(!isSameValue(one, two));
	assert(!isSameValue(one, [b: 1]));
	assert(!isSameValue(empty, (int[string]).init));
	string[string] text = ["k": a], otherText = ["k": "a"];
	assert(isSameValue(text, otherText));

	// Unions and pointers are compared by identity.
	static struct U { union { string s; size_t n; } }
	U u1, u2, u3;
	u1.s = a;
	u2.s = a;
	u3.s = a.idup;
	assert(isSameValue(u1, u2));
	assert(!isSameValue(u1, u3));
	int* p = new int, q = new int;
	assert(isSameValue(p, p));
	assert(!isSameValue(p, q));

	static struct NoCopy
	{
		string s;
		@disable this(this);
	}
	static struct Holder
	{
		NoCopy value;
		const string s;
	}
	auto h1 = Holder(NoCopy(a), a), h2 = Holder(NoCopy("a"), "a");
	assert(isSameValue(h1, h2));
	h2.value.s = b;
	assert(!isSameValue(h1, h2));

	static struct Node { Node[] children; string name; }
	auto tree = Node([Node(null, a)]);
	assert(isSameValue(tree, Node([Node(null, "a")])));
	assert(!isSameValue(tree, Node([Node(null, b)])));

	static struct Buffer { void[4] data; }
	assert(isSameValue(Buffer(), Buffer()));

	void[] v = a.dup;
	assert(isSameValue(v, v));
	assert(!isSameValue(v, cast(void[]) a.dup));
}

// Test @Optional with a non-copyable field
debug(ae_unittest) unittest
{
	static struct NoCopy
	{
		int x;
		@disable this(this);
	}
	static struct S
	{
		@Optional NoCopy value;
	}
	S s;
	int[string] result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, s);
	assert(result.length == 0);
}

// Test @Optional
debug(ae_unittest) unittest
{
	static struct S
	{
		int a;
		@Optional int b;
		@Optional int c;
	}

	S original = S(42, 0, 7);

	int[string] asAA;
	auto aaSink = deserializer(&asAA);
	Serializer.Impl!Object.read(aaSink, original);
	assert("a" in asAA);
	assert("b" !in asAA);
	assert("c" in asAA);

	S result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.a == 42);
	assert(result.b == 0);
	assert(result.c == 7);
}

// Test @Required
debug(ae_unittest) unittest
{
	import std.exception : assertThrown, collectException;
	import ae.utils.serialization.json : jsonParse;

	static struct S
	{
		@Required int a;
		@Required @SerializedName("bee") int b;
		@Required @SerializedAlias("cee") int c;
		int d;
	}

	assert(`{"a":1,"bee":2,"c":3}`.jsonParse!S == S(1, 2, 3, 0));
	assert(`{"a":1,"bee":2,"cee":3}`.jsonParse!S == S(1, 2, 3, 0));
	auto e = collectException(`{"a":1,"c":3,"d":4}`.jsonParse!S);
	assert(e && e.msg == "Missing required field bee", e ? e.msg : null);
	assertThrown(`{}`.jsonParse!S);

	// Required fields of nested structs are checked too
	static struct Outer { S inner; }
	assertThrown(`{"inner":{"a":1,"bee":2}}`.jsonParse!Outer);
}

// Test @IgnoreUnknown
debug(ae_unittest) unittest
{
	static struct Full
	{
		int a;
		int b;
		int c;
	}

	@IgnoreUnknown static struct Partial
	{
		int a;
		int c;
	}

	Full original = Full(1, 2, 3);

	Partial result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.a == 1);
	assert(result.c == 3);
}

// Test @IgnoreUnknown with non-scalar unknown fields
debug(ae_unittest) unittest
{
	static struct Inner { int x; int y; }

	static struct Full
	{
		int a;
		Inner nested;
		int[] arr;
		int c;
	}

	@IgnoreUnknown static struct Partial
	{
		int a;
		int c;
	}

	Full original = Full(1, Inner(10, 20), [100, 200], 3);

	Partial result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.a == 1);
	assert(result.c == 3);
}

// Test skipping unknown JSON fields without GC allocations.
debug(ae_unittest) unittest
{
	import core.memory : GC;
	import std.array : replicate;
	import ae.utils.serialization.json : jsonParse;

	@IgnoreUnknown static struct Partial { int keep; }

	enum escaped = `"` ~ `\u0061\n\"\\`.replicate(256) ~ `"`;
	immutable string input = `{"discard":` ~ escaped ~
		`,"nested":[{"discard":` ~ escaped ~ `},[null,{}]],"keep":42}`;

	auto before = GC.stats().allocatedInCurrentThread;
	auto result = jsonParse!Partial(input);
	auto after = GC.stats().allocatedInCurrentThread;

	assert(result.keep == 42);
	assert(after == before);
}

// Test @Exclude
debug(ae_unittest) unittest
{
	static struct S
	{
		int a;
		@Exclude int secret;
		int c;
	}

	S original = S(1, 42, 3);

	int[string] asAA;
	auto aaSink = deserializer(&asAA);
	Serializer.Impl!Object.read(aaSink, original);
	assert("a" in asAA);
	assert("secret" !in asAA);
	assert("c" in asAA);

	S result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.a == 1);
	assert(result.secret == 0);
	assert(result.c == 3);
}

// Test @Extras -- collects unknown fields during deserialization
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	static struct Full
	{
		int a;
		int b;
		string c;
	}

	static struct Partial
	{
		int a;
		@Extras SO[string] extras;
	}

	Full original = Full(1, 2, "hello");

	Partial result;
	auto sink = deserializer(&result);
	Serializer.Impl!Object.read(sink, original);
	assert(result.a == 1);
	assert("b" in result.extras);
	assert("c" in result.extras);
}

// Test @Extras -- emits entries during serialization
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	static struct S
	{
		int a;
		@Extras SO[string] extras;
	}

	S original;
	original.a = 1;
	original.extras["b"] = SO(42);
	original.extras["c"] = SO("hello");

	// Capture the emitted fields and their scalar kinds.
	SO[string] asAA;
	auto sink = deserializer(&asAA);
	Serializer.Impl!Object.read(sink, original);
	assert("a" in asAA);
	assert("b" in asAA);
	assert("c" in asAA);
}

// Test @Extras round-trip
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store;
	alias SO = SerializedObject!(immutable(char));

	static struct Full { int a; int b; string c; }
	static struct Partial { int a; @Extras SO[string] extras; }

	Full original = Full(1, 2, "hello");

	// Full -> Partial (collects extras)
	Partial partial;
	auto sink1 = deserializer(&partial);
	Serializer.Impl!Object.read(sink1, original);
	assert(partial.a == 1);
	assert("b" in partial.extras);
	assert("c" in partial.extras);

	// Partial -> Full (re-emits extras)
	Full result;
	auto sink2 = deserializer(&result);
	Serializer.Impl!Object.read(sink2, partial);
	assert(result.a == 1);
	assert(result.b == 2);
	assert(result.c == "hello");
}

// Preserve integer limits through the serializer and the deserializer.
debug(ae_unittest) unittest
{
	static struct Exact
	{
		byte small;
		int medium;
		long signedLimit;
		ulong unsignedLimit;
	}

	static struct Wider
	{
		short small;
		long medium;
		long signedLimit;
		ulong unsignedLimit;
	}

	auto original = Exact(byte.min, int.max, long.min, ulong.max);
	Exact exact;
	Serializer.Impl!Object.read(deserializer(&exact), original);
	assert(exact == original);

	Wider wider;
	Serializer.Impl!Object.read(deserializer(&wider), original);
	assert(wider == Wider(byte.min, int.max, long.min, ulong.max));
}

debug(ae_unittest) unittest
{
	import std.conv : ConvOverflowException;
	import std.exception : assertThrown;

	long result;
	assertThrown!ConvOverflowException(
		Serializer.Impl!Object.read(deserializer(&result), ulong.max));
}

debug(ae_unittest) unittest
{
	// Probe DIP1000 since the preview flag does not define version(DIP1000).
	// Only DIP1000 infers scope for a pointer to a local in @safe code.
	// Escapes of scope parameters are not a usable probe: older compilers
	// reject them without DIP1000 but do not enforce return on opSlice.
	enum dip1000 = __traits(compiles, () @safe {
		int x;
		int* p = &x;
	});
	static if (dip1000)
		static assert(!__traits(compiles, (NativeNumeric!int n) @safe {
			auto slice = n.text[];
			assert(slice.length);
		}));

	auto number = NativeNumeric!double(2.0);
	assert(number.text[] == "2.0");

	auto spelling = number.text;
	static assert(is(typeof(spelling[]) == const(char)[]));
	assert(spelling[] == "2.0");
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : toJson;

	static struct Numbers
	{
		double tenth, one, huge, negativeZero, third;
		float maxFloat;
		long minSigned;
		ulong maxUnsigned;
	}

	auto numbers = Numbers(0.1, 1.0, 1e300, -0.0, 1 / 3.0, float.max, long.min, ulong.max);
	assert(toJson(numbers) ==
		`{"tenth":0.1,"one":1.0,"huge":1e+300,"negativeZero":-0.0,"third":0.3333333333333333,` ~
		`"maxFloat":3.4028235e+38,"minSigned":-9223372036854775808,"maxUnsigned":18446744073709551615}`);
}

// Numeric events expose their native value to protocol consumers.
debug(ae_unittest) unittest
{
	static struct Probe(N)
	{
		N actual;

		void handle(V)(V event)
		{
			static if (isProtocolNumeric!V)
			{
				static assert(is(typeof(event.value) == N));
				actual = event.value;
			}
			else
				assert(0);
		}
	}

	Probe!long integral;
	Serializer.Impl!Object.read(&integral, long.min);
	assert(integral.actual == long.min);

	Probe!double floating;
	Serializer.Impl!Object.read(&floating, 0.1);
	assert(floating.actual == 0.1);
}

debug(ae_unittest) unittest
{
	static struct CustomNumeric(V)
	{
		enum isProtocolNumeric = true;
		V value;
		string text = "42.5";
	}

	foreach (event; tuple(CustomNumeric!bool(true), CustomNumeric!(void*)()))
	{
		double result;
		auto sink = deserializer(&result);
		sink.handle(event);
		assert(result == 42.5);
	}
}

debug(ae_unittest) package struct StringMarkerProbe
{
	import std.typecons : Tuple;

	Tuple!(string, bool)[] events;

	void handle(V)(V value)
	{
		static if (isProtocolString!V)
			events ~= typeof(events[0])(retainText!string(value.text), stringIsUntyped!V);
		else static if (isProtocolArray!V || isProtocolMap!V)
			value.reader(&this);
		else static if (isProtocolField!V)
		{
			value.nameReader(&this);
			value.valueReader(&this);
		}
		else
			assert(false, "Unexpected event in string marker test");
	}
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONFragment, jsonParse;

	static struct Page { JSONFragment[] data; }

	enum object = `{ "unknown" : [1,  2], "s":"\u0061" }`;
	enum array = `[ 3,  4 ]`;
	enum elements = "[  " ~ object ~ "  , " ~ array ~ "  ]";
	string input = elements.idup;
	auto fragments = jsonParse!(JSONFragment[])(input);
	assert(fragments.length == 2);
	assert(fragments[0].json == object);
	assert(fragments[1].json == array);
	assert(fragments[0].json.ptr == input.ptr + "[  ".length);
	assert(fragments[1].json.ptr == input.ptr + ("[  " ~ object ~ "  , ").length);

	auto page = jsonParse!Page(`{ "data": ` ~ elements ~ " }");
	assert(page.data == fragments);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;

	static struct Element
	{
		enum isSerializationSink = true;
		string raw;

		void putRawJson(string value) { raw = value; }
		void handle(V)(V value) { assert(false, "Expected raw JSON"); }
	}

	auto elements = jsonParse!(Element[])(`[  1e0 , "\u0061"  ]`);
	assert(elements == [Element("1e0"), Element(`"\u0061"`)]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;

	static struct Element
	{
		enum isSerializationSink = true;
		string text;

		void opDispatch(string name, Raw)(Raw raw)
		if (name == "putRawJson" && is(Raw == string))
		{
			text = raw;
		}

		void handle(V)(V value) { assert(false, "Expected raw JSON"); }
	}

	enum raw = `"\u0061"`;
	assert(jsonParse!Element(raw).text == raw);
	assert(jsonParse!(Element[])("[ " ~ raw ~ " ]")[0].text == raw);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;

	static struct Element
	{
		enum isSerializationSink = true;
		string text;

		void putRawJson(ref string raw) { text = raw; }
		void handle(V)(V value) { text = "events"; }
	}

	enum raw = `"\u0061"`;
	auto scalar = jsonParse!Element(raw);
	assert(jsonParse!(Element[])("[ " ~ raw ~ " ]")[0].text == scalar.text);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONFragment, jsonParse;

	alias Element = Tuple!JSONFragment;
	enum raw = `{ "s" : "\u0061" }`;
	enum array = "[ " ~ raw ~ " ]";
	assert(jsonParse!Element(raw)[0].json == raw);
	assert(jsonParse!(Element[])(array)[0][0].json == raw);
	assert(jsonParse!(Element[1])(array)[0][0].json == raw);
	assert(jsonParse!(Tuple!Element)(raw)[0][0].json == raw);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONFragment, jsonParse;

	auto input = `[  [ 1,  2 ]  ]`.dup;
	auto fragments = jsonParse!(JSONFragment[])(input);
	assert(fragments.length == 1);
	input[5] = '9';
	assert(fragments[0].json == `[ 1,  2 ]`);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONFragment, jsonParse;
	import ae.utils.serialization.store : SerializedObject;

	alias SO = SerializedObject!(immutable(char));
	auto tree = jsonParse!SO(`[ { "a" : [1,  2] }, [ 3,  4 ] ]`);
	auto fragments = tree.deserializeTo!(JSONFragment[]);
	assert(fragments == [JSONFragment(`{"a":[1,2]}`), JSONFragment(`[3,4]`)]);
}

debug(ae_unittest) unittest
{
	static struct ValueReader(V)
	{
		V event;
		void opCall(Sink)(Sink sink)
		{
			sink.handle(event);
		}
	}
	ValueReader!(String!string) value = {event: String!string("v")};

	string[string] mutableKey, constKey;
	auto name = "x".dup[0 .. 0];
	assert(name !is null);
	const(char)[] constName = name;
	deserializer(&mutableKey).traverse(name, value);
	deserializer(&constKey).traverse(constName, value);
	assert(mutableKey == ["": "v"] && constKey == ["": "v"]);
	assert(mutableKey.keys[0] !is null && constKey.keys[0] !is null,
		"traverse lost the non-null empty key");

	import core.memory : GC;
	int[const(char)[]] fixedKeys;
	ValueReader!(NativeNumeric!int) fixedValue = {event: NativeNumeric!int(7)};
	{
		immutable(char)[2] fixedName = "ab";
		deserializer(&fixedKeys).traverse(fixedName, fixedValue);
	}
	assert(fixedKeys.length == 1 && fixedKeys["ab"] == 7 && GC.addrOf(fixedKeys.keys[0].ptr) !is null);

	import std.meta : AliasSeq;
	static struct FieldKey { const(char)[] name; }
	static struct ConstructorKey
	{
		const(char)[] name;
		this(const(char)[] name) { this.name = name; }
	}
	foreach (Key; AliasSeq!(FieldKey, ConstructorKey))
	{
		int[Key] keys;
		{
			char[2] fixedName = "ab";
			deserializer(&keys).traverse(fixedName, fixedValue);
			fixedName[] = 'z';
		}
		assert(keys.length == 1 && keys.keys[0].name == "ab");
		assert(GC.addrOf(keys.keys[0].name.ptr) !is null);
		assert(keys[Key("ab")] == 7);
	}

	int[int] numericKey;
	ValueReader!(NativeNumeric!int) number = {event: NativeNumeric!int(7)};
	deserializer(&numericKey).traverse("42".dup, number);
	assert(numericKey == [42: 7]);

	int[] arrayName = [1];
	int[const(int)[]] arrayKeys;
	deserializer(&arrayKeys).traverse(arrayName, number);
	assert(arrayKeys.keys[0].ptr is arrayName.ptr);

	static struct Element
	{
		int value;
		@disable this(this);
	}

	auto nonCopyableName = new Element[1];
	int[const(Element)[]] nonCopyableKeys;
	deserializer(&nonCopyableKeys).traverse(nonCopyableName, number);
	assert(nonCopyableKeys.keys[0].ptr is nonCopyableName.ptr);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.bson : parseBson;
	import ae.utils.serialization.cbor : parseCbor;
	import ae.utils.serialization.json : JsonOptions, jsonParse, toJson;
	import ae.utils.serialization.msgpack : parseMsgpack;
	import std.typecons : Nullable;

	static assert({ auto v = jsonParse!(int[])("[]"); return v !is null && v.length == 0; }());
	static assert({ auto v = jsonParse!(int[string])("{}"); return v !is null && v.length == 0; }());
	static assert({ auto v = jsonParse!(int[])("null"); return v is null; }());
	static assert({
		auto v = jsonParse!(Nullable!(int[]))("[]");
		return !v.isNull && v.get !is null && v.get.length == 0;
	}());

	static struct Payload
	{
		int[] a;
		int[string] m;
		int[] na;
		int[string] nm;
	}

	enum document = `{"a":[],"m":{},"na":null,"nm":null}`;
	auto json = jsonParse!Payload(document);
	auto msgpack = parseMsgpack!Payload([
		0x84, 0xA1, 'a', 0x90, 0xA1, 'm', 0x80,
		0xA2, 'n', 'a', 0xC0, 0xA2, 'n', 'm', 0xC0,
	]);
	auto cbor = parseCbor!Payload([
		0xA4, 0x61, 'a', 0x80, 0x61, 'm', 0xA0,
		0x62, 'n', 'a', 0xF6, 0x62, 'n', 'm', 0xF6,
	]);
	auto bson = parseBson!Payload([
		29, 0, 0, 0,
		4, 'a', 0, 5, 0, 0, 0, 0,
		3, 'm', 0, 5, 0, 0, 0, 0,
		0x0A, 'n', 'a', 0, 0x0A, 'n', 'm', 0, 0,
	]);
	foreach (payload; [json, msgpack, cbor, bson])
	{
		assert(payload.a !is null && payload.a.length == 0);
		assert(payload.m !is null && payload.m.length == 0);
		assert(payload.na is null && payload.nm is null);
	}

	enum asNull = SerializerOptions.NullHandling.asNull;
	enum options = SerializerOptions(asNull, asNull, asNull);
	assert(toJson!(JsonOptions.init, options)(json) == document);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONExtrasOf, jsonParse;
	import std.meta : AliasSeq;

	static struct MapLike
	{
		int[string] data;

		@property auto keys()
		{
			return data.keys;
		}

		@property auto values()
		{
			return data.values;
		}

		void opIndexAssign(int value, string key)
		{
			data[key] = value;
		}
	}
	static assert(isMapLike!MapLike);

	assert(jsonParse!(JSONExtrasOf!(const char))("{}")._data is null);
	assert(jsonParse!MapLike("{}").data is null);

	static class Key {}
	int[Key] withClassKey = jsonParse!(int[Key])("{}");
	assert(withClassKey !is null && withClassKey.length == 0);

	static struct EmptyReader
	{
		void opCall(Sink)(Sink sink) {}
	}

	static struct ImmutableField
	{
		immutable int value;
	}

	static struct NoAssign
	{
		int value;
		@disable void opAssign(NoAssign);
	}

	static struct NoCopy
	{
		int value;
		@disable this(this);
	}

	enum AAEnum : int[string]
	{
		empty = null,
	}

	// Destinations outside the normalization keep their base behavior.
	AAEnum aaEnum;
	deserializer(&aaEnum).handle(Map!EmptyReader.init);
	assert(aaEnum is null);

	foreach (AA; AliasSeq!(const(int)[string], immutable(int)[string], shared(int)[string],
		ImmutableField[string], NoAssign[string], NoCopy[string], int[Key], int[const(char)[]]))
	{
		AA aa;
		deserializer(&aa).handle(Map!EmptyReader.init);
		assert(aa !is null && aa.length == 0, AA.stringof);
	}

	foreach (A; AliasSeq!(const(int)[], immutable(int)[], string[], ImmutableField[], NoAssign[]))
	{
		A a;
		deserializer(&a).handle(Array!EmptyReader.init);
		assert(a !is null && a.length == 0, A.stringof);
	}
}

debug(ae_unittest) private struct ScalarCoercionProbe(T)
{
	T value;
	bool numeric, untyped;

	void handle(V)(V v)
	{
		static if (isProtocolNumeric!V || isProtocolString!V)
		{
			numeric = isProtocolNumeric!V;
			untyped = stringIsUntyped!V;
			deserializer(&value).handle(v);
		}
		else
			assert(0, "Expected a numeric or string event");
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.utils.serialization.filter : typeCoercer, untypedScalars;

	static struct Source { char character; }
	static struct Destination { const(char)[] character; }
	static struct Text
	{
		const(char)[] value;
		this(const(char)[] text) { value = text; }
	}

	Destination destination;
	Serializer.Impl!Object.read(deserializer(&destination), Source('x'));
	const(char)[] fixedText;
	Text aggregate, fixedAggregate;
	ScalarCoercionProbe!(const(char)[]) coerced, untyped;
	ScalarCoercionProbe!Text recoerced;
	int[const(char)[]] keys;
	{
		auto filter = typeCoercer(&coerced, false, false, true);
		filter.handle(NativeNumeric!int(42));
		auto coercingNumber = typeCoercer(&recoerced, true);
		coercingNumber.handle(String!(InlineText!2)(InlineText!2("45")));
		Serializer.Impl!Object.read(deserializer(&keys), ['x': 7]);
		auto untypedFilter = untypedScalars(&untyped);
		untypedFilter.handle(NativeNumeric!int(43));
		char[2] fixed = "ok";
		deserializer(&fixedText).handle(String!(char[2])(fixed));
		deserializer(&aggregate).handle(NativeNumeric!int(44));
		deserializer(&fixedAggregate).handle(String!(char[2])(fixed));
		fixed[] = 'z';
	}

	assert(destination.character == "x");
	assert(!coerced.numeric && !coerced.untyped && coerced.value == "42",
		"TypeCoercer did not emit a typed string");
	assert(!untyped.numeric && untyped.untyped && untyped.value == "43",
		"UntypedScalars did not emit an untyped string");
	assert(recoerced.numeric && recoerced.value.value == "45",
		"TypeCoercer did not emit a numeric event");
	assert(fixedText == "ok");
	assert(aggregate.value == "44" && fixedAggregate.value == "ok");
	assert(keys.length == 1 && keys["x"] == 7);
	foreach (text; [destination.character, coerced.value, untyped.value,
			fixedText, aggregate.value, fixedAggregate.value, recoerced.value.value, keys.keys[0]])
		assert(GC.addrOf(text.ptr) !is null);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.utils.serialization.cbor : parseCbor;
	import ae.utils.serialization.filter : typeCoercer, untypedScalars;

	static struct ReadOnly
	{
		const(char)[] text;
		this(const(char)[] text) { this.text = text; }
		@disable this(char[] text);
	}

	static struct Overloaded
	{
		const(char)[] text;
		bool usedMutable;

		this(const(char)[] text) { this.text = text; }
		this(char[] text) { this.text = text; usedMutable = true; }
	}

	auto decoded = parseCbor!ReadOnly([0x18, 42]);
	assert(decoded.text == "42" && GC.addrOf(decoded.text.ptr) !is null);

	ScalarCoercionProbe!Overloaded coerced, untyped;
	Overloaded encoded;
	{
		auto coercer = typeCoercer(&coerced, false, false, true);
		auto untyper = untypedScalars(&untyped);
		coercer.handle(NativeNumeric!int(43));
		untyper.handle(NativeNumeric!int(44));
		Serializer.Impl!Object.read(deserializer(&encoded), 'x');
	}

	assert(!coerced.numeric && !coerced.untyped && coerced.value.text == "43" && !coerced.value.usedMutable,
		"TypeCoercer did not emit a typed string with a const view");
	assert(!untyped.numeric && untyped.untyped && untyped.value.text == "44" && !untyped.value.usedMutable,
		"UntypedScalars did not emit an untyped string with a const view");
	assert(encoded.text == "x" && encoded.usedMutable);
	foreach (text; [coerced.value.text, untyped.value.text, encoded.text])
		assert(GC.addrOf(text.ptr) !is null);
}

// A map-like type with one entry.
debug(ae_unittest) private struct OneEntryMap
{
	string key;

	@property string[] keys() { return [key]; }
	@property int[] values() { return [1]; }
	int opApply(scope int delegate(string, int) dg) { return dg(key, 1); }
}

// Null string keys are emitted as empty strings.
debug(ae_unittest) unittest
{
	static struct NameSink
	{
		size_t* count;

		void handle(V)(V v)
		{
			static if (isProtocolString!V)
			{
				assert(v.text[] !is null && v.text.length == 0);
				(*count)++;
			}
			else
				static assert(false, V.stringof);
		}
	}

	static struct KeySink
	{
		size_t count;

		void handle(V)(V v)
		{
			static if (isProtocolMap!V)
				v.reader(&this);
			else static if (isProtocolField!V)
				v.nameReader(NameSink(&count));
			else
				assert(false, V.stringof);
		}
	}

	enum asNull = SerializerOptions.NullHandling.asNull;
	int[string] aa = [cast(string) null: 1];

	static void check(alias S, T)(T value)
	{
		KeySink sink;
		S.Impl!Object.read(&sink, value);
		assert(sink.count == 1);
	}

	alias AllAsNull = CustomSerializer!(NoSerializeTransform, SerializerOptions(asNull, asNull, asNull));
	check!Serializer(aa);
	check!AllAsNull(aa);
	check!Serializer(OneEntryMap(null));
	check!AllAsNull(OneEntryMap(null));
}

debug(ae_unittest) private template PrefixStrings(alias read, T)
{
	enum hasTransform = is(T == string);

	static void serialize(Sink)(Sink sink, auto ref T value)
	{
		assert(value !is null);
		sink.handle(String!string("p_" ~ value));
	}
}

// A transform of the key type applies to keys too.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonWriter;
	import ae.utils.textout : StringBuilder;

	static void check(T)(T value, string expected)
	{
		JsonWriter!StringBuilder writer;
		CustomSerializer!PrefixStrings.Impl!Object.read(&writer, value);
		auto result = writer.finish();
		assert(result == expected, result);
	}

	check(["item": 1], `{"p_item":1}`);
	check(OneEntryMap("item"), `{"p_item":1}`);
	check([cast(string) null: 1], `{"p_":1}`);
	check(OneEntryMap(null), `{"p_":1}`);
}

// Shared by the tests of the null handling of sinks, sources and filters.
debug(ae_unittest) package struct NullFixture
{
	static struct Nested
	{
		string s;
		int[] a;
		int[string] m;
		int* p;
		Nullable!string n, ns;
	}

	string s, e;
	int[] a, ea;
	int[string] m, em;
	int* p;
	Nullable!string n, ns;
	Nested x;

	static NullFixture make()
	{
		NullFixture f;
		f.e = "";
		f.ea = (new int[1])[0 .. 0];
		f.em["k"] = 1;
		f.em.remove("k");
		f.ns = nullable(string.init);
		f.x.ns = nullable(string.init);
		assert(f.e !is null && f.ea !is null && f.em !is null);
		return f;
	}

	// As recorded by EventRecorder.
	enum events = `{s=N"" e="" a=N[] ea=[] m=N{} em={} p=null n=null ns=N"" `
		~ `x={s=N"" a=N[] m=N{} p=null n=null ns=N"" } } `;
}

// Writes down the events it receives; `N` stands for `NullOf`.
debug(ae_unittest) package struct EventRecorder
{
	string log;

	void handle(V)(V v)
	{
		static if (isProtocolField!V)
		{
			import ae.utils.serialization.filter : NameCaptureSink;
			NameCaptureSink name;
			v.nameReader(&name);
			log ~= name.name ~ "=";
			v.valueReader(&this);
		}
		else
		{
			static if (isNullOf!V)
				log ~= "N";
			static if (isProtocolNull!V)
				log ~= "null";
			else static if (isProtocolBoolean!V)
				log ~= v.value ? "true" : "false";
			else static if (isProtocolNumeric!V)
				log ~= retainText!string(v.text);
			else static if (isProtocolString!V)
				log ~= `"` ~ retainText!string(v.text) ~ `"`;
			else static if (isProtocolArray!V)
			{
				log ~= "[";
				v.reader(&this);
				log ~= "]";
			}
			else static if (isProtocolMap!V)
			{
				log ~= "{";
				v.reader(&this);
				log ~= "}";
			}
			else
				static assert(false, V.stringof);
			log ~= " ";
		}
	}
}

debug(ae_unittest) package string recordEvents(Source)(auto ref Source source)
{
	EventRecorder recorder;
	source.read(&recorder);
	return recorder.log;
}

// Null D values are marked; Null stands for the absence of a value.
debug(ae_unittest) unittest
{
	auto fixture = NullFixture.make();

	EventRecorder recorder;
	Serializer.Impl!Object.read(&recorder, fixture);
	assert(recorder.log == NullFixture.events, recorder.log);

	enum asNull = SerializerOptions.NullHandling.asNull;
	EventRecorder nulls;
	CustomSerializer!(NoSerializeTransform, SerializerOptions(asNull, asNull, asNull))
		.Impl!Object.read(&nulls, fixture);
	assert(nulls.log == `{s=null e="" a=null ea=[] m=null em={} p=null n=null ns=null `
		~ `x={s=null a=null m=null p=null n=null ns=null } } `, nulls.log);
}

// NullOf is dispatched as the event which it wraps.
debug(ae_unittest) unittest
{
	alias NS = NullOf!(String!string);
	alias NA = NullOf!(Array!EmptyReader);
	alias NM = NullOf!(Map!EmptyReader);
	static assert( isProtocolString!NS && !isProtocolArray!NS && !isProtocolMap!NS);
	static assert(!isProtocolString!NA &&  isProtocolArray!NA && !isProtocolMap!NA);
	static assert(!isProtocolString!NM && !isProtocolArray!NM &&  isProtocolMap!NM);
}

// Null values stay null, and empty ones stay non-null.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store : SerializedObject;

	static void check(NullFixture f)
	{
		assert(f.s is null && f.a is null && f.m is null && f.p is null && f.n.isNull);
		assert(!f.ns.isNull && f.ns.get is null);
		assert(f.e !is null && f.e.length == 0);
		assert(f.ea !is null && f.ea.length == 0);
		assert(f.em !is null && f.em.length == 0);
		assert(f.x.s is null && f.x.a is null && f.x.m is null && f.x.p is null && f.x.n.isNull);
		assert(!f.x.ns.isNull && f.x.ns.get is null);
	}

	auto fixture = NullFixture.make();

	NullFixture direct;
	Serializer.Impl!Object.read(deserializer(&direct), fixture);
	check(direct);

	check(SerializedObject!(immutable char).from(fixture).deserializeTo!NullFixture);
}

// NullOf gives null for any destination which accepts it.
debug(ae_unittest) unittest
{
	import std.exception : assertThrown;
	import std.meta : AliasSeq;
	import ae.utils.serialization.store : SerializedObject;

	alias SO = SerializedObject!(immutable char);

	foreach (source; [SO.from(string.init), SO.from((int[]).init), SO.from((int[string]).init)])
	{
		foreach (T; AliasSeq!(int[], int[string], string))
			assert(source.deserializeTo!T is null);
		assertThrown!Exception(source.deserializeTo!int);
	}

	int[1] zero = [0];
	assert(SO.from((int[]).init).deserializeTo!(int[1]) == zero);
}

// Pointers to arrays, associative arrays and other types without `new U`
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : jsonParse;
	import std.typecons : Nullable;

	static assert({ auto p = jsonParse!(string*)(`"x"`); return p !is null && *p == "x"; }());

	static void check(T)(string emptyDocument, string document, T value)
	{
		static struct S { T* field; }

		assert(jsonParse!(T*)("null") is null);
		assert(jsonParse!S(`{"field":null}`).field is null);
		assert(jsonParse!(T*[])("[null]")[0] is null);
		assert(jsonParse!(Nullable!(T*))("null").isNull);

		static void verify(T* p, T expected)
		{
			assert(p !is null && *p !is null && *p == expected);
		}

		void parse(string json, T expected)
		{
			verify(jsonParse!(T*)(json), expected);
			verify(jsonParse!S(`{"field":` ~ json ~ `}`).field, expected);
			verify(jsonParse!(T*[])(`[` ~ json ~ `]`)[0], expected);
			verify(jsonParse!(Nullable!(T*))(json).get, expected);
		}

		parse(emptyDocument, T.init);
		parse(document, value);
	}

	check!string(`""`, `"x"`, "x");
	check!(int[])("[]", "[1]", [1]);
	check!(int[string])("{}", `{"a":1}`, ["a": 1]);

	int[3] three = [1, 2, 3];
	assert(*jsonParse!(int[3]*)("[1,2,3]") == three);
	assert(jsonParse!(int[3]*)("null") is null);
}

// Pointers to null, empty and other values survive a round trip.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.store : SerializedObject;
	import std.typecons : Nullable, nullable;

	static void check(T)(T* value)
	{
		static struct S
		{
			T* field;
			T*[] elements;
			Nullable!(T*) optional;
		}

		alias SO = SerializedObject!(immutable char);

		void verify(T* p)
		{
			if (value is null)
				assert(p is null);
			else
				assert(p !is null && (*p is null) == (*value is null) && *p == *value);
		}

		verify(SO.from(value).deserializeTo!(T*));

		auto s = SO.from(S(value, [value], nullable(value))).deserializeTo!S;
		verify(s.field);
		verify(s.elements[0]);
		assert(s.optional.isNull == (value is null));
		if (!s.optional.isNull)
			verify(s.optional.get);
	}

	static void checkAll(T)(T empty, T value)
	{
		T nullValue;
		assert(empty !is null && empty.length == 0);
		check!T(null);
		check(&nullValue);
		check(&empty);
		check(&value);
	}

	int[string] emptyMap = ["a": 1];
	emptyMap.remove("a");

	checkAll!string("", "x");
	checkAll!(int[])((new int[1])[0 .. 0], [1]);
	checkAll!(int[string])(emptyMap, ["a": 1]);
}
