/**
 * HTTP content coding tests with the zlib implementations.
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
import core.time : Duration;
import std.conv : to;

import ae.net.asockets : socketManager;
import ae.net.http.caching : CachedResource;
import ae.net.http.client : HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse;
import ae.net.http.responseex : HttpResponseEx;
import ae.net.http.server : HttpServer, HttpServerConnection;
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
