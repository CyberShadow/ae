/**
 * Reference-counted objects for handling large amounts of raw _data.
 *
 * Using the `Data` type will only place a small object in managed
 * memory, keeping the actual bytes in unmanaged memory.
 *
 * A proxy class (`Memory`) is used to safely allow multiple
 * references to the same block of unmanaged memory.
 *
 * When the `Memory` object is destroyed, the unmanaged memory is
 * deallocated.
 *
 * This has the following advantage over using managed memory (regular
 * D arrays):
 *
 * - Faster allocation and deallocation, since memory is requested from
 *   the OS directly as whole pages.
 *
 * - Greatly reduced chance of memory leaks (on 32-bit platforms) due to
 *   stray pointers.
 *
 * - Overall improved GC performance due to reduced size of managed heap.
 *
 * - Memory is immediately returned to the OS when no more references
 *   remain.
 *
 * - Unlike D arrays, `Data` objects know their reference count,
 *   enabling things like copy-on-write or safely casting away constness.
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

module ae.sys.data;

import core.exception : OutOfMemoryError, onOutOfMemoryError;

import std.algorithm.mutation : move;
import std.traits : hasIndirections, Unqual, isSomeChar;

// https://issues.dlang.org/show_bug.cgi?id=23961
//import ae.utils.array : emptySlice, sliceIndex, bytes, fromBytes;

debug(DATA) import core.stdc.stdio;

version (ae_data_nogc)
	private enum useGC = false;
else
	private enum useGC = true;

static if (useGC)
	import core.memory : GC;

/**
 * A reference to a reference-counted block of memory.
 * Represents a slice of data, which may be backed by managed memory,
 * unmanaged memory, memory-mapped files, etc.
 *
 * Params:
 *  T = the element type. "void" has a special meaning in that memory
 *      will not be default-initialized.
 */
