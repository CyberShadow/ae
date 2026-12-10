/**
 * Registers zlib-backed implementations ("zlib") of the "raw-deflate",
 * "zlib" and "gzip" formats. Dub: depending on ae:zlib is enough.
 * rdmd / dmd -i: import this module.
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

module ae.utils.compression.zlib;

import ae.sys.data : Data;
import ae.sys.dataset : DataVec;
import ae.utils.compression;
import ae.utils.zlib : ZlibMode, ZlibOptions, ZlibProcess;

/// A compression or decompression stream backed by zlib.
final class ZlibCompressionStream(bool compressing) : CompressionStream
{
	private ZlibProcess!compressing process;

	/// Initialize the stream with the given zlib options.
	static if (compressing)
		this(ZlibOptions options)
		{
			process.init(options);
		}
	else
		this(ZlibOptions options, size_t maxOutput = size_t.max)
		{
			process.init(options, maxOutput);
		}

	override void put(scope const(Data)[] input)
	{
		foreach (ref chunk; input)
			process.processChunk(chunk);
	}

	override DataVec syncFlush()
	{
		return process.syncFlush();
	}

	override DataVec finish()
	{
		return process.flush();
	}

	override void reset()
	{
		process.reset();
	}
}

/// Creates zlib streams for the selected format.
final class ZlibCompressionCodec : CompressionCodec
{
	private ZlibMode mode;

	/// Select the zlib stream format.
	this(ZlibMode mode)
	{
		this.mode = mode;
	}

	override CompressionStream compressor(int level)
	{
		return new ZlibCompressionStream!true(ZlibOptions(level, 15, mode));
	}

	override CompressionStream decompressor(size_t maxOutput = size_t.max)
	{
		return new ZlibCompressionStream!false(ZlibOptions(ZlibOptions.init.deflateLevel, 15, mode), maxOutput);
	}
}

static this()
{
	compressionRegistry("raw-deflate").register("zlib", () => new ZlibCompressionCodec(ZlibMode.raw));
	compressionRegistry("zlib").register("zlib", () => new ZlibCompressionCodec(ZlibMode.normal));
	compressionRegistry("gzip").register("zlib", () => new ZlibCompressionCodec(ZlibMode.gzipOnly));
}

debug(ae_unittest) unittest
{
	import ae.utils.compression : compressionRegistry;

	foreach (format; ["raw-deflate", "zlib", "gzip"])
		assert(compressionRegistry(format).names == ["zlib"], format);
}

debug(ae_unittest) unittest
{
	import ae.sys.data : Data;
	import ae.sys.dataset : joinToGC;
	import ae.utils.compression : compress, decompress;

	foreach (format; ["raw-deflate", "zlib", "gzip"])
		foreach (level; [-1, 9])
		{
			ubyte[] original = [0x00, 0xFF, 0x01, 0x00, 0xFF, 0x01];
			auto encoded = compress(format, [Data(original[0 .. 3]), Data(original[3 .. $])], level);
			assert(decompress(format, encoded[]).joinToGC == original, format);

			auto empty = compress(format, null, level);
			assert(empty.joinToGC.length > 0, format);
			assert(decompress(format, empty[]).joinToGC.length == 0, format);
		}
}

debug(ae_unittest) unittest
{
	import ae.sys.dataset : joinToGC;
	import ae.utils.compression : compress, decompress;

	ubyte[21] original;
	foreach (format; ["raw-deflate", "zlib", "gzip"])
	{
		auto encoded = compress(format, [Data(original[])]).joinToGC;
		DataVec fragments;
		foreach (i; 0 .. encoded.length)
			fragments ~= Data(encoded[i .. i + 1]);

		assert(decompress(format, fragments[]).joinToGC == original[], format);
	}
}

debug(ae_unittest) unittest
{
	import ae.sys.data : Data;
	import ae.sys.dataset : joinToGC;
	import ae.utils.compression : compressionCodec;

	auto codec = compressionCodec("raw-deflate");
	auto compressor = codec.compressor(-1);
	scope(exit) destroy(compressor);
	auto decompressor = codec.decompressor();
	scope(exit) destroy(decompressor);

	auto original = cast(const(ubyte)[]) "the quick brown fox jumps over the lazy dog";
	Data[1] input = [Data(original)];
	compressor.put(input[]);
	auto first = compressor.syncFlush();
	ubyte[] flushTail = [0x00, 0x00, 0xFF, 0xFF];
	auto firstBytes = first.joinToGC;
	assert(firstBytes.length >= flushTail.length);
	assert(firstBytes[$ - flushTail.length .. $] == flushTail);
	decompressor.put(first[]);
	assert(decompressor.syncFlush().joinToGC == original);

	compressor.put(input[]);
	auto second = compressor.syncFlush();
	assert(second.joinToGC.length < firstBytes.length);
	decompressor.put(second[]);
	assert(decompressor.syncFlush().joinToGC == original);

	compressor.reset();
	compressor.put(input[]);
	auto afterReset = compressor.syncFlush();
	assert(afterReset.joinToGC.length > second.joinToGC.length);

	// Decode the post-reset output without access to the first two messages.
	auto fresh = codec.decompressor();
	scope(exit) destroy(fresh);
	fresh.put(afterReset[]);
	assert(fresh.syncFlush().joinToGC == original);

	auto last = compressor.finish();
	fresh.put(last[]);
	assert(fresh.finish().empty);

	fresh.reset();
	fresh.put(afterReset[]);
	fresh.put(last[]);
	assert(fresh.finish().joinToGC == original);
}

debug(ae_unittest) unittest
{
	import ae.sys.data : Data;
	import ae.sys.dataset : joinToGC;
	import ae.utils.compression : decompress;

	// The FNAME fixture from ae.utils.gzip (test.txt).
	ubyte[] fixture = [
		0x1F, 0x8B, 0x08, 0x08, 0xD3, 0xB2, 0x6E, 0x4F, 0x02, 0x00, 0x74, 0x65, 0x73, 0x74, 0x2E, 0x74,
		0x78, 0x74, 0x00, 0x2B, 0xC9, 0x48, 0x55, 0x28, 0x2C, 0xCD, 0x4C, 0xCE, 0x56, 0x48, 0x2A, 0xCA,
		0x2F, 0xCF, 0x53, 0x48, 0xCB, 0xAF, 0x50, 0xC8, 0x2A, 0xCD, 0x2D, 0x28, 0x56, 0xC8, 0x2F, 0x4B,
		0x2D, 0x52, 0x00, 0x49, 0xE7, 0x24, 0x56, 0x55, 0x2A, 0xA4, 0xE4, 0xA7, 0x03, 0x00, 0x14, 0x51,
		0x0C, 0xCE, 0x2B, 0x00, 0x00, 0x00];
	assert(decompress("gzip", [Data(fixture)]).joinToGC ==
		cast(const(ubyte)[]) "the quick brown fox jumps over the lazy dog");
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	import ae.sys.data : Data;
	import ae.sys.dataset : joinData;
	import ae.utils.compression : compress, compressionCodec;

	foreach (format; ["gzip", "zlib"])
	{
		ubyte[] original = [42];
		auto encoded = compress(format, [Data(original)]).joinData;
		Data[1] truncated = [encoded[0 .. encoded.length - 1]];
		auto decompressor = compressionCodec(format).decompressor();
		scope(exit) destroy(decompressor);
		decompressor.put(truncated[]);
		assertThrown(decompressor.finish());
	}
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	import ae.sys.dataset : joinData, joinToGC;
	import ae.utils.compression : compress, compressionCodec;
	import ae.utils.zlib : ZlibException;

	ubyte[] original = [1, 2, 3];
	foreach (format; ["raw-deflate", "zlib", "gzip"])
	{
		auto encoded = compress(format, [Data(original)]);
		auto stream = compressionCodec(format).decompressor();
		scope(exit) destroy(stream);

		stream.put(encoded[]);
		assert(stream.syncFlush().joinToGC == original, format);
		assert(stream.finish().empty, format);

		stream.reset();
		auto trailing = encoded.joinData ~ cast(ubyte) 42;
		Data[1] input = [trailing];
		assertThrown!ZlibException(stream.put(input[]));

		stream.reset();
		stream.put(encoded[]);
		assert(stream.finish().joinToGC == original, format);
	}
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;
	import ae.sys.dataset : joinToGC;

	enum limit = 4096;
	auto original = Data(new ubyte[1024 * 1024]);
	auto encoded = compress("zlib", [original]);
	assert(encoded.joinToGC.length < limit);

	auto stream = compressionCodec("zlib").decompressor(limit);
	scope(exit) destroy(stream);
	assertThrown!CompressionOutputLimitException(stream.put(encoded[]));

	stream.reset();
	auto exact = compress("zlib", [original[0 .. limit]]);
	stream.put(exact[]);
	assert(stream.finish().joinToGC.length == limit);
}
