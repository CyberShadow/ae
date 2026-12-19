/**
 * A simple HTTP client.
 *
 * License:
 *   This Source Code Form is subject to the terms of
 *   the Mozilla Public License, v. 2.0. If a copy of
 *   the MPL was not distributed with this file, You
 *   can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * Authors:
 *   Stéphan Kochen <stephan@kochen.nl>
 *   Vladimir Panteleev <ae@cy.md>
 *   Vincent Povirk <madewokherd@gmail.com>
 *   Simon Arlott
 */

module ae.net.http.client;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : any;
import std.algorithm.comparison : among;
import std.array : join;
import std.algorithm.mutation : move, swap;
import std.exception : enforce;
import std.string;
import std.conv;
import std.datetime;
import std.uri;
import std.utf;

import ae.net.asockets;
import ae.net.http.chunked : ChunkedDecodingAdapter;
import ae.net.ietf.headers;
import ae.sys.timing : mainTimer, Timer, TimerTask;
import ae.net.ietf.headerparse;
import ae.net.ietf.url;
import ae.net.ssl;
import ae.sys.dataset : DataVec, bytes, joinData, joinToGC;
import ae.utils.array : as, asBytes, asSlice, nonNull, shift;
import ae.utils.exception : CaughtException;
import ae.sys.data;

debug(HTTP_CLIENT) debug = HTTP;
debug(HTTP) import std.stdio : stderr;

public import ae.net.http.common;

/// Implements an HTTP/1.1 client connection to a single server.
/// Responses with repeated Content-Length fields are rejected.
class HttpClient
{
protected:
	Connector connector;  // Bottom-level transport factory.
	TimeoutAdapter timer; // Timeout adapter.
	IConnection conn;     // Top-level abstract connection. Reused for new connections.

	HttpRequest[] requestQueue; // Requests that have been enqueued to send after the connection is established.

	HttpResponse currentResponse; // Response to the currently-processed request.
	HttpRequest[] inFlight; // Sent requests awaiting responses.
	size_t answerable; // Leading `inFlight` requests sent before the data being processed was received.

	DataVec headerBuffer; // Received but un-parsed headers
	ConnectionAdapter bodyDecoder;

	/// Connect to a request's destination.
	void connect(HttpRequest request)
	{
		assert(conn.state == ConnectionState.disconnected);

		// We must install a data read handler to indicate that we want to receive readable events.
		// Though, this isn't going to be actually called.
		// TODO: this should probably be fixed in OpenSSLAdapter instead.
		conn.handleReadData = (Data _/*data*/) { assert(false); };

		if (request.proxy !is null)
			connector.connect(request.proxyHost, request.proxyPort);
		else
			connector.connect(request.host, request.port);
		assert(conn.state.among(ConnectionState.resolving, ConnectionState.connecting, ConnectionState.connected, ConnectionState.disconnected));
	}

	/// Move the next queued request into the in-flight queue.
	final HttpRequest getNextRequest()
	{
		assert(requestQueue.length);
		auto request = requestQueue.shift();
		inFlight ~= request;
		return request;
	}

	/// Called when the underlying connection (TCP, TLS...) is established.
	void onConnect()
	{
		onIdle();
	}

	/// Called when we're ready to send a request.
	void onIdle()
	{
		assert(isIdle);

		if (pipelining)
		{
			assert(keepAlive, "keepAlive is required for pipelining");
			// Pipeline all queued requests
			while (requestQueue.length)
				sendRequest(getNextRequest());
		}
		else
		{
			// One request at a time
			if (requestQueue.length)
				sendRequest(getNextRequest());
		}

		expectResponse();
	}

	/// Returns true when we are connected but not waiting for anything.
	/// Requests can always be sent immediately when this is true.
	bool isIdle()
	{
		if (conn.state == ConnectionState.connected && inFlight.length == 0)
		{
			assert(!currentResponse);
			return true;
		}
		return false;
	}

	/// Encode and send a request (headers and body) to the connection.
	/// Has no other side effects.
	void sendRequest(HttpRequest request)
	{
		string reqMessage = request.method ~ " ";
		if (request.proxy !is null) {
			reqMessage ~= "http://" ~ request.host;
			if (request.port != 80)
				reqMessage ~= format(":%d", request.port);
		}
		reqMessage ~= request.resource ~ " HTTP/1.1\r\n";

		foreach (string header, string value; request.headers)
			if (value !is null)
				reqMessage ~= header ~ ": " ~ value ~ "\r\n";

		reqMessage ~= "\r\n";
		debug(HTTP)
		{
			stderr.writefln("Sending request:");
			foreach (line; reqMessage.split("\r\n"))
				stderr.writeln("> ", line);
			if (request.data)
				stderr.writefln("} (%d bytes data follow)", request.data.bytes.length);
		}

		conn.send(Data(reqMessage.asBytes));
		conn.send(request.data[]);
	}

	/// Called to set up the client to be ready to receive a response.
	void expectResponse()
	{
		if (inFlight.length > 0)
			conn.handleReadData = &onNewResponse;
		else
		if (keepAlive)
			conn.handleReadData = &onIdleData;
	}

	/// Keep read interest armed while idle so a peer close is noticed.
	private void onIdleData(Data data)
	{
		conn.disconnect("Unexpected data with no matching request", DisconnectType.error);
	}

	/// Received data handler used while we are receiving headers.
	void onNewResponse(Data data)
	{
		answerable = inFlight.length;
		onHeaderData(data.asSlice);
	}

	/// Called when we've received some data from the response headers.
	void onHeaderData(scope Data[] data)
	{
		assert(answerable);
		try
		{
			headerBuffer ~= data;

			string statusLine;
			Headers headers;

			debug(HTTP) auto oldData = headerBuffer.dup;

			if (!parseHeaders(headerBuffer, statusLine, headers))
				return;

			debug(HTTP)
			{
				stderr.writefln("Got response:");
				auto reqMessage = oldData.bytes[0..oldData.bytes.length-headerBuffer.bytes.length].joinToGC().as!string;
				foreach (line; reqMessage.split("\r\n"))
					stderr.writeln("< ", line);
			}

			currentResponse = new HttpResponse;
			currentResponse.parseStatusLine(statusLine);
			currentResponse.headers = headers;

			onHeadersReceived();
		}
		catch (CaughtException e)
		{
			if (conn !is null && conn.state == ConnectionState.connected)
				conn.disconnect(e.msg.length ? e.msg : e.classinfo.name, DisconnectType.error);
			else
			{
				auto context = conn is null ? "after the connection was handed off" : "after the connection was closed";
				throw new Exception("Unhandled exception " ~ context ~ ": " ~ e.msg, e);
			}
		}
	}

	/// Called when we've read all headers (currentResponse.headers is populated).
	void onHeadersReceived()
	{
		if (currentResponse.status / 100 == 1)
		{
			enforce(currentResponse.status != HttpStatusCode.SwitchingProtocols,
				"Unexpected 101 Switching Protocols response");
			currentResponse = null;
			return onHeaderData(null);
		}

		if (handleResponseHeaders)
			handleResponseHeaders(currentResponse);

		auto rest = move(headerBuffer);
		if (conn is null)
		{
			auto decoder = bodyDecoder;
			bodyDecoder = null;
			if (decoder.state == ConnectionState.connected &&
				(rest.bytes.length || cast(EmptyBodyStream) decoder))
				decoder.onReadData(rest.joinData());
			return;
		}
		if (currentResponse is null)
			return;

		if (!bodyDecoder)
		{
			bodyDecoder = createBodyDecoder(&onBodyFinished);
			if (!bodyDecoder)
				return onDone(rest[]);

			bodyDecoder.handleReadData = &onBodyData;
			bodyDecoder.handleDisconnect = &onDisconnect;
			conn.handleReadData = &onBodyRead;
		}

		if (rest.bytes.length)
			bodyDecoder.onReadData(rest.joinData());
	}