struct TData(T)
if (!hasIndirections!T || is(Unqual!T == void))
{
private:
	// https://issues.dlang.org/show_bug.cgi?id=23961
	import ae.utils.array : emptySlice, sliceIndex, as, asBytes;

	/// Wrapped data
	T[] data;

	/// Reference to the memory of the actual data - may be null to
	/// indicate wrapped data in managed memory.
	/// Used to maintain the reference count to unmanaged data, and
	/// for in-place expands (for appends).
	Memory memory;

	// --- Typed Memory construction helpers

	// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
	static T[] allocateMemory(U)(out Memory memory, size_t initialSize, size_t capacity, scope void delegate(Unqual!U[] contents) /*pure*/ @safe nothrow @nogc fill)
	{
		debug (AE_DEBUG_DATA_GUARD)
			memory = unmanagedNew!GuardMemory(initialSize * T.sizeof, capacity * T.sizeof);
		else
		{
			if (capacity * T.sizeof < OSAllocator.pageSize)
				memory = unmanagedNew!CMemory(initialSize * T.sizeof, capacity * T.sizeof);
			else
				memory = unmanagedNew!OSMemory(initialSize * T.sizeof, capacity * T.sizeof);
		}
		fill(cast(Unqual!U[])memory.contents);
		return cast(T[])memory.contents;
	}

	static T[] allocateMemory(U)(out Memory memory, U[] initialData)
	{
		assert(initialData.length * U.sizeof % T.sizeof == 0, "Unaligned allocation size");
		auto initialSize = initialData.length * U.sizeof / T.sizeof;
		// @trusted to allow copying void[] to void[]
		return allocateMemory!U(memory, initialSize, initialSize, (contents) @trusted { contents[] = initialData[]; });
	}

	static T[] allocateMemory(out Memory memory, size_t initialSize, size_t capacity)
	{
		return allocateMemory!T(memory, initialSize, capacity, (contents) {
			static if (!is(Unqual!T == void))
				contents[] = T.init;
		});
	}

	// --- Concatenation / appending helpers

	// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
	void reallocate(size_t size, size_t capacity, scope void delegate(Unqual!T[] contents) /*pure*/ @safe nothrow @nogc fill)
	{
		Memory newMemory;
		// @trusted to allow copying void[] to void[]
		auto newData = allocateMemory!T(newMemory, size, capacity, (contents) @trusted {
			contents[0 .. this.data.length] = this.data;
			fill(contents[this.data.length .. $]);
		});

		clear();
		this.memory = newMemory;
		this.memory.referenceCount++;
		this.data = newData;
	}

	// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
	void expand(size_t newSize, size_t newCapacity, scope void delegate(Unqual!T[] contents) /*pure*/ @safe nothrow @nogc fill)
	@trusted // Allow slicing data.ptr
	in
	{
		assert(length < newSize);
		assert(newSize <= newCapacity);
	}
	out
	{
		assert(length == newSize);
	}
	do
	{
		if (newCapacity <= capacity)
		{
			auto dataBytes = this.data.asBytes;
			auto pos = memory.contents.sliceIndex(dataBytes); // start position in memory data in bytes
			memory.setSize(pos + newSize * T.sizeof);
			auto oldSize = data.length;
			data = data.ptr[0..newSize];
			fill(cast(Unqual!T[])data[oldSize .. $]);
		}
		else
			reallocate(newSize, newCapacity, fill);
	}

	// Maximum preallocation for append operations.
	enum maxPrealloc = 4*1024*1024; // must be power of 2

	alias Appendable = const(Unqual!T)[];
	static assert(is(typeof((T[]).init ~ Appendable.init)));

	static TData createConcatenation(Appendable left, Appendable right)
	{
		auto newSize = left.length + right.length;
		Memory newMemory;
		// @trusted to allow copying void[] to void[]
		allocateMemory!T(newMemory, newSize, newSize, (contents) @trusted {
			contents[0 .. left.length] = left[];
			contents[left.length .. $] = right[];
		});
		return TData(newMemory);
	}

	TData concat(Appendable right)
	{
		if (right.length == 0)
			return this;
		return createConcatenation(this.data, right);
	}

	TData prepend(Appendable left)
	{
		if (left.length == 0)
			return this;
		return createConcatenation(left, this.data);
	}

	static size_t getPreallocSize(size_t length)
	{
		import ae.utils.math : isPowerOfTwo, nextPowerOfTwo;
		static assert(isPowerOfTwo(maxPrealloc));

		if (length < maxPrealloc)
			return nextPowerOfTwo(length);
		else
			return ((length-1) | (maxPrealloc-1)) + 1;
	}

	TData append(Appendable right)
	{
		if (right.length == 0)
			return this;
		size_t newLength = length + right.length;
		// @trusted to allow copying void[] to void[]
		expand(newLength, getPreallocSize(newLength), (contents) @trusted {
			contents[] = right[];
		});
		return this;
	}

	// --- Conversion helpers

	void assertUnique() const
	{
		assert(
			(data is null)
			||
			(memory && memory.referenceCount == 1)
		);
	}

	void becomeUnique()
	out
	{
		assertUnique();
	}
	do
	{
		if (!memory) // null, empty, or GC-owned data
			this = TData(data);
		else
		if (memory.referenceCount > 1)
			this = TData(data);
	}

	debug invariant
	{
		if (data.length == 0)
			assert(memory is null, "Zero-length Data pinning Memory");
		if (memory)
			assert(memory.referenceCount > 0, "Data referencing Memory with bad reference count");
	}

public:
	// --- Lifetime - construction

	// TODO: overload the constructor on scope/non-scope to detect when to reallocate?
	// https://issues.dlang.org/show_bug.cgi?id=23941

	/**
	 * DWIM constructor for creating a new instance wrapping the given data.
	 *
	 * In the current implementation, `data` is always copied into the
	 * new instance, however past and future implementations may not
	 * guarantee this (`wrapGC`-like construction may be used
	 * opportunistically instead).
	 */
	this(U)(U[] data)
	if (is(typeof({ U[] u; T[] t = u.dup; })))
	{
		if (data is null)
			this.data = null;
		else
		if (data.length == 0)
			this.data = emptySlice!T;
		else
		// if (forceReallocation || GC.addrOf(data.ptr) is null)
		{
			// copy (emplace) into unmanaged memory
			this.data = allocateMemory(this.memory, data);
			this.memory.referenceCount++;
		}
		// else
		// {
		// 	// just save a reference
		// 	this.data = data;
		// }

		assert(this.length * T.sizeof == data.length * U.sizeof);
	}

	/// Create a new null-like instance.
	this(typeof(null) n)
	{
	}

	deprecated this(U)(U[] data)
	if (is(T == ubyte) &&
		!is(typeof({ U[] u; T[] t = u.dup; })) &&
		is(typeof({ U[] u; void[] t = u.dup; })))
	{
		const(void)[] v = data;
		this(cast(const(ubyte)[])v);
	}

	/// Create a new instance with given size/capacity. Capacity defaults to size.
	this(size_t size, size_t capacity = 0)
	in
	{
		assert(capacity == 0 || size <= capacity);
	}
	do
	{
		if (!capacity)
			capacity = size;

		if (capacity)
		{
			this.data = allocateMemory(this.memory, size, capacity);
			this.memory.referenceCount++;
		}
		else
		{
			memory = null;
			this.data = null;
		}

		assert(this.length == size);
	}

	/// Allow assigning null to clear.
	void opAssign(typeof(null))
	{
		clear();
	}

	/// Create a new instance which slices some range of managed (GC-owned) memory.
	/// Does not copy the data.
	static if (useGC)
	static TData wrapGC(T[] data)
	{
		assert(data.length == 0 || GC.addrOf(data.ptr) !is null, "wrapGC data must be GC-owned");
		TData result;
		result.data = data;
		return result;
	}

	/// Create a new instance slicing all of the given memory's contents.
	this(Memory memory)
	{
		this.memory = memory;
		this.memory.referenceCount++;
		this.data = cast(T[])memory.contents;
	}

	this(this) @safe
	{
		if (memory)
		{
			memory.referenceCount++;
			debug (DATA_REFCOUNT) debugLog("%p -> %p: Incrementing refcount to %d", cast(void*)&this, cast(void*)memory, memory.referenceCount);
		}
		else
			debug (DATA_REFCOUNT) debugLog("%p -> %p: this(this) with no memory", cast(void*)&this, cast(void*)memory);
	}

	// --- Lifetime - destruction

	// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
	~this() /*pure*/ @trusted nothrow @nogc
	{
		clear();
		// https://issues.dlang.org/show_bug.cgi?id=13809
		// (cast(void delegate() pure nothrow @nogc)&clear)();
	}

	/// Unreference contents, freeing it if this was the last reference.
	void clear() nothrow @nogc
	{
		if (memory)
		{
			assert(memory.referenceCount > 0, "Dangling pointer to Memory");
			memory.referenceCount--;
			debug (DATA_REFCOUNT) debugLog("%p -> %p: Decrementing refcount to %d", cast(void*)&this, cast(void*)memory, memory.referenceCount);
			if (memory.referenceCount == 0)
				unmanagedDelete(memory);

			memory = null;
		}

		this.data = null;
	}

	// This used to be an unsafe method which deleted the wrapped data.
	// Now that Data is refcounted, this simply calls clear() and
	// additionally asserts that this Data is the only Data holding
	// a reference to the memory.
	deprecated void deleteContents()
	out
	{
		assert(memory is null);
	}
	do
	{
		if (memory)
		{
			assert(memory.referenceCount == 1, "Attempting to call deleteContents with more than one reference");
			clear();
		}
	}

	// --- Lifetime - conversion

	/// Returns an instance with the same data as the current instance, and a reference count of 1.
	/// The current instance is cleared.
	/// If the current instance already has a reference count of 1, no copying is done.
	TData ensureUnique()
	{
		becomeUnique();
		return move(this);
	}

	/// Soft (memory-safe) cast:
	/// Cast contents to another type, and returns an instance with that contents.
	/// Constness is preserved. No copying is done.
	auto asDataOf(U)()
	if (is(typeof(this.data.asBytes.as!(U[])) == U[]))
	{
		TData!U result;
		result.data = this.data.asBytes.as!(U[]);
		result.memory = this.memory;
		if (result.memory)
			result.memory.referenceCount++;
		return result;
	}

	/// Hard (normally memory-unsafe) cast:
	/// Cast contents to another type, and returns an instance with that contents.
	/// The current instance is cleared. U may have an incompatible constness.
	/// To enforce memory safety, the current instance must be the only one
	/// holding a reference to the data (call `ensureUnique` first).
	/// No copying is done.
	TData!U castTo(U)()
	if (!hasIndirections!U)
	{
		assertUnique();

		TData!U result;
		result.data = cast(U[])data;
		result.memory = this.memory;
		this.data = null;
		this.memory = null;
		return result;
	}

	// --- Contents access

	private enum enterImpl = q{
		// We must make a copy of ourselves to ensure that, should
		// `fn` overwrite the `this` instance, the passed contents
		// slice remains valid.
		auto self = this;
		scope data = self.data; // Add `scope` attribute
		return fn(data);
	};

	/// Get temporary access to the data referenced by this Data instance.
	// This non-templated overload set exists to allow
	// lambda functions (anonymous function templates).
	void enter(scope void delegate(scope T[])                          fn)                          { mixin(enterImpl); }
	void enter(scope void delegate(scope T[]) @safe                    fn) @safe                    { mixin(enterImpl); } /// ditto
	// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
	// void enter(scope void delegate(scope T[])       pure               fn)       pure               { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[]) @safe pure               fn) @safe pure               { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[])            nothrow       fn)            nothrow       { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[]) @safe      nothrow       fn) @safe      nothrow       { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[])       pure nothrow       fn)       pure nothrow       { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[]) @safe pure nothrow       fn) @safe pure nothrow       { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[])                    @nogc fn)                    @nogc { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[]) @safe              @nogc fn) @safe              @nogc { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[])       pure         @nogc fn)       pure         @nogc { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[]) @safe pure         @nogc fn) @safe pure         @nogc { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[])            nothrow @nogc fn)            nothrow @nogc { mixin(enterImpl); } /// ditto
	void enter(scope void delegate(scope T[]) @safe      nothrow @nogc fn) @safe      nothrow @nogc { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[])       pure nothrow @nogc fn)       pure nothrow @nogc { mixin(enterImpl); } /// ditto
	// void enter(scope void delegate(scope T[]) @safe pure nothrow @nogc fn) @safe pure nothrow @nogc { mixin(enterImpl); } /// ditto

	// https://issues.dlang.org/show_bug.cgi?id=23956
	// void enter(scope void delegate(scope const(T)[])                          fn) const                          { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe                    fn) const @safe                    { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])       pure               fn) const       pure               { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe pure               fn) const @safe pure               { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])            nothrow       fn) const            nothrow       { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe      nothrow       fn) const @safe      nothrow       { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])       pure nothrow       fn) const       pure nothrow       { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe pure nothrow       fn) const @safe pure nothrow       { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])                    @nogc fn) const                    @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe              @nogc fn) const @safe              @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])       pure         @nogc fn) const       pure         @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe pure         @nogc fn) const @safe pure         @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])            nothrow @nogc fn) const            nothrow @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe      nothrow @nogc fn) const @safe      nothrow @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[])       pure nothrow @nogc fn) const       pure nothrow @nogc { mixin(enterImpl); }
	// void enter(scope void delegate(scope const(T)[]) @safe pure nothrow @nogc fn) const @safe pure nothrow @nogc { mixin(enterImpl); }

	// For everything else, there is a template overload.
	// Note: Dg is a IFTI-inferred parameter due to
	// https://issues.dlang.org/show_bug.cgi?id=23955
	auto enter(this This, Dg)(scope Dg fn) { mixin(enterImpl); }

	/// Put a copy of the data on D's managed heap, and return it.
	T[] toGC() const
	{
		return data.dup;
	}

	// deprecated alias toHeap = toGC;
	// https://issues.dlang.org/show_bug.cgi?id=23954
	deprecated T[] toHeap() const { return toGC(); }

	/**
	   Get the referenced data. Unsafe!

	   All operations on the returned contents must be accompanied by
	   a live reference to the `Data` object, in order to keep a
	   reference towards the Memory owning the contents.

	   Be sure not to lose `Data` references while using their contents!
	   For example, avoid code like this:
	   ----
	   getSomeData()        // returns Data
		   .unsafeContents  // returns ubyte[]
		   .useContents();  // uses the ubyte[] ... while there is no Data to reference it
	   ----
	   The `Data` return value may be unreachable once `.unsafeContents` is evaluated.
	   Use `.toGC` instead of `.unsafeContents` in such cases to safely get a GC-owned copy,
	   or use `.enter(contents => ...)` to safely get a temporary reference.
	*/
	@property inout(T)[] unsafeContents() inout @system { return this.data; }

	// deprecated alias contents = unsafeContents;
	// https://issues.dlang.org/show_bug.cgi?id=23954
	deprecated @property inout(T)[] contents() inout @system { return this.data; }

	deprecated @property Unqual!T[] mcontents() @system
	{
		becomeUnique();
		return cast(Unqual!T[])data;
	}

	// --- Array-like operations

	/// 
	@property size_t length() const
	{
		return data.length;
	}
	alias opDollar = length; /// ditto

	deprecated @property inout(T)* ptr() inout { return unsafeContents.ptr; }

	deprecated @property Unqual!T* mptr() @system { return mcontents.ptr; }

	bool opCast(T)() const
		if (is(T == bool))
	{
		return data !is null;
	} ///

	/// Return the maximum value that can be set to `length` without causing a reallocation
	@property size_t capacity() const
	{
		if (memory is null)
			return length;
		// We can only safely expand if the memory slice is at the end of the used unmanaged memory block,
		// or, if we are the only reference.
		auto dataBytes = this.data.asBytes;
		auto pos = memory.contents.sliceIndex(dataBytes); // start position in memory data in bytes
		auto end = pos + dataBytes.length;                // end   position in memory data in bytes
		assert(end <= memory.size);
		if ((end == memory.size || memory.referenceCount == 1) && end < memory.capacity)
			return (memory.capacity - pos) / T.sizeof; // integer division truncating towards zero
		else
			return length;
	}

	/// Resize contents
	@property void length(size_t newLength)
	{
		if (newLength == length) // no change
			return;
		if (newLength < length)  // shorten
		{
			if (!newLength)
				this = TData(emptySlice!T);
			else
				data = data[0..newLength];
		}
		else                 // lengthen
			expand(newLength, newLength, (contents) {
				static if (!is(Unqual!T == void))
					contents[] = T.init;
			});
	}

	/// Create a copy of the data
	@property This dup(this This)()
	{
		return This(this.data);
	}

	/// Create a new `Data` containing the concatenation of `this` and `data`.
	/// Does not preallocate for successive appends.
	template opBinary(string op) if (op == "~")
	{
		TData opBinary(Appendable data)
		{
			return concat(data);
		} ///

		TData opBinary(TData data)
		{
			return concat(data.data);
		} ///

		static if (!is(Unqual!T == void))
		TData opBinary(T value)
		{
			return concat((&value)[0..1]);
		} ///

		static if (is(T == ubyte))
		deprecated TData opBinary(const(void)[] data)
		{
			return concat(cast(Appendable)data);
		}
	}

	/// Create a new `Data` containing the concatenation of `data` and `this`.
	/// Does not preallocate for successive appends.
	template opBinaryRight(string op) if (op == "~")
	{
		TData opBinaryRight(Appendable data)
		{
			return prepend(data);
		} ///

		static if (!is(Unqual!T == void))
		TData opBinaryRight(T value)
		{
			return prepend((&value)[0..1]);
		} ///

		static if (is(T == ubyte))
		deprecated TData opBinaryRight(const(void)[] data)
		{
			return prepend(cast(Appendable)data);
		}
	}

	/// Append data to this `Data`.
	/// Unlike concatenation (`a ~ b`), appending (`a ~= b`) will preallocate.
	template opOpAssign(string op) if (op == "~")
	{
		TData opOpAssign(Appendable data)
		{
			return append(data);
		} ///

		TData opOpAssign(TData data)
		{
			return append(data.data);
		} ///

		static if (!is(Unqual!T == void))
		TData opOpAssign(T value)
		{
			return append((&value)[0..1]);
		} ///

		static if (is(T == ubyte))
		deprecated TData opOpAssign(const(void)[] data)
		{
			return append(cast(Appendable)data);
		}
	}

	/// Access an individual item.
	static if (!is(Unqual!T == void))
	T opIndex(size_t index)
	{
		return data[index];
	}

	/// Write an individual item.
	static if (is(typeof(data[0] = T.init)))
	T opIndexAssign(T value, size_t index)
	{
		return data[index] = value;
	}

	/// Returns a `Data` pointing at a slice of this `Data`'s contents.
	TData opSlice()
	{
		return this;
	}

	/// ditto
	TData opSlice(size_t x, size_t y)
	in
	{
		assert(x <= y);
		assert(y <= length);
	}
	out(result)
	{
		assert(result.length == y-x);
	}
	do
	{
		if (x == y)
			return TData(emptySlice!T);
		else
		{
			TData result = this;
			result.data = result.data[x .. y];
			return result;
		}
	}

	package(ae) // TODO: is this a good API?
	sizediff_t indexOf(const(T)[] needle) const
	{
		static if (is(typeof(imported!q{ae.utils.array}.indexOf(this.data, needle))))
			return imported!q{ae.utils.array}.indexOf(this.data, needle);
		else
		static if (is(typeof(imported!q{std.string}.indexOf(this.data, needle))))
			return imported!q{std.string}.indexOf(this.data, needle);
		else
		{
			if (this.data.length >= needle.length)
				foreach (i; 0 .. this.data.length - needle.length + 1)
					if (this.data[i .. i + needle.length] == needle)
						return i;
			return -1;
		}
	}

	bool opEquals(ref TData other) const { return data == other.data; }
	bool opEquals(TData other) const { return data == other.data; }
	bool opEquals(scope T[] other) const { return data == other; }

	package(ae) // ditto
	static if (is(T == ubyte))
	deprecated sizediff_t indexOf(const(void)[] needle) const
	{
		return indexOf(cast(const(ubyte)[])needle);
	}

	// --- Range operations

	/// Range primitive.
	@property bool empty() const { return length == 0; }
	static if (!is(Unqual!T == void))
	T front() { return data[0]; } ///
	void popFront() { this = this[1 .. $]; } ///

	// /// Return a new `Data` for the first `size` bytes, and slice this instance from size to end.
	// Data popFront(size_t size)
	// in
	// {
	// 	assert(size <= length);
	// }
	// do
	// {
	// 	Data result = this;
	// 	result.contents = contents[0..size];
	// 	this  .contents = contents[size..$];
	// 	return result;
	// }
}

