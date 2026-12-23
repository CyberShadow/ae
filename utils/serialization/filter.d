/**
 * Reusable filter infrastructure for the source/sink serialization framework.
 *
 * A filter sits between a source and a sink, receives events, optionally
 * transforms them, and forwards to a downstream sink. This module provides
 * mixin templates and generic wrapper structs that eliminate boilerplate
 * when writing serialization filters.
 *
 * Convention: filter structs must have:
 *   - a `downstream` member (the sink to forward to)
 *   - a `makeFilter(S)(S sink)` method (creates a new filter for nested levels)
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

module ae.utils.serialization.filter;

import std.conv;

import ae.utils.serialization.serialization;
import ae.utils.serialization.store;

public import ae.utils.serialization.serialization : DrainSink;

// =========================================================================
// Generic wrapper structs
// =========================================================================

/// Wraps an array reader to insert a filter around each element sink.
/// Config must have `makeFilter(Sink)(Sink sink)`.
struct FilteredArrayReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		auto filter = config.makeFilter(sink);
		originalReader(&filter);
	}
}

/// Wraps a value reader to push events through a new filter instance.
struct FilteredValueReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		auto filter = config.makeFilter(sink);
		originalReader(&filter);
	}
}

/// Wraps an object reader to filter only field values (names pass through).
struct ValueFilteredObjectReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		ValueFilteredFieldSink!(Sink, Config) fs = {downstream: sink, config: config};
		originalReader(&fs);
	}
}

/// Field sink that filters values but passes names through unchanged.
struct ValueFilteredFieldSink(Sink, Config)
{
	Sink downstream;
	Config config;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolField, Field;

		static if (isProtocolField!V)
		{
			alias VR = typeof(v.valueReader);
			FilteredValueReader!(VR, Config) wvr = {originalReader: v.valueReader, config: config};
			alias NR = typeof(v.nameReader);
			downstream.handle(Field!(NR, typeof(wvr))(v.nameReader, wvr));
		}
		else
			static assert(false, "ValueFilteredFieldSink: expected Field, got " ~ V.stringof);
	}
}

/// Wraps an object reader to filter both field names and values.
struct FullFilteredObjectReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		FullFilteredFieldSink!(Sink, Config) fs = {downstream: sink, config: config};
		originalReader(&fs);
	}
}

/// Field sink that filters both names and values.
struct FullFilteredFieldSink(Sink, Config)
{
	Sink downstream;
	Config config;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolField, Field;

		static if (isProtocolField!V)
		{
			alias NR = typeof(v.nameReader);
			alias VR = typeof(v.valueReader);
			FilteredValueReader!(NR, Config) wnr = {originalReader: v.nameReader, config: config};
			FilteredValueReader!(VR, Config) wvr = {originalReader: v.valueReader, config: config};
			downstream.handle(Field!(typeof(wnr), typeof(wvr))(wnr, wvr));
		}
		else
			static assert(false, "FullFilteredFieldSink: expected Field, got " ~ V.stringof);
	}
}

// =========================================================================
// Mixin templates
// =========================================================================

/// Provides default pass-through for scalar sink events.
/// The mixing struct must have a `downstream` member.
/// For arrays and objects, simply forwards without filtering.
mixin template ScalarPassthrough()
{
	void handle(V)(V v)
	{
		downstream.handle(v);
	}
}

/// Provides default pass-through for all sink events with recursive filtering.
/// For arrays and objects, wraps readers to insert filters at nested levels.
/// Object handling filters values only (names pass through unchanged).
/// The mixing struct must have `downstream` and `makeFilter(S)(S sink)`.
mixin template RecursivePassthrough()
{
	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, rewrapMap;

		static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			ValueFilteredObjectReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapMap(v, wr));
		}
		else
			downstream.handle(v);
	}
}

// =========================================================================
// Utility: NameCaptureSink
// =========================================================================

/// A minimal sink that captures a string value (for reading field names).
struct NameCaptureSink
{
	string name;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolString;

		static if (isProtocolString!V)
			name = retainText!string(v.text);
		// Other types: ignore (field names are always strings)
	}
}

debug(ae_unittest) unittest
{
	import core.memory : GC;

	NameCaptureSink sink;
	{
		immutable(char[2]) name = "id";
		auto event = String!(typeof(name))(name);
		sink.handle(event);
	}
	assert(sink.name == "id");
	assert(GC.addrOf(sink.name.ptr) !is null);
}

/// Creates a reader callable that emits a string to any sink.
struct StringEmitter(S)
{
	S value;
	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : String;
		sink.handle(String!(typeof(value))(value));
	}
}

auto stringEmitter(S)(S value)
{
	StringEmitter!S r = {value: value};
	return r;
}

// =========================================================================
// Filter: RecursionLimiter
// =========================================================================

/**
 * Filter that throws when nesting exceeds `maxDepth`.
 *
 * A container at nesting depth `maxDepth` or deeper (the top-level
 * value has depth 0) causes an `Exception` to be thrown instead of
 * being forwarded.
 *
 * The limiter also bounds the recursion of the source it is attached
 * to. Under the reader rules, a value which the sink does not read is
 * skipped by the source, which recurses through all of its nesting.
 * To prevent this, if the downstream sink returns without reading a
 * container (or a map field's name or value), the limiter itself reads it,
 * through a limiter wrapping `DrainSink`, so that every level of
 * nesting is depth-checked. Scalars stay undecoded on this path.
 *
 * Invariant: with the limiter directly downstream of a source, the
 * source never recurses deeper than about `maxDepth` + 1 levels,
 * whatever the sink reads.
 */
struct RecursionLimiter(Sink)
{
	Sink downstream;
	uint maxDepth;
	uint currentDepth;

	auto makeFilter(S)(S sink)
	{
		return RecursionLimiter!S(sink, maxDepth, currentDepth + 1);
	}

	/// Reads a value (nested one level below this limiter's container)
	/// which the downstream sink did not read, so that its nesting is
	/// depth-checked.
	void skip(Reader)(Reader reader)
	{
		auto drain = RecursionLimiter!DrainSink(DrainSink(), maxDepth, currentDepth + 1);
		reader(&drain);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, rewrapMap;

		static if (isProtocolArray!V || isProtocolMap!V)
		{
			if (currentDepth >= maxDepth)
				throw new Exception("Recursion limit exceeded (maximum depth: " ~ maxDepth.to!string ~ ")");
			auto self = &this;
			alias R = typeof(v.reader);
			bool called;
			static if (isProtocolArray!V)
			{
				LimitedReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self, called: &called};
				downstream.handle(rewrapArray(v, wr));
				if (!called)
					skip(v.reader);
			}
			else
			{
				LimitedObjectReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self, called: &called};
				downstream.handle(rewrapMap(v, wr));
				if (!called)
				{
					// Map readers emit fields; the field sink walks the values.
					LimitedFieldSink!(DrainSink, typeof(self)) fs = {downstream: DrainSink(), config: self};
					v.reader(&fs);
				}
			}
		}
		else
			downstream.handle(v);
	}
}

/// Like `FilteredValueReader`, but records that it was called.
struct LimitedReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;
	bool* called;

	void opCall(Sink)(Sink sink)
	{
		*called = true;
		auto filter = config.makeFilter(sink);
		originalReader(&filter);
	}
}