	private ConnectionAdapter createBodyDecoder(void delegate(scope Data[]) onFinished)
	{
		auto status = currentResponse.status;
		if (inFlight[0].method == "HEAD" || status.among(HttpStatusCode.NoContent, HttpStatusCode.NotModified))
			return null;

		if (auto encodings = currentResponse.headers.getAll("Transfer-Encoding"))
		{
			enforce(encodings.length == 1 && icmp(encodings[0], "chunked") == 0,
				"Unsupported Transfer-Encoding: " ~ encodings.join(", "));
			enforce("Content-Length" !in currentResponse.headers,
				"Response contains both Transfer-Encoding and Content-Length");
			auto decoder = new ChunkedDecodingAdapter(conn);
			decoder.handleFinished = onFinished;
			return decoder;
		}

		if (auto lengths = currentResponse.headers.getAll("Content-Length"))
		{
			// Reject duplicate field lines, including identical values.
			enforce(lengths.length == 1, "Multiple Content-Length fields");
			auto length = lengths[0].strip().to!size_t();
			if (length == 0)
				return null;
			auto decoder = new ContentLengthAdapter(conn, length);
			decoder.handleFinished = onFinished;
			return decoder;
		}

		return new ConnectionAdapter(conn);
	}

	/// Received data handler used while we are receiving the response body.
	private void onBodyRead(Data data)
	{
		answerable = inFlight.length;
		bodyDecoder.onReadData(data);
	}

	private void onBodyData(Data data)
	{
		currentResponse.data ~= data;
	}

	private void onBodyFinished(scope Data[] rest)
	{
		onDone(rest);
	}

	/// Called when body framing has delimited the current response.
	/// `rest` holds any bytes that followed it in the same read.
	void onDone(scope Data[] rest)
	{
		auto response = finalizeResponse();
		assert(answerable);
		answerable--;

		// No request sent before these bytes arrived remains to be answered.
		if (rest.bytes.length && !answerable)
		{
			conn.disconnect("Unexpected data with no matching request", DisconnectType.error);
			return submitResponse(response, null);
		}

		if (keepAlive && responsePersistent(response))
		{
			if (isIdle())
				onIdle();
			else
				expectResponse();
		}
		else
		{
			conn.disconnect("All data read");
			return submitResponse(response, null);
		}

		// Dispatch this response before parsing the next one. If the
		// handler closes the connection, onDisconnect clears these bytes.
		headerBuffer ~= rest;
		submitResponse(response, null);
		if (headerBuffer.bytes.length)
			onHeaderData(null);
	}

	private bool responsePersistent(HttpResponse response)
	{
		auto fields = response.headers.getAll("Connection");
		bool hasToken(string token)
		{
			return fields.any!(field => field.splitter(',').any!(part => icmp(part.strip(), token) == 0));
		}
		return !hasToken("close") &&
			(response.protocolVersion != "HTTP/1.0" || hasToken("keep-alive"));
	}

	/// Wrap up and return the current response,
	/// and clean up the client for another request.
	HttpResponse finalizeResponse()
	{
		auto response = currentResponse;
		currentResponse = null;

		inFlight.shift();

		conn.handleConnect = &onConnect;
		conn.handleDisconnect = &onDisconnect;
		conn.handleBufferFlushed = null;
		bodyDecoder = null;
		conn.handleReadData = null;

		return response;
	}

	/// Submit a received response.
	void submitResponse(HttpResponse response, string reason)
	{
		if (!reason)
			reason = "All data read";
		if (handleResponse)
			handleResponse(response, reason);
	}

	/// Disconnect handler
	void onDisconnect(string reason, DisconnectType type)
	{
		headerBuffer = DataVec.init;
		answerable = 0;

		// Retire the dead connection's requests before a callback can queue
		// work for a new connection.
		auto pending = inFlight.length;
		HttpResponse response;
		if (pending)
		{
			// Only a graceful EOF on a close-delimited body completes
			// a response that has not already been finalized.
			bool complete = type == DisconnectType.graceful && bodyDecoder !is null &&
				(cast(BodyFramingAdapter) bodyDecoder) is null;
			response = finalizeResponse();
			if (!complete)
				response = null;
			inFlight = null;
		}

		// On error, fail the requests that were queued at disconnect too.
		if (type == DisconnectType.error)
		{
			pending += requestQueue.length;
			requestQueue = null;
		}

		// Start any surviving queued work before dispatching callbacks.
		// request() can then start a connection only if none is underway.
		if (requestQueue.length)
			connect(requestQueue[0]);

		foreach (index; 0 .. pending)
			submitResponse(index == 0 ? response : null, reason.nonNull);

		// Call the user disconnect handler, if one bas been set.
		if (handleDisconnect)
			handleDisconnect(reason, type);
	}

	IConnection adaptConnection(IConnection conn)
	{
		return conn;
	}

public:
	/// User-Agent header to advertise.
	string agent = "ae.net.http.client (+https://github.com/CyberShadow/ae)";
	/// Keep connection alive after one request.
	bool keepAlive = false;
	/// Send requests without waiting for a response. Requires keepAlive.
	bool pipelining = false;

	/// Constructor.
	this(Duration timeout = 30.seconds, Connector connector = new TcpConnector)
	{
		assert(timeout >= Duration.zero);

		this.connector = connector;
		IConnection c = connector.getConnection();

		c = adaptConnection(c);

		if (timeout > Duration.zero)
		{
			timer = new TimeoutAdapter(c);
			timer.setIdleTimeout(timeout);
			c = timer;
		}

		conn = c;
		conn.handleConnect = &onConnect;
		conn.handleDisconnect = &onDisconnect;
	}

	/// Fix up a response to set up required headers, etc.
	/// Done automatically by `request`, unless called with `normalize == false`.
	void normalizeRequest(HttpRequest request)
	{
		if ("User-Agent" !in request.headers && agent)
			request.headers["User-Agent"] = agent;
		if ("Accept-Encoding" !in request.headers)
			request.headers["Accept-Encoding"] = (availableContentCodings() ~ ["identity;q=0.5", "*;q=0"]).join(", ");
		if (request.data)
			request.headers["Content-Length"] = to!string(request.data.bytes.length);
		if ("Connection" !in request.headers)
			request.headers["Connection"] = keepAlive ? "keep-alive" : "close";
	}

	/// Send an HTTP request.
	/// Do not modify `request` after passing it in. The client may send it
	/// later if queued and uses its method to determine response framing.
	void request(HttpRequest request, bool normalize = true)
	{
		assert(conn, "HTTP client connection was handed off");
		if (normalize)
			normalizeRequest(request);

		requestQueue ~= request;

		assert(conn.state <= ConnectionState.connected, "Attempting a HTTP request on a %s connection".format(conn.state));
		if (conn.state == ConnectionState.disconnected)
		{
			connect(request);
			return; // onConnect will do the rest
		}

		// |---------+------------+------------+---------------------------------------------------------------|
		// | enqueue | keep-alive | pipelining | outcome                                                       |
		// |---------+------------+------------+---------------------------------------------------------------|
		// | no      | no         | no         | one request and one connection at a time                      |
		// | no      | no         | yes        | error, need keep-alive for pipelining                         |
		// | no      | yes        | no         | keep connection alive so that we can send more requests later |
		// | no      | yes        | yes        | keep-alive + pipelining                                       |
		// | yes     | no         | no         | disconnect and connect again, once per queued request         |
		// | yes     | no         | yes        | error, need keep-alive for pipelining                         |
		// | yes     | yes        | no         | when one response is processed, send the next queued request  |
		// | yes     | yes        | yes        | send all requests at once after connecting                    |
		// |---------+------------+------------+---------------------------------------------------------------|

		// |------------+------------+-----------------------------------------------------------------|
		// | keep-alive | pipelining | wat do in request()                                             |
		// |------------+------------+-----------------------------------------------------------------|
		// | no         | no         | assert(!connected), connect, enqueue                            |
		// | no         | yes        | assert                                                          |
		// | yes        | no         | enqueue or send now if connected; enqueue and connect otherwise |
		// | yes        | yes        | send now if connected; enqueue and connect otherwise            |
		// |------------+------------+-----------------------------------------------------------------|

		if (!keepAlive)
		{
			if (!pipelining)
			{}
			else
				assert(false, "keepAlive is required for pipelining");
		}
		else
		{
			if (!pipelining)
			{
				// Can we send it now?
				if (isIdle())
					onIdle();
			}
			else
			{
				// Can we send it now?
				if (conn.state == ConnectionState.connected)
				{
					bool wasIdle = isIdle();
					assert(requestQueue.length == 1);
					while (requestQueue.length)
						sendRequest(getNextRequest());
					if (wasIdle)
						expectResponse();
				}
			}
		}
	}