debug(ae_unittest) unittest
{
	import core.exception : AssertError;
	import core.memory : GC;
	import std.exception : assertThrown;
	import ae.utils.array : emptySlice;

	alias AliasSeq(TList...) = TList;
	foreach (B; AliasSeq!(ubyte, uint, char, void))
	{
		alias Ts = AliasSeq!(B, const(B), immutable(B));
		foreach (T; Ts)
		{
			// Template instantiation
			{
				TData!T d;
				cast(void) d;
			}
			// .enter type
			{
				TData!T d;
				d.enter((scope contents) { T[] _ = contents; });
			}
			// .enter with functors
			{
				import ae.utils.functor.primitives : functor;
				TData!T d;
				d.enter(functor!((contents) {
					assert(contents == d.unsafeContents);
				}));
			}
			// // .enter with const
			// {
			// 	const TData!T d;
			// 	d.enter((scope contents) { const T[] _ = contents; });
			// }
			// .enter with return value
			{
				TData!T d;
				auto l = d.enter((T[] contents) => contents.length);
				assert(l == d.length);
			}
			// Construction from typeof(null)
			{
				auto d = TData!T(null);
				assert(d.length == 0);
				assert(d.unsafeContents.ptr is null);
			}
			// Construction from null slice
			{
				T[] arr = null;
				auto d = TData!T(arr);
				assert(d.length == 0);
				assert(d.unsafeContents.ptr is null);
			}
			// Construction from non-null empty
			{
				auto d = TData!T(emptySlice!T());
				assert(d.length == 0);
				assert(d.unsafeContents.ptr !is null);
			}
			// Construction from non-empty non-GC slice
			{
				T[5] arr = void;
				assert(GC.addrOf(arr.ptr) is null);
				auto d = TData!T(arr[]);
				assert(d.length == 5);
				assert(d.unsafeContents.ptr !is null);
				assert(GC.addrOf(d.unsafeContents.ptr) is null);
			}
			// Construction from non-empty GC slice
			{
				T[] arr = new T[5];
				assert(GC.addrOf(arr.ptr) !is null);
				auto d = TData!T(arr);
				assert(d.length == 5);
				assert(d.unsafeContents.ptr !is null);
				assert(GC.addrOf(d.unsafeContents.ptr) is null);
			}
			// wrapGC from GC slice
			static if (useGC)
			{{
				T[] arr = new T[5];
				auto d = TData!T.wrapGC(arr);
				assert(d.length == 5);
				assert(d.unsafeContents.ptr is arr.ptr);
			}}
			// wrapGC from non-GC slice
			static if (useGC)
			{{
				static T[5] arr = void;
				assertThrown!AssertError(TData!T.wrapGC(arr[]));
			}}
			// .capacity
			{
				T[] arr = new T[5];
				auto d = TData!T(arr);
				assert(d.capacity >= 5);
				auto d2 = d[0 .. 3];
				assert(d2.capacity == 3);
				d = null;
				assert(d2.capacity >= 5); // Sole reference; safe to expand over old data
			}

			// Try a bunch of operations with different kinds of instances
			static T[5] arr = void;
			TData!T delegate()[] generators = [
				delegate () => TData!T(),
				delegate () => TData!T(null),
				delegate () => TData!T(T[].init),
				delegate () => TData!T(arr[]),
				delegate () => TData!T(arr[0 .. 0]),
				delegate () => TData!T(arr[].dup),
				delegate () => TData!T(arr[].dup[0 .. 0]),
			];
			static if (useGC)
				generators ~= [
					delegate () => TData!T.wrapGC(arr[].dup),
					delegate () => TData!T.wrapGC(arr[].dup[0 .. 0]),
				];
			static if (is(B == void))
				foreach (B2; AliasSeq!(ubyte, uint, char, void))
					foreach (T2; AliasSeq!(B2, const(B2), immutable(B2)))
						static if (is(typeof({ T2[] u; T[] t = u; })))
						{
							static T2[5] arr2 = void;
							generators ~= [
								delegate () => TData!T(T2[].init),
								delegate () => TData!T(arr2[]),
								delegate () => TData!T(arr2[0 .. 0]),
								delegate () => TData!T(arr2[].dup),
								delegate () => TData!T(arr2[].dup[0 .. 0]),
							];
							static if (useGC)
								generators ~= [
									delegate () => TData!T.wrapGC(arr2[].dup),
								//	delegate () => TData!T.wrapGC(arr2[].dup[0 .. 0]), // TODO: why not?
								];
						}
			foreach (generator; generators)
			{
				// General coherency
				{
					auto d = generator();
					auto length = d.length;
					auto contents = d.unsafeContents;
					assert(contents.length == length);
					size_t entered;
					d.enter((enteredContents) {
						assert(enteredContents is contents);
						entered++;
					});
					assert(entered == 1);
					assert(d.dup.unsafeContents == contents);
				}
				// Lifetime with .enter
				{
					auto d = generator();
					d.enter((contents) {
						d = typeof(d)(null);
						(cast(ubyte[])contents)[] = 42;
					});
				}
				// toGC
				{
					auto d = generator();
					auto contents = d.unsafeContents;
					assert(d.toGC() == contents);
				}
				// In-place expansion (resize to capacity)
				{
					auto d = generator();
					auto oldContents = d.unsafeContents;
					d.length = d.capacity;
					assert(d.unsafeContents.ptr == oldContents.ptr);
				}
				// Copying expansion (resize past capacity)
				{
					auto d = generator();
					auto oldContents = d.unsafeContents;
					d.length = d.capacity + 1;
					assert(d.unsafeContents.ptr != oldContents.ptr);
				}
				// Equality
				{
					auto d1 = generator();
					auto d2 = generator();
					assert(d1 == d2);
				}
				// Concatenation
				{
					void test(L, R)(L left, R right)
					{
						{
							auto result = left ~ right;
							assert(result.length == left.length + right.length);
							// TODO: test contents, need opEquals?
						}
						static if (!is(Unqual!T == void))
						{
							if (left.length)
							{
								auto result = left[0] ~ right;
								assert(result.length == 1 + right.length);
							}
							if (right.length)
							{
								auto result = left ~ right[0];
								assert(result.length == left.length + 1);
							}
						}
					}

					foreach (generator2; generators)
					{
						test(generator(), generator2());
						test(generator().toGC, generator2());
						test(generator(), generator2().toGC);
					}
				}
				// Appending
				{
					void test(L, R)(L left, R right)
					{
						{
							auto result = left;
							result ~= right;
							assert(result.length == left.length + right.length);
							// TODO: test contents, need opEquals?
						}
						static if (!is(Unqual!T == void))
						{
							if (right.length)
							{
								auto result = left;
								result ~= right[0];
								assert(result.length == left.length + 1);
							}
						}
					}

					foreach (generator2; generators)
					{
						test(generator(), generator2());
						// test(generator().toGC, generator2());
						test(generator(), generator2().toGC);
					}
				}
				// Slicing to zero
				{
					auto l = generator().length;
					foreach (n; [0, l/2, l])
					{
						auto d = generator();
						d = d[n .. n];
						assert(d == d);
					}
				}
				// Shrinking to zero
				{
					auto d = generator();
					d.length = 0;
					assert(d == d);
				}
				// Reference count
				{
					auto d = generator();
					if (d.memory)
					{
						assert(d.memory.referenceCount == 1);
						{
							auto s = d[1..4];
							assert(d.memory.referenceCount == 2);
							cast(void) s;
						}
						assert(d.memory.referenceCount == 1);
					}
				}
			}

			// Test effects of construction from various sources
			{
				void testSource(S)(S s)
				{
					void testData(TData!T d)
					{
						// Test true-ish-ness
						assert(!! s == !! d);
						// Test length
						static if (is(typeof(s.length)))
							assert(s.length * s[0].sizeof == d.length * T.sizeof);
						// Test content
						assert(s == d.unsafeContents);
					}
					// Construction
					testData(TData!T(s));
					// wrapGC
					static if (useGC)
						static if (is(typeof(*s.ptr) == T))
							if (GC.addrOf(s.ptr))
								testData(TData!T.wrapGC(s));
					// Appending
					{
						TData!T d;
						d ~= s;
					}
				}
				testSource(null);
				testSource(T[].init);
				testSource(arr[]);
				testSource(arr[0 .. 0]);
				testSource(arr[].dup);
				testSource(arr[].dup[0 .. 0]);
				testSource(arr[].idup);
				testSource(arr[].idup[0 .. 0]);
				static if (is(B == void))
					foreach (B2; AliasSeq!(ubyte, uint, char, void))
						foreach (T2; AliasSeq!(B2, const(B2), immutable(B2)))
							static if (is(typeof({ T2[] u; T[] t = u; })))
							{
								static T2[5] arr2 = void;
								testSource(T2[].init);
								testSource(arr2[]);
								testSource(arr2[0 .. 0]);
								testSource(arr2[].dup);
								testSource(arr2[].dup[0 .. 0]);
							}
			}

			foreach (U; Ts)
			{
				// Construction from compatible slice
				{
					U[] u;
					TData!T(u);
					static if (useGC)
						static if (is(typeof({ T[] t = u; })))
							cast(void) TData!T.wrapGC(u);
				}
			}
		}
	}
}

