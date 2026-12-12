/**
 * HTTP Server-Sent Events (SSE).
 *
 * Sends and receives events over HTTP using the `text/event-stream` format.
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

module ae.net.http.sse;

import core.time : Duration, msecs;

import std.encoding : sanitize;
import std.string : indexOf;

import std.conv : to;

import ae.net.asockets : IConnection, DisconnectType, LineBufferedAdapter;
import ae.sys.data : Data;
import ae.utils.array : asBytes;

/// An SSE (Server-Sent Events) connection that formats and sends events
/// over an underlying connection.
///
/// SSE is a unidirectional protocol — this class only sends events, it does
/// not read from the connection. Each method sends a complete SSE message
/// (terminated by a blank line) as a single write to the underlying connection.
///
/// Usage:
/// ---
/// server.handleRequest = (request, conn) {
///     auto sse = startSseResponse(conn);
///     sse.sendEvent("hello");
///     sse.sendEvent(`{"temp": 42}`, "update");
///     sse.sendComment();  // keep-alive
///     sse.disconnect("done");
/// };
/// ---
///
/// See_Also: `startSseResponse` for a convenience function that sets up
/// the response headers and body framing.
class SseConnection
{
	private IConnection conn;

	this(IConnection conn)
	{
		this.conn = conn;
	}

	/// Send an event with optional type and id fields.
	///
	/// Multi-line `data` is split on `'\n'`, and each line is sent as a
	/// separate `data:` field.
	void sendEvent(scope const(char)[] data, scope const(char)[] event = null, scope const(char)[] id = null)
	{
		char[] buf;

		if (event.length > 0)
		{
			buf ~= "event: ";
			buf ~= event;
			buf ~= '\n';
		}

		if (id.length > 0)
		{
			buf ~= "id: ";
			buf ~= id;
			buf ~= '\n';
		}

		// Split data on newlines; each line gets its own "data: " prefix.
		size_t start = 0;
		foreach (i, c; data)
		{
			if (c == '\n')
			{
				buf ~= "data: ";
				buf ~= data[start .. i];
				buf ~= '\n';
				start = i + 1;
			}
		}
		buf ~= "data: ";
		buf ~= data[start .. $];
		buf ~= "\n\n";

		conn.send(Data(cast(const(ubyte)[]) buf));
	}

	/// Send a comment (typically used as a keep-alive ping).
	///
	/// Format: `": <text>\n\n"` (or `":\n\n"` if `text` is empty).
	void sendComment(scope const(char)[] text = null)
	{
		if (text.length > 0)
		{
			char[] buf;
			buf ~= ": ";
			buf ~= text;
			buf ~= "\n\n";
			conn.send(Data(cast(const(ubyte)[]) buf));
		}
		else
			conn.send(Data(":\n\n".asBytes));
	}

	/// Send a retry directive telling the client to wait the given interval
	/// before reconnecting.
	///
	/// Format: `"retry: <ms>\n\n"`
	void sendRetry(Duration interval)
	{
		auto ms = interval.total!"msecs";
		auto str = "retry: " ~ ms.to!string ~ "\n\n";
		conn.send(Data(cast(const(ubyte)[]) str));
	}

	/// Close the event stream.
	void disconnect(string reason = IConnection.defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
	{
		conn.disconnect(reason, type);
	}
}

/// A Server-Sent Event.
struct SseEvent
{
	string type;        /// Event type, defaulting to "message".
	string data;        /// Data lines joined by LF.
	string lastEventId; /// Last event ID at dispatch time.
}

/// Receives events from an HTTP event stream.
final class SseReader
{
	/// Receives one line without its terminator per read from `conn`.
	/// Use a `LineBufferedAdapter` with `anyNewline` for raw event-stream
	/// bytes. Replaces `conn`'s `handleReadData` and `handleDisconnect`
	/// callbacks.
	this(IConnection conn)
	{
		this.conn = conn;
		conn.handleReadData = &onReadData;
		conn.handleDisconnect = &onDisconnect;
	}

	/// Called for each complete event. Set before the stream receives data.
	void delegate(SseEvent event) handleEvent;

	/// Optional callback for retry intervals representable as `Duration`.
	void delegate(Duration retry) handleRetry;

	/// Optional callback when the stream disconnects.
	void delegate(string reason, DisconnectType type) handleDisconnect;

	/// Close the event stream.
	void disconnect(string reason = IConnection.defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
	{
		conn.disconnect(reason, type);
	}

private:
	IConnection conn;
	bool firstLine = true;
	string eventType, lastEventId;
	char[] eventData;

	void onReadData(Data data)
	{
		auto line = cast(string) data.toGC();
		if (firstLine)
		{
			firstLine = false;
			enum bom = "\xEF\xBB\xBF";
			if (line.length >= bom.length && line[0 .. bom.length] == bom)
				line = line[bom.length .. $];
		}
		onLine(sanitize(line));
	}

	void onLine(string line)
	{
		if (!line.length)
		{
			auto type = eventType.length ? eventType : "message";
			eventType = null;
			if (eventData.length)
			{
				auto event = SseEvent(type, eventData[0 .. $ - 1].idup, lastEventId);
				eventData = null;
				assert(handleEvent);
				handleEvent(event);
			}
			return;
		}

		auto colon = line.indexOf(':');
		if (colon == 0)
			return;

		auto field = line;
		string value;
		if (colon > 0)
		{
			field = line[0 .. colon];
			value = line[colon + 1 .. $];
			if (value.length && value[0] == ' ')
				value = value[1 .. $];
		}

		switch (field)
		{
			case "event":
				eventType = value;
				break;
			case "data":
				eventData ~= value;
				eventData ~= '\n';
				break;
			case "id":
				if (value.indexOf('\0') < 0)
					lastEventId = value;
				break;
			case "retry":
				if (handleRetry && value.length)
					onRetry(value);
				break;
			default:
				break;
		}
	}

	void onRetry(string value)
	{
		enum limit = cast(ulong) Duration.max.total!"msecs";
		ulong delay;
		foreach (c; value)
		{
			if (c < '0' || c > '9')
				return;
			auto digit = c - '0';
			if (delay > (limit - digit) / 10)
				return;
			delay = delay * 10 + digit;
		}
		handleRetry(msecs(cast(long) delay));
	}

	void onDisconnect(string reason, DisconnectType type)
	{
		eventData = null;
		eventType = null;
		lastEventId = null;
		if (handleDisconnect)
			handleDisconnect(reason, type);
	}
}

import ae.net.http.chunked : startChunkedResponse;
import ae.net.http.common : HttpResponse, HttpStatusCode;
import ae.net.http.server : BaseHttpServerConnection;

/// Start an SSE response on the given HTTP server connection.
///
/// Sends response headers with `Content-Type: text/event-stream`,
/// and `Cache-Control: no-cache`, then returns an `SseConnection`. The body
/// uses chunked encoding for HTTP/1.1 and later and is delimited by closing
/// the connection for HTTP/1.0.
///
/// Usage:
/// ---
/// server.handleRequest = (request, conn) {
///     auto sse = startSseResponse(conn);
///     sse.sendEvent("hello");
///     sse.disconnect("done");
/// };
/// ---
///
/// See_Also: `startChunkedResponse` which this builds on.
SseConnection startSseResponse(BaseHttpServerConnection conn, HttpResponse response = null)
{
	if (response is null)
	{
		response = new HttpResponse();
		response.status = HttpStatusCode.OK;
	}
	response.headers["Content-Type"] = "text/event-stream";
	response.headers["Cache-Control"] = "no-cache";
	auto chunked = startChunkedResponse(conn, response);
	return new SseConnection(chunked);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : ConnectionState;
	import ae.sys.dataset : bytes, joinToGC;
	import ae.utils.array : as;

	// Collect data sent through the SSE connection.
	Data[] sent;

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

	auto sse = new SseConnection(inner);

	// Simple data-only event.
	sse.sendEvent("hello");
	auto result = sent.bytes[].joinToGC().as!string;
	assert(result == "data: hello\n\n", result);

	// Event with type and id.
	sent = null;
	sse.sendEvent("payload", "update", "42");
	result = sent.bytes[].joinToGC().as!string;
	assert(result == "event: update\nid: 42\ndata: payload\n\n", result);

	// Multi-line data.
	sent = null;
	sse.sendEvent("line1\nline2\nline3");
	result = sent.bytes[].joinToGC().as!string;
	assert(result == "data: line1\ndata: line2\ndata: line3\n\n", result);

	// Comment (keep-alive).
	sent = null;
	sse.sendComment();
	result = sent.bytes[].joinToGC().as!string;
	assert(result == ":\n\n", result);

	// Comment with text.
	sent = null;
	sse.sendComment("ping");
	result = sent.bytes[].joinToGC().as!string;
	assert(result == ": ping\n\n", result);

	// Retry directive.
	sent = null;
	import core.time : seconds;
	sse.sendRetry(30.seconds);
	result = sent.bytes[].joinToGC().as!string;
	assert(result == "retry: 30000\n\n", result);
}

debug(ae_unittest) private final class SseReaderTestConnection : IConnection
{
	import ae.net.asockets : ConnectionState;

	ReadDataHandler onRead;
	DisconnectHandler onDisconnect;

	@property ConnectionState state() { return connectionState; }
	void send(scope Data[] data, int priority) { assert(0, "Unexpected write"); }
	@property void handleConnect(ConnectHandler value) {}
	@property void handleReadData(ReadDataHandler value) { onRead = value; }
	@property void handleDisconnect(DisconnectHandler value) { onDisconnect = value; }
	@property void handleBufferFlushed(BufferFlushedHandler value) {}

	void disconnect(string reason, DisconnectType type)
	{
		connectionState = ConnectionState.disconnected;
		onDisconnect(reason, type);
	}

	void feed(string input)
	{
		onRead(Data(input.asBytes));
	}

	private ConnectionState connectionState = ConnectionState.connected;
}

debug(ae_unittest) private void testSseReaderFragmentation(string input, scope void delegate(string[]) check)
{
	check([input]);

	string[] bytes;
	foreach (i; 0 .. input.length)
		bytes ~= input[i .. i + 1];
	check(bytes);

	foreach (split; 1 .. input.length)
		check([input[0 .. split], input[split .. $]]);
}

debug(ae_unittest) unittest
{
	import core.time : msecs;
	import std.format : format;

	void check(string input, SseEvent[] expectedEvents, Duration[] expectedRetries = null)
	{
		void run(string[] chunks)
		{
			auto conn = new SseReaderTestConnection;
			auto lines = new LineBufferedAdapter(conn);
			lines.anyNewline = true;
			auto reader = new SseReader(lines);
			SseEvent[] events;
			Duration[] retries;
			reader.handleEvent = (event) { events ~= event; };
			reader.handleRetry = (retry) { retries ~= retry; };

			foreach (chunk; chunks)
				conn.feed(chunk);

			assert(events == expectedEvents,
				format!"Chunks %s produced events %s, expected %s"(chunks, events, expectedEvents));
			assert(retries == expectedRetries,
				format!"Chunks %s produced retries %s, expected %s"(chunks, retries, expectedRetries));
		}

		testSseReaderFragmentation(input, &run);
	}

	check("data: a\n\n", [SseEvent("message", "a", "")]);
	check("data: a\ndata: b\n\n", [SseEvent("message", "a\nb", "")]);
	check("data\n\n", [SseEvent("message", "", "")]);

	foreach (input; [
		"data: a\r\ndata: b\r\n\r\n",
		"data: a\rdata: b\r\r",
		"data: a\r\ndata: b\n\r",
	])
		check(input, [SseEvent("message", "a\nb", "")]);

	check("\xEF\xBB\xBFdata: x\n\n\xEF\xBB\xBFdata: y\n\n",
		[SseEvent("message", "x", "")]);
	check("data:  two\n\ndata:x\n\n",
		[SseEvent("message", " two", ""), SseEvent("message", "x", "")]);
	check(": ping\n\n", []);
	check("data: a\n: ping\nfoo: bar\ndata: b\n\n",
		[SseEvent("message", "a\nb", "")]);

	check("event: update\ndata: a\n\ndata: b\n\n",
		[SseEvent("update", "a", ""), SseEvent("message", "b", "")]);
	check("event: x\n\ndata: y\n\n", [SseEvent("message", "y", "")]);
	check("id: 1\ndata: a\n\ndata: b\n\nid: bad\0id\ndata: c\n\nid\ndata: d\n\ndata: e\n\n",
		[SseEvent("message", "a", "1"), SseEvent("message", "b", "1"),
		 SseEvent("message", "c", "1"), SseEvent("message", "d", ""),
		 SseEvent("message", "e", "")]);

	check("retry: 1500\n", [], [1500.msecs]);
	check("retry: 1.5\n", []);
	check("retry: \n", []);
	check("retry: \u0661\n", []);

	enum maxRetry = Duration.max.total!"msecs";
	check(format!"retry: %s\n"(maxRetry), [], [maxRetry.msecs]);
	check(format!"retry: %s\n"(maxRetry + 1), []);
	check("retry: 18446744073709551616\n", []); // ulong.max + 1

	check("data: \xFF\n\n", [SseEvent("message", "\uFFFD", "")]);
}

debug(ae_unittest) unittest
{
	enum input = "data: a\n";

	void check(string[] chunks)
	{
		auto conn = new SseReaderTestConnection;
		auto lines = new LineBufferedAdapter(conn);
		lines.anyNewline = true;
		auto reader = new SseReader(lines);
		size_t disconnects;
		reader.handleEvent = (event) { assert(0, "Dispatched an incomplete event"); };
		reader.handleDisconnect = (reason, type) {
			assert(reason == "Peer closed");
			assert(type == DisconnectType.graceful);
			disconnects++;
		};

		foreach (chunk; chunks)
			conn.feed(chunk);
		assert(disconnects == 0);
		conn.disconnect("Peer closed", DisconnectType.graceful);
		assert(disconnects == 1);
	}

	testSseReaderFragmentation(input, &check);
}

debug(ae_unittest) unittest
{
	auto conn = new SseReaderTestConnection;
	auto lines = new LineBufferedAdapter(conn);
	lines.anyNewline = true;
	auto reader = new SseReader(lines);
	SseEvent[] events;
	size_t disconnects;
	reader.handleEvent = (event) {
		events ~= event;
		reader.disconnect("Stopped reading");
	};
	reader.handleDisconnect = (reason, type) {
		assert(reason == "Stopped reading");
		assert(type == DisconnectType.requested);
		disconnects++;
	};

	conn.feed("data: first\n\ndata: second\n\n");
	assert(events == [SseEvent("message", "first", "")]);
	assert(disconnects == 1);
}
