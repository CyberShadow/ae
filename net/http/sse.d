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
import std.string : icmp, indexOf, strip;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : all;
import std.array : join;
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
import ae.net.http.client : HttpClient, HttpsClient;
import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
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

/// Connect to an SSE endpoint using the given client and request.
/// Set the reader's event handler before returning from `handler`.
/// Failures before hand-off go to `errorHandler`; once streaming starts,
/// disconnects are reported by the reader.
void connectSse(HttpClient client, HttpRequest request,
	void delegate(SseReader sse, HttpResponse response) handler,
	void delegate(string error) errorHandler)
{
	request.headers["Accept"] = "text/event-stream";
	request.headers["Accept-Encoding"] = "identity";

	client.handleResponseHeaders = (HttpResponse response) {
		auto types = response.headers.getAll("Content-Type");
		auto encodings = response.headers.getAll("Content-Encoding");
		if (response.status == HttpStatusCode.OK && types.length == 1)
		{
			auto mediaType = types[0];
			auto parameter = mediaType.indexOf(';');
			if (parameter >= 0)
				mediaType = mediaType[0 .. parameter];

			if (icmp(mediaType.strip(), "text/event-stream") == 0 &&
				encodings.all!(field => field.splitter(',').all!(coding => icmp(coding.strip(), "identity") == 0)))
			{
				auto lines = new LineBufferedAdapter(client.streamBody());
				lines.anyNewline = true;
				handler(new SseReader(lines), response);
				return;
			}
		}

		client.disconnect("Unexpected SSE response: HTTP " ~ (cast(ushort) response.status).to!string ~
			" " ~ response.statusMessage ~ " (Content-Type: " ~ types.join(", ") ~
			", Content-Encoding: " ~ encodings.join(", ") ~ ")");
	};

	client.handleResponse = (HttpResponse response, string reason) {
		assert(response is null);
		errorHandler(reason);
	};
	client.request(request);
}

/// Connect to an SSE endpoint using an HTTP or HTTPS client.
void connectSse(HttpRequest request,
	void delegate(SseReader sse, HttpResponse response) handler,
	void delegate(string error) errorHandler)
{
	HttpClient client;
	if (request.protocol == "https")
		client = new HttpsClient;
	else
		client = new HttpClient;
	connectSse(client, request, handler, errorHandler);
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

debug(ae_unittest) private auto loopbackSseRequest(ushort port)
{
	import ae.net.http.common : HttpRequest;

	return new HttpRequest("http://127.0.0.1:" ~ port.to!string);
}

debug(ae_unittest) private void runSseLoopbackTest()
{
	import core.time : seconds;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;

	auto watchdog = setTimeout({ assert(0, "SSE loopback test stalled"); }, 5.seconds);
	watchdog.daemon = true;
	scope (exit)
		if (watchdog.isWaiting())
			watchdog.cancel();
	socketManager.loop();
}

debug(ae_unittest) unittest // Incremental chunked SSE with caller-supplied headers
{
	import core.time : seconds;
	import std.algorithm.searching : canFind;
	import ae.net.http.client : HttpClient;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.server : HttpServer, HttpServerConnection;

	SseConnection sender;
	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		assert(request.protocolVersion == "1.1");
		assert(request.headers["Authorization"] == "Basic dXNlcjpwYXNz");
		assert(request.headers["Accept"].canFind("text/event-stream"));
		assert(request.headers["Accept-Encoding"] == "identity");
		sender = startSseResponse(conn);
		sender.sendEvent("one");
		server.close();
	};
	auto request = loopbackSseRequest(server.listen(0, "127.0.0.1"));
	request.headers["Authorization"] = "Basic dXNlcjpwYXNz";

	SseEvent[] events;
	DisconnectType[] disconnects;
	connectSse(new HttpClient(5.seconds), request, (SseReader reader, HttpResponse response) {
		assert(response.status == HttpStatusCode.OK);
		reader.handleEvent = (event) {
			events ~= event;
			if (events.length == 1)
			{
				assert(event == SseEvent("message", "one", ""));
				sender.sendEvent("two\nlines", "update", "7");
				sender.disconnect();
			}
		};
		reader.handleDisconnect = (reason, type) {
			assert(events == [SseEvent("message", "one", ""), SseEvent("update", "two\nlines", "7")]);
			disconnects ~= type;
		};
	}, (error) { assert(0, error); });
	runSseLoopbackTest();
	assert(disconnects == [DisconnectType.graceful]);
}

debug(ae_unittest) private ushort serveSseWithBody(void delegate(SseConnection, IConnection) send)
{
	import ae.net.http.common : HttpRequest;
	import ae.net.http.server : HttpServer, HttpServerConnection;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		auto response = new HttpResponse;
		response.status = HttpStatusCode.OK;
		response.headers["Content-Type"] = "text/event-stream";
		auto body = startChunkedResponse(conn, response);
		server.close();
		send(new SseConnection(body), body);
	};
	return server.listen(0, "127.0.0.1");
}

debug(ae_unittest) unittest // A client close is requested locally and graceful at the server
{
	DisconnectType[] serverDisconnects;
	auto port = serveSseWithBody((sender, body) {
		// Read interest is required for the server to observe the client's EOF.
		body.handleReadData = (data) { assert(0, "Unexpected data from the SSE client"); };
		body.handleDisconnect = (reason, type) { serverDisconnects ~= type; };
		sender.sendEvent("one");
	});

	SseEvent[] events;
	DisconnectType[] disconnects;
	connectSse(loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		reader.handleEvent = (event) {
			events ~= event;
			reader.disconnect();
		};
		reader.handleDisconnect = (reason, type) { disconnects ~= type; };
	}, (error) { assert(0, error); });
	runSseLoopbackTest();
	assert(events == [SseEvent("message", "one", "")]);
	assert(disconnects == [DisconnectType.requested]);
	assert(serverDisconnects == [DisconnectType.graceful]);
}