// pure/@safe/nothrow/@nogc compilation test
// No pure due to https://issues.dlang.org/show_bug.cgi?id=23959
debug(ae_unittest) /*pure*/ @safe nothrow @nogc unittest
{
	TData!ubyte d;
	d.enter((scope contents) { ubyte[] _ = contents; });
	d = TData!ubyte(null);
	assert(d.length == 0);

	ubyte[] arr1 = null;
	d = TData!ubyte(arr1);

	ubyte[0] arr2;
	d = TData!ubyte(arr2[]);

	ubyte[5] arr3 = void;
	d = TData!ubyte(arr3[]);

	d.enter((contents) {
		d = typeof(d)(null);
		(cast(ubyte[])contents)[] = 42;
	});

	d.length = d.length + 1;
	d.length = d.capacity;

	d = d ~ d;
	d ~= d;
	d.enter((contents) {
		d = d ~ contents;
		d = contents ~ d;
		d ~= contents;
	});
}

debug(ae_unittest) unittest
{
	import std.format : format;
	assert(format!"%s"(TData!char("hello")) == "hello");
}

/// Get the underlying type of a `TData`.
/// (For `Data`, this will be `ubyte`.)
template DataElementType(D)
if (is(D == TData!T, T))
{
	static if (is(D == TData!T, T))
		alias DataElementType = T;
}
static assert(is(DataElementType!Data == ubyte));