	/// Returns true if a connection is active
	/// (whether due to an in-flight request or due to keep-alive).
	bool connected()
	{
		assert(conn, "HTTP client connection was handed off");
		if (inFlight.length > 0)
			return true;
		if (keepAlive && conn.state == ConnectionState.connected)
			return true;
		return false;
	}

	/// Close the connection to the HTTP server.
	void disconnect(string reason = IConnection.defaultDisconnectReason)
	{
		assert(conn, "HTTP client connection was handed off");
		conn.disconnect(reason);
	}

	/// Optional callback for a final response's status and headers. Call
	/// `streamBody` here to take over the body. Otherwise it is buffered
	/// and delivered to `handleResponse`.
	void delegate(HttpResponse response) handleResponseHeaders;

	/// Take over the current response body during `handleResponseHeaders`.
	/// Requires exactly one in-flight request and no queued requests.
	/// Set the returned connection's read and disconnect handlers before
	/// returning from the headers callback.
	///
	/// Removes transfer framing and leaves content codings intact. The
	/// connection closes when the body ends. A complete body ends with
	/// a graceful disconnect, framing or transport failures with an error,
	/// and a caller-initiated disconnect with requested.
	///
	/// The HTTP client cannot be reused after hand-off and receives no
	/// response or disconnect callback for the stream. Its idle timeout
	/// is cancelled. A connector-level timeout still applies.
	IConnection streamBody()
	{
		assert(currentResponse !is null && bodyDecoder is null);
		assert(inFlight.length == 1 && requestQueue.length == 0);

		ConnectionAdapter decoder;
		auto onFinished = (scope Data[] rest) {
			if (rest.bytes.length)
				decoder.disconnect("Unexpected data after response body", DisconnectType.error);
			else
				decoder.disconnect("End of response body", DisconnectType.graceful);
		};
		conn.handleReadData = null;
		decoder = createBodyDecoder(onFinished);
		if (decoder is null)
		{
			auto empty = new EmptyBodyStream(conn);
			empty.handleFinished = onFinished;
			decoder = empty;
		}
		bodyDecoder = decoder;

		if (timer)
			timer.cancelIdleTimeout();

		inFlight = null;
		currentResponse = null;
		conn = null;
		return decoder;
	}

	private static final class EmptyBodyStream : BodyFramingAdapter
	{
		this(IConnection conn) { super(conn); }

		override void onReadData(Data data)
		{
			finish(data.asSlice);
		}
	}

	/// User-supplied callback for handling the response.
	void delegate(HttpResponse response, string disconnectReason) handleResponse;

	/// Optional disconnect callback.
	/// Generally using this only makes sense with a persistent
	/// connection with keepAlive=true.
	void delegate(string disconnectReason, DisconnectType type) handleDisconnect;
}

/// HTTPS client.
class HttpsClient : HttpClient
{
	/// SSL context and adapter to use for TLS.
	SSLContext ctx;
	SSLAdapter adapter; /// ditto

	/// Constructor.
	this(Duration timeout = 30.seconds)
	{
		ctx = ssl.createContext(SSLContext.Kind.client);
		super(timeout);
	}

	/// Constructor with custom connector (e.g., for SOCKS5).
	this(Duration timeout, Connector connector)
	{
		ctx = ssl.createContext(SSLContext.Kind.client);
		super(timeout, connector);
	}

	protected override IConnection adaptConnection(IConnection conn)
	{
		adapter = ssl.createAdapter(ctx, conn);
		return adapter;
	}

	protected override void connect(HttpRequest request)
	{
		super.connect(request);
		if (conn.state != ConnectionState.connecting && conn.state != ConnectionState.connected)
		{
			assert(conn.state == ConnectionState.disconnected);
			return; // synchronous connection error
		}
		adapter.setHostName(request.host);
	}
}

/// Abstract connection factory for use with `HttpClient`.
/// Implementations provide connection objects that can be wrapped with adapters
/// before the actual network connection is established.
class Connector
{
	/// Get the connection object for wrapping with adapters.
	/// Called during `HttpClient` construction, before connecting.
	abstract IConnection getConnection();

	/// Initiate the connection to the specified host and port.
	/// Called when a request is made.
	abstract void connect(string host, ushort port);
}

/// Base connector for socket-based connections.
class SocketConnector(SocketType) : Connector
{
	protected SocketType conn;

	this()
	{
		conn = new SocketType();
	}

	override IConnection getConnection()
	{
		return conn;
	}
}

/// Default TCP connector using `TcpConnection`.
class TcpConnector : SocketConnector!TcpConnection
{
	override void connect(string host, ushort port)
	{
		conn.connect(host, port);
	}
}

/// Unix domain socket connector (Posix only).
version(Posix)
class UnixConnector : SocketConnector!SocketConnection
{
	string path;

	this(string path)
	{
		this.path = path;
	}

	override void connect(string host, ushort port)
	{
		import std.socket;
		auto addr = new UnixAddress(path);
		conn.connect([AddressInfo(AddressFamily.UNIX, SocketType.STREAM, cast(ProtocolType)0, addr, path)]);
	}
}

/// Named-pipe connector (Windows only).
/// `connect()` ignores its host/port arguments — the pipe name is set at
/// connector construction (matching the `UnixConnector` precedent above).
version (Windows)
class NamedPipeConnector : Connector
{
	/// Pipe path (e.g. `\\.\pipe\foo`).
	string pipeName;

	/// Optional security attributes, forwarded to `CreateFileW`.
	SECURITY_ATTRIBUTES* securityAttributes;

	private WindowsPipeConnection conn;

	this(string pipeName, SECURITY_ATTRIBUTES* sa = null)
	{
		this.pipeName = pipeName;
		this.securityAttributes = sa;
		this.conn = new WindowsPipeConnection();   // deferred-handle ctor
	}

	override IConnection getConnection() { return conn; }

	override void connect(string /*host*/, ushort /*port*/)
	{
		conn.connect(pipeName, securityAttributes);
	}
}

/// Base class for connectors that wrap another connector and add an adapter.
/// Subclasses should create the adapter in their constructor using `inner.getConnection()`.
class AdaptingConnector : Connector
{
	protected Connector inner;
	protected IConnection adapted;

	this(Connector inner)
	{
		this.inner = inner;
	}

	override IConnection getConnection()
	{
		return adapted;
	}

	override void connect(string host, ushort port)
	{
		inner.connect(host, port);
	}
}

/// Connector that adds connect and idle timeout handling to another connector.
class TimeoutConnector : AdaptingConnector
{
	private Duration connectTimeout;
	private Duration idleTimeout;
	private TimeoutAdapter idleAdapter;
	private TimerTask connectTimer;

