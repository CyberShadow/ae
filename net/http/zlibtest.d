/**
 * HTTP content coding and WebSocket permessage-deflate tests with the zlib implementations.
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

module ae.net.http.zlibtest;

debug(ae_unittest):
import core.time : Duration, seconds;
import std.conv : to;

import ae.net.asockets : DisconnectType, socketManager;
import ae.net.http.caching : CachedResource;
import ae.net.http.client : HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServer, HttpServerConnection;
import ae.net.http.websocket : PerMessageDeflate, WebSocketAdapter, accept, connectWebSocket;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec, bytes;
import ae.utils.array : asBytes;
import ae.utils.compression.zlib;

debug(ae_unittest) unittest
{
	auto request = new HttpRequest("http://127.0.0.1/");
	auto client = new HttpClient(Duration.zero);
	client.normalizeRequest(request);
	assert(request.headers["Accept-Encoding"] == "gzip, deflate, identity;q=0.5, *;q=0");
}

debug(ae_unittest) unittest
{
	enum original = "A text response negotiated with zlib codecs.";
	foreach (accepted, encoding; [
		"gzip": "gzip",
		"deflate": "deflate",
		"x-gzip": "x-gzip",
		"identity": null,
		"deflate;q=0.5, gzip": "gzip",
		"deflate, gzip": "deflate",
	])
	{
		auto request = new HttpRequest;
		request.headers["Accept-Encoding"] = accepted;
		auto response = new HttpResponse;
		response.headers["Content-Type"] = "text/plain";
		response.data ~= Data(original.asBytes);

		response.optimizeData(request.headers);

		assert(response.headers.get("Content-Encoding", null) == encoding, accepted);
		assert(response.headers.get("Vary", null) == (encoding ? "Accept-Encoding" : null), accepted);
		assert(response.getContent().toGC() == original, accepted);
	}
}

debug(ae_unittest) unittest
{
	enum original = "A text response sent over HTTP with gzip.";
	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection connection)
	{
		auto response = new HttpResponseEx;
		connection.sendResponse(response.serveText(original));
	};
	auto port = server.listen(0, "127.0.0.1");

	auto client = new HttpClient;
	client.keepAlive = false;
	bool received;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		server.close();
		assert(response, disconnectReason);
		assert(response.headers["Content-Encoding"] == "gzip");
		assert(response.getContent().toGC() == original);
		received = true;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ port.to!string));
	socketManager.loop();
	assert(received);
}

debug(ae_unittest) unittest
{
	enum original = "A cached response requested with a zlib encoding.";
	foreach (encoding; ["deflate", "gzip"])
	{
		auto resource = new CachedResource(DataVec(Data(original.asBytes)), "text/plain");
		auto request = new HttpRequest;
		request.headers["Accept-Encoding"] = encoding;

		auto response = resource.getResponse(request);
		response.optimizeData(request.headers);

		assert(response.headers["Content-Encoding"] == encoding);
		assert(response.data.bytes.length > 0);
		assert(response.getContent().toGC() == original);
	}
}

version (HAVE_WS_PEER)
debug(ae_unittest) unittest
{
	// Integration test: D client connects to external WebSocket echo server.
	// The peer server must support permessage-deflate (RFC 7692).
	import std.process : environment;
	if (environment.get("WS_TEST_MODE", "") != "client") return;

	import ae.net.asockets : socketManager;

	auto port = environment.get("WS_SERVER_PORT", "18765");

	bool ok;
	connectWebSocket(
		"ws://127.0.0.1:" ~ port ~ "/",
		(WebSocketAdapter ws) {
			assert(ws.deflateEnabled, "permessage-deflate was not negotiated with server");
			ws.handleReadData = (Data data) {
				assert(data.toGC() == "Hello from D client");
				ok = true;
				ws.disconnect("Test complete");
			};
			ws.send(Data("Hello from D client".asBytes));
		},
		(string error) {
			assert(false, "WebSocket connection failed: " ~ error);
		},
	);

	socketManager.loop();
	assert(ok);
}

version (HAVE_WS_PEER)
debug(ae_unittest) unittest
{
	// Integration test: D server accepts connection from external WebSocket client.
	// The peer client must support permessage-deflate (RFC 7692).
	import std.process : environment;
	if (environment.get("WS_TEST_MODE", "") != "server") return;

	import ae.net.http.server : HttpServer;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;

	auto s = new HttpServer;
	bool ok;
	s.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		auto ws = accept(request, serverConn);
		assert(ws.deflateEnabled, "permessage-deflate was not negotiated with client");
		ws.handleReadData = (Data data) {
			ok = true;
			ws.send(data); // echo
		};
		ws.handleDisconnect = (string reason, DisconnectType type) {
			setTimeout({ s.close(); }, 0.seconds);
		};
	};
	auto port = environment.get("WS_PORT", "18766").to!ushort;
	s.listen(port, "127.0.0.1");

	// Signal readiness to the test harness
	import std.file : fileWrite = write;
	fileWrite(environment.get("WS_READY_FILE", "/tmp/ws_ready"), "ready");

	socketManager.loop();
	assert(ok);
}

debug(ae_unittest) unittest
{
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.asockets : socketManager;

	auto s = new HttpServer;
	s.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		auto ws = accept(request, serverConn);
		assert(ws.deflateEnabled, "Server: permessage-deflate was not negotiated");
		ws.handleReadData = (Data data) {
			ws.send(data); // echo
		};
	};
	auto port = s.listen(0, "127.0.0.1");

	bool ok;
	connectWebSocket(
		"ws://127.0.0.1:" ~ port.to!string ~ "/",
		(WebSocketAdapter ws) {
			assert(ws.deflateEnabled, "Client: permessage-deflate was not negotiated");
			ws.handleReadData = (Data data) {
				assert(data.toGC() == "Hello Compressed WebSocket");
				ok = true;
				ws.disconnect("Test complete");
				s.close();
			};
			ws.send(Data("Hello Compressed WebSocket".asBytes));
		},
		(string error) {
			assert(false, "WebSocket connection failed: " ~ error);
		},
	);

	socketManager.loop();
	assert(ok);
}

version (HAVE_WS_PEER)
debug(ae_unittest) unittest
{
	// Integration test: D client connects to external echo server configured
	// with no_context_takeover. Multiple messages are sent to verify that
	// the zlib stream is properly reset between messages.
	import std.process : environment;
	if (environment.get("WS_TEST_MODE", "") != "client_nctx") return;

	import ae.net.asockets : socketManager;

	auto port = environment.get("WS_SERVER_PORT", "18765");
	enum messages = ["Message one", "Message two", "Message three"];
	int received;

	bool ok;
	connectWebSocket(
		"ws://127.0.0.1:" ~ port ~ "/",
		(WebSocketAdapter ws) {
			assert(ws.deflateEnabled, "permessage-deflate was not negotiated");
			ws.handleReadData = (Data data) {
				assert(data.toGC() == messages[received], "Echo mismatch on message " ~ received.to!string);
				received++;
				if (received < messages.length)
					ws.send(Data(messages[received].asBytes));
				else
				{
					ok = true;
					ws.disconnect("Test complete");
				}
			};
			ws.send(Data(messages[0].asBytes));
		},
		(string error) {
			assert(false, "WebSocket connection failed: " ~ error);
		},
	);

	socketManager.loop();
	assert(ok);
	assert(received == messages.length);
}

version (HAVE_WS_PEER)
debug(ae_unittest) unittest
{
	// Integration test: D server accepts connection from external client
	// configured with no_context_takeover. Multiple messages verify that
	// the zlib stream is properly reset between messages.
	import std.process : environment;
	if (environment.get("WS_TEST_MODE", "") != "server_nctx") return;

	import ae.net.http.server : HttpServer;
	import ae.net.asockets : socketManager;
	import ae.sys.timing : setTimeout;

	auto s = new HttpServer;
	int received;
	s.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		auto ws = accept(request, serverConn);
		assert(ws.deflateEnabled, "permessage-deflate was not negotiated with client");
		ws.handleReadData = (Data data) {
			received++;
			ws.send(data); // echo
		};
		ws.handleDisconnect = (string reason, DisconnectType type) {
			setTimeout({ s.close(); }, 0.seconds);
		};
	};
	auto port = environment.get("WS_PORT", "18767").to!ushort;
	s.listen(port, "127.0.0.1");

	// Signal readiness to the test harness
	import std.file : fileWrite = write;
	fileWrite(environment.get("WS_READY_FILE", "/tmp/ws_ready_nctx"), "ready");

	socketManager.loop();
	assert(received == 3, "Expected 3 messages, got " ~ received.to!string);
}

private void checkWebSocketDeflateEcho(PerMessageDeflate mode, string[] messages)
{
	import ae.sys.timing : setTimeout;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection connection)
	{
		auto ws = accept(request, connection, mode);
		assert(ws.deflateEnabled, "Server: permessage-deflate was not negotiated");
		ws.handleReadData = (Data data)
		{
			ws.send(data);
		};
	};
	auto port = server.listen(0, "127.0.0.1");
	auto deadline = setTimeout(
	{
		assert(false, "Timed out waiting for compressed WebSocket echoes");
	}, 5.seconds);

	size_t received;
	connectWebSocket(
		"ws://127.0.0.1:" ~ port.to!string ~ "/",
		(WebSocketAdapter ws)
		{
			assert(ws.deflateEnabled, "Client: permessage-deflate was not negotiated");
			ws.handleReadData = (Data data)
			{
				assert(data.toGC() == messages[received], "Echo mismatch on message " ~ received.to!string);
				if (++received < messages.length)
					ws.send(Data(messages[received].asBytes));
				else
				{
					deadline.cancel();
					ws.disconnect("Test complete");
					server.close();
				}
			};
			ws.send(Data(messages[0].asBytes));
		},
		(string error)
		{
			assert(false, "WebSocket connection failed: " ~ error);
		},
		mode,
	);

	socketManager.loop();
	assert(received == messages.length);
}

debug(ae_unittest) unittest
{
	checkWebSocketDeflateEcho(PerMessageDeflate.force, ["Hello Forced Deflate"]);
}

debug(ae_unittest) unittest
{
	checkWebSocketDeflateEcho(PerMessageDeflate.negotiate, [
		"Compressed WebSocket message one",
		"Compressed WebSocket message two",
		"Compressed WebSocket message three",
	]);
}

debug(ae_unittest) unittest
{
	import std.range : repeat;
	import std.array : array;
	import ae.net.http.websocket : testMessageSize;
	import ae.sys.dataset : joinData;
	import ae.utils.zlib : ZlibDeflater, ZlibMode, ZlibOptions;

	ZlibDeflater deflater;
	deflater.init(ZlibOptions(-1, 15, ZlibMode.raw));
	auto original = Data('a'.repeat(256).array.asBytes);
	deflater.processChunk(original);
	auto payload = deflater.syncFlush().joinData.toGC();
	payload = payload[0 .. $ - 4];
	assert(payload.length < 126);

	// RSV1 belongs to the empty initial fragment. FIN belongs to the empty last one.
	ubyte[] frames = [0x42, 0, 0x00, 0, 0x00, cast(ubyte)payload.length];
	testMessageSize(original.length, frames ~ payload ~ cast(ubyte[])[0x80, 0x00], cast(string)original.toGC, true);
}

debug(ae_unittest) unittest
{
	import ae.net.http.websocket : testMessageSize;
	import ae.sys.dataset : joinData;
	import ae.utils.zlib : ZlibDeflater, ZlibMode, ZlibOptions;

	enum limit = 8 * 1024;
	ZlibDeflater deflater;
	deflater.init(ZlibOptions(-1, 15, ZlibMode.raw));
	auto message = Data(new ubyte[3 * 1024 * 1024]);
	deflater.processChunk(message);
	auto payload = deflater.syncFlush().joinData.toGC();
	payload = payload[0 .. $ - 4]; // Omit the sync flush marker for permessage-deflate.
	assert(payload.length >= 126 && payload.length < limit);

	// FIN | RSV1 | binary, followed by a 16-bit payload length.
	ubyte[] header = [0xC2, 126, cast(ubyte)(payload.length >> 8), cast(ubyte)payload.length];
	testMessageSize(limit, header ~ payload, null, true);
}