/// The most common use case of manipulating unmanaged memory is
/// working with raw bytes, whether they're received from the network,
/// read from a file, or elsewhere.
alias Data = TData!ubyte;

// ************************************************************************

deprecated("legacy transitive import - please `import ae.sys.dataset;`.")
public import ae.sys.dataset : copyTo, joinData, joinToHeap, DataVec, shift, bytes, DataSetBytes;

deprecated alias DataWrapper = Memory;

package(ae) // TODO: is this a good API?
T as(T)(Data data)
{
	assert(data.length == T.sizeof, "Incorrect data size");
	return data.asDataOf!T.front;
}

package(ae) // TODO: is this a good API?
T pop(T)(ref Data data)
{
	assert(data.length >= T.sizeof, "Insufficient bytes in data");
	auto result = data[0 .. T.sizeof].asDataOf!T.front;
	data = data[T.sizeof .. $];
	return result;
}

// ************************************************************************

/// Base abstract class which owns a block of memory.
abstract class Memory
{
	sizediff_t referenceCount = 0; /// Reference count.
	abstract @property inout(ubyte)[] contents() inout pure @safe nothrow @nogc; /// The owned memory
	abstract @property size_t size() const pure @safe nothrow @nogc;  /// Length of `contents`.
	abstract void setSize(size_t newSize) pure @safe nothrow @nogc; /// Resize `contents` up to `capacity`.
	abstract @property size_t capacity() const pure @safe nothrow @nogc; /// Maximum possible size.

