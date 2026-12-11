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
import std.experimental.allocator.common : stateSize;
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
/// Storage growth moves elements without
/// calling postblits, constructors, destructors, or move hooks.
/// This leaves pointers into an element pointing at its old address.
/// Element types with opPostMove, directly or in a field, are rejected.
struct FastAppender(I, Allocator = GCAllocator)
{
private:
	enum PAGE_SIZE = 4096;
	enum MIN_SIZE  = PAGE_SIZE / 2 + 1; // smallest size that can expand

	alias T = Unqual!I;

	T* cursor, start, end;
	bool unique; // Holding a unique reference to the buffer?

	void reserve(size_t len) @trusted
	{
		// In a function body, so that T may contain a FastAppender!T.
		static assert(!hasElaborateMove!T, "FastAppender relocates elements bitwise, but "
			~ T.stringof ~ " has opPostMove (directly or in a field)");

		immutable size = cursor-start;
		immutable newSize = size + len;
		immutable capacity = end-start;

		if (start)
		{
			size_t extended = 0;
			static if (is(Allocator == GCAllocator))
			{
				// std.allocator does not have opportunistic extend
				import core.memory : GC;
				extended = GC.extend(start, (newSize - capacity) * T.sizeof,
					(newSize * 2 - capacity) * T.sizeof) / T.sizeof;
			}
			else
			{
				static if (hasMember!(Allocator, "expand"))
				{
					void[] buf = start[0..capacity];
					if (allocator.expand(buf, newSize * T.sizeof))
					{
						assert(buf.ptr == start);
						extended = buf.length / T.sizeof;
					}
				}
			}
			if (extended)
			{
				initializeFresh(start[capacity..extended]);
				end = start + extended;
				return;
			}
		}

		enum minSize = max(1, MIN_SIZE / T.sizeof);
		auto newCapacity = newSize < minSize ? minSize : newSize * 2;

		auto buffer = allocator.allocate(newCapacity * T.sizeof);
		if (!buffer.ptr)
			onOutOfMemoryError();
		scope(failure) allocator.deallocate(buffer);
		auto newStart = cast(T*)buffer.ptr;
		initializeFresh(newStart[size..newCapacity]);

		import core.stdc.string : memcpy;
		if (size)
			memcpy(newStart, start, size * T.sizeof);
		if (unique)
			allocator.deallocate(start[0..capacity]);
		start = newStart;
		cursor = start + size;
		end = start + newCapacity;
		unique = true;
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
		if (cursor && unique)
			allocator.deallocate(start[0..end-start]);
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

	/// Get a reference to the buffer.
	/// Ownership of the buffer is passed to the caller
	/// (Appender will not deallocate it after this call).
	I[] get()
	{
		unique = false;
		return peek();
	}

	/// As with `get`, but ownership is preserved.
	/// The return value is valid until the next allocation,
	/// or until Appender is destroyed.
	I[] peek() @trusted
	{
		return cast(I[])start[0..cursor-start];
	}

	/// How many items can be appended without a reallocation.
	@property size_t capacity()
	{
		return end-start;
	}

	/// Resize backing buffer to the given capacity.
	@property void capacity(size_t value)
	{
		immutable current = end - start;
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
		/// Set the length (up to the current capacity).
		@property void length(size_t value) @trusted
		{
			if (start + value > end)
				preallocate(start + value - end);
			cursor = start + value;
			assert(cursor <= end);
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
			assert(a.get == "");
			immutable C[] s = "bcd";
			a.put(C('a'), s, C('e'));
			assert(a.get == "abcde");
			a.clear();
			assert(a.get == "");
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
			assert(a.get == "xxx");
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