	/**
	 * Create a timeout connector with separate connect and idle timeouts.
	 *
	 * Params:
	 *   inner = The underlying connector to wrap
	 *   connectTimeout = Maximum duration to establish connection
	 *   idleTimeout = Maximum duration of inactivity after connection is established
	 */
	this(Connector inner, Duration connectTimeout, Duration idleTimeout)
	{
		super(inner);
		this.connectTimeout = connectTimeout;
		this.idleTimeout = idleTimeout;

		// Create idle timeout adapter wrapping the inner connection
		idleAdapter = new TimeoutAdapter(inner.getConnection());
		// Note: idle timeout is set in onConnect, not here
		adapted = new ConnectTimeoutAdapter(idleAdapter, this);
	}

	/// Convenience constructor using the same duration for both timeouts.
	this(Connector inner, Duration timeout)
	{
		this(inner, timeout, timeout);
	}

	override void connect(string host, ushort port)
	{
		// Start connect timeout timer
		if (connectTimer is null)
		{
			connectTimer = new TimerTask(&onConnectTimeout);
		}
		else if (connectTimer.isWaiting())
		{
			connectTimer.cancel();
		}
		mainTimer.add(connectTimer, now + connectTimeout);

		inner.connect(host, port);
	}

	private void onConnectTimeout(Timer, TimerTask)
	{
		if (adapted.state.disconnectable)
			adapted.disconnect("Connect timeout", DisconnectType.error);
	}

	private void onConnected()
	{
		// Cancel connect timeout
		if (connectTimer && connectTimer.isWaiting())
			connectTimer.cancel();

		// Start idle timeout
		idleAdapter.setIdleTimeout(idleTimeout);
	}

	/// Helper adapter to intercept onConnect and trigger timeout logic.
	private static class ConnectTimeoutAdapter : ConnectionAdapter
	{
		private TimeoutConnector owner;

		this(IConnection next, TimeoutConnector owner)
		{
			super(next);
			this.owner = owner;
		}

		override void onConnect()
		{
			owner.onConnected();
			super.onConnect();
		}
	}
}

private void delegate(HttpResponse response, string disconnectReason) toResponseHandler(
	void delegate(Data) resultHandler,
	void delegate(string) errorHandler,
	void delegate(HttpResponse) redirectHandler = null,
)
{
	return (HttpResponse response, string disconnectReason)
	{
		if (!response)
			if (errorHandler)
				errorHandler(disconnectReason);
			else
				throw new Exception(disconnectReason);
		else
		if (redirectHandler && response.status >= 300 && response.status < 400 && "Location" in response.headers)
			redirectHandler(response);
		else
			if (errorHandler)
				try
					resultHandler(response.getContent());
				catch (Exception e)
					errorHandler(e.msg);
			else
				resultHandler(response.getContent());
	};
}

private void delegate(Data result) toDataResultHandler(void delegate(string result) resultHandler)
{
	return (Data data)
	{
		auto result = data.toGC().as!string;
		std.utf.validate(result);
		resultHandler(result);
	};
}

private void delegate(HttpResponse response, string disconnectReason) toResponseHandler(
	void delegate(string) resultHandler,
	void delegate(string) errorHandler,
	void delegate(HttpResponse) redirectHandler = null,
)
{
	return toResponseHandler(
		resultHandler.toDataResultHandler,
		errorHandler,
		redirectHandler,
	);
}

/// Asynchronous HTTP request
void httpRequest(HttpRequest request, void delegate(HttpResponse response, string disconnectReason) responseHandler)
{
	HttpClient client;
	if (request.protocol == "https")
		client = new HttpsClient;
	else
		client = new HttpClient;

	client.handleResponse = responseHandler;
	client.request(request);
}

/// ditto
void httpRequest(HttpRequest request, void delegate(Data) resultHandler, void delegate(string) errorHandler, int redirectCount = 0)
{
	httpRequest(request, toResponseHandler(
		resultHandler,
		errorHandler,
		(HttpResponse response)
		{
			if (redirectCount == 15)
				throw new Exception("HTTP redirect loop: " ~ request.url);
			request.resource = applyRelativeURL(request.url, response.headers["Location"]);
			if (response.status == HttpStatusCode.SeeOther)
			{
				request.method = "GET";
				request.data = null;
			}
			httpRequest(request, resultHandler, errorHandler, redirectCount+1);
		}
	));
}

/// ditto
void httpRequest(HttpRequest request, void delegate(string) resultHandler, void delegate(string) errorHandler)
{
	httpRequest(request,
		resultHandler.toDataResultHandler,
		errorHandler,
	);
}

/// ditto
void httpGet(string url, void delegate(HttpResponse response, string disconnectReason) responseHandler)
{
	httpRequest(new HttpRequest(url), responseHandler);
}

/// ditto
void httpGet(string url, void delegate(Data) resultHandler, void delegate(string) errorHandler)
{
	httpRequest(new HttpRequest(url), resultHandler, errorHandler);
}

/// ditto
void httpGet(string url, void delegate(string) resultHandler, void delegate(string) errorHandler)
{
	httpRequest(new HttpRequest(url), resultHandler, errorHandler);
}

/// ditto
void httpPost(string url, DataVec postData, string contentType, void delegate(HttpResponse response, string disconnectReason) responseHandler)
{
	auto request = new HttpRequest;
	request.resource = url;
	request.method = "POST";
	if (contentType)
		request.headers["Content-Type"] = contentType;
	request.data = move(postData);
	httpRequest(request, responseHandler);
}

/// ditto
void httpPost(string url, DataVec postData, string contentType, void delegate(Data) resultHandler, void delegate(string) errorHandler)
{
	httpPost(url, move(postData), contentType, toResponseHandler(resultHandler, errorHandler));
}

/// ditto
void httpPost(string url, DataVec postData, string contentType, void delegate(string) resultHandler, void delegate(string) errorHandler)
{
	httpPost(url, move(postData), contentType, toResponseHandler(resultHandler, errorHandler));
}

/// ditto
void httpPost(string url, UrlParameters vars, void delegate(HttpResponse response, string disconnectReason) responseHandler)
{
	return httpPost(url, DataVec(Data(encodeUrlParameters(vars).asBytes)), "application/x-www-form-urlencoded", responseHandler);
}

/// ditto
void httpPost(string url, UrlParameters vars, void delegate(Data) resultHandler, void delegate(string) errorHandler)
{
	return httpPost(url, DataVec(Data(encodeUrlParameters(vars).asBytes)), "application/x-www-form-urlencoded", resultHandler, errorHandler);
}

/// ditto
void httpPost(string url, UrlParameters vars, void delegate(string) resultHandler, void delegate(string) errorHandler)
{
	return httpPost(url, DataVec(Data(encodeUrlParameters(vars).asBytes)), "application/x-www-form-urlencoded", resultHandler, errorHandler);
}

// https://issues.dlang.org/show_bug.cgi?id=7016
debug (ae_unittest)
{
	static import ae.net.http.server;
	static import ae.net.http.responseex;
}

/// Send each nonempty canned response after its corresponding request header block.
/// Requests have no bodies.
debug(ae_unittest) ushort serveCanned(string[] responses, bool closeAfterLast)
{
	assert(responses.length);
	auto server = new TcpServer;
	size_t nextResponse;
	server.handleAccept = (TcpConnection conn)
	{
		string pending;
		conn.handleReadData = (Data data)
		{
			if (nextResponse == responses.length)
				return; // Ignore requests after the last canned response.
			pending ~= cast(string)data.toGC();
			enum separator = "\r\n\r\n";
			ptrdiff_t end;
			while ((end = pending.indexOf(separator)) >= 0)
			{
				pending = pending[end + separator.length .. $];
				auto response = responses[nextResponse++];
				if (response.length)
					conn.send(Data(response.asBytes));
				if (nextResponse == responses.length)
				{
					server.close();
					if (closeAfterLast)
						conn.disconnect();
					return;
				}
			}
		};
	};
	return server.listen(0, "127.0.0.1");
}