	debug ~this() nothrow @nogc
	{
		debug(DATA_REFCOUNT) debugLog("%.*s.~this, referenceCount==%d", this.classinfo.name.length, this.classinfo.name.ptr, referenceCount);
		assert(referenceCount == 0, "Deleting Memory with non-zero reference count");
	}
}

/// Set threshold of allocated memory to trigger a garbage collection.
static if (useGC)
void setGCThreshold(size_t value) { collectThreshold = value; }

// ************************************************************************

package:

/// How many bytes are currently in `Data`-owned memory.
static /*thread-local*/ size_t dataMemory, dataMemoryPeak;
/// How many `Memory` instances there are live currently.
static /*thread-local*/ uint   dataCount;
/// How many allocations have been done so far.
static /*thread-local*/ uint   allocCount;

/// Allocate and construct a new class in `malloc`'d memory.
C unmanagedNew(C, Args...)(auto ref Args args) @trusted
if (is(C == class))
{
	import std.conv : emplace;
	enum size = __traits(classInstanceSize, C);
	auto p = unmanagedAlloc(size);
	emplace!C(p[0..size], args);
	return cast(C)p;
}

/// Delete a class instance created with `unmanagedNew`.
void unmanagedDelete(C)(C c) nothrow @nogc
if (is(C == class))
{
	// Add attributes to object.destroy by cast:
	// - Add @nogc.
	//   Object.~this is not @nogc, but allocating in a destructor crashes the GC anyway,
	//   so all class destructors are already effectively @nogc.
	// - Add pure as well.
	//   Memory implementations may have impure destructors,
	//   such as closing file descriptors for memory-mapped files.
	//   However, implementations SHOULD be pure as far as the program's state is concerned.
	static void callDestroy(C c) nothrow { c.destroy(); }
	// No pure due to: https://issues.dlang.org/show_bug.cgi?id=23959
	(cast(void function(C) /*pure*/ nothrow @nogc) &callDestroy)(c);

	unmanagedFree(cast(void*)c);
}

void* unmanagedAlloc(size_t sz) pure nothrow @nogc
{
	import core.stdc.stdlib : malloc;

	// Cast to add `pure` to malloc.
	// Allocating with `new` is pure, and so should be malloc.
	alias PureMalloc = extern (C) void* function(size_t) pure nothrow @nogc @system;
	auto p = (cast(PureMalloc) &malloc)(sz);

	debug(DATA_REFCOUNT) debugLog("? -> %p: Allocating via malloc (%d bytes)", p, cast(uint)sz);

	if (!p)
		//throw new OutOfMemoryError();
		onOutOfMemoryError(); // @nogc

	//GC.addRange(p, sz);
	return p;
}

void unmanagedFree(void* p) pure nothrow @nogc
{
	import core.stdc.stdlib : free;

	if (p)
	{
		debug(DATA_REFCOUNT) debugLog("? -> %p: Deleting via free", p);

		//GC.removeRange(p);

		// Cast to add `pure` to free.
		// Same rationale as for malloc.
		alias PureFree = extern (C) void function(void* ptr) pure nothrow @nogc @system;
		(cast(PureFree) &free)(p);
	}
}

version (Windows)
	import core.sys.windows.windows;
else
{
	import core.sys.posix.unistd;
	import core.sys.posix.sys.mman;
}

static if (useGC)
{
	/// Threshold of allocated memory to trigger a collect.
	__gshared size_t collectThreshold = 8*1024*1024; // 8MB
	/// Counter towards the threshold.
	/*thread-local*/ size_t allocatedThreshold;
}

/// Some form of dynamically-allocated memory.
/// Implementation is provided by the Allocator parameter.
/*private*/ class DynamicMemory(Allocator) : Memory
{
	/// Pointer to actual data.
	ubyte* data;
	/// Used size. Needed for safe appends.
	size_t _size;
	/// Allocated capacity.
	size_t _capacity;

	static if (useGC)
	{
		deprecated alias collectThreshold = .collectThreshold;
		deprecated alias allocatedThreshold = .allocatedThreshold;
	}

	/// Create a new instance with given capacity.
	this(size_t size, size_t capacity) pure @trusted nothrow @nogc
	{
		// Add attributes to the implementation by cast:
		// - Add pure.
		//   - The implementation is "pure" in the same way that the D
		//     garbage collector is "pure", even though it has global state.
		// - Add @nogc.
		//   - There are a few common use cases for the @nogc attribute:
		//     1. The entire program does not use the GC (and probably does not even link to one).
		//     2. The program does use the GC, but some sections should not
		//        (e.g. they perform only performance-sensitive computations
		//        and accidental GC allocations should be caught and avoided).
		//     3. The code is a library which wants to be usable by either GC or @nogc programs.
		//   - The second case is the most common in my personal experience,
		//     so by default we assume that a GC is present but still offer a @nogc interface.
		//   - We do this to offer better memory usage and reclaim memory faster
		//     when Data instances are on the D GC heap, but are unreferenced.
		//   - To actually use this module without the D GC, compile with -version=ae_data_nogc.
		//   - (Ideally, we would offer both a @nogc and non-@nogc interface,
		//     and let the caller's @nogc-ness select which one is used,
		//     in the same way that the compiler can choose between a @nogc and non-@nogc overload,
		//     however this is not currently feasible to implement.)
		(cast(void delegate(size_t size, size_t capacity) pure @trusted nothrow @nogc)&thisImpl)(size, capacity);
	}

	private final void thisImpl(size_t size, size_t capacity) @trusted nothrow
	{
		data = cast(ubyte*)Allocator.allocate(/*ref*/ capacity);
		static if (useGC)
			if (data is null)
			{
				debug(DATA) fprintf(stderr, "Garbage collect triggered by failed Data allocation of %llu bytes... ", cast(ulong)capacity);
				GC.collect();
				debug(DATA) fprintf(stderr, "Done\n");
				data = cast(ubyte*)Allocator.allocate(/*ref*/ capacity);
				.allocatedThreshold = 0;
			}
		if (data is null)
		{
			debug (AE_DEBUG_DATA_LEAK) dumpDataAllocations();
			onOutOfMemoryError();
		}

		dataMemory += capacity;
		if (dataMemoryPeak < dataMemory)
			dataMemoryPeak = dataMemory;
		dataCount ++;
		allocCount ++;

		this._size = size;
		this._capacity = capacity;

		debug (AE_DEBUG_DATA_LEAK) trackAllocation(this);

		static if (useGC)
		{
			// also collect
			.allocatedThreshold += capacity;
			if (.allocatedThreshold > .collectThreshold)
			{
				debug(DATA) fprintf(stderr, "Garbage collect triggered by total allocated Data exceeding threshold... ");
				GC.collect();
				debug(DATA) fprintf(stderr, "Done\n");
				.allocatedThreshold = 0;
			}
		}
	}

	/// Destructor - destroys the wrapped data.
	~this() @nogc
	{
		debug (AE_DEBUG_DATA_LEAK) untrackAllocation(this);
		Allocator.deallocate(data, capacity);
		data = null;
		// If Memory is created and manually deleted, there is no need to cause frequent collections
		static if (useGC)
		{
			if (.allocatedThreshold > capacity)
				.allocatedThreshold -= capacity;
			else
				.allocatedThreshold = 0;
		}

		dataMemory -= capacity;
		dataCount --;
	}

	@property override
	size_t size() const pure @safe nothrow @nogc { return _size; }

	@property override
	size_t capacity() const pure @safe nothrow @nogc { return _capacity; }

	override void setSize(size_t newSize) pure @safe nothrow @nogc
	{
		assert(newSize <= capacity);
		_size = newSize;
	}

	@property override
	inout(ubyte)[] contents() inout pure @trusted nothrow @nogc
	{
		return data[0 .. _size];
	}
}

