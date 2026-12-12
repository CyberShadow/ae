/**
 * HTTP chunked transfer encoding.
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

module ae.net.http.chunked;

import std.algorithm.mutation : move;

import ae.net.asockets : ConnectionAdapter, IConnection, DisconnectType, ConnectionState;
import ae.sys.data : Data;
import ae.sys.dataset : bytes, DataVec, joinData, joinToGC;
import ae.utils.array : as, asBytes, asSlice;

/// Adapter which encodes outgoing data as HTTP chunked transfer encoding.
///
/// Each `send` call produces one HTTP chunk. Disconnecting the connection
/// sends the terminal chunk (`0\r\n\r\n`).
///
/// Can be composed with other adapters:
/// ---
/// Application → ChunkedEncodingAdapter → TimeoutAdapter → TcpConnection
/// ---
///
/// See_Also: `startChunkedResponse` for a convenience function that
/// sets up a chunked response on an HTTP server connection.
class ChunkedEncodingAdapter : ConnectionAdapter
{
	this(IConnection next)
	{
		super(next);
	}

	alias send = typeof(super).send;

	override void send(scope Data[] data, int priority)
	{
		auto totalLen = data.bytes.length;
		if (totalLen == 0)
			return;

		// Build chunk header: "<hex-length>\r\n"
		char[size_t.sizeof * 2 + 2] buf;
		int pos = cast(int) buf.length;
		buf[--pos] = '\n';
		buf[--pos] = '\r';
		auto n = totalLen;
		do
		{
			buf[--pos] = "0123456789ABCDEF"[n & 0xF];
			n >>= 4;
		}
		while (n);

		next.send(Data(cast(const(ubyte)[]) buf[pos .. $]), priority);
		next.send(data, priority);
		next.send(Data("\r\n".asBytes), priority);
	}

	override void disconnect(string reason = defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
	{
		if (next.state == ConnectionState.connected)
			next.send(Data("0\r\n\r\n".asBytes));
		super.disconnect(reason, type);
	}
}

/// Adapter which decodes incoming chunked transfer-encoded data.
///
/// Buffers incoming data and emits decoded chunks to `readDataHandler`.
/// When the terminal chunk (`0\r\n\r\n`) is received, fires
/// `handleFinished` with any remaining data after the chunked body.
///
/// Chunk extensions and trailers are parsed and discarded.
class ChunkedDecodingAdapter : BodyFramingAdapter
{
	this(IConnection next)
	{
		super(next);
	}

	public override void onReadData(Data data)
	{
		assert(!finished, "ChunkedDecodingAdapter received data after body was complete");
		buffer ~= data;
		decodeChunks();
	}

	override void onDisconnect(string reason, DisconnectType type)
	{
		buffer = DataVec.init;
		super.onDisconnect(reason, type);
	}

private:
	DataVec buffer;

	/// Current parser state.
	enum State { chunkSize, chunkData, chunkDataCRLF, chunkTrailer }
	State state;

	size_t currentChunkRemaining; // bytes remaining in the current chunk body

	void decodeChunks()
	{
		while (buffer.bytes.length > 0 && !finished)
		{
			final switch (state)
			{
				case State.chunkSize:
					if (!parseChunkSize())
						return; // need more data
					break;

				case State.chunkData:
					if (!consumeChunkData())
						return; // need more data
					break;

				case State.chunkDataCRLF:
					if (!skipChunkDataCRLF())
						return; // need more data
					break;

				case State.chunkTrailer:
					if (!skipTrailers())
						return; // need more data
					break;
			}
		}
	}

	/// Parse a chunk-size line: `<hex-size>[;extensions]\r\n`
	/// Returns false if we need more data.
	bool parseChunkSize()
	{
		auto lineEnd = findCRLF();
		if (lineEnd < 0)
			return false;

		// Extract the line as a string
		auto line = buffer.bytes[0 .. lineEnd].joinToGC().as!string;
		buffer = buffer.bytes[lineEnd + 2 .. buffer.bytes.length]; // skip past \r\n

		// Strip chunk extensions (everything after ';')
		auto semiPos = indexOf(line, ';');
		auto sizeStr = line;
		if (semiPos >= 0)
		{
			sizeStr = line[0 .. semiPos];
			while (sizeStr.length && (sizeStr[$ - 1] == ' ' || sizeStr[$ - 1] == '\t'))
				sizeStr = sizeStr[0 .. $ - 1];
		}

		if (sizeStr.length == 0)
		{
			disconnect("Invalid chunk size: empty", DisconnectType.error);
			return false;
		}

		// Parse hex size
		currentChunkRemaining = 0;
		foreach (c; sizeStr)
		{
			int digit;
			if (c >= '0' && c <= '9')
				digit = c - '0';
			else if (c >= 'a' && c <= 'f')
				digit = 10 + c - 'a';
			else if (c >= 'A' && c <= 'F')
				digit = 10 + c - 'A';
			else
			{
				disconnect("Invalid chunk size: " ~ sizeStr, DisconnectType.error);
				return false;
			}
			if (currentChunkRemaining > size_t.max / 16)
			{
				disconnect("Invalid chunk size: " ~ sizeStr, DisconnectType.error);
				return false;
			}
			currentChunkRemaining = currentChunkRemaining * 16 + digit;
		}

		if (currentChunkRemaining == 0)
		{
			// Terminal chunk — skip trailers
			state = State.chunkTrailer;
		}
		else
			state = State.chunkData;

		return true;
	}

	/// Consume chunk body data.
	/// Returns false if we need more data.
	bool consumeChunkData()
	{
		auto available = buffer.bytes.length;
		if (available == 0)
			return false;

		if (available < currentChunkRemaining)
		{
			// Deliver what we have so far
			auto partial = buffer.bytes[0 .. available];
			buffer = DataVec.init;
			currentChunkRemaining -= available;
			super.onReadData(partial.joinData());
			return false;
		}

		// We have the full chunk body (or the remaining portion).
		auto chunk = buffer.bytes[0 .. currentChunkRemaining];
		buffer = buffer.bytes[currentChunkRemaining .. buffer.bytes.length];
		currentChunkRemaining = 0;
		state = State.chunkDataCRLF;
		super.onReadData(chunk.joinData());
		return true;
	}

	/// Skip the \r\n after chunk data.
	/// Returns false if we need more data.
	bool skipChunkDataCRLF()
	{
		if (buffer.bytes.length < 2)
			return false;

		if (buffer.bytes[0 .. 2].joinData().unsafeContents != "\r\n".asBytes)
		{
			disconnect("Missing CRLF after chunk data", DisconnectType.error);
			return false;
		}

		buffer = buffer.bytes[2 .. buffer.bytes.length];
		state = State.chunkSize;
		return true;
	}

	/// Skip trailer headers after the terminal chunk.
	/// Trailers end with an empty line (\r\n).
	/// Returns false if we need more data.
	bool skipTrailers()
	{
		// Look for \r\n — either an empty line (end of trailers)
		// or a trailer header line to skip.
		while (true)
		{
			auto lineEnd = findCRLF();
			if (lineEnd < 0)
				return false;

			if (lineEnd == 0)
			{
				// Empty line — end of trailers (and end of chunked message)
				buffer = buffer.bytes[2 .. buffer.bytes.length];
				auto rest = move(buffer);
				finish(rest[]);
				return true;
			}

			// Skip this trailer line
			buffer = buffer.bytes[lineEnd + 2 .. buffer.bytes.length];
		}
	}

	/// Find index of first \r\n in the buffer, or -1.
	sizediff_t findCRLF()
	{
		auto len = buffer.bytes.length;
		if (len < 2)
			return -1;
		auto bts = buffer.bytes;
		foreach (i; 0 .. len - 1)
		{
			if (bts[i] == '\r' && bts[i + 1] == '\n')
				return cast(sizediff_t) i;
		}
		return -1;
	}

	static sizediff_t indexOf(string s, char c)
	{
		foreach (i, ch; s)
			if (ch == c)
				return cast(sizediff_t) i;
		return -1;
	}
}

import ae.net.http.common : BodyFramingAdapter, HttpResponse, HttpStatusCode;
import ae.net.http.server : BaseHttpServerConnection;

/// Start a streamed response on the given HTTP server connection.
///
/// Returns an `IConnection` that sends a chunked body for HTTP/1.1 and later.
/// Disconnecting sends the terminal chunk for HTTP/1.1 and later and closes
/// the connection. For HTTP/1.0, closing the connection delimits the body.
/// The response must have neither a Content-Length nor a Transfer-Encoding
/// header when passed to this function.
///
/// This uses `upgrade` internally, so the HTTP connection is fully detached
/// and will not accept further requests (no keep-alive).
///
/// Usage:
/// ---
/// server.handleRequest = (request, conn) {
///     auto response = new HttpResponse();
///     response.status = HttpStatusCode.OK;
///     response.headers["Content-Type"] = "text/event-stream";
///     auto stream = startChunkedResponse(conn, response);
///
///     // stream is now an IConnection
///     stream.send(Data("hello".asBytes));
///     // ...
///     stream.disconnect(); // finishes the body and closes the connection
/// };
/// ---
///
/// See_Also: The WebSockets implementation in `ae.net.http.websocket`
/// which uses the same `upgrade` pattern.
IConnection startChunkedResponse(BaseHttpServerConnection conn, HttpResponse response)
{
	assert("Content-Length" !in response.headers && "Transfer-Encoding" !in response.headers,
		"startChunkedResponse owns response framing");
	bool chunked = conn.currentRequest.protocolVersion != "1.0";
	if (chunked)
		response.headers["Transfer-Encoding"] = "chunked";
	conn.persistent = false;
	conn.sendHeaders(response);
	auto upgrade = conn.upgrade();
	return chunked ? new ChunkedEncodingAdapter(upgrade.conn) : upgrade.conn;
}

debug(ae_unittest) unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;
	import ae.net.asockets : TcpConnection, socketManager;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.server : HttpServer, HttpServerConnection;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		foreach (name; ["Content-Length", "Transfer-Encoding"])
		{
			auto response = new HttpResponse;
			response.status = HttpStatusCode.OK;
			response.headers[name] = "0";
			assertThrown!AssertError(startChunkedResponse(conn, response));
		}
		auto response = new HttpResponse;
		response.status = HttpStatusCode.OK;
		startChunkedResponse(conn, response).disconnect();
		server.close();
	};
	auto port = server.listen(0, "127.0.0.1");
	auto client = new TcpConnection;
	client.handleConnect = {
		client.send(Data("GET / HTTP/1.0\r\nHost: localhost\r\n\r\n".asBytes));
	};
	client.handleReadData = (Data data) {};
	client.connect("127.0.0.1", port);
	socketManager.loop();
}

debug(ae_unittest) unittest
{
	import ae.sys.dataset : joinToGC;
	import ae.utils.array : as;

	// Collect data sent through the adapter.
	Data[] sent;

	// Use a ChunkedEncodingAdapter over a mock connection.
	auto inner = new class IConnection
	{
		@property ConnectionState state() { return ConnectionState.connected; }
		void send(scope Data[] data, int priority)
		{
			foreach (d; data)
				sent ~= d;
		}
		void disconnect(string reason, DisconnectType type) {}
		@property void handleConnect(ConnectHandler value) {}
		@property void handleReadData(ReadDataHandler value) {}
		@property void handleDisconnect(DisconnectHandler value) {}
		@property void handleBufferFlushed(BufferFlushedHandler value) {}
	};

	auto adapter = new ChunkedEncodingAdapter(inner);

	// Send "Hello" (5 bytes).
	adapter.send(Data("Hello".asBytes));
	auto result = sent.bytes[].joinToGC().as!string;
	assert(result == "5\r\nHello\r\n", result);

	// Send multiple fragments as one chunk.
	sent = null;
	adapter.send([Data("ab".asBytes), Data("cd".asBytes)]);
	result = sent.bytes[].joinToGC().as!string;
	assert(result == "4\r\nabcd\r\n", result);

	// Empty send produces no output.
	sent = null;
	adapter.send(Data());
	assert(sent.length == 0);
}

// Test ChunkedDecodingAdapter
debug(ae_unittest) unittest
{
	import ae.net.asockets : IConnection;

	// Collect decoded data and finished signal.
	Data[] received;
	bool finished;
	Data[] remaining;

	alias ReadDataHandler = void delegate(Data);
	alias ConnectHandler = void delegate();
	alias DisconnectHandler = void delegate(string, DisconnectType);
	alias BufferFlushedHandler = void delegate();

	auto inner = new class IConnection
	{
		ReadDataHandler rdh;

		@property ConnectionState state() { return ConnectionState.connected; }
		void send(scope Data[] data, int priority) {}
		void disconnect(string reason, DisconnectType type) {}
		@property void handleConnect(ConnectHandler value) {}
		@property void handleReadData(ReadDataHandler value) { rdh = value; }
		@property void handleDisconnect(DisconnectHandler value) {}
		@property void handleBufferFlushed(BufferFlushedHandler value) {}
	};

	void setupChunked()
	{
		received = null;
		finished = false;
		remaining = null;
		auto adapter = new ChunkedDecodingAdapter(inner);
		adapter.handleReadData = (Data d) { received ~= d; };
		adapter.handleFinished = (scope Data[] rest) { finished = true; remaining = rest.dup; inner.rdh = null; };
	}

	// Feed a complete chunked body in one go:
	// 5 bytes "Hello", then 7 bytes " World!", then terminal chunk.
	setupChunked();
	inner.rdh(Data(("5\r\nHello\r\n7\r\n World!\r\n0\r\n\r\n").asBytes));

	auto result = received.bytes[].joinToGC().as!string;
	assert(result == "Hello World!", result);
	assert(finished);

	// Test incremental feeding: data arrives byte-by-byte.
	setupChunked();

	auto chunked = "A\r\n0123456789\r\n0\r\n\r\n";
	foreach (i, c; chunked)
	{
		ubyte[1] b = [cast(ubyte) c];
		inner.rdh(Data(b[]));
	}

	result = received.bytes[].joinToGC().as!string;
	assert(result == "0123456789", result);
	assert(finished);

	// Test chunk extensions are ignored.
	setupChunked();
	inner.rdh(Data("3;ext=val\r\nabc\r\n0\r\n\r\n".asBytes));

	result = received.bytes[].joinToGC().as!string;
	assert(result == "abc", result);
	assert(finished);

	// Test trailers are skipped.
	setupChunked();
	inner.rdh(Data("2\r\nOK\r\n0\r\nTrailer: value\r\n\r\n".asBytes));

	result = received.bytes[].joinToGC().as!string;
	assert(result == "OK", result);
	assert(finished);

	// Test remaining data is returned (pipelining).
	setupChunked();
	inner.rdh(Data("2\r\nOK\r\n0\r\n\r\nGET / HTTP".asBytes));

	result = received.bytes[].joinToGC().as!string;
	assert(result == "OK", result);
	assert(finished);
	auto restStr = remaining.bytes[].joinToGC().as!string;
	assert(restStr == "GET / HTTP", restStr);
}

debug(ae_unittest) private final class ChunkedDecoderTestConnection : IConnection
{
	ReadDataHandler readData;
	DisconnectHandler notifyDisconnect;
	DisconnectType[] disconnects;

	@property ConnectionState state()
	{
		return disconnects.length ? ConnectionState.disconnected : ConnectionState.connected;
	}
	void send(scope Data[] data, int priority) {}
	void disconnect(string reason, DisconnectType type)
	{
		disconnects ~= type;
		notifyDisconnect(reason, type);
	}
	@property void handleConnect(ConnectHandler value) {}
	@property void handleReadData(ReadDataHandler value) { readData = value; }
	@property void handleDisconnect(DisconnectHandler value) { notifyDisconnect = value; }
	@property void handleBufferFlushed(BufferFlushedHandler value) {}
}

debug(ae_unittest) unittest // Graceful transport close before or after the terminal chunk
{
	void testDisconnect(string body, DisconnectType expectedType, string expectedReason)
	{
		auto inner = new ChunkedDecoderTestConnection;
		auto adapter = new ChunkedDecodingAdapter(inner);
		DisconnectType[] types;
		string[] reasons;
		adapter.handleReadData = (Data data) {};
		adapter.handleFinished = (scope Data[] rest) {};
		adapter.handleDisconnect = (string reason, DisconnectType type) {
			types ~= type;
			reasons ~= reason;
		};

		inner.readData(Data(body.asBytes));
		inner.disconnect("Peer closed", DisconnectType.graceful);
		assert(types == [expectedType], "Unexpected disconnect type for chunked body: " ~ body);
		assert(reasons == [expectedReason]);
	}

	testDisconnect("5\r\nHello\r\n0\r\n\r\n", DisconnectType.graceful, "Peer closed");
	testDisconnect("5\r\nHel", DisconnectType.error,
		"Connection closed before end of message body (Peer closed)");
}

debug(ae_unittest) unittest // Space and tab before a chunk extension are allowed
{
	auto inner = new ChunkedDecoderTestConnection;
	auto adapter = new ChunkedDecodingAdapter(inner);
	Data[] received;
	bool finished;
	adapter.handleReadData = (Data data) { received ~= data; };
	adapter.handleFinished = (scope Data[] rest) { finished = true; };
	inner.readData(Data("5 \t;ext=value\r\nHello\r\n0\r\n\r\n".asBytes));
	assert(finished && received.bytes[].joinToGC().as!string == "Hello",
		"Chunk size rejected BWS before an extension");
}

debug(ae_unittest) unittest // Invalid chunk size
{
	auto inner = new ChunkedDecoderTestConnection;
	auto adapter = new ChunkedDecodingAdapter(inner);
	adapter.handleReadData = (Data data) { assert(false, "Unexpected body data"); };
	adapter.handleFinished = (scope Data[] rest) { assert(false, "Unexpected body completion"); };

	inner.readData(Data("Z\r\n".asBytes));

	assert(inner.disconnects == [DisconnectType.error], "Invalid chunk size did not cause an error disconnect");
}

debug(ae_unittest) unittest // Missing chunk data terminator
{
	auto inner = new ChunkedDecoderTestConnection;
	auto adapter = new ChunkedDecodingAdapter(inner);
	Data[] received;
	bool finished;
	adapter.handleReadData = (Data data) { received ~= data; };
	adapter.handleFinished = (scope Data[] rest) { finished = true; };

	inner.readData(Data("3\r\nabcXX0\r\n\r\n".asBytes));

	assert(inner.disconnects == [DisconnectType.error], "Missing chunk data terminator did not cause an error disconnect");
	assert(received.bytes[].joinToGC().as!string == "abc");
	assert(!finished);
}

debug(ae_unittest) unittest // Disconnect from the first chunk's read handler
{
	auto inner = new ChunkedDecoderTestConnection;
	auto adapter = new ChunkedDecodingAdapter(inner);
	Data[] received;
	bool finished;
	adapter.handleReadData = (Data data) {
		received ~= data;
		if (received.length == 1)
			adapter.disconnect();
	};
	adapter.handleFinished = (scope Data[] rest) { finished = true; };

	inner.readData(Data("1\r\na\r\n1\r\nb\r\n0\r\n\r\n".asBytes));

	assert(inner.disconnects == [DisconnectType.requested]);
	auto result = received.bytes[].joinToGC().as!string;
	assert(result == "a", "Body data delivered after disconnect: " ~ result);
	assert(!finished);
}


debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind, startsWith;
	import std.string : indexOf;

	import ae.net.asockets : TcpConnection, socketManager;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.http.sse : startSseResponse;

	foreach (versionString; ["1.1", "1.0"])
	{
		auto server = new HttpServer;
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			auto sse = startSseResponse(conn);
			sse.sendEvent("hello");
			sse.disconnect();
			server.close();
		};
		auto port = server.listen(0, "127.0.0.1");

		string response;
		auto client = new TcpConnection;
		client.handleConnect = {
			client.send(Data(("GET / HTTP/" ~ versionString ~ "\r\nHost: x\r\n\r\n").asBytes));
		};
		client.handleReadData = (Data data) {
			data.enter((contents) { response ~= contents.as!(const(char)[]); });
		};
		client.connect("127.0.0.1", port);

		socketManager.loop();

		assert(response.startsWith("HTTP/" ~ versionString ~ " 200"), response);
		auto headerEnd = response.indexOf("\r\n\r\n");
		assert(headerEnd >= 0, response);
		auto headers = response[0 .. headerEnd];
		auto body = response[headerEnd + 4 .. $];
		if (versionString == "1.0")
		{
			assert(!headers.canFind("\r\nTransfer-Encoding:"), response);
			assert(body == "data: hello\n\n", response);
		}
		else
		{
			assert(headers.canFind("\r\nTransfer-Encoding: chunked"), response);
			assert(body == "D\r\ndata: hello\n\n\r\n0\r\n\r\n", response);
		}
	}
}