debug(ae_unittest) unittest
{
	auto port = serveCanned(
		["HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"],
		true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		++count;
		assert(response, disconnectReason);
		assert(response.status == HttpStatusCode.OK,
			"Expected final HTTP 200 response, got HTTP " ~ to!string(cast(ushort)response.status));
		assert(response.getContent().toGC() == "OK");
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(count == 1);
}

debug(ae_unittest) unittest // HTTP/1.1 request
{
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.http.responseex : HttpResponseEx;

	auto server = new HttpServer;
	string protocolVersion;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn)
	{
		protocolVersion = request.protocolVersion;
		conn.sendResponse((new HttpResponseEx).serveText("OK"));
	};
	auto port = server.listen(0, "127.0.0.1");
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	bool receivedResponse;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		assert(response, disconnectReason);
		assert(response.status == HttpStatusCode.OK);
		receivedResponse = true;
		server.close();
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(receivedResponse);
	assert(protocolVersion == "1.1", "Expected an HTTP/1.1 request, got HTTP/" ~ protocolVersion);
}

debug(ae_unittest) unittest // HEAD keep-alive
{
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.http.responseex : HttpResponseEx;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn)
	{
		conn.sendResponse((new HttpResponseEx).serveText("Hello!"));
	};
	auto port = server.listen(0, "127.0.0.1");
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	int count;
	string headLength;
	string[] headEncodings;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		assert(response, "Expected a HEAD or GET response: " ~ disconnectReason);
		assert(response.status == HttpStatusCode.OK);
		switch (++count)
		{
			case 1:
				headLength = response.headers["Content-Length"];
				headEncodings = response.headers.getAll("Content-Encoding");
				assert(response.data.bytes.length == 0);
				client.request(new HttpRequest(url));
				break;
			case 2:
				assert(headLength == response.headers["Content-Length"]);
				assert(headEncodings == response.headers.getAll("Content-Encoding"));
				assert(response.getContent().toGC() == "Hello!");
				server.close();
				client.disconnect();
				break;
			default:
				assert(0, "Unexpected response");
		}
	};
	auto head = new HttpRequest(url);
	head.method = "HEAD";
	client.request(head);
	socketManager.loop();
	assert(count == 2);
}

debug(ae_unittest) unittest // 304 keep-alive
{
	auto port = serveCanned([
		"HTTP/1.1 304 Not Modified\r\nContent-Length: 10\r\n\r\n",
		"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK",
	], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		assert(response, "Expected HTTP 304 or 200: " ~ disconnectReason);
		switch (++count)
		{
			case 1:
				assert(response.status == HttpStatusCode.NotModified);
				assert(response.getContent().length == 0);
				client.request(new HttpRequest(url));
				break;
			case 2:
				assert(response.status == HttpStatusCode.OK);
				assert(response.getContent().toGC() == "OK");
				client.disconnect();
				break;
			default:
				assert(0, "Unexpected response");
		}
	};
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(count == 2);
}

debug(ae_unittest) unittest // Truncated Content-Length
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		++count;
		assert(!response, "Truncated Content-Length response was delivered as success");
		assert(disconnectReason.indexOf("before end of message body") >= 0, disconnectReason);
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(count == 1);
}

debug(ae_unittest) unittest // HTTP/1.0 close-delimited body
{
	auto port = serveCanned(["HTTP/1.0 200 OK\r\n\r\nhello"], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		++count;
		assert(response, disconnectReason);
		assert(response.status == HttpStatusCode.OK);
		assert(response.getContent().toGC() == "hello");
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(count == 1);
}

debug(ae_unittest) unittest // Repeated Content-Length is ambiguous
{
	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\nabc",
	], true);
	auto client = new HttpClient(5.seconds);
	int responses;
	client.handleResponse = (HttpResponse response, string reason) {
		++responses;
		assert(response is null, "Accepted repeated Content-Length");
		assert(reason.indexOf("Multiple Content-Length") >= 0, reason);
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(responses == 1);
}

debug(ae_unittest) unittest // A close-delimited response callback can start a new request
{
	auto server = new TcpServer;
	int connections;
	server.handleAccept = (TcpConnection peer) {
		auto body = ++connections == 1 ? "one" : "two";
		peer.handleReadData = (Data data) {
			peer.send(Data(("HTTP/1.0 200 OK\r\n\r\n" ~ body).asBytes));
			peer.disconnect();
			if (connections == 2)
				server.close();
		};
	};
	auto url = "http://127.0.0.1:" ~ to!string(server.listen(0, "127.0.0.1"));
	auto client = new HttpClient(5.seconds);
	string[] bodies;
	client.handleResponse = (HttpResponse response, string reason) {
		assert(response, reason);
		bodies ~= cast(string) response.getContent().toGC();
		if (bodies.length == 1)
			client.request(new HttpRequest(url));
	};
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(connections == 2 && bodies == ["one", "two"]);
}

debug(ae_unittest) unittest // Response Connection tokens and protocol version control reuse
{
	foreach (headers; [
		"HTTP/1.1 200 OK\r\nConnection: upgrade\r\nConnection: other, cLoSe\r\n",
		"HTTP/1.0 200 OK\r\nConnection: upgrade\r\n",
	])
	{
		auto server = new TcpServer;
		int connections;
		server.handleAccept = (TcpConnection peer) {
			bool first = ++connections == 1;
			string pending;
			bool responded;
			peer.handleReadData = (Data data) {
				pending ~= cast(string) data.toGC();
				if (pending.indexOf("\r\n\r\n") < 0)
					return;
				if (first)
				{
					assert(!responded, "Sent another request on a nonpersistent connection");
					responded = true;
					pending = null;
					peer.send(Data((headers ~ "Content-Length: 1\r\n\r\na").asBytes));
				}
				else
				{
					peer.send(Data("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nb".asBytes));
					peer.disconnect();
					server.close();
				}
			};
		};
		auto url = "http://127.0.0.1:" ~ to!string(server.listen(0, "127.0.0.1"));
		auto client = new HttpClient(5.seconds);
		client.keepAlive = true;
		string[] bodies;
		client.handleResponse = (HttpResponse response, string reason) {
			assert(response, reason);
			bodies ~= cast(string) response.getContent().toGC();
		};
		client.request(new HttpRequest(url));
		client.request(new HttpRequest(url));
		socketManager.loop();
		assert(connections == 2 && bodies == ["a", "b"]);
	}
}

debug(ae_unittest) unittest // Idle keep-alive connections are reused until the peer closes
{
	foreach (closePeer; [false, true])
	{
		auto initialSockets = socketManager.size();
		enum wire = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive\r\n\r\na";
		auto server = new TcpServer;
		TcpConnection peer;
		int connections;
		server.handleAccept = (TcpConnection accepted)
		{
			++connections;
			peer = accepted;
			string pending;
			accepted.handleReadData = (Data data)
			{
				pending ~= cast(string)data.toGC();
				if (pending.indexOf("\r\n\r\n") >= 0)
				{
					pending = null;
					accepted.send(Data(wire.asBytes));
				}
			};
		};
		auto url = "http://127.0.0.1:" ~ to!string(server.listen(0, "127.0.0.1"));
		// The idle timeout also bounds the wait for the graceful disconnect.
		auto client = new HttpClient(5.seconds);
		client.keepAlive = true;
		int responses;
		string disconnectFailure;
		if (closePeer)
			client.handleDisconnect = (string reason, DisconnectType type)
			{
				if (type != DisconnectType.graceful)
				{
					disconnectFailure = reason;
					server.close();
					return;
				}
				assert(responses == 1);
				client.handleDisconnect = null;
				client.request(new HttpRequest(url));
			};
		client.handleResponse = (HttpResponse response, string reason)
		{
			assert(response, reason);
			assert(response.status == HttpStatusCode.OK);
			if (++responses == 1)
			{
				if (closePeer)
					peer.disconnect();
				else
					client.request(new HttpRequest(url));
			}
			else
			{
				server.close();
				peer.disconnect();
				client.disconnect();
			}
		};
		client.request(new HttpRequest(url));
		socketManager.loop();
		assert(socketManager.size() == initialSockets);
		assert(responses == 2, "Expected two responses, got disconnect: " ~ disconnectFailure);
		assert(connections == (closePeer ? 2 : 1));
	}
}