debug(ae_unittest) unittest // A missing terminal chunk ends the SSE stream with an error
{
	import ae.net.asockets : ConnectionAdapter;

	auto port = serveSseWithBody((sender, body) {
		sender.sendEvent("one");
		(cast(ConnectionAdapter) body).next.disconnect();
	});

	SseEvent[] events;
	DisconnectType[] disconnects;
	connectSse(loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		reader.handleEvent = (event) { events ~= event; };
		reader.handleDisconnect = (reason, type) {
			assert(events == [SseEvent("message", "one", "")]);
			disconnects ~= type;
		};
	}, (error) { assert(0, error); });
	runSseLoopbackTest();
	assert(disconnects == [DisconnectType.error]);
}

debug(ae_unittest) unittest // Close-delimited SSE with a Content-Type parameter
{
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.0 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\ndata: x\r\n\r\n",
	], true);

	SseEvent[] events;
	DisconnectType[] disconnects;
	connectSse(loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		reader.handleEvent = (event) { events ~= event; };
		reader.handleDisconnect = (reason, type) {
			assert(events == [SseEvent("message", "x", "")]);
			disconnects ~= type;
		};
	}, (error) { assert(0, error); });
	runSseLoopbackTest();
	assert(disconnects == [DisconnectType.graceful]);
}

debug(ae_unittest) unittest // A list of only identity codings permits streaming
{
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ~
		"Content-Encoding: identity, identity\r\nContent-Encoding: IDENTITY\r\n" ~
		"Content-Length: 9\r\n\r\ndata: x\n\n",
	], true);

	SseEvent[] events;
	connectSse(loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		reader.handleEvent = (event) { events ~= event; };
		reader.handleDisconnect = (reason, type) { assert(type == DisconnectType.graceful, reason); };
	}, (error) { assert(0, error); });
	runSseLoopbackTest();
	assert(events == [SseEvent("message", "x", "")]);
}

debug(ae_unittest) private string expectSseConnectionError(ushort port)
{
	string[] errors;
	connectSse(loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		assert(0, "Unexpected SSE stream");
	}, (error) { errors ~= error; });
	runSseLoopbackTest();
	assert(errors.length == 1);
	return errors[0];
}

debug(ae_unittest) unittest // SSE rejection closes an unfinished body immediately
{
	import core.time : msecs;
	import std.algorithm.searching : startsWith;
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
	], false);
	auto client = new HttpClient(250.msecs);
	client.keepAlive = true;
	string[] errors;
	connectSse(client, loopbackSseRequest(port), (SseReader reader, HttpResponse response) {
		assert(false, "Unexpected SSE stream");
	}, (string reason) { errors ~= reason; });
	runSseLoopbackTest();
	assert(errors.length == 1 && errors[0].startsWith("Unexpected SSE response"), errors.to!string);
	assert(!client.connected);
}

debug(ae_unittest) unittest // An SSE media type alone does not qualify a non-200 response
{
	import std.algorithm.searching : startsWith;
	import ae.net.http.common : HttpRequest;
	import ae.net.http.server : HttpServer, HttpServerConnection;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
		auto response = new HttpResponse;
		response.status = HttpStatusCode.NotFound;
		response.headers["Content-Type"] = "text/event-stream";
		conn.sendResponse(response);
		server.close();
	};
	auto error = expectSseConnectionError(server.listen(0, "127.0.0.1"));
	assert(error.startsWith("Unexpected SSE response: HTTP 404"), error);
}

debug(ae_unittest) unittest // A successful HTTP response still needs the SSE media type
{
	import std.algorithm.searching : canFind, startsWith;
	import ae.net.http.client : serveCanned;

	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 0\r\n\r\n"], true);
	auto error = expectSseConnectionError(port);
	assert(error.startsWith("Unexpected SSE response: HTTP 200") && error.canFind("text/plain"), error);
}

debug(ae_unittest) unittest // Coded event streams are rejected
{
	import std.algorithm.searching : canFind, startsWith;
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: identity, gzip\r\nContent-Length: 0\r\n\r\n",
	], true);
	auto error = expectSseConnectionError(port);
	assert(error.startsWith("Unexpected SSE response: HTTP 200") && error.canFind("gzip"), error);
}

debug(ae_unittest) unittest // A repeated Content-Encoding must not mask another coding
{
	import std.algorithm.searching : startsWith;
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ~
		"Content-Encoding: identity\r\nContent-Encoding: gzip\r\nContent-Length: 3\r\n\r\nabc",
	], true);
	auto error = expectSseConnectionError(port);
	assert(error.startsWith("Unexpected SSE response: HTTP 200"), error);
}

debug(ae_unittest) unittest // A repeated Content-Type must not mask another media type
{
	import std.algorithm.searching : startsWith;
	import ae.net.http.client : serveCanned;

	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ~
		"Content-Type: text/plain\r\nContent-Length: 3\r\n\r\nabc",
	], true);
	auto error = expectSseConnectionError(port);
	assert(error.startsWith("Unexpected SSE response: HTTP 200"), error);
}

debug(ae_unittest) unittest // Connection failure reaches the error callback
{
	import ae.net.asockets : TcpServer;

	auto server = new TcpServer;
	auto port = server.listen(0, "127.0.0.1");
	server.close();
	assert(expectSseConnectionError(port).length);
}