/// Like `FullFilteredObjectReader`, but records that it was called,
/// and depth-checks every field.
struct LimitedObjectReader(OrigReader, Config)
{
	OrigReader originalReader;
	Config config;
	bool* called;

	void opCall(Sink)(Sink sink)
	{
		*called = true;
		LimitedFieldSink!(Sink, Config) fs = {downstream: sink, config: config};
		originalReader(&fs);
	}
}

/// Field sink which depth-checks names and values, including the ones
/// the downstream sink leaves unread. Names need this too: in formats
/// such as MessagePack and CBOR, a map key can be a nested container.
struct LimitedFieldSink(Sink, Config)
{
	Sink downstream;
	Config config;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolField, Field;

		static if (isProtocolField!V)
		{
			alias NR = typeof(v.nameReader);
			alias VR = typeof(v.valueReader);
			bool nameCalled, valueCalled;
			LimitedReader!(NR, Config) wnr = {originalReader: v.nameReader, config: config, called: &nameCalled};
			LimitedFieldValueReader!(NR, VR, Config) wvr = {
				nameReader: v.nameReader, nameCalled: &nameCalled,
				originalReader: v.valueReader, config: config, called: &valueCalled,
			};
			downstream.handle(Field!(typeof(wnr), typeof(wvr))(wnr, wvr));
			// If the value was read, its reader already walked an unread name.
			if (!nameCalled)
				config.skip(v.nameReader);
			if (!valueCalled)
				config.skip(v.valueReader);
		}
		else
			static assert(false, "LimitedFieldSink: expected Field, got " ~ V.stringof);
	}
}

/// Value reader which, per the reader rules, first walks the field name
/// if the sink left it unread, so the source does not skip it unchecked.
struct LimitedFieldValueReader(NameReader, OrigReader, Config)
{
	NameReader nameReader;
	bool* nameCalled;
	OrigReader originalReader;
	Config config;
	bool* called;

	void opCall(Sink)(Sink sink)
	{
		*called = true;
		if (!*nameCalled)
		{
			*nameCalled = true;
			config.skip(nameReader);
		}
		auto filter = config.makeFilter(sink);
		originalReader(&filter);
	}
}

auto recursionLimiter(Sink)(Sink sink, uint maxDepth)
{
	return RecursionLimiter!Sink(sink, maxDepth, 0);
}

// =========================================================================
// Filter: FieldRenamer
// =========================================================================

/// Filter that renames object fields based on a runtime mapping.
/// Renaming applies recursively at all nesting levels.
struct FieldRenamer(Sink)
{
	Sink downstream;
	const(string)[] from;
	const(string)[] to;

	auto makeFilter(S)(S sink)
	{
		return FieldRenamer!S(sink, from, to);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, rewrapMap;

		static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			RenamerObjectReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapMap(v, wr));
		}
		else
			downstream.handle(v);
	}

	private static struct RenamerObjectReader(OrigReader, Config)
	{
		OrigReader originalReader;
		Config config;

		void opCall(OSink)(OSink objSink)
		{
			RenamerFieldSink!(OSink, Config) fs = {objSink: objSink, config: config};
			originalReader(&fs);
		}
	}

	private static struct RenamerFieldSink(OSink, Config)
	{
		OSink objSink;
		Config config;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField, Field;

			static if (isProtocolField!V)
			{
				NameCaptureSink capture;
				v.nameReader(&capture);

				string name = capture.name;
				foreach (i, f; config.from)
					if (name == f)
					{
						name = config.to[i];
						break;
					}

				auto emitter = stringEmitter(name);
				alias VR = typeof(v.valueReader);
				FilteredValueReader!(VR, Config) wvr = {originalReader: v.valueReader, config: config};
				objSink.handle(Field!(typeof(emitter), typeof(wvr))(emitter, wvr));
			}
			else
				static assert(false, "RenamerFieldSink: expected Field, got " ~ V.stringof);
		}
	}
}

auto fieldRenamer(Sink)(Sink sink, const(string)[] from, const(string)[] to)
{
	return FieldRenamer!Sink(sink, from, to);
}

// =========================================================================
// Filter: TypeCoercer
// =========================================================================

/// Filter that converts between compatible scalar types.
struct TypeCoercer(Sink)
{
	Sink downstream;
	bool stringsToNumbers;
	bool stringsToBoolean;
	bool numbersToStrings;

	auto makeFilter(S)(S sink)
	{
		return TypeCoercer!S(sink, stringsToNumbers, stringsToBoolean, numbersToStrings);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap,
			ProtocolTextType, Boolean, Numeric, String,
			rewrapArray, rewrapMap;

		static if (isProtocolNull!V || isProtocolBoolean!V)
			downstream.handle(v);
		else static if (isProtocolNumeric!V)
		{
			if (numbersToStrings)
			{
				alias S = ProtocolTextType!V;
				downstream.handle(String!S(v.text));
			}
			else
				downstream.handle(v);
		}
		else static if (isProtocolString!V)
		{
			alias S = ProtocolTextType!V;
			if (!stringsToBoolean && !stringsToNumbers)
			{
				downstream.handle(v);
				return;
			}

			auto storage = v.text;
			auto text = storage[];
			if (stringsToBoolean)
			{
				if (text == "true")  { downstream.handle(Boolean(true));  return; }
				if (text == "false") { downstream.handle(Boolean(false)); return; }
			}
			if (stringsToNumbers && isNumericString(text))
			{
				downstream.handle(Numeric!S(storage));
				return;
			}
			downstream.handle(v);
		}
		else static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			ValueFilteredObjectReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapMap(v, wr));
		}
		else
			downstream.handle(v);
	}

	private static bool isNumericString(S)(S s)
	{
		if (s.length == 0) return false;
		size_t i = 0;
		if (s[0] == '-' || s[0] == '+') i++;
		if (i >= s.length) return false;
		bool hasDigit = false;
		bool hasDot = false;
		while (i < s.length)
		{
			if (s[i] >= '0' && s[i] <= '9') { hasDigit = true; i++; }
			else if (s[i] == '.' && !hasDot) { hasDot = true; i++; }
			else if ((s[i] == 'e' || s[i] == 'E') && hasDigit)
			{
				i++;
				if (i < s.length && (s[i] == '+' || s[i] == '-')) i++;
				if (i >= s.length || s[i] < '0' || s[i] > '9') return false;
				while (i < s.length && s[i] >= '0' && s[i] <= '9') i++;
				return i == s.length;
			}
			else return false;
		}
		return hasDigit;
	}
}

auto typeCoercer(Sink)(Sink sink, bool strToNum = false, bool strToBool = false, bool numToStr = false)
{
	return TypeCoercer!Sink(sink, strToNum, strToBool, numToStr);
}

// =========================================================================
// Filter: UntypedScalars
// =========================================================================

/// Restores the lenient scalar conversion used before scalar kinds were
/// enforced, for callers that rely on it.
///
/// Re-emits every string and numeric event, including object keys, as
/// untyped text, except that null strings (`NullOf`) are passed on
/// unchanged. The deserializer then converts numbers to strings, and
/// strings to numbers and bools, as before. String spellings of arrays or
/// associative arrays are not converted.
struct UntypedScalars(Sink)
{
	Sink downstream;