debug(ae_unittest) unittest // Unsolicited bytes arriving while keep-alive is idle are a protocol error
{
	import ae.sys.timing : setTimeout;

	auto initialSockets = socketManager.size();
	enum wire = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na";
	auto server = new TcpServer;
	TcpConnection peer;
	server.handleAccept = (TcpConnection accepted)
	{
		peer = accepted;
		string pending;
		accepted.handleReadData = (Data data)
		{
			pending ~= cast(string)data.toGC();
			if (pending.indexOf("\r\n\r\n") >= 0)
			{
				accepted.handleReadData = null;
				accepted.send(Data(wire.asBytes));
			}
		};
	};
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	int responses, disconnects;
	client.handleResponse = (HttpResponse response, string reason)
	{
		assert(response, reason);
		assert(response.getContent().toGC() == "a");
		++responses;
		setTimeout({ peer.send(Data("x".asBytes)); }, 50.msecs);
	};
	client.handleDisconnect = (string reason, DisconnectType type)
	{
		peer.disconnect();
		server.close();
		assert(type == DisconnectType.error, reason);
		assert(reason == "Unexpected data with no matching request", reason);
		++disconnects;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(server.listen(0, "127.0.0.1"))));
	socketManager.loop();
	assert(responses == 1 && disconnects == 1);
	assert(socketManager.size() == initialSockets);
}

