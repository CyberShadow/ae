/**
 * Compressed data formats, identified by name. Well-known names:
 *
 *   "raw-deflate" — raw DEFLATE, RFC 1951 (no header/trailer;
 *     WebSocket permessage-deflate, RFC 7692)
 *   "zlib" — RFC 1950 (HTTP content coding "deflate")
 *   "gzip" — RFC 1952
 *   "br" — Brotli, RFC 7932
 *   "zstd" — Zstandard frames, RFC 8878 (implementations should produce
 *     frames with Window_Size <= 8 MB so they are usable as the HTTP
 *     "zstd" coding, RFC 9659)
 *   "compress" — Unix compress (adaptive LZW, .Z)
 *
 * ae:zlib (ae.utils.compression.zlib) implements the first three.
 * Other packages may register any of these or new names.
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

module ae.utils.compression;

import ae.sys.data;
import ae.sys.dataset;
import ae.utils.registry;

import std.exception : enforce;

/// Thrown when a decompression stream exceeds its output limit.
class CompressionOutputLimitException : Exception
{
	this() { super("Decompressed output exceeds the size limit"); } ///
}

/// A stateful compressor or decompressor.
interface CompressionStream
{
	/// Feed input.
	void put(scope const(Data)[] input);

	/// Return all output for the input so far without ending the stream
	/// (zlib Z_SYNC_FLUSH). For DEFLATE-based formats, non-empty compressor
	/// output ends with an empty stored block (00 00 FF FF).
	/// Returns output produced since the last `syncFlush`, `finish` or `reset`.
	DataVec syncFlush();

	/// End the stream and return the remaining output. A compressor writes the
	/// format trailer; a decompressor throws if the input was incomplete or
	/// fails its checksum. Afterwards only `reset` may be called.
	DataVec finish();

	/// Return to the initial state, discarding pending output and history
	/// (used for permessage-deflate *_no_context_takeover).
	void reset();
}

/// Creates compression and decompression streams for a format.
interface CompressionCodec
{
	/// Create a compression stream.
	/// `level`: -1 for the implementation default, otherwise 0 (store) .. 9 (best).
	CompressionStream compressor(int level);

	/// Create a decompression stream with an output budget in bytes.
	/// If output since the last syncFlush, finish or reset exceeds maxOutput,
	/// put, syncFlush or finish throws CompressionOutputLimitException.
	/// The stream must then be reset or discarded.
	CompressionStream decompressor(size_t maxOutput = size_t.max);
}

/// The registry of implementations of compression format `format`
/// (created empty on first use). Register from a module constructor:
///   compressionRegistry("gzip").register("zlib", () => new MyGzipCodec);
ref Registry!CompressionCodec compressionRegistry(string format)
{
	return compressionRegistries_.require(format, Registry!CompressionCodec(
		"implementation of the \"" ~ format ~ "\" compression format",
		`Depend on (or import) a package providing it; ae:zlib (ae.utils.compression.zlib) provides "raw-deflate", "zlib" and "gzip".`));
}

/// The single implementation of `format`; throws if none or several are registered.
CompressionCodec compressionCodec(string format)
{
	return compressionRegistry(format).the;
}

/// Encode a complete stream and release the compressor before returning.
DataVec compress(string format, scope const(Data)[] input, int level = -1)
{
	auto stream = compressionCodec(format).compressor(level);
	scope(exit) destroy(stream);
	stream.put(input);
	return stream.finish();
}

/// Decode a complete stream and release the decompressor before returning.
DataVec decompress(string format, scope const(Data)[] input)
{
	auto stream = compressionCodec(format).decompressor();
	scope(exit) destroy(stream);
	stream.put(input);
	return stream.finish();
}

package(ae) Registry!CompressionCodec[string] compressionRegistries_;

debug(ae_unittest) package(ae) struct CompressionRegistryOverride
{
	private typeof(compressionRegistries_) saved;

	this(bool)
	{
		saved = compressionRegistries_;
		compressionRegistries_ = null;
	}

	@disable this();
	@disable this(this);

	~this()
	{
		compressionRegistries_ = saved;
	}
}

debug(ae_unittest) package(ae) final class TestCodec : CompressionCodec
{
	static size_t compressorCalls;

	override CompressionStream compressor(int level)
	{
		compressorCalls++;
		return new Stream!true;
	}

	override CompressionStream decompressor(size_t maxOutput)
	{
		return new Stream!false(maxOutput);
	}

	private static final class Stream(bool compressing) : CompressionStream
	{
		private DataVec pending;

		static if (!compressing)
		{
			private size_t maxOutput, pendingSize;

			this(size_t maxOutput)
			{
				this.maxOutput = maxOutput;
			}
		}

		override void put(scope const(Data)[] input)
		{
			foreach (ref chunk; input)
			{
				static if (!compressing)
				{
					pendingSize += chunk.length;
					// Up to four trailing bytes may be framing, resolved by take().
					if (pendingSize > 4 && pendingSize - 4 > maxOutput)
						throw new CompressionOutputLimitException;
				}
				pending ~= Data(chunk.unsafeContents);
			}
		}

		override DataVec syncFlush()
		{
			return take([0, 0, 0xFF, 0xFF]);
		}

		override DataVec finish()
		{
			return take([0xFE]);
		}

		override void reset()
		{
			pending = DataVec.init;
			static if (!compressing)
				pendingSize = 0;
		}

		private DataVec take(const(ubyte)[] trailer)
		{
			import std.algorithm.mutation : move;

			static if (compressing)
			{
				pending ~= Data(trailer);
				return move(pending);
			}
			else
			{
				auto bytes = pending.joinToGC;
				enforce(bytes.length >= trailer.length && bytes[$ - trailer.length .. $] == trailer,
					"Invalid test compression trailer");
				if (bytes.length - trailer.length > maxOutput)
					throw new CompressionOutputLimitException;
				reset();
				DataVec result;
				result ~= Data(bytes[0 .. $ - trailer.length]);
				return result;
			}
		}
	}
}

debug(ae_unittest) static assert(!__traits(compiles, {
	CompressionRegistryOverride invalid;
}));

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);
	auto codec = compressionCodec("gzip");
	assert(cast(TestCodec) codec !is null);

	{
		auto nested = CompressionRegistryOverride(true);
		assert(compressionRegistry("gzip").empty);
		assert(compressionRegistry("zlib").empty);
		auto missing = collectException(compressionCodec("zlib")).msg;
		assert(missing.canFind(`"zlib" compression format`));
		assert(missing.canFind("ae:zlib"));
	}

	assert(compressionCodec("gzip") is codec);
	compressionRegistry("gzip").register("other", () => new TestCodec);
	assert(collectException(compressionCodec("gzip")).msg.canFind("More than one"));
}

debug(ae_unittest) unittest
{
	import ae.sys.data : Data;
	import ae.sys.dataset : joinToGC;

	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	ubyte[] original = [0x00, 0xFE, 0xFF];
	auto encoded = compress("gzip", [Data(original)]);
	assert(encoded.joinToGC == [0x00, 0xFE, 0xFF, 0xFE]);
	assert(decompress("gzip", encoded[]).joinToGC == original);
}