// TODO: Maybe use std.experimental.allocator, one day.
// One blocker is that it needs to stop pretending the page size is 4096 everywhere.

private struct OSAllocator
{
	static immutable size_t pageSize;

	shared static this()
	{
		version (Windows)
		{
			import core.sys.windows.winbase : GetSystemInfo, SYSTEM_INFO;

			SYSTEM_INFO si;
			GetSystemInfo(&si);
			pageSize = si.dwPageSize;
		}
		else
		{
			pageSize = sysconf(_SC_PAGE_SIZE);
		}
	}

	static void* allocate(ref size_t size) /*pure*/ nothrow @nogc
	{
		if (is(typeof(pageSize)))
			size = ((size-1) | (pageSize-1))+1;

		version(Windows)
		{
			return VirtualAlloc(null, size, MEM_COMMIT, PAGE_READWRITE);
		}
		else
		version(Posix)
		{
			version(linux)
				import core.sys.linux.sys.mman : MAP_ANON;
			auto p = mmap(null, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
			return (p == MAP_FAILED) ? null : p;
		}
		else
			return core.stdc.malloc(size);
	}

	static void deallocate(void* p, size_t size) @nogc
	{
		debug
		{
			(cast(ubyte*)p)[0..size] = 0xDB;
		}
		version(Windows)
			VirtualFree(p, 0, MEM_RELEASE);
		else
		version(Posix)
			munmap(p, size);
		else
			core.stdc.free(size);
	}
}

/// Wrapper for data in RAM, allocated from the OS.
alias OSMemory = DynamicMemory!OSAllocator;

private struct CAllocator
{
	static void* allocate(ref size_t size) /*pure*/ nothrow @nogc
	{
		import core.stdc.stdlib : malloc;
		return malloc(size);
	}