	auto makeFilter(S)(S sink)
	{
		return untypedScalars(sink);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolString, isProtocolNumeric,
			isProtocolArray, isProtocolMap, ProtocolTextType, UntypedString,
			rewrapArray, rewrapMap;

		static if (isNullOf!V)
			downstream.handle(v);
		else static if (isProtocolString!V || isProtocolNumeric!V)
			downstream.handle(UntypedString!(ProtocolTextType!V)(v.text));
		else static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) reader = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, reader));
		}
		else static if (isProtocolMap!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FullFilteredObjectReader!(R, typeof(self)) reader = {originalReader: v.reader, config: self};
			downstream.handle(rewrapMap(v, reader));
		}
		else
			downstream.handle(v);
	}
}

/// Wrap a deserializer with an untyped scalar filter.
/// ---
/// int result;
/// auto parser = JsonParser!()(`"42"`);
/// auto sink = untypedScalars(jsonCustomDeserializer(&result));
/// parser.read(&sink);
/// ---
auto untypedScalars(Sink)(Sink sink)
{
	return UntypedScalars!Sink(sink);
}

// =========================================================================
// Filter: NullsAsNull
// =========================================================================

/// Replaces events which stand for null D strings, arrays and associative
/// arrays (`NullOf`) with `Null`, so that sinks which would write an empty
/// value write a null instead.
struct NullsAsNull(Sink)
{
	import core.lifetime : forward;

	Sink downstream;

	auto makeFilter(S)(S sink) { return nullsAsNull(sink); }

	// Forwarding keeps temporaries temporary, so that the filter accepts
	// exactly what the sink does.
	void putRawJson(Raw)(auto ref Raw raw)
	if (is(typeof(downstream.putRawJson(forward!raw))))
	{
		downstream.putRawJson(forward!raw);
	}

	void handle(V)(V v)
	{
		static if (isNullOf!V)
			downstream.handle(Null());
		else
			passthrough.handle(v);
	}

	private mixin RecursivePassthrough passthrough;
}

/// ditto
auto nullsAsNull(Sink)(Sink sink)
{
	return NullsAsNull!Sink(sink);
}

// =========================================================================
// Filter: FieldFilter
// =========================================================================

/// Filter that only passes through fields in an allow-list.
/// Fields not in the list are drained (skipped). Applies recursively.
struct FieldFilter(Sink)
{
	Sink downstream;
	const(string)[] allowedFields;

	auto makeFilter(S)(S sink)
	{
		return FieldFilter!S(sink, allowedFields);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, rewrapMap;

		static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FieldFilterObjectReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapMap(v, wr));
		}
		else
			downstream.handle(v);
	}

	private static struct FieldFilterObjectReader(OrigReader, Config)
	{
		OrigReader originalReader;
		Config config;

		void opCall(OSink)(OSink objSink)
		{
			FieldFilterFieldSink!(OSink, Config) fs = {objSink: objSink, config: config};
			originalReader(&fs);
		}
	}

	private static struct FieldFilterFieldSink(OSink, Config)
	{
		OSink objSink;
		Config config;

		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolField, Field;

			static if (isProtocolField!V)
			{
				NameCaptureSink capture;
				v.nameReader(&capture);

				bool allowed = false;
				foreach (f; config.allowedFields)
					if (capture.name == f)
					{
						allowed = true;
						break;
					}

				if (allowed)
				{
					auto emitter = stringEmitter(capture.name);
					alias VR = typeof(v.valueReader);
					FilteredValueReader!(VR, Config) wvr = {originalReader: v.valueReader, config: config};
					objSink.handle(Field!(typeof(emitter), typeof(wvr))(emitter, wvr));
				}
			}
			else
				static assert(false, "FieldFilterFieldSink: expected Field, got " ~ V.stringof);
		}
	}
}

auto fieldFilter(Sink)(Sink sink, const(string)[] allowedFields)
{
	return FieldFilter!Sink(sink, allowedFields);
}

// =========================================================================
// Filter: TaggedUnionFilter
// =========================================================================

/// Filter that intercepts objects, reads a discriminator field, and rewrites
/// the event stream to wrap the remaining fields in a sub-object keyed by
/// the tag value. This turns `{"type":"image","url":"..."}` into
/// `{"image":{"url":"..."}}`, allowing downstream deserialization into a
/// struct with `@Optional` variant fields.
///
/// The filter buffers each object into a `SerializedObject`, reads the tag,
/// removes the tag field, then replays as a wrapper object. A null object
/// (`NullOf`) is passed on unchanged.
struct TaggedUnionFilter(Sink)
{
	alias SO = SerializedObject!(immutable(char));

	Sink downstream;
	string tagField;
	/// Optional mapping from tag values to field names.
	/// If null/empty, tag values are used as field names directly.
	const(string[string]) tagToField;

	auto makeFilter(S)(S sink)
	{
		return TaggedUnionFilter!S(sink, tagField, tagToField);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, Map;

		static if (isNullOf!V)
			downstream.handle(v);
		else static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			// Buffer the entire object into a SerializedObject
			SO store;
			store.handle(v);

			assert(store.type == SO.Type.object);
			auto tagSO = tagField in store._object;
			if (tagSO is null)
			{
				// No tag field — pass through with nested filtering
				auto self = &this;
				SOFilteredObjectReader!(typeof(self)) fr = {obj: &store, config: self};
				downstream.handle(Map!(typeof(fr))(fr));
				return;
			}

			string tagValue;
			auto tvSink = deserializer(&tagValue);
			tagSO.read(tvSink);

			// Determine the wrapper field name
			string fieldName;
			if (tagToField !is null && tagValue in tagToField)
				fieldName = tagToField[tagValue];
			else
				fieldName = tagValue;

			// Remove the tag field
			store._object.remove(tagField);

			// Emit: {"fieldName": {remaining fields...}} with recursive filtering
			auto self = &this;
			TaggedWrapperObjectReader!(typeof(self)) wor = {
				fieldName: fieldName, inner: &store, config: self
			};
			downstream.handle(Map!(typeof(wor))(wor));
		}
		else
			downstream.handle(v);
	}
}

/// Replays a buffered SO object through a filter, so nested objects get processed.
private struct SOFilteredObjectReader(Config)
{
	alias SO = SerializedObject!(immutable(char));
	SO* obj;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Field;

		foreach (name, ref value; obj._object)
		{
			auto nameEmitter = stringEmitter(name);
			SOFilteredValueReader!(Config) vr = {value: &value, config: config};
			sink.handle(Field!(typeof(nameEmitter), typeof(vr))(nameEmitter, vr));
		}
	}
}

/// Replays a single SO value through a filter.
private struct SOFilteredValueReader(Config)
{
	alias SO = SerializedObject!(immutable(char));
	SO* value;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		auto filter = config.makeFilter(sink);
		value.read(&filter);
	}
}

/// Reader that emits {"fieldName": {filtered inner object}} for the tag case.
private struct TaggedWrapperObjectReader(Config)
{
	alias SO = SerializedObject!(immutable(char));
	string fieldName;
	SO* inner;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Field;

		auto nameEmitter = stringEmitter(fieldName);
		TaggedWrapperValueReader!(Config) vr = {obj: inner, config: config};
		sink.handle(Field!(typeof(nameEmitter), typeof(vr))(nameEmitter, vr));
	}
}

