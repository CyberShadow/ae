/**
 * Optimized copying appender, no chaining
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

module ae.utils.appender;

import core.exception : onOutOfMemoryError;
import std.algorithm.comparison : max;
import std.experimental.allocator.common : goodAllocSize, stateSize;
import std.experimental.allocator.gc_allocator : GCAllocator;
import std.traits;

/// UFCS shim for classic output ranges, which only take a single-argument put.
void putEx(R, U...)(auto ref R r, U items)
{
	foreach (item; items)
	{
		static if (is(typeof(r.put(item))))
			r.put(item);
		else
		static if (is(typeof(r.put(item[]))))
			r.put(item[]);
		else
		static if (is(typeof({ foreach (c; item) r.put(c); })))
			foreach (c; item)
				r.put(c);
		else
		static if (is(typeof(r.put((&item)[0..1]))))
			r.put((&item)[0..1]);
		else
			static assert(false, "Can't figure out how to put " ~ typeof(item).stringof ~ " into a " ~ R.stringof);
	}
}

@safe:

/// Noncopyable appender. Elements must support bitwise relocation.
/// Storage growth or compaction by `finish()` moves elements without
/// calling postblits, constructors, destructors, or move hooks.
/// This leaves pointers into an element pointing at its old address.
/// Element types with opPostMove, directly or in a field, are rejected.
struct FastAppender(I, Allocator = GCAllocator)
{
private:
	alias T = Unqual!I;
	// Druntime's conservative GC uses 4 KiB pages (conservative/gc.d).
	enum gcPageSize = 4096;
	// Only built-in scalar assignments can write a fresh slot without
	// consulting its previous value, including assignments to their arrays.
	enum initializeStorage = !plainAssignment!T;

	template plainAssignment(E)
	{
		static if (is(E == A[n], A, size_t n))
			enum plainAssignment = plainAssignment!A;
		else
			enum plainAssignment = isScalarType!E;
	}

	void[] storage;
	T* cursor;

	T* start() @trusted { return cast(T*)storage.ptr; }
	T* end() @trusted { return start + capacity; }

	void reserve(size_t len) @trusted
	{
		// In a function body, so that T may contain a FastAppender!T.
		static assert(!hasElaborateMove!T, "FastAppender relocates elements bitwise, but "
			~ T.stringof ~ " has opPostMove (directly or in a field)");

		immutable size = length;
		immutable required = (size + len) * T.sizeof;
		if (required <= storage.length)
			return;

		enum minBytes = 64;
		immutable target = max(required, 2 * storage.length, minBytes);

		if (start)
		{
			immutable oldCapacity = capacity;
			static if (is(Allocator == GCAllocator))
			{
				import core.memory : GC;
				// GC.extend rejects small-object pools in extendNoSync.
				if (storage.length >= gcPageSize)
				{
					auto extended = GC.extend(start, required - storage.length, target - storage.length);
					if (extended)
						storage = storage.ptr[0..extended];
				}
			}
			else
			static if (hasMember!(Allocator, "expand"))
			{
				auto buffer = storage;
				if (allocator.expand(buffer, required - storage.length))
				{
					assert(buffer.ptr == storage.ptr);
					storage = buffer;
				}
			}
			if (storage.length >= required)
			{
				static if (initializeStorage)
					initializeFresh(start[oldCapacity..capacity]);
				return;
			}
		}

		void[] newStorage;
		static if (is(Allocator == GCAllocator))
		{
			import core.memory : GC;
			enum attrs = hasIndirections!T ? 0 : GC.BlkAttr.NO_SCAN;
			auto block = GC.qalloc(target, attrs);
			newStorage = block.base[0..block.size];
		}
		else
			newStorage = allocator.allocate(allocator.goodAllocSize(target));

		if (!newStorage.ptr)
			onOutOfMemoryError();
		scope(failure) allocator.deallocate(newStorage);
		relocateTo(newStorage);
		if (storage.ptr)
			allocator.deallocate(storage);
		storage = newStorage;
		cursor = start + size;
	}

	void initializeFresh(T[] elements) @trusted
	{
		import core.stdc.string : memset;

		static if (__traits(isZeroInit, T))
			memset(elements.ptr, 0, elements.length * T.sizeof);
		else
		{
			// A union initializer is a mutable rvalue of T.init's bytes,
			// so T need not be immutable-convertible or constructible.
			static union Initial
			{
				T value = T.init;
				void[T.sizeof] bytes;
			}
			foreach (ref element; elements)
				*cast(void[T.sizeof]*)&element = Initial.init.bytes;
		}
	}

	void relocateTo(void[] buffer) @trusted
	{
		import core.stdc.string : memcpy;

		immutable size = length;
		static if (initializeStorage)
			initializeFresh((cast(T*)buffer.ptr)[size..buffer.length / T.sizeof]);
		if (size)
			memcpy(buffer.ptr, storage.ptr, size * T.sizeof);
	}

public:
	/// The allocator.
	static if (stateSize!Allocator)
		Allocator allocator;
	else
		alias allocator = Allocator.instance;

	static if (stateSize!Allocator == 0)
	{
		/// Preallocate
		this(size_t capacity)
		{
			reserve(capacity);
		}
	}

	@disable this(this);

	~this() @trusted
	{
		if (storage.ptr)
			allocator.deallocate(storage);
	}

	/// Put elements.
	/// Accepts any number of items (and will allocate at most once per call).
	/// Items can be of the element type (I), or arrays.
	void putEx(U...)(scope U items) @trusted
		if (CanPutAll!U)
	{
		// TODO: check for static if length is 1
		auto cursorEnd = cursor;
		foreach (item; items)
			static if (is(typeof(cursor[0] = item)))
				cursorEnd++;
			else
			// TODO: is this too lax? it allows passing static arrays by value
			static if (is(typeof(cursor[0..1] = item[0..1])))
				cursorEnd += item.length;
			else
				static assert(0, "Can't put " ~ typeof(item).stringof);

		if (cursorEnd > end)
		{
			auto len = cursorEnd - cursor;
			reserve(len);
			cursorEnd = cursor + len;
		}
		auto cursor = this.cursor;
		this.cursor = cursorEnd;

		static if (items.length == 1)
		{
			alias items[0] item;
			static if (is(typeof(cursor[0] = item)))
				cursor[0] = item;
			else
				cursor[0..item.length] = item[];
		}
		else
		{
			foreach (item; items)
				static if (is(typeof(cursor[0] = item)))
					*cursor++ = item;
				else
				static if (is(typeof(cursor[0..1] = item[0..1])))
				{
					cursor[0..item.length] = item[];
					cursor += item.length;
				}
		}
	}

	alias put = putEx; /// Output range shim.

	/// Unsafe. Use together with preallocate().
	void uncheckedPut(U...)(U items) @system
		if (CanPutAll!U)
	{
		auto cursor = this.cursor;

		foreach (item; items)
			static if (is(typeof(cursor[0] = item)))
				*cursor++ = item;
			else
			static if (is(typeof(cursor[0..1] = item[0..1])))
			{
				cursor[0..item.length] = item;
				cursor += item.length;
			}

		this.cursor = cursor;
	}

	/// Ensure we can append at least `len` more bytes before allocating.
	void preallocate(size_t len)
	{
		if (end - cursor < len)
			reserve(len);
	}

	/// Allocate a number of bytes, without initializing them,
	/// and return the slice to be filled in.
	/// The slice reference is temporary, and valid until the next allocation.
	T[] allocate(size_t len) @system
	{
		auto cursorEnd = cursor + len;
		if (cursorEnd > end)
		{
			reserve(len);
			cursorEnd = cursor + len;
		}
		auto result = cursor[0..len];
		cursor = cursorEnd;
		return result;
	}

	private template CanPutAll(U...)
	{
		static if (U.length==0)
			enum bool CanPutAll = true;
		else
		{
			enum bool CanPutAll =
				(
					is(typeof(cursor[0   ] = U[0].init      )) ||
				 	is(typeof(cursor[0..1] = U[0].init[0..1]))
				) && CanPutAll!(U[1..$]);
		}
	}

	/// `~=` support.
	void opOpAssign(string op, U)(U item)
		if (op=="~" && is(typeof(put!U)))
	{
		put(item);
	}

	/// Transfer the contents to the caller, compacting the allocation to
	/// the result length. Release it with the same allocator if needed.
	/// The appender becomes empty and keeps its allocator. Returns null
	/// if there were no contents.
	I[] finish() @trusted
	{
		immutable size = length;
		immutable bytes = size * T.sizeof;
		auto result = storage;

		if (bytes == 0)
		{
			if (storage.ptr)
				allocator.deallocate(storage);
			result = null;
		}
		else if (bytes < storage.length)
		{
			static if (hasMember!(Allocator, "reallocate"))
			{
				if (!allocator.reallocate(result, bytes))
					onOutOfMemoryError();
			}
			else
			{
				result = allocator.allocate(bytes);
				if (!result.ptr)
					onOutOfMemoryError();
				scope(failure) allocator.deallocate(result);
				relocateTo(result);
				allocator.deallocate(storage);
			}
		}

		storage = null;
		cursor = null;
		return (cast(I*)result.ptr)[0..size];
	}

	/// Borrow the contents until the next mutation or destruction of the appender.
	I[] peek() return @trusted
	{
		return cast(I[])start[0..cursor-start];
	}

	/// How many items can be appended without a reallocation.
	@property size_t capacity()
	{
		return storage.length / T.sizeof;
	}

	/// Resize backing buffer to the given capacity.
	@property void capacity(size_t value)
	{
		immutable current = capacity;
		assert(value >= current, "Cannot shrink capacity");
		reserve(value - length);
	}

	/// How many items have been written so far.
	@property size_t length()
	{
		return cursor-start;
	}

	static if (is(I == T)) // mutable types only
	{
		/// Set the length, allocating more space if needed.
		@property void length(size_t value) @trusted
		{
			immutable oldLength = length;
			if (value > oldLength)
			{
				preallocate(value - oldLength);
				static if (!initializeStorage)
					start[oldLength..value] = T.init;
			}
			cursor = start + value;
		}

		/// Effectively empties the data, but preserves the storage for reuse.
		/// Same as setting length to 0.
		void clear()
		{
			cursor = start;
		}
	}
}

debug(ae_unittest) @safe unittest
{
	import std.meta : AliasSeq;
	import std.experimental.allocator.mallocator : Mallocator;

	foreach (Allocator; AliasSeq!(GCAllocator, Mallocator))
		foreach (C; AliasSeq!(char, wchar, dchar))
		{
			FastAppender!(C, Allocator) a;
			assert(a.peek == "");
			immutable C[] s = "bcd";
			a.put(C('a'), s, C('e'));
			assert(a.peek == "abcde");
			a.clear();
			assert(a.peek == "");
		}
}

debug(ae_unittest) @system unittest
{
	import std.meta : AliasSeq;
	import std.experimental.allocator.mallocator : Mallocator;

	foreach (Allocator; AliasSeq!(GCAllocator, Mallocator))
		foreach (C; AliasSeq!(char, wchar, dchar))
		{
			FastAppender!(C, Allocator) a;
			a.allocate(3)[] = 'x';
			assert(a.peek == "xxx");
		}
}

debug(ae_unittest) @system unittest
{
	struct UnsafeSink
	{
		void put(T)(T _) @system {}
	}

	UnsafeSink s;
	s.putEx("hello");
}

debug(ae_unittest) @system unittest
{
	import core.memory : GC;

	pragma(inline, false)
	static void appendPointer(ref FastAppender!(int*) appender)
	{
		appender.put(new int(42));
	}

	FastAppender!(int*) appender;
	appendPointer(appender);
	assert(!(GC.getAttr(GC.addrOf(appender.peek().ptr)) & GC.BlkAttr.NO_SCAN));
	GC.collect();
	assert(*appender.peek()[0] == 42);
}

debug(ae_unittest) @safe unittest
{
	import std.meta : AliasSeq;

	foreach (T; AliasSeq!(char, ubyte))
	{
		FastAppender!T appender;
		enum written = cast(T) 'x';
		appender.put(written);
		appender.length = appender.capacity + 1;
		assert(appender.peek()[0] == written);
		foreach (value; appender.peek()[1..$])
			assert(value == T.init);
	}
}

debug(ae_unittest) @safe unittest
{
	import std.meta : AliasSeq;

	foreach (T; AliasSeq!(char, ubyte))
	{
		FastAppender!T appender;
		appender.put(cast(T) 'x');
		appender.clear();
		appender.length = 1;
		assert(appender.peek()[0] == T.init);
	}
}

debug(ae_unittest) @system unittest
{
	import core.memory : GC;

	auto appender = FastAppender!ubyte(8192);
	appender.put(ubyte(42));
	auto original = appender.peek().ptr;
	auto bytes = GC.sizeOf(original);
	assert(appender.capacity == bytes);

	// Only require in-place growth when this block has free pages after it.
	// Restore its original size before exercising the appender's growth.
	if (GC.extend(original, bytes, bytes))
	{
		auto restored = GC.realloc(original, bytes);
		assert(restored == original);
		assert(GC.sizeOf(original) == bytes);

		appender.length = bytes;
		appender.put(ubyte(43));
		assert(appender.peek().ptr == original);
		assert(appender.capacity == 2 * bytes);
		assert(appender.peek()[0] == 42);
		assert(appender.peek()[$ - 1] == 43);
	}
}

debug(ae_unittest) @safe unittest
{
	FastAppender!char appender;
	assert(appender.finish() is null);
	appender.put("first");
	auto first = appender.finish();
	assert(appender.length == 0);
	assert(appender.capacity == 0);
	assert(appender.finish() is null);

	appender.put("other");
	auto second = appender.finish();
	assert(first == "first");
	assert(second == "other");
}

debug(ae_unittest) @system unittest
{
	import std.experimental.allocator.mallocator : Mallocator;

	char[] result;
	{
		auto appender = FastAppender!(char, Mallocator)(128);
		appender.put("malloc");
		result = appender.finish();
	}
	assert(result == "malloc");
	Mallocator.instance.deallocate(result);
}

debug(ae_unittest) @system unittest
{
	import std.experimental.allocator.mallocator : Mallocator;

	struct Calls
	{
		size_t[4] allocated, deallocated;
		size_t allocations, deallocations;
	}

	struct RecordingAllocator
	{
		Calls* calls;

		static size_t goodAllocSize(size_t bytes) { return bytes; }

		void[] allocate(size_t bytes)
		{
			calls.allocated[calls.allocations++] = bytes;
			return Mallocator.instance.allocate(bytes);
		}

		bool deallocate(void[] buffer)
		{
			calls.deallocated[calls.deallocations++] = buffer.length;
			return Mallocator.instance.deallocate(buffer);
		}
	}

	Calls calls;
	ushort[] result;
	size_t reservedBytes;
	{
		FastAppender!(ushort, RecordingAllocator) appender;
		appender.allocator = RecordingAllocator(&calls);
		appender.preallocate(128);
		reservedBytes = appender.capacity * ushort.sizeof;
		appender.put(ushort(42), ushort(43));
		assert(calls.allocations == 1);
		assert(calls.allocated[0] == reservedBytes);

		result = appender.finish();
		assert(calls.allocations == 2);
		assert(calls.allocated[1] == 2 * ushort.sizeof);
		assert(calls.deallocations == 1);
		assert(calls.deallocated[0] == reservedBytes);

		appender.put(ushort(44));
		assert(calls.allocations == 3);
		assert(appender.peek()[0] == 44);
	}
	assert(calls.deallocations == 2);
	assert(calls.deallocated[1] == calls.allocated[2]);
	assert(result == [ushort(42), ushort(43)]);
	RecordingAllocator allocator = RecordingAllocator(&calls);
	allocator.deallocate(result);
	assert(calls.deallocations == 3);
	assert(calls.deallocated[2] == calls.allocated[1]);

	int live;
	Calls relocationCalls;
	FastAppender!(RelocationProbe, RecordingAllocator) relocated;
	relocated.allocator = RecordingAllocator(&relocationCalls);
	relocated.preallocate(128);
	import core.lifetime : emplace;
	emplace(relocated.allocate(1).ptr, &live, 7);
	assert(live == 1);

	auto compacted = relocated.finish();
	assert(relocationCalls.allocations == 2);
	assert(live == 1 && compacted[0].id == 7);
	destroy(compacted[0]);
	assert(live == 0);
	relocated.allocator.deallocate(compacted);
}

debug(ae_unittest) private struct RelocationProbe
{
	int* live;
	size_t id;

	this(int* counter, size_t id)
	{
		live = counter;
		this.id = id;
		++*live;
	}

	this(this)
	{
		if (live)
			++*live;
	}

	~this()
	{
		if (live)
			--*live;
	}
}

debug(ae_unittest) private __gshared int backing;

debug(ae_unittest) private struct GlobalPointer
{
	int* p = &backing;
	uint marker = 123;
}

debug(ae_unittest) @system unittest
{
	import std.experimental.allocator.mallocator : Mallocator;
	import std.meta : AliasSeq;

	static struct NoDefault
	{
		int* p;
		uint marker = 123;
		@disable this();
		this(int* p) { this.p = p; }
	}

	static struct NoAssign
	{
		int* p;
		uint marker = 123;
		@disable void opAssign(NoAssign);
	}

	foreach (A; AliasSeq!(GCAllocator, Mallocator))
		foreach (E; AliasSeq!(GlobalPointer, GlobalPointer[2], NoDefault, NoAssign))
		{
			FastAppender!(E, A) appender;
			foreach (_; 0 .. 3000)
			{
				auto slot = appender.allocate(1);
				static if (is(E == GlobalPointer[2]))
					foreach (ref element; slot[0])
						assert(element.p is &backing && element.marker == 123);
				else
					assert(slot[0].p is E.init.p && slot[0].marker == 123);
			}

			static if (is(E == NoDefault))
			{
				appender.put(NoDefault(new int(42)));
				assert(*appender.peek()[$ - 1].p == 42);
			}
		}
}

debug(ae_unittest) @system unittest
{
	import core.lifetime : emplace;
	import std.experimental.allocator.mallocator : Mallocator;
	import std.meta : AliasSeq;

	foreach (A; AliasSeq!(GCAllocator, Mallocator))
	{
		int live;
		FastAppender!(RelocationProbe, A) appender;
		foreach (i; 0 .. 3000)
		{
			emplace(appender.allocate(1).ptr, &live, i);
			assert(live == i + 1);
		}

		auto elements = appender.peek();
		foreach (i, ref element; elements)
			assert(element.id == i && element.live is &live);
		foreach (ref element; elements)
			destroy(element);
		assert(live == 0);
	}
}

debug(ae_unittest) private struct Node
{
	int x;
	FastAppender!Node children;
}

debug(ae_unittest) unittest
{
	import std.experimental.allocator.mallocator : Mallocator;
	import std.meta : AliasSeq;

	static struct PostMove
	{
		void opPostMove(const ref PostMove old) {}
	}

	static struct HasPostMove
	{
		PostMove[1] inner;
	}

	foreach (A; AliasSeq!(GCAllocator, Mallocator))
	{
		static assert(!__traits(compiles, { FastAppender!(PostMove, A) a; a.preallocate(1); }));
		static assert(!__traits(compiles, { FastAppender!(HasPostMove, A) a; a.preallocate(1); }));
	}

	Node node;
	node.children.length = 3;
	assert(node.children.length == 3);
}

debug(ae_unittest) unittest
{
	static void putPure() pure
	{
		static struct Element
		{
			int* p;
			uint marker = 123;
		}

		FastAppender!Element appender;
		appender.put(Element(null));
		assert(appender.peek()[0].marker == 123);
	}

	putPure();
}

debug(ae_unittest) @system unittest
{
	import std.experimental.allocator.mallocator : Mallocator;

	struct ZeroedAllocator
	{
		static ZeroedAllocator instance;
		enum alignment = Mallocator.alignment;

		static void[] allocate(size_t bytes)
		{
			auto buffer = Mallocator.instance.allocate(bytes);
			(cast(ubyte[])buffer)[] = 0;
			return buffer;
		}

		static bool deallocate(void[] buffer)
		{
			return Mallocator.instance.deallocate(buffer);
		}
	}

	static struct Accumulator
	{
		uint value = 123;
		void opAssign(int n) { value += n; }
	}

	static assert(!hasIndirections!Accumulator && !hasElaborateAssign!Accumulator);
	FastAppender!(Accumulator, ZeroedAllocator) appender;
	appender.put(1);
	assert(appender.peek()[0].value == 124);
	appender.uncheckedPut(2);
	assert(appender.peek()[1].value == 125);
}

debug(ae_unittest) @system unittest
{
	import core.lifetime : emplace;
	import std.experimental.allocator.mallocator : Mallocator;
	import std.meta : AliasSeq;

	foreach (A; AliasSeq!(GCAllocator, Mallocator))
		foreach (count; [1, 3000])
		{
			int live;
			FastAppender!(RelocationProbe, A) appender;
			if (count == 1)
				appender.preallocate(1000);
			foreach (i; 0 .. count)
				emplace(appender.allocate(1).ptr, &live, i + 7);

			auto elements = appender.finish();
			assert(live == count && elements.length == count);
			foreach (i, ref element; elements)
				assert(element.id == i + 7 && element.live is &live);
			foreach (ref element; elements)
				destroy(element);
			assert(live == 0);

			static if (is(A == Mallocator))
				Mallocator.instance.deallocate(elements);
		}
}