	static void deallocate(void* p, size_t size) @nogc
	{
		import core.stdc.stdlib : free;
		free(p);
	}
}

/// Wrapper for data in RAM, allocated from the C standard library.
/// Used for small objects.
alias CMemory = DynamicMemory!CAllocator;

debug (AE_DEBUG_DATA_GUARD)
{
	// AE_DEBUG_DATA_GUARD: fault on stale access to freed Data memory.
	//
	// Every Data allocation, however small, gets its own page mapping,
	// with the payload placed so that it ends right before an inaccessible
	// guard page (overruns past the capacity fault too; capacity is rounded
	// up to 16 bytes for alignment). On free, the mapping is never unmapped:
	// its physical memory is released and the whole range becomes
	// inaccessible but stays reserved, so the address is never reused and
	// any later read or write through a retained slice faults at the access
	// site.
	//
	// Freed ranges thus cost only address space and kernel mapping entries.
	// On Linux, each live allocation uses up to two mappings (payload and
	// guard page), and adjacent freed ranges merge. If the process exceeds
	// `vm.max_map_count` (65530 in the kernel default; systemd raises it to
	// 1048576), allocations fail with an out-of-memory error; raise the
	// limit in that case. On Windows, reservations are made with 64 KiB
	// granularity.
	//
	// To get a stack trace for a fault on Linux, call druntime's
	// `etc.linux.memoryerror.registerMemoryErrorHandler()` at startup: the
	// fault is then thrown as an `InvalidPointerError` whose trace points at
	// the access. Alternatively, build with `-g`, enable core dumps, and use
	// `bt` in GDB.

	private alias GuardMemory = DynamicMemory!GuardAllocator;

	private struct GuardAllocator
	{
		import core.stdc.stdlib : abort;
		version (linux)
			import core.sys.linux.sys.mman : MAP_ANON, MAP_NORESERVE;

		static size_t roundUp(size_t n, size_t alignment) @nogc nothrow
		{
			return (n + alignment - 1) & ~(alignment - 1);
		}

		static void* allocate(ref size_t size) @nogc nothrow
		{
			auto pageSize = OSAllocator.pageSize;
			if (size > size_t.max - 2 * pageSize)
				return null;
			auto capacity = roundUp(size, 16);
			auto payload = roundUp(capacity, pageSize);
			auto length = payload + pageSize;

			version (Windows)
			{
				auto base = VirtualAlloc(null, length, MEM_RESERVE, PAGE_NOACCESS);
				if (base is null)
					return null;
				if (VirtualAlloc(base, payload, MEM_COMMIT, PAGE_READWRITE) is null)
				{
					if (!VirtualFree(base, 0, MEM_RELEASE))
						abort();
					return null;
				}
			}
			else
			{
				auto base = mmap(null, length, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
				if (base == MAP_FAILED)
					return null;
				if (mprotect(base, payload, PROT_READ | PROT_WRITE) != 0)
				{
					if (munmap(base, length) != 0)
						abort();
					return null;
				}
			}

			size = capacity;
			return base + payload - capacity;
		}

		static void deallocate(void* p, size_t size) @nogc nothrow
		{
			auto pageSize = OSAllocator.pageSize;
			auto payload = roundUp(size, pageSize);
			auto base = p + size - payload;

			version (Windows)
			{
				if (!VirtualFree(base, payload, MEM_DECOMMIT))
					abort();
			}
			else
			{
				// Replace the mapping in one syscall, so no thread can
				// access discarded pages between dropping and protecting them.
				enum flags = MAP_PRIVATE | MAP_ANON | MAP_FIXED;
				version (linux)
					enum guardFlags = flags | MAP_NORESERVE;
				else
					enum guardFlags = flags;
				if (mmap(base, payload + pageSize, PROT_NONE, guardFlags, -1, 0) != base)
					abort();
			}
		}
	}
}

// ************************************************************************

debug(DATA_REFCOUNT) import ae.utils.exception, ae.sys.memory, core.stdc.stdio;

debug(DATA_REFCOUNT) void debugLog(Args...)(const char* s, Args args) @nogc
{
	fprintf(stderr, s, args);
	fprintf(stderr, "\n");
	if (inCollect())
		fprintf(stderr, "\t(in GC collect)\n");
	else
		(cast(void function() @nogc)&debugStackTrace)();
	fflush(core.stdc.stdio.stderr);
}

debug(DATA_REFCOUNT) void debugStackTrace()
{
	try
		foreach (line; getStackTrace())
			fprintf(stderr, "\t%.*s\n", cast(int)line.length, line.ptr);
	catch (Throwable e)
		fprintf(stderr, "\t(stacktrace error: %.*s)", cast(int)e.msg.length, e.msg.ptr);
}

// ************************************************************************

// Data leak tracking: captures stack traces for all live Data allocations
// and dumps them grouped by allocation site when out of memory occurs.
debug(AE_DEBUG_DATA_LEAK)
{
	import ae.utils.exception : TraceInfo, captureStackTrace, printCapturedStackTrace;

	// Track live allocations: Memory instance -> allocation stack trace
	private __gshared TraceInfo[Memory] liveAllocations;

	private void trackAllocation(Memory mem) nothrow
	{
		liveAllocations[mem] = captureStackTrace();
	}

	// Not @nogc: removal may shrink (reallocate) the AA.
	// The call site in the @nogc Memory destructor is exempt by virtue of being a debug statement.
	private void untrackAllocation(Memory mem) nothrow
	{
		liveAllocations.remove(mem);
	}

public:

	void dumpDataAllocations()
	{
		import core.stdc.stdio : stderr, fprintf, fflush;
		import std.array : array;
		import std.algorithm.sorting : sort;

		fprintf(stderr, "\n============================================================\n");
		fprintf(stderr, "AE_DEBUG_DATA_LEAK: Dumping live allocations\n");
		fprintf(stderr, "Total: %zu bytes in %u allocations\n", dataMemory, dataCount);
		fprintf(stderr, "============================================================\n\n");

		// Aggregate by stack trace string
		struct Stats { size_t bytes; uint count; TraceInfo trace; }
		Stats[string] byTrace;

		foreach (mem, trace; liveAllocations)
		{
			auto key = trace ? trace.toString() : "(no trace)";
			if (auto p = key in byTrace)
			{
				p.bytes += mem.capacity;
				p.count++;
			}
			else
				byTrace[key] = Stats(mem.capacity, 1, trace);
		}

		// Print sorted by bytes descending
		auto sorted = byTrace.byKeyValue.array.sort!((a, b) => a.value.bytes > b.value.bytes);
		foreach (kv; sorted)
		{
			fprintf(stderr, "--- %zu bytes (%u allocations) ---\n", kv.value.bytes, kv.value.count);
			printCapturedStackTrace(kv.value.trace);
			fprintf(stderr, "\n");
		}

		fprintf(stderr, "============================================================\n\n");
		fflush(stderr);
	}
}

// ************************************************************************

debug (AE_DEBUG_DATA_GUARD)
{
	version (Posix)
	{
		debug (ae_unittest) private void expectDataGuardFault(scope void delegate() access, string message)
		{
			import core.sys.posix.signal : signal, SIG_DFL, SIG_ERR, SIGSEGV;
			import core.sys.posix.sys.resource : RLIMIT_CORE, rlimit, setrlimit;
			import core.sys.posix.sys.wait : waitpid, WIFSIGNALED, WTERMSIG;
			import core.sys.posix.unistd : fork, _exit;

			auto child = fork();
			assert(child >= 0, "fork failed");
			if (child == 0)
			{
				rlimit noCore;
				if (setrlimit(RLIMIT_CORE, &noCore) != 0)
					_exit(2);
				// The unittest runner can install its own SIGSEGV reporter.
				if (signal(SIGSEGV, SIG_DFL) == SIG_ERR)
					_exit(2);
				access();
				_exit(0);
			}

			int status;
			auto waited = waitpid(child, &status, 0);
			assert(waited == child, "waitpid failed");
			assert(WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV, message);
		}

		debug(ae_unittest) unittest
		{
			import core.volatile : volatileLoad;

			foreach (size; [size_t(1), OSAllocator.pageSize + 1])
			{
				auto data = Data(size);
				ubyte* address;
				// Deliberately retain a pointer beyond the borrow and the owning Data.
				data.enter((scope contents) @trusted {
					address = cast(ubyte*)cast(size_t)contents.ptr;
				});
				data.clear();
				expectDataGuardFault({ volatileLoad(address); }, "Stale Data read did not fault");
			}
		}

		debug(ae_unittest) unittest
		{
			import core.volatile : volatileStore;

			auto data = Data(1);
			auto address = data.unsafeContents.ptr;
			data.clear();
			expectDataGuardFault({ volatileStore(address, ubyte(42)); }, "Stale Data write did not fault");
		}

		debug(ae_unittest) unittest
		{
			import core.volatile : volatileLoad;

			foreach (size; [size_t(1), OSAllocator.pageSize + 1])
			{
				auto data = Data(size);
				data.length = data.capacity;
				auto end = data.unsafeContents.ptr + data.length;
				expectDataGuardFault({ volatileLoad(end); }, "Read one byte past Data capacity did not fault");
			}
		}

		debug(ae_unittest) unittest
		{
			import core.volatile : volatileLoad;

			auto data = Data([ubyte(42)]);
			auto oldAddress = data.unsafeContents.ptr;
			auto tail = new ubyte[data.capacity];
			tail[] = 7;
			data ~= tail;
			assert(data.unsafeContents.ptr != oldAddress);
			assert(data.length == tail.length + 1);
			assert(data.unsafeContents[0] == 42);
			assert(data.unsafeContents[1 .. $] == tail);
			expectDataGuardFault({ volatileLoad(oldAddress); }, "Read through a borrow invalidated by append did not fault");
		}
	}

	debug(ae_unittest) unittest
	{
		auto data = Data(1, 16);
		data.unsafeContents[0] = 1;
		auto address = data.unsafeContents.ptr;
		data ~= [ubyte(2), 3];
		assert(data.unsafeContents.ptr == address);
		assert(data.unsafeContents == [ubyte(1), 2, 3]);

		auto slice = data[1 .. $];
		auto joined = slice ~ Data([ubyte(4)]);
		auto copy = joined.toGC();
		joined.clear();
		assert(copy == [ubyte(2), 3, 4]);
	}
}