/// Replays a buffered SO object as a value (emits Map) with values filtered.
private struct TaggedWrapperValueReader(Config)
{
	alias SO = SerializedObject!(immutable(char));
	SO* obj;
	Config config;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Map;

		SOFilteredObjectReader!(Config) fr = {obj: obj, config: config};
		sink.handle(Map!(typeof(fr))(fr));
	}
}

auto taggedUnionFilter(Sink)(Sink sink, string tagField, const(string[string]) tagToField = null)
{
	return TaggedUnionFilter!Sink(sink, tagField, tagToField);
}

// =========================================================================
// Filter: EnvelopeUnwrapFilter
// =========================================================================

/// Reverse of `TaggedUnionFilter`: intercepts objects that look like
/// `{"image":{"url":"..."}}` and rewrites to `{"type":"image","url":"..."}`.
/// Used for D struct -> JSON serialization of tagged unions.
struct EnvelopeUnwrapFilter(Sink)
{
	alias SO = SerializedObject!(immutable(char));

	Sink downstream;
	string tagField;
	/// Variant field names to recognize. If a single-field object has one of
	/// these as its key, it's treated as a tagged union envelope.
	const(string)[] variantFields;

	auto makeFilter(S)(S sink)
	{
		return EnvelopeUnwrapFilter!S(sink, tagField, variantFields);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, String;

		static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			// Buffer to inspect
			SO store;
			store.handle(v);
			assert(store.type == SO.Type.object);

			// Find which key is a variant field with an object value
			string activeVariant = null;
			foreach (f; variantFields)
			{
				if (auto p = f in store._object)
				{
					if (p.type == SO.Type.object)
					{
						activeVariant = f;
						break;
					}
				}
			}

			if (activeVariant is null)
			{
				// Not an envelope — pass through
				store.read(this.downstream);
				return;
			}

			// Unwrap: merge the inner object's fields with the tag field
			auto inner = &store._object[activeVariant];
			assert(inner.type == SO.Type.object);

			// Add tag field to inner
			SO tagVal;
			tagVal.handle(String!(string)(activeVariant));
			inner._object[tagField] = tagVal;

			// Remove the variant field from outer, replace with inner's fields
			store._object.remove(activeVariant);
			foreach (k, ref vv; inner._object)
				store._object[k] = vv;

			store.read(this.downstream);
		}
		else
			downstream.handle(v);
	}
}

auto envelopeUnwrapFilter(Sink)(Sink sink, string tagField, const(string)[] variantFields)
{
	return EnvelopeUnwrapFilter!Sink(sink, tagField, variantFields);
}

// =========================================================================
// Filter: ObjectTransformFilter
// =========================================================================

/// Filter that buffers objects into `SerializedObject`, calls a user-provided
/// transform function, then replays the result. Nested objects are also
/// recursively transformed.
struct ObjectTransformFilter(Sink, Fn)
{
	alias SO = SerializedObject!(immutable(char));

	Sink downstream;
	Fn transform;

	auto makeFilter(S)(S sink)
	{
		return ObjectTransformFilter!(S, Fn)(sink, transform);
	}

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray, isProtocolMap,
			rewrapArray, Map;

		static if (isProtocolArray!V)
		{
			auto self = &this;
			alias R = typeof(v.reader);
			FilteredArrayReader!(R, typeof(self)) wr = {originalReader: v.reader, config: self};
			downstream.handle(rewrapArray(v, wr));
		}
		else static if (isProtocolMap!V)
		{
			SO store;
			store.handle(v);

			SO result = transform(store);

			// Replay the transformed result with recursive filtering on nested values.
			if (result.type == SO.Type.object && !result.isNullValue)
			{
				auto self = &this;
				SOFilteredObjectReader!(typeof(self)) fr = {obj: &result, config: self};
				downstream.handle(Map!(typeof(fr))(fr));
			}
			else
			{
				// Transform returned a non-object or a null object — replay directly
				result.read(this.downstream);
			}
		}
		else
			downstream.handle(v);
	}
}

auto objectTransformFilter(Fn, Sink)(Sink sink, Fn transform)
{
	return ObjectTransformFilter!(Sink, Fn)(sink, transform);
}

// =========================================================================
// Unit tests
// =========================================================================


// --- RecursionLimiter tests ---

debug(ae_unittest) unittest
{
	static struct S { int a; string b; }
	S original = S(42, "hello");
	S result;
	auto sink = deserializer(&result);
	auto filter = recursionLimiter(sink, 2);
	Serializer.Impl!Object.read(&filter, original);
	assert(result.a == 42);
	assert(result.b == "hello");
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	static struct Inner { int x; }
	static struct Outer { int a; Inner inner; }

	Outer original = Outer(42, Inner(7));
	Outer result;
	auto sink = deserializer(&result);
	auto filter = recursionLimiter(sink, 1);
	assertThrown(Serializer.Impl!Object.read(&filter, original));
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	int[][] original = [[1, 2], [3, 4]];
	int[][] result;
	auto sink = deserializer(&result);
	auto filter = recursionLimiter(sink, 1);
	assertThrown(Serializer.Impl!Object.read(&filter, original));
}

// Hostile depth: the limiter must bound the source's recursion,
// whatever the sink reads.
debug(ae_unittest) unittest
{
	import std.array : replicate;
	import std.algorithm.searching : canFind;
	import ae.utils.serialization.json : JsonParser;

	@IgnoreUnknown static struct Ignoring { int x; }

	// Reads every container, ignoring scalars
	static struct Reader
	{
		void handle(V)(V v)
		{
			static if (isProtocolArray!V || isProtocolMap!V)
				v.reader(&this);
			else static if (isProtocolField!V)
			{
				v.nameReader(&this);
				v.valueReader(&this);
			}
		}
	}

	static void check(Sink)(Sink sink, string input)
	{
		auto limiter = recursionLimiter(sink, 64);
		try
			JsonParser!()(input).read(&limiter);
		catch (Exception e)
		{
			assert(e.msg.canFind("Recursion limit"), e.msg);
			return;
		}
		assert(false, "No exception");
	}

	enum depth = 1_000_000;
	foreach (chain; ["[", `{"a":`])
	{
		auto deep = chain.replicate(depth);

		// (a) @IgnoreUnknown struct; the deep value is in an unknown field
		Ignoring ignoring;
		check(deserializer(&ignoring), `{"deep":` ~ deep);
		// (b) DrainSink directly
		check(DrainSink(), deep);
		// (c) a sink reading everything
		check(Reader(), deep);
	}
}

// Deep but within the limit.
debug(ae_unittest) unittest
{
	import std.array : replicate;
	import ae.utils.serialization.json : JsonParser;

	enum n = 60;
	auto text = "[".replicate(n) ~ "5" ~ "]".replicate(n);
	// Read through to a flat sink; every level passes the depth check
	struct Counter
	{
		size_t* count;
		void handle(V)(V v)
		{
			import ae.utils.serialization.serialization : isProtocolArray;
			static if (isProtocolArray!V)
			{
				(*count)++;
				v.reader(&this);
			}
		}
	}
	size_t count;
	auto limiter = recursionLimiter(Counter(&count), 64);
	JsonParser!()(text).read(&limiter);
	assert(count == n);
}