debug(ae_unittest) unittest // An unsolicited second response is a protocol error
{
	enum wire = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na";
	auto port = serveCanned([wire ~ wire], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	int responses, disconnects;
	client.handleResponse = (HttpResponse response, string reason) {
		assert(response, reason);
		assert(response.getContent().toGC() == "a");
		++responses;
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		assert(type == DisconnectType.error, reason);
		assert(reason.indexOf("no matching request") >= 0, reason);
		++disconnects;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(responses == 1 && disconnects == 1);
}

debug(ae_unittest) unittest // Closing from handleResponse discards further pipelined bytes
{
	enum response = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na";
	auto port = serveCanned([null, response ~ response], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	client.pipelining = true;
	int completed, cancelled;
	client.handleResponse = (HttpResponse message, string reason) {
		if (message is null)
			++cancelled;
		else
		{
			++completed;
			client.disconnect();
		}
	};
	client.request(new HttpRequest(url));
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(completed == 1 && cancelled == 1);
}

debug(ae_unittest) unittest // Chunked response
{
	auto port = serveCanned([
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ~
		"5\r\nHello\r\n7\r\n World!\r\n0\r\n\r\n",
	], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		++count;
		assert(response, disconnectReason);
		assert(response.status == HttpStatusCode.OK);
		assert(response.getContent().toGC() == "Hello World!",
			"Expected decoded chunked response body");
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(count == 1);
}

debug(ae_unittest) unittest // Pipelined chunked responses in one write
{
	enum headers = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
	auto port = serveCanned([
		null, // Wait for the second request before sending both responses.
		headers ~ "5\r\nfirst\r\n0\r\n\r\n" ~
		headers ~ "6\r\nsecond\r\n0\r\n\r\n",
	], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	client.pipelining = true;
	immutable expected = ["first", "second"];
	size_t count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		assert(response, disconnectReason);
		assert(response.status == HttpStatusCode.OK);
		assert(count < expected.length, "Unexpected pipelined response");
		assert(response.getContent().toGC() == expected[count],
			"Expected pipelined chunked bodies in request order");
		if (++count == expected.length)
			client.disconnect();
	};
	client.request(new HttpRequest(url));
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(count == expected.length);
}

debug(ae_unittest) private void expectResponseFramingError(string headersAndBody, string expectedReason)
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\n" ~ headersAndBody], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int count;
	client.handleResponse = (HttpResponse response, string disconnectReason)
	{
		++count;
		assert(!response, "Expected response failure: " ~ expectedReason);
		assert(disconnectReason.indexOf(expectedReason) >= 0, disconnectReason);
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(count == 1);
}

debug(ae_unittest) unittest // Truncated chunked response
{
	expectResponseFramingError("Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n",
		"before end of message body");
}

debug(ae_unittest) unittest // Unsupported Transfer-Encoding
{
	expectResponseFramingError("Transfer-Encoding: gzip\r\n\r\n", "Unsupported Transfer-Encoding");
}

debug(ae_unittest) unittest // A repeated Transfer-Encoding must not mask another coding
{
	expectResponseFramingError("Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n\r\n0\r\n\r\n",
		"Unsupported Transfer-Encoding");
}

debug(ae_unittest) unittest // Transfer-Encoding with Content-Length
{
	expectResponseFramingError("Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n",
		"Content-Length");
}

debug(ae_unittest) private ushort serveChunkedStream(void delegate(IConnection) start)
{
	import ae.net.http.chunked : startChunkedResponse;
	import ae.net.http.server : HttpServer, HttpServerConnection;

	auto server = new HttpServer;
	server.handleRequest = (HttpRequest request, HttpServerConnection conn)
	{
		auto response = new HttpResponse;
		response.status = HttpStatusCode.OK;
		auto stream = startChunkedResponse(conn, response);
		server.close();
		start(stream);
	};
	return server.listen(0, "127.0.0.1");
}

debug(ae_unittest) private void runStreamingTest()
{
	import ae.sys.timing : setTimeout;

	auto watchdog = setTimeout({ assert(0, "HTTP streaming test stalled"); }, 5.seconds);
	watchdog.daemon = true;
	scope (exit)
		if (watchdog.isWaiting())
			watchdog.cancel();
	socketManager.loop();
}

// Inspect the transport's read interest without installing a consumer.
debug(ae_unittest) package(ae.net.http) final class HandoffTestConnector : AdaptingConnector
{
	private final class ReadProbe : ConnectionAdapter
	{
		this(IConnection conn) { super(conn); }

		override @property void handleReadData(ReadDataHandler value)
		{
			if (readDataHandler && !value)
				clearedReadHandler = true;
			super.handleReadData(value);
		}
	}

	bool clearedReadHandler;

	this()
	{
		super(new TcpConnector);
		adapted = new ReadProbe(inner.getConnection());
	}
}

debug(ae_unittest) unittest // Streaming clears the HTTP transport's read handler
{
	IConnection serverBody;
	auto port = serveChunkedStream((IConnection stream) { serverBody = stream; });
	auto connector = new HandoffTestConnector;
	auto client = new HttpClient(5.seconds, connector);
	bool handedOff;
	client.handleResponse = (HttpResponse response, string reason) { assert(false, reason); };
	client.handleResponseHeaders = (HttpResponse response) {
		auto body = client.streamBody();
		assert(connector.clearedReadHandler, "The HTTP read handler survived stream hand-off");
		handedOff = true;
		body.disconnect();
		serverBody.disconnect();
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(handedOff);
}

debug(ae_unittest) unittest // Incremental chunked stream
{
	IConnection serverBody;
	auto port = serveChunkedStream((IConnection stream)
	{
		serverBody = stream;
		stream.send(Data("A".asBytes));
	});
	auto client = new HttpClient(5.seconds);
	string[] reads;
	int disconnects;
	client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
	client.handleResponseHeaders = (HttpResponse response)
	{
		assert(response.status == HttpStatusCode.OK);
		auto body = client.streamBody();
		body.handleReadData = (Data data)
		{
			reads ~= cast(string)data.toGC();
			if (reads.length == 1)
			{
				assert(reads[0] == "A");
				serverBody.send(Data("B".asBytes));
			}
			else
			{
				assert(reads == ["A", "B"]);
				serverBody.disconnect();
			}
		};
		body.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(type == DisconnectType.graceful, reason);
			assert(reads == ["A", "B"]);
			++disconnects;
		};
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(disconnects == 1);
}

debug(ae_unittest) unittest // Client closes the streamed body
{
	int serverDisconnects;
	auto port = serveChunkedStream((IConnection stream)
	{
		// Read interest is required to observe the client's EOF.
		stream.handleReadData = (Data data) { assert(0, "Unexpected data from the streaming client"); };
		stream.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(type == DisconnectType.graceful, reason);
			++serverDisconnects;
		};
		stream.send(Data("A".asBytes));
	});
	auto client = new HttpClient(5.seconds);
	int disconnects;
	client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
	client.handleResponseHeaders = (HttpResponse response)
	{
		auto body = client.streamBody();
		body.handleReadData = (Data data)
		{
			assert(data.toGC() == "A");
			body.disconnect();
		};
		body.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(type == DisconnectType.requested, reason);
			++disconnects;
		};
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(disconnects == 1);
	assert(serverDisconnects == 1);
}

debug(ae_unittest) unittest // Server closes before the terminal chunk
{
	auto port = serveChunkedStream((IConnection stream)
	{
		stream.send(Data("A".asBytes));
		(cast(ConnectionAdapter)stream).next.disconnect();
	});
	auto client = new HttpClient(5.seconds);
	string received;
	int disconnects;
	client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
	client.handleResponseHeaders = (HttpResponse response)
	{
		auto body = client.streamBody();
		body.handleReadData = (Data data) { received ~= cast(string)data.toGC(); };
		body.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(type == DisconnectType.error, reason);
			assert(received == "A");
			++disconnects;
		};
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(disconnects == 1);
}

debug(ae_unittest) private void expectGracefulStream(string wireResponse, bool closeAfterWrite)
{
	auto port = serveCanned([wireResponse], closeAfterWrite);
	auto client = new HttpClient(5.seconds);
	bool headersHandled;
	string received;
	int disconnects;
	client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
	client.handleResponseHeaders = (HttpResponse response)
	{
		auto body = client.streamBody();
		body.handleReadData = (Data data)
		{
			assert(headersHandled);
			received ~= cast(string)data.toGC();
		};
		body.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(headersHandled);
			assert(type == DisconnectType.graceful, reason);
			assert(received == "xyz");
			++disconnects;
		};
		scope (exit) headersHandled = true;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(disconnects == 1);
}

debug(ae_unittest) unittest // Close-delimited stream
{
	expectGracefulStream("HTTP/1.0 200 OK\r\n\r\nxyz", true);
}

debug(ae_unittest) unittest // Headers, body and terminal chunk in one write
{
	expectGracefulStream(
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nxyz\r\n0\r\n\r\n", false);
}

debug(ae_unittest) unittest // Bodyless final responses can be streamed
{
	foreach (wire; [
		"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
		"HTTP/1.1 204 No Content\r\n\r\n",
		"HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n",
		"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n",
		"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\nx",
	])
	{
		bool head = wire.indexOf("200 OK\r\nContent-Length: 9") >= 0;
		bool unexpectedData = wire[$ - 1] == 'x';
		auto port = serveCanned([wire], true);
		auto client = new HttpClient(5.seconds);
		bool returned;
		int disconnects;
		client.handleResponseHeaders = (HttpResponse response) {
			auto body = client.streamBody();
			body.handleReadData = (Data data) { assert(false, "Bodyless response delivered data"); };
			body.handleDisconnect = (string reason, DisconnectType type) {
				assert(returned, "Stream ended inside the headers callback");
				if (unexpectedData)
					assert(type == DisconnectType.error && reason == "Unexpected data after response body", reason);
				else
					assert(type == DisconnectType.graceful && reason == "End of response body", reason);
				++disconnects;
			};
			scope (exit) returned = true;
		};
		client.handleResponse = (HttpResponse response, string reason) { assert(false, reason); };
		auto request = new HttpRequest("http://127.0.0.1:" ~ to!string(port));
		if (head)
			request.method = "HEAD";
		client.request(request);
		runStreamingTest();
		assert(disconnects == 1);
	}
}

debug(ae_unittest) unittest // The last fixed-length read can close the stream
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nxyz"], false);
	auto client = new HttpClient(5.seconds);
	int reads, disconnects;
	client.handleResponseHeaders = (HttpResponse response) {
		auto body = client.streamBody();
		body.handleReadData = (Data data) {
			reads += cast(int)data.length;
			if (reads == 3)
				body.disconnect();
		};
		body.handleDisconnect = (string reason, DisconnectType type) {
			assert(type == DisconnectType.requested, reason);
			++disconnects;
		};
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(reads == 3 && disconnects == 1);
}

debug(ae_unittest) unittest // Closing a hand-off in the headers callback drops buffered bytes
{
	foreach (wire; [
		"HTTP/1.0 200 OK\r\n\r\nxyz",
		"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nxyz",
		"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nxyz\r\n0\r\n\r\n",
	])
	{
		auto port = serveCanned([wire], true);
		auto client = new HttpClient(5.seconds);
		int disconnects;
		client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
		client.handleResponseHeaders = (HttpResponse response) {
			auto body = client.streamBody();
			body.handleReadData = (Data data) { assert(0, "Read data after closing the body"); };
			body.handleDisconnect = (string reason, DisconnectType type) {
				assert(type == DisconnectType.requested, reason);
				++disconnects;
			};
			body.disconnect();
		};
		client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
		runStreamingTest();
		assert(disconnects == 1);
	}
}

debug(ae_unittest) unittest // Closing the HTTP client in the headers callback cancels body reception
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nxyz"], true);
	auto client = new HttpClient(5.seconds);
	int responses, disconnects;
	client.handleResponseHeaders = (HttpResponse response) { client.disconnect(); };
	client.handleResponse = (HttpResponse response, string reason) {
		assert(response is null, "Cancelling in the headers callback must discard the response");
		++responses;
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		assert(type == DisconnectType.requested, reason);
		++disconnects;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(responses == 1 && disconnects == 1);
}

debug(ae_unittest) unittest // Observing response headers preserves buffering
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nxyz"], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int headerCalls, responseCalls;
	client.handleResponseHeaders = (HttpResponse response)
	{
		assert(response.status == HttpStatusCode.OK);
		++headerCalls;
	};
	client.handleResponse = (HttpResponse response, string reason)
	{
		assert(headerCalls == 1);
		assert(response, reason);
		assert(response.getContent().toGC() == "xyz");
		++responseCalls;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	runStreamingTest();
	assert(headerCalls == 1 && responseCalls == 1);
}

debug(ae_unittest) unittest // Stream a response after reconnecting the client
{
	auto bufferedPort = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nA"], true);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	bool buffered;
	client.handleResponse = (HttpResponse response, string reason)
	{
		assert(response, reason);
		assert(response.getContent().toGC() == "A");
		buffered = true;
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(bufferedPort)));
	runStreamingTest();
	assert(buffered);

	auto streamedPort = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nB"], true);
	string received;
	int disconnects;
	client.handleResponse = (HttpResponse response, string reason) { assert(0, reason); };
	client.handleResponseHeaders = (HttpResponse response)
	{
		auto body = client.streamBody();
		body.handleReadData = (Data data) { received ~= cast(string)data.toGC(); };
		body.handleDisconnect = (string reason, DisconnectType type)
		{
			assert(type == DisconnectType.graceful, reason);
			assert(received == "B");
			++disconnects;
		};
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(streamedPort)));
	runStreamingTest();
	assert(disconnects == 1);
}

debug(ae_unittest) unittest
{
	import ae.utils.compression;

	auto isolation = CompressionRegistryOverride(true);
	auto client = new HttpClient(Duration.zero);

	string acceptEncoding()
	{
		auto request = new HttpRequest("http://127.0.0.1/");
		client.normalizeRequest(request);
		return request.headers["Accept-Encoding"];
	}

	assert(acceptEncoding() == "identity;q=0.5, *;q=0");

	compressionRegistry("gzip").register("test", () => new TestCodec);
	compressionRegistry("zlib").register("test", () => new TestCodec);
	assert(acceptEncoding() == "gzip, deflate, identity;q=0.5, *;q=0");

	compressionRegistry("br").register("test", () => new TestCodec);
	assert(acceptEncoding() == "gzip, deflate, br, identity;q=0.5, *;q=0");
}

debug(ae_unittest) unittest
{
	import ae.net.http.common : HttpRequest, HttpResponse;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.http.responseex : HttpResponseEx;

	foreach (enqueue; [false, true])
	foreach (keepAlive; [false, true])
	foreach (pipelining; [false, true])
	{
		if (pipelining && !keepAlive)
			continue;
		debug (HTTP) stderr.writefln("===== Testing enqueue=%s keepAlive=%s pipelining=%s", enqueue, keepAlive, pipelining);

		auto s = new HttpServer;
		s.handleRequest = (HttpRequest _/*request*/, HttpServerConnection conn) {
			auto response = new HttpResponseEx;
			conn.sendResponse(response.serveText("Hello!"));
		};
		auto port = s.listen(0, "127.0.0.1");

		auto c = new HttpClient;
		c.keepAlive = keepAlive;
		c.pipelining = pipelining;
		auto r = new HttpRequest("http://127.0.0.1:" ~ to!string(port));
		int count;
		c.handleResponse =
			(HttpResponse response, string _/*disconnectReason*/)
			{
				assert(response, "HTTP server error");
				assert(response.getContent().toGC() == "Hello!");
				if (++count == 5)
				{
					s.close();
					if (keepAlive)
						c.disconnect();
				}
				else
					if (!enqueue)
						c.request(r);
			};
		foreach (n; 0 .. enqueue ? 5 : 1)
			c.request(r);

		socketManager.loop();

		assert(count == 5);
	}
}

debug(ae_unittest) private string wire(string body)
{
	return "HTTP/1.1 200 OK\r\nContent-Length: " ~ to!string(body.length) ~ "\r\n\r\n" ~ body;
}

debug(ae_unittest) unittest // T2: Leftover data is not matched to a queued request sent afterwards
{
	auto port = serveCanned([wire("a") ~ wire("x")], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	int responses, disconnects;
	client.handleResponse = (HttpResponse response, string reason) {
		switch (++responses)
		{
			case 1:
				assert(!response, "Unsolicited data was matched to a later request");
				assert(reason.indexOf("no matching request") >= 0, reason);
				break;
			case 2:
				assert(response, reason);
				assert(response.getContent().toGC() == "a");
				break;
			default:
				assert(false);
		}
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		assert(type == DisconnectType.error, reason);
		++disconnects;
	};
	client.request(new HttpRequest(url));
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(responses == 2 && disconnects == 1);
}

debug(ae_unittest) unittest // T3: A request chained after unexpected data uses a fresh connection
{
	class CountingClient : HttpClient
	{
		int[] requestsPerConnection;

		override void onConnect()
		{
			requestsPerConnection ~= 0;
			super.onConnect();
		}

		override void sendRequest(HttpRequest request)
		{
			assert(++requestsPerConnection[$ - 1] == 1,
				"Sent another request on the connection that delivered unexpected data");
			super.sendRequest(request);
		}
	}

	auto port = serveCanned([wire("a") ~ wire("x"), wire("b")], true);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new CountingClient;
	client.keepAlive = true;
	string[] bodies;
	int errors;
	client.handleResponse = (HttpResponse response, string reason) {
		assert(response, reason);
		bodies ~= cast(string) response.getContent().toGC();
		if (bodies.length == 1)
		{
			client.request(new HttpRequest(url));
			assert(errors == 1, "The error disconnect must precede the completed response");
		}
		else
			client.disconnect();
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		if (type == DisconnectType.error)
		{
			assert(reason.indexOf("no matching request") >= 0, reason);
			++errors;
		}
	};
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(bodies == ["a", "b"] && client.requestsPerConnection == [1, 1] && errors == 1);
}

debug(ae_unittest) private void expectDataAfterResponse(ushort port)
{
	auto client = new HttpClient(5.seconds);
	client.keepAlive = false;
	int responses, disconnects;
	client.handleResponse = (HttpResponse response, string reason) {
		++responses;
		assert(response, reason);
		assert(response.getContent().toGC() == "a");
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		++disconnects;
		assert(type == DisconnectType.error, reason);
		assert(reason.indexOf("no matching request") >= 0, reason);
	};
	client.request(new HttpRequest("http://127.0.0.1:" ~ to!string(port)));
	socketManager.loop();
	assert(responses == 1 && disconnects == 1);
}

debug(ae_unittest) unittest // T4: Data after a non-keep-alive response, same read
{
	expectDataAfterResponse(serveCanned([wire("a") ~ "X"], false));
}

debug(ae_unittest) unittest // T5: Data after a non-keep-alive response, later body read
{
	import ae.sys.timing : setTimeout;
	foreach (parts; [
		["HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n", "aX"],
		["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", "1\r\na\r\n0\r\n\r\nX"],
	])
	{
		auto server = new TcpServer;
		server.handleAccept = (TcpConnection conn) {
			server.close();
			string pending;
			conn.handleReadData = (Data data) {
				pending ~= cast(string)data.toGC();
				if (pending.indexOf("\r\n\r\n") < 0)
					return;
				pending = null;
				conn.send(Data(parts[0].asBytes));
				setTimeout({ conn.send(Data(parts[1].asBytes)); }, 10.msecs);
				conn.handleReadData = (Data) {};
			};
		};
		expectDataAfterResponse(server.listen(0, "127.0.0.1"));
	}
}

debug(ae_unittest) unittest // T6: Pipelined leftover is not matched to a request sent during the same read
{
	auto port = serveCanned([null, wire("a") ~ wire("b") ~ wire("x")], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	client.pipelining = true;
	int responses, disconnects;
	client.handleResponse = (HttpResponse response, string reason) {
		switch (++responses)
		{
			case 1:
				assert(response, reason);
				assert(response.getContent().toGC() == "a");
				client.request(new HttpRequest(url));
				break;
			case 2:
				assert(!response, "Unsolicited data was matched to a later request");
				assert(reason.indexOf("no matching request") >= 0, reason);
				break;
			case 3:
				assert(response, reason);
				assert(response.getContent().toGC() == "b");
				break;
			default:
				assert(false);
		}
	};
	client.handleDisconnect = (string reason, DisconnectType type) {
		assert(type == DisconnectType.error, reason);
		++disconnects;
	};
	client.request(new HttpRequest(url));
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(responses == 3 && disconnects == 1);
}

debug(ae_unittest) unittest // T7: A request sent between body reads can match the next read
{
	auto port = serveCanned(["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\na", "b" ~ wire("c")], false);
	auto url = "http://127.0.0.1:" ~ to!string(port);
	auto client = new HttpClient(5.seconds);
	client.keepAlive = true;
	client.pipelining = true;
	int headers, responses;
	client.handleResponseHeaders = (HttpResponse response) {
		// The second request only becomes answerable on the next body read.
		if (++headers == 1)
			client.request(new HttpRequest(url));
	};
	client.handleResponse = (HttpResponse response, string reason) {
		assert(response, reason);
		switch (++responses)
		{
			case 1:
				assert(response.getContent().toGC() == "ab");
				break;
			case 2:
				assert(response.getContent().toGC() == "c");
				client.disconnect();
				break;
			default:
				assert(false);
		}
	};
	client.request(new HttpRequest(url));
	socketManager.loop();
	assert(responses == 2);
}