// Hostile depth in a map key (MessagePack keys can be containers).
debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.array : replicate;
	import ae.utils.serialization.msgpack : MsgpackParser;

	// Reads only field values
	static struct ValueOnly
	{
		void handle(V)(V v)
		{
			static if (isProtocolMap!V)
				v.reader(&this);
			else static if (isProtocolField!V)
				v.valueReader(&this);
		}
	}

	static void check(Sink)(Sink sink, const(ubyte)[] input)
	{
		auto limiter = recursionLimiter(sink, 64);
		try
			MsgpackParser(input).read(&limiter);
		catch (Exception e)
		{
			assert(e.msg.canFind("Recursion limit"), e.msg);
			return;
		}
		assert(false, "No exception");
	}

	// {[[[...0...]]]: 0}: a one-entry map whose key is nested 1,000,000 deep
	ubyte[] input = [0x81];
	input ~= (cast(ubyte[]) [0x91]).replicate(1_000_000);
	input ~= [0x00, 0x00];
	check(DrainSink(), input);
	check(ValueOnly(), input);
}

// --- FieldRenamer tests ---

debug(ae_unittest) unittest
{
	static struct Input { string first_name; string last_name; int age; }
	Input original = Input("John", "Doe", 30);

	SerializedObject!()[string] result;
	auto sink = deserializer(&result);
	auto filter = fieldRenamer(sink,
		["first_name", "last_name"],
		["firstName", "lastName"]);
	Serializer.Impl!Object.read(&filter, original);

	assert(result["firstName"].deserializeTo!string == "John");
	assert(result["lastName"].deserializeTo!string == "Doe");
	assert(result["age"].deserializeTo!int == 30);
	assert("first_name" !in result);
	assert("last_name" !in result);
}

debug(ae_unittest) unittest
{
	static struct Address { string street_name; string city; }
	static struct Person { string first_name; Address address; }

	Person original = Person("John", Address("Main St", "NYC"));

	@IgnoreUnknown static struct FlatPerson { string firstName; }

	FlatPerson result;
	auto sink = deserializer(&result);
	auto filter = fieldRenamer(sink,
		["first_name", "street_name"],
		["firstName", "streetName"]);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.firstName == "John");
}

// --- TypeCoercer tests ---

debug(ae_unittest) unittest
{
	static struct Event
	{
		enum isProtocolString = true;
		int* reads;

		@property string text()
		{
			++*reads;
			return "42";
		}
	}

	static struct Sink
	{
		int* forwarded;

		void handle(V)(V v)
		{
			static if (is(V == Event))
				forwarded = v.reads;
			else
				assert(0, "Expected the original string event");
		}
	}

	int reads;
	Sink sink;
	auto filter = typeCoercer(&sink);
	filter.handle(Event(&reads));
	assert(sink.forwarded == &reads);
	assert(reads == 0);
}

debug(ae_unittest) unittest
{
	static struct Input { int a; string name; }
	static struct Output { string a; string name; }

	Input original = Input(42, "hello");
	Output result;
	auto sink = deserializer(&result);
	auto filter = typeCoercer(sink, false, false, true);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.a == "42");
	assert(result.name == "hello");
}

debug(ae_unittest) unittest
{
	static struct Input { string value; string name; }
	static struct Output { int value; string name; }

	Input original = Input("42", "hello");
	Output result;
	auto sink = deserializer(&result);
	auto filter = typeCoercer(sink, true, false, false);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.value == 42);
	assert(result.name == "hello");
}

debug(ae_unittest) unittest
{
	static struct Input { string flag; string name; }
	static struct Output { bool flag; string name; }

	Input original = Input("true", "hello");
	Output result;
	auto sink = deserializer(&result);
	auto filter = typeCoercer(sink, false, true, false);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.flag == true);
	assert(result.name == "hello");
}

debug(ae_unittest) unittest
{
	int[] intOriginal = [1, 2, 3];
	string[] result;
	auto sink = deserializer(&result);
	auto filter = typeCoercer(sink, false, false, true);
	Serializer.Impl!Object.read(&filter, intOriginal);

	assert(result == ["1", "2", "3"]);
}

// --- UntypedScalars tests ---

debug(ae_unittest) private T parseWithUntypedScalars(T)(string input)
{
	import ae.utils.serialization.json : JsonOptions, JsonParser, jsonCustomDeserializer;

	enum options = JsonOptions(JsonOptions.NonStringKeys.asIs);
	T result;
	auto parser = JsonParser!(immutable(char), options)(input);
	auto sink = untypedScalars(jsonCustomDeserializer(&result));
	parser.read(&sink);
	assert(parser.eof);
	return result;
}

debug(ae_unittest) unittest
{
	assert(parseWithUntypedScalars!string("1") == "1");
}

debug(ae_unittest) unittest
{
	assert(parseWithUntypedScalars!int(`"42"`) == 42);
}

debug(ae_unittest) unittest
{
	assert(parseWithUntypedScalars!bool(`"true"`));
}

debug(ae_unittest) unittest
{
	assert(parseWithUntypedScalars!(int[][string][string])(`{"outer":{3:["42"]}}`)
		== ["outer": ["3": [42]]]);
}

debug(ae_unittest) unittest
{
	import std.typecons : Tuple, tuple;

	assert(parseWithUntypedScalars!(Tuple!(bool, bool, string))(`[true,false,null]`)
		== tuple(true, false, cast(string) null));
}

// --- FieldFilter tests ---

debug(ae_unittest) unittest
{
	static struct Input { string name; int age; string secret; string role; }
	@IgnoreUnknown static struct Output { string name; int age; }

	Input original = Input("John", 30, "s3cr3t", "admin");
	Output result;
	auto sink = deserializer(&result);
	auto filter = fieldFilter(sink, ["name", "age"]);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.name == "John");
	assert(result.age == 30);
}

debug(ae_unittest) unittest
{
	static struct Input { string name; int age; string secret; }

	Input original = Input("John", 30, "hidden");
	SerializedObject!()[string] result;
	auto sink = deserializer(&result);
	auto filter = fieldFilter(sink, ["name", "age"]);
	Serializer.Impl!Object.read(&filter, original);

	assert("name" in result);
	assert("age" in result);
	assert("secret" !in result);
	assert(result.length == 2);
}

debug(ae_unittest) unittest
{
	static struct Inner { string x; string y; string z; }
	static struct Outer { string a; Inner inner; string b; }
	@IgnoreUnknown static struct OuterResult { string a; }

	Outer original = Outer("keep", Inner("1", "2", "3"), "drop");

	OuterResult result;
	auto sink = deserializer(&result);
	auto filter = fieldFilter(sink, ["a", "x", "inner"]);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.a == "keep");
}

debug(ae_unittest) unittest
{
	static struct Input { string name; int age; }

	Input original = Input("John", 30);
	string[string] result;
	auto sink = deserializer(&result);
	auto filter = fieldFilter(sink, []);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.length == 0);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	static struct Inner { int count; }
	static struct Output { Inner inner; string name; }

	auto parser = JsonParser!()(
		`{"discard":{"items":[1,{"value":2}]},"inner":{"discard":[{"value":"\n"}],"count":7},"name":"kept"}`,
		0);
	Output result;
	auto filter = fieldFilter(deserializer(&result), ["inner", "count", "name"]);
	parser.read(&filter);

	assert(result.inner.count == 7);
	assert(result.name == "kept");
	assert(parser.eof);
}

// --- Composition tests ---

debug(ae_unittest) unittest
{
	static struct Input { string first_name; string age; }
	@IgnoreUnknown static struct Output { string firstName; int age; }

	Input original = Input("John", "30");

	Output result;
	auto sink = deserializer(&result);
	auto coercer = typeCoercer(sink, true, false, false);
	auto renamer = fieldRenamer(&coercer,
		["first_name"],
		["firstName"]);
	Serializer.Impl!Object.read(&renamer, original);

	assert(result.firstName == "John");
	assert(result.age == 30);
}

debug(ae_unittest) unittest
{
	static struct Input { string first_name; int age; string secret; }

	Input original = Input("John", 30, "hidden");

	SerializedObject!()[string] result;
	auto sink = deserializer(&result);
	auto renamer = fieldRenamer(sink,
		["first_name"],
		["firstName"]);
	auto filter = fieldFilter(&renamer, ["first_name", "age"]);
	Serializer.Impl!Object.read(&filter, original);

	assert("firstName" in result);
	assert("age" in result);
	assert("secret" !in result);
	assert(result.length == 2);
}

debug(ae_unittest) unittest
{
	static struct Input { string user_name; string age; string secret; }
	@IgnoreUnknown static struct Output { string userName; int age; }

	Input original = Input("John", "30", "hidden");

	Output result;
	auto sink = deserializer(&result);
	auto coercer = typeCoercer(sink, true, false, false);
	auto renamer = fieldRenamer(&coercer, ["user_name"], ["userName"]);
	auto filter = fieldFilter(&renamer, ["user_name", "age"]);
	Serializer.Impl!Object.read(&filter, original);

	assert(result.userName == "John");
	assert(result.age == 30);
}

// Replaying a SerializedObject through filters into a JsonWriter.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonWriter, jsonParse;
	import ae.utils.textout : StringBuilder;

	enum input = `{"a":[1,{"b":2}]}`;
	auto source = input.jsonParse!(SerializedObject!(immutable char));

	static void check(alias wrap, Source)(ref Source source, string expected)
	{
		JsonWriter!StringBuilder writer;
		auto filter = wrap(&writer);
		source.read(&filter);
		auto result = writer.finish();
		assert(result == expected, result);
	}

	check!(sink => recursionLimiter(sink, 10))(source, input);
	check!(sink => untypedScalars(sink))(source, `{"a":["1",{"b":"2"}]}`);
	check!(sink => typeCoercer(sink, false, false, true))(source, `{"a":["1",{"b":"2"}]}`);
}

// Serializing a recursive type into a JsonWriter.
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonWriter, toJson;
	import ae.utils.textout : StringBuilder;

	static struct Config { string s; Config[] c; Config[string] m; }
	auto config = Config("x", [Config("y")]);
	enum expected = `{"s":"x","c":[{"s":"y","c":[],"m":{}}],"m":{}}`;

	JsonWriter!StringBuilder writer;
	auto filter = recursionLimiter(&writer, 10);
	Serializer.Impl!Object.read(&filter, config);
	auto result = writer.finish();
	assert(result == expected, result);

	assert(toJson(config) == expected);
}

// --- Null values ---

debug(ae_unittest) unittest
{
	static void check(alias wrap, T)(T value, string expected)
	{
		EventRecorder recorder;
		auto filter = wrap(&recorder);
		NullMarkingSerializer.Impl!Object.read(&filter, value);
		assert(recorder.log == expected, recorder.log);
	}

	// Every filter keeps null values apart.
	static void checkKept(alias wrap)()
	{
		check!wrap(NullFixture.make(), NullFixture.events);
		check!wrap((int[string]).init, "N{} ");
		check!wrap((int[]).init, "N[] ");
		check!wrap(string.init, `N"" `);
	}

	alias SO = SerializedObject!();

	checkKept!(sink => recursionLimiter(sink, 10));
	checkKept!(sink => fieldRenamer(sink, ["y"], ["z"]));
	checkKept!(sink => fieldFilter(sink, ["s", "e", "a", "ea", "m", "em", "p", "n", "ns", "x"]));
	checkKept!(sink => typeCoercer(sink, true, true, true));
	checkKept!(sink => untypedScalars(sink));
	checkKept!(sink => taggedUnionFilter(sink, "type"));
	checkKept!(sink => envelopeUnwrapFilter(sink, "type", ["y"]));
	checkKept!(sink => objectTransformFilter(sink, (SO o) => o));

	// A transform may also return a null object.
	check!(sink => objectTransformFilter(sink, (SO o) => SO.from((int[string]).init)))(
		["k": 1], "N{} ");
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;
	import ae.utils.serialization.json : JsonOptions, JsonWriter, toJson;
	import ae.utils.serialization.sponge : SerializationSponge;
	import ae.utils.textout : StringBuilder;

	static string write(alias wrap, Source)(ref Source source)
	{
		// A sponge's map keys cannot be replayed into a JsonWriter directly.
		static if (is(Source == SerializationSponge))
		{
			SerializedObject!() writer;
			auto filter = wrap(&writer);
			source.read(&filter);
			return toJson(writer);
		}
		else
		{
			JsonWriter!StringBuilder writer;
			auto filter = wrap(&writer);
			static if (is(Source == NullFixture))
				NullMarkingSerializer.Impl!Object.read(&filter, source);
			else
				source.read(&filter);
			return writer.finish();
		}
	}

	static void check(Source)(ref Source source, string expected)
	{
		static void checkOne(alias wrap)(ref Source source, string expected)
		{
			auto result = write!wrap(source);
			assert(result == expected, result);
		}

		checkOne!(sink => nullsAsNull(sink))(source, expected);
		checkOne!(sink => recursionLimiter(nullsAsNull(sink), 10))(source, expected);
		checkOne!(sink => nullsAsNull(recursionLimiter(sink, 10)))(source, expected);
		checkOne!(sink => untypedScalars(nullsAsNull(sink)))(source, expected);
		checkOne!(sink => nullsAsNull(untypedScalars(sink)))(source, expected);
	}

	enum expected = `{"s":null,"e":"","a":null,"ea":[],"m":null,"em":{},"p":null,"n":null,"ns":null,`
		~ `"x":{"s":null,"a":null,"m":null,"p":null,"n":null,"ns":null}}`;

	auto fixture = NullFixture.make();
	check(fixture, expected);
	SerializedObject!() stored;
	NullMarkingSerializer.Impl!Object.read(&stored, fixture);
	check(stored, expected);
	SerializationSponge sponge;
	NullMarkingSerializer.Impl!Object.read(&sponge, fixture);
	check(sponge, expected);

	enum asNull = SerializerOptions.NullHandling.asNull;
	enum options = SerializerOptions(asNull, asNull, asNull);
	assert(toJson!(JsonOptions.init, options)(fixture) == expected);

	// Array elements
	JsonWriter!StringBuilder writer;
	auto filter = nullsAsNull(&writer);
	NullMarkingSerializer.Impl!Object.read(&filter, tuple(
		[null, fixture.e], [null, fixture.ea], [null, fixture.em]));
	auto result = writer.finish();
	assert(result == `[[null,""],[null,[]],[null,{}]]`, result);
}

// nullsAsNull with a recursive type
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonWriter;
	import ae.utils.textout : StringBuilder;

	static struct Config { string s; Config[] c; Config[string] m; }

	JsonWriter!StringBuilder writer;
	auto filter = nullsAsNull(&writer);
	NullMarkingSerializer.Impl!Object.read(&filter, Config("x", [Config()]));
	auto result = writer.finish();
	assert(result == `{"s":"x","c":[{"s":null,"c":null,"m":null}],"m":null}`, result);
}

// nullsAsNull passes raw JSON through
debug(ae_unittest) unittest
{
	import std.typecons : tuple;
	import ae.utils.serialization.json : JSONFragment, JsonCustomSerializer, JsonWriter;
	import ae.utils.textout : StringBuilder;

	static void check(T)(T value, string expected)
	{
		JsonWriter!StringBuilder writer;
		auto filter = nullsAsNull(&writer);
		JsonCustomSerializer.Impl!Object.read(&filter, value);
		auto result = writer.finish();
		assert(result == expected, result);
	}

	// Spaced out, so that re-serializing it would not give the same text.
	auto fragment = JSONFragment(`{ "x" : 1 }`);
	check(tuple(fragment, string.init, ""), `[{ "x" : 1 },null,""]`);
	check(["k": fragment], `{"k":{ "x" : 1 }}`);
}

// nullsAsNull offers putRawJson exactly when its sink accepts the argument
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JSONFragment, JSONFragmentOf, JsonCustomSerializer, JsonParser;

	enum raw = `{ "x" : 1 }`;

	static struct Received
	{
		string raw;
		bool events;
	}

	static struct RefSink
	{
		Received received;
		void putRawJson(ref string text) { received.raw = text; }
		void handle(V)(V v) { received.events = true; }
	}

	static struct ConstRefSink
	{
		Received received;
		void putRawJson(ref const(string) text) { received.raw = text; }
		void handle(V)(V v) { received.events = true; }
	}

	static struct CharSink
	{
		Received received;
		void putRawJson(char[] text) { received.raw = text.idup; }
		void handle(V)(V v) { received.events = true; }
	}

	static struct ConstCharSink
	{
		Received received;
		void putRawJson(const(char)[] text) { received.raw = text.idup; }
		void handle(V)(V v) { received.events = true; }
	}

	// Raw calls and events must match those of the sink without the filter.
	static void compare(alias feed, Sink)()
	{
		Sink direct, filtered;
		feed(&direct);
		auto filter = nullsAsNull(&filtered);
		feed(&filter);
		assert(filtered.received == direct.received, Sink.stringof);
	}

	static void check(alias feed)()
	{
		compare!(feed, RefSink);
		compare!(feed, ConstRefSink);
		compare!(feed, CharSink);
		compare!(feed, ConstCharSink);
	}

	check!((sink) {
		auto fragment = JSONFragment(raw);
		JsonCustomSerializer.Impl!Object.read(sink, fragment);
	});
	check!((sink) {
		const fragment = JSONFragment(raw);
		JsonCustomSerializer.Impl!Object.read(sink, fragment);
	});
	check!((sink) {
		auto fragment = JSONFragmentOf!char(raw.dup);
		JsonCustomSerializer.Impl!Object.read(sink, fragment);
	});
	// A parser passes a temporary.
	check!((sink) {
		auto parser = JsonParser!(immutable char)(raw, 0);
		parser.read(sink);
	});

	// Raw text does arrive through the filter.
	ConstRefSink sink;
	auto filter = nullsAsNull(&sink);
	const fragment = JSONFragment(raw);
	JsonCustomSerializer.Impl!Object.read(&filter, fragment);
	assert(sink.received == Received(raw));

	EventRecorder recorder;
	auto recorderFilter = nullsAsNull(&recorder);
	JsonCustomSerializer.Impl!Object.read(&recorderFilter, JSONFragment(raw));
	assert(recorder.log == `{x=1 } `, recorder.log);
}

// --- TaggedUnionFilter tests ---

private
{
	struct ImagePayload
	{
		string url;
		int width;
	}

	struct TextPayload
	{
		string content;
	}

	@IgnoreUnknown struct Envelope
	{
		@Optional ImagePayload image;
		@Optional TextPayload text;
	}

	struct TaggedWrapper
	{
		string id;
		Envelope payload;
	}

	struct TaggedWrapperArray
	{
		Envelope[] items;
	}
}

// Tag first — basic image payload
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"type":"image","url":"pic.jpg","width":800}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);
	assert(result.text == TextPayload.init);
}

// Tag last
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"url":"pic.jpg","width":800,"type":"image"}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);
}

// Text variant
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"type":"text","content":"hello world"}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.text.content == "hello world");
	assert(result.image == ImagePayload.init);
}

// Nested tagged union (inside another struct)
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"id":"msg1","payload":{"type":"image","url":"pic.jpg","width":800}}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	TaggedWrapper result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.id == "msg1");
	assert(result.payload.image.url == "pic.jpg");
	assert(result.payload.image.width == 800);
}

// Array of tagged unions
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"items":[{"type":"image","url":"pic.jpg","width":800},{"type":"text","content":"hello"}]}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	TaggedWrapperArray result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.items.length == 2);
	assert(result.items[0].image.url == "pic.jpg");
	assert(result.items[0].image.width == 800);
	assert(result.items[1].text.content == "hello");
}

// Tag value -> field name mapping
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `{"kind":"img","url":"pic.jpg","width":800}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "kind", ["img": "image", "txt": "text"]);
	parser.read(&filter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);
}

// Top-level array of tagged unions
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	auto json = `[{"type":"image","url":"pic.jpg","width":800},{"type":"text","content":"hello"}]`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope[] result;
	auto sink = deserializer(&result);
	auto filter = taggedUnionFilter(sink, "type");
	parser.read(&filter);

	assert(result.length == 2);
	assert(result[0].image.url == "pic.jpg");
	assert(result[1].text.content == "hello");
}

// --- EnvelopeUnwrapFilter tests ---

// D struct -> EnvelopeUnwrapFilter -> JSON (serialization)
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonWriter, jsonParse;
	import ae.utils.textout : StringBuilder;

	Envelope original;
	original.image = ImagePayload("pic.jpg", 800);

	JsonWriter!StringBuilder writer;
	auto filter = envelopeUnwrapFilter(&writer, "type", ["image", "text"]);
	Serializer.Impl!Object.read(&filter, original);
	auto json = writer.finish();

	auto parsed = jsonParse!(SerializedObject!()[string])(json);
	assert(parsed["type"].deserializeTo!string == "image");
	assert(parsed["url"].deserializeTo!string == "pic.jpg");
	assert(parsed["width"].deserializeTo!int == 800);
	assert("image" !in parsed);
}

// Round-trip: JSON -> TaggedUnionFilter -> D struct -> EnvelopeUnwrapFilter -> JSON
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser, JsonWriter, jsonParse;
	import ae.utils.textout : StringBuilder;

	// Deserialize
	auto jsonIn = `{"type":"text","content":"hello world"}`;
	auto parser = JsonParser!(immutable(char))(jsonIn, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto readFilter = taggedUnionFilter(sink, "type");
	parser.read(&readFilter);

	assert(result.text.content == "hello world");

	// Serialize back
	JsonWriter!StringBuilder writer;
	auto writeFilter = envelopeUnwrapFilter(&writer, "type", ["image", "text"]);
	Serializer.Impl!Object.read(&writeFilter, result);
	auto jsonOut = writer.finish();

	auto parsed = jsonParse!(string[string])(jsonOut);
	assert(parsed["type"] == "text");
	assert(parsed["content"] == "hello world");
}

// Round-trip with image variant, full cycle
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser, JsonWriter, jsonParse;
	import ae.utils.textout : StringBuilder;

	auto jsonIn = `{"type":"image","url":"pic.jpg","width":800}`;
	auto parser = JsonParser!(immutable(char))(jsonIn, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto readFilter = taggedUnionFilter(sink, "type");
	parser.read(&readFilter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);

	// Serialize
	JsonWriter!StringBuilder writer;
	auto writeFilter = envelopeUnwrapFilter(&writer, "type", ["image", "text"]);
	Serializer.Impl!Object.read(&writeFilter, result);
	auto jsonOut = writer.finish();

	// Re-deserialize
	auto parser2 = JsonParser!(immutable(char))(jsonOut, 0);
	Envelope result2;
	auto sink2 = deserializer(&result2);
	auto readFilter2 = taggedUnionFilter(sink2, "type");
	parser2.read(&readFilter2);

	assert(result2.image.url == "pic.jpg");
	assert(result2.image.width == 800);
}

// --- ObjectTransformFilter tests ---

// Generic transform — manual envelope wrapping
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;
	alias SO = SerializedObject!(immutable(char));

	auto json = `{"type":"image","url":"pic.jpg","width":800}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = objectTransformFilter(sink, (SO obj) {
		auto tagSO = "type" in obj._object;
		if (tagSO is null)
			return obj;
		string tagValue;
		auto tvSink = deserializer(&tagValue);
		tagSO.read(tvSink);

		SO inner;
		inner.type = SO.Type.object;
		foreach (k, ref v; obj._object)
			if (k != "type")
				inner._object[k] = v;

		SO wrapper;
		wrapper.type = SO.Type.object;
		wrapper._object[tagValue] = inner;
		return wrapper;
	});
	parser.read(&filter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);
}

// ObjectTransformFilter with nested tagged unions
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;
	alias SO = SerializedObject!(immutable(char));

	auto json = `{"id":"msg1","payload":{"type":"text","content":"hello"}}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	TaggedWrapper result;
	auto sink = deserializer(&result);
	auto filter = objectTransformFilter(sink, (SO obj) {
		auto tagSO = "type" in obj._object;
		if (tagSO is null)
			return obj;

		string tagValue;
		auto tvSink = deserializer(&tagValue);
		tagSO.read(tvSink);

		SO inner;
		inner.type = SO.Type.object;
		foreach (k, ref v; obj._object)
			if (k != "type")
				inner._object[k] = v;

		SO wrapper;
		wrapper.type = SO.Type.object;
		wrapper._object[tagValue] = inner;
		return wrapper;
	});
	parser.read(&filter);

	assert(result.id == "msg1");
	assert(result.payload.text.content == "hello");
}

// ObjectTransformFilter with integer tags
debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;
	alias SO = SerializedObject!(immutable(char));

	auto json = `{"type":1,"url":"pic.jpg","width":800}`;
	auto parser = JsonParser!(immutable(char))(json, 0);

	Envelope result;
	auto sink = deserializer(&result);
	auto filter = objectTransformFilter(sink, (SO obj) {
		auto tagSO = "type" in obj._object;
		if (tagSO is null)
			return obj;
		auto tag = tagSO.deserializeTo!int;

		string fieldName;
		if (tag == 1)
			fieldName = "image";
		else if (tag == 2)
			fieldName = "text";
		else
			return obj;

		SO inner;
		inner.type = SO.Type.object;
		foreach (k, ref v; obj._object)
			if (k != "type")
				inner._object[k] = v;
		SO wrapper;
		wrapper.type = SO.Type.object;
		wrapper._object[fieldName] = inner;
		return wrapper;
	});
	parser.read(&filter);

	assert(result.image.url == "pic.jpg");
	assert(result.image.width == 800);
}

// --- SerializedObject capture through reader-wrapping filters ---

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser, jsonCustomDeserializer, jsonParse, toJson;

	alias SO = SerializedObject!();

	static void check(alias wrap)(string input, string expected)
	{
		SO direct;
		SO[string] fields;

		auto directFilter = wrap(&direct);
		auto directParser = JsonParser!()(input);
		directParser.read(&directFilter);
		assert(directParser.eof);

		auto fieldsFilter = wrap(jsonCustomDeserializer(&fields));
		auto fieldsParser = JsonParser!()(input);
		fieldsParser.read(&fieldsFilter);
		assert(fieldsParser.eof);

		auto expectedFields = jsonParse!(SO[string])(expected);
		assert(direct.length == expectedFields.length);
		assert(fields.length == expectedFields.length);
		foreach (key, ref value; expectedFields)
		{
			assert(key in direct);
			assert(key in fields);
			assert(toJson(direct[key]) == toJson(value));
			assert(toJson(fields[key]) == toJson(value));
		}
	}

	check!(sink => recursionLimiter(sink, 8))(
		`{"x":[{"n":42}]}`, `{"x":[{"n":42}]}`);
	check!(sink => fieldRenamer(sink, ["n"], ["number"]))(
		`{"x":[{"n":42}]}`, `{"x":[{"number":42}]}`);
	check!(sink => typeCoercer(sink, true))(
		`{"x":[{"n":"42"}]}`, `{"x":[{"n":42}]}`);
	check!(sink => untypedScalars(sink))(
		`{"x":[{"n":42}]}`, `{"x":[{"n":"42"}]}`);
	check!(sink => fieldFilter(sink, ["x", "n"]))(
		`{"x":[{"n":42,"secret":1}]}`, `{"x":[{"n":42}]}`);
	check!(sink => taggedUnionFilter(sink, "type"))(
		`{"x":[{"type":"variant","n":42}]}`, `{"x":[{"variant":{"n":42}}]}`);
	check!(sink => envelopeUnwrapFilter(sink, "type", ["variant"]))(
		`{"variant":{"x":[{"n":42}]}}`, `{"type":"variant","x":[{"n":42}]}`);
	check!(sink => objectTransformFilter(sink, (SO obj)
	{
		obj.remove("secret");
		return obj;
	}))(`{"x":[{"n":42,"secret":1}]}`, `{"x":[{"n":42}]}`);
}

debug(ae_unittest) unittest
{
	alias SO = SerializedObject!();

	auto result = parseWithUntypedScalars!(SO[string])(`{"x":["42"]}`);
	assert(result["x"].deserializeTo!(int[]) == [42]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser;

	alias SO = SerializedObject!();
	SO result;
	auto filter = untypedScalars(&result);
	auto parser = JsonParser!()("[1]");
	parser.read(&filter);

	assert(result.length == 1);
	assert(result[0].type == SO.Type.string_);
	assert(result.deserializeTo!(int[]) == [1]);
}

debug(ae_unittest) unittest
{
	import ae.utils.serialization.json : JsonParser, jsonCustomDeserializer;

	alias SO = SerializedObject!();
	SO[string] result;
	auto transform = objectTransformFilter(jsonCustomDeserializer(&result), (SO obj) => obj);
	auto filter = untypedScalars(&transform);
	auto parser = JsonParser!()(`{"x":["42"]}`);
	parser.read(&filter);

	assert(result["x"].deserializeTo!(int[]) == [42]);
}
