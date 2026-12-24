/**
 * WebSockets implementation.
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

module ae.net.http.websocket;

import core.time : Duration, minutes, seconds;

import std.conv : to;
import std.exception : enforce;
import std.random : Mt19937_64, uniform;
import std.uni : icmp;

import ae.net.asockets : ConnectionAdapter, IConnection, DisconnectType, ConnectionState, KeepaliveAdapter;
import ae.sys.data : Data;
import ae.sys.dataset : joinData, DataVec, bytes;
import ae.sys.osrng : genRandom;
import ae.utils.array : as, asBytes, asStaticBytes, asSlice;
import ae.utils.bitmanip : NetworkByteOrder;

import ae.utils.compression;

/// Compression mode for WebSocket permessage-deflate (RFC 7692).
enum PerMessageDeflate
{
	disable,   /// Never use compression.
	negotiate, /// Use compression if a codec is registered and the peer supports it.
	force,     /// Require a registered codec and peer support.
}

private struct PerMessageDeflateStreams
{
	CompressionStream deflater, inflater;

	this(int compressionLevel, size_t maxMessageSize)
	{
		auto codec = compressionCodec("raw-deflate");
		deflater = codec.compressor(compressionLevel);
		scope(failure) destroy(deflater);
		inflater = codec.decompressor(maxMessageSize);
	}
}

/// Adapter which decodes/encodes WebSocket frames.
class WebSocketAdapter : ConnectionAdapter
{
	enum Flags : ubyte
	{
		fin  = 0b1000_0000,
		rsv1 = 0b0100_0000,
		rsv2 = 0b0010_0000,
		rsv3 = 0b0001_0000,

		opMask              = 0xF,
		controlMask         = 0x8,

		// Non-control frames
		opContinuationFrame = 0x0,
		opTextFrame         = 0x1,
		opBinaryFrame       = 0x2,

		// Control frames
		opClose             = 0x8,
		opPing              = 0x9,
		opPong              = 0xA,
	}

	enum LengthByte : ubyte
	{
		init          = 0x00,
		lengthMask    = 0x7F,
		lengthIs16Bit = 0x7E,
		lengthIs64Bit = 0x7F,
		masked        = 0x80,
	}

	bool useMask, requireMask, sendBinary;

	/// Whether permessage-deflate compression is active on this connection.
	@property bool deflateEnabled() const
	{
		return deflater !is null;
	}

	this(
		IConnection next,
		bool useMask = false,
		bool requireMask = false,
		bool sendBinary = true,
		Duration pingInterval = 1.minutes,
		Duration pongTimeout = 1.minutes,
		bool useDeflate = false,
		int compressionLevel = -1,
		bool noDeflateContextTakeover = false,
		bool noInflateContextTakeover = false,
		size_t maxMessageSize = size_t.max,
	)
	{
		this(next, useMask, requireMask, sendBinary, pingInterval, pongTimeout,
			useDeflate ? PerMessageDeflateStreams(compressionLevel, maxMessageSize) : PerMessageDeflateStreams.init,
			noDeflateContextTakeover, noInflateContextTakeover, maxMessageSize);
	}

	private this(
		IConnection next,
		bool useMask,
		bool requireMask,
		bool sendBinary,
		Duration pingInterval,
		Duration pongTimeout,
		PerMessageDeflateStreams streams,
		bool noDeflateContextTakeover,
		bool noInflateContextTakeover,
		size_t maxMessageSize,
	)
	{
		deflater = streams.deflater;
		inflater = streams.inflater;
		noDeflateContextTakeover_ = noDeflateContextTakeover;
		noInflateContextTakeover_ = noInflateContextTakeover;
		this.useMask = useMask;
		this.requireMask = requireMask;
		this.sendBinary = sendBinary;
		this.maxMessageSize = maxMessageSize;

		if (useMask)
		{
			ubyte[8] bytes;
			genRandom(bytes);
			this.maskRNG = Mt19937_64(bytes.as!ulong);
		}

		// A ping is sent after `pingInterval` without incoming data;
		// if nothing at all is received within `pongTimeout` of that,
		// the connection is disconnected with reason "Time-out".
		keepalive = new KeepaliveAdapter(next, pingInterval, pongTimeout);
		super(keepalive);
		keepalive.handleProbe = &sendPing;
	}

	final void send(Data message)
	{
		send(message.asSlice);
	}

	alias send = IConnection.send; /// ditto

	override void send(scope Data[] message, int priority)
	{
		if (deflater !is null)
		{
			auto compressed = compressMessage(message);
			sendFrame(
				cast(Flags)(
					(sendBinary ? Flags.opBinaryFrame : Flags.opTextFrame) |
					Flags.rsv1 |
					Flags.fin
				),
				compressed,
			);
			return;
		}

		foreach (fragmentIndex, fragment; message)
		{
			Flags flags;
			if (fragmentIndex == 0)
				flags = sendBinary ? Flags.opBinaryFrame : Flags.opTextFrame;
			else
				flags = Flags.opContinuationFrame;
			if (fragmentIndex + 1 == message.length)
				flags |= Flags.fin;

			sendFrame(flags, fragment);
		}
	}

	override void disconnect(string reason = defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
	{
		closeConnection(Data.init, reason, type);
	}

private:
	Mt19937_64 maskRNG;

	/// The receive buffer.
	Data inBuffer;

	/// The accumulated fragments.
	DataVec outBuffer;
	bool fragmentedMessageOpen;
	size_t outBufferSize;
	/// Largest accepted incoming message, in bytes, both as received and after decompression.
	size_t maxMessageSize;

	/// Sends pings and enforces the pong time-out.
	KeepaliveAdapter keepalive;

	bool messageCompressed_;
	bool noDeflateContextTakeover_;
	bool noInflateContextTakeover_;
	CompressionStream deflater, inflater;

	Data compressMessage(scope Data[] message)
	{
		deflater.put(message);
		auto compressed = deflater.syncFlush().joinData;
		if (noDeflateContextTakeover_)
			deflater.reset();
		// Strip trailing 0x00 0x00 0xFF 0xFF (sync flush marker)
		// per RFC 7692 Section 7.2.1.
		// The tail is absent when there is nothing new to flush
		// (e.g. empty message after a prior flush).
		if (compressed.length == 0)
			return Data.init;
		assert(compressed.length >= 4);
		return compressed[0 .. $ - 4];
	}

	Data decompressMessage(Data compressed)
	{
		if (compressed.length == 0)
			return Data.init;
		// Append 0x00 0x00 0xFF 0xFF per RFC 7692 Section 7.2.1
		inflater.put(compressed.asSlice);
		auto tail = Data(cast(ubyte[])[0x00, 0x00, 0xFF, 0xFF]);
		inflater.put(tail.asSlice);
		auto result = inflater.syncFlush().joinData;
		if (noInflateContextTakeover_)
			inflater.reset();
		return result;
	}

	void sendFrame(Flags flags, Data payload)
	{
		auto totalLength =
			1 + // flags
			1 + // length byte
			(
				payload.length <=    125 ? 0 :
				payload.length <= 0xFFFF ? 2 :
											8
			) + // length
			(useMask ? 4 : 0) + // mask
			payload.length;
		auto packet = Data(totalLength);
		packet.enter((scope ubyte[] bytes) {
			size_t pos;

			bytes[pos++] = flags;

			auto lengthByte = useMask ? LengthByte.masked : LengthByte.init;

			if (payload.length <= 125)
			{
				lengthByte |= cast(ubyte)payload.length;
				bytes[pos++] = lengthByte;
			}
			else
			if (payload.length <= 0xFFFF)
			{
				lengthByte |= LengthByte.lengthIs16Bit;
				bytes[pos++] = lengthByte;

				NetworkByteOrder!ushort len = cast(ushort)payload.length;
				foreach (b; len.asBytes)
					bytes[pos++] = b;
			}
			else
			{
				lengthByte |= LengthByte.lengthIs64Bit;
				bytes[pos++] = lengthByte;

				NetworkByteOrder!ulong len = payload.length;
				foreach (b; len.asBytes)
					bytes[pos++] = b;
			}

			payload.enter((scope ubyte[] fragmentBytes) {
				if (useMask)
				{
					auto mask = maskRNG.uniform!uint.asStaticBytes;
					foreach (b; mask)
						bytes[pos++] = b;
					foreach (i, b; fragmentBytes)
						bytes[pos++] = b ^ mask[i % 4];
				}
				else
					foreach (b; fragmentBytes)
						bytes[pos++] = b;
			});

			assert(pos == bytes.length);

		});
		next.send(packet);
	}

	void closeConnection(Data payload, string reason, DisconnectType type)
	{
		if (next.state == ConnectionState.connected)
			sendFrame(cast(Flags)(Flags.opClose | Flags.fin), payload);
		super.disconnect(reason, type);
	}

	void messageTooBig()
	{
		NetworkByteOrder!ushort status = 1009;
		// The protocol error is in the reason. A requested transport disconnect
		// drains the send queue so the peer receives the Close frame.
		closeConnection(Data(status.asBytes), "WebSocket message exceeds maxMessageSize", DisconnectType.requested);
	}

	void sendPing()
	{
		sendFrame(cast(Flags)(Flags.opPing | Flags.fin), Data.init);
	}

protected:
	/// Called when data has been received.
	final override void onReadData(Data data)
	{
		inBuffer ~= data;
		bool stop;
		while (!stop)
		{
			inBuffer.enter((scope ubyte[] bytes) {

				if (inBuffer.length < 2) { stop = true; return; }

				size_t pos = 0;
				auto flags = cast(Flags)bytes[pos++];
				auto lengthByte = cast(LengthByte)bytes[pos++];

				bool masked;
				if (lengthByte & LengthByte.masked)
					masked = true;

				if (requireMask)
					enforce(masked, "Fragment was not masked");

				auto lengthSize =
					(lengthByte & LengthByte.lengthMask) == LengthByte.lengthIs16Bit ? 2 :
					(lengthByte & LengthByte.lengthMask) == LengthByte.lengthIs64Bit ? 8 :
					                                                                   0;
				if (inBuffer.length < pos + lengthSize) { stop = true; return; }

				ulong length;
				if ((lengthByte & LengthByte.lengthMask) == LengthByte.lengthIs16Bit)
				{
					NetworkByteOrder!ushort len;
					foreach (ref b; len.asBytes)
						b = bytes[pos++];
					length = len;
					// RFC 6455 §5.2: the minimal number of bytes must be used.
					enforce(length > 125, "Non-minimal WebSocket frame length encoding");
				}
				else
				if ((lengthByte & LengthByte.lengthMask) == LengthByte.lengthIs64Bit)
				{
					NetworkByteOrder!ulong len;
					foreach (ref b; len.asBytes)
						b = bytes[pos++];
					length = len;
					// RFC 6455 §5.2: the most significant bit must be 0,
					// and the minimal number of bytes must be used.
					enforce(!(length >> 63), "Invalid WebSocket frame length");
					enforce(length > ushort.max, "Non-minimal WebSocket frame length encoding");
				}
				else
					length = (lengthByte & LengthByte.lengthMask);

				if (flags & Flags.controlMask)
					enforce(length <= 125, "Control frame payload exceeds 125 bytes");
				else
				{
					auto accumulated = (flags & Flags.opMask) == Flags.opContinuationFrame ? outBufferSize : 0;
					if (length > maxMessageSize - accumulated)
					{
						stop = true;
						messageTooBig();
						return;
					}
				}

				auto headerLength = pos + (masked ? 4 : 0);
				if (bytes.length < headerLength || bytes.length - headerLength < length)
				{
					stop = true;
					return;
				}

				auto fragment = Data(cast(size_t)length);
				fragment.enter((scope ubyte[] fragmentBytes) {
					if (masked)
					{
						ubyte[4] mask;
						foreach (ref b; mask)
							b = bytes[pos++];
						foreach (i, ref b; fragmentBytes)
							b = bytes[pos++] ^ mask[i % 4];
					}
					else
					{
						foreach (ref b; fragmentBytes)
							b = bytes[pos++];
					}
				});

				assert(pos == headerLength + length);
				inBuffer = inBuffer[pos .. $];

				switch (flags & Flags.opMask)
				{
					case Flags.opContinuationFrame:
						enforce(fragmentedMessageOpen, "Continuation frame without an initial frame");
						goto dataFrame;

					case Flags.opTextFrame:
					case Flags.opBinaryFrame:
						enforce(!fragmentedMessageOpen, "Unexpected non-continuation frame");
						if (inflater !is null)
							messageCompressed_ = cast(bool)(flags & Flags.rsv1);
						goto dataFrame;

					dataFrame:
						if (fragment.length)
						{
							outBufferSize += fragment.length;
							outBuffer ~= fragment;
						}
						fragmentedMessageOpen = !(flags & Flags.fin);
						if (!fragmentedMessageOpen)
						{
							auto m = outBuffer.joinData;
							outBuffer = null;
							outBufferSize = 0;
							if (messageCompressed_)
							{
								try
									m = decompressMessage(m);
								catch (CompressionOutputLimitException)
								{
									stop = true;
									messageTooBig();
									return;
								}
								messageCompressed_ = false;
							}
							super.onReadData(m);
						}
						break;

					case Flags.opClose:
						enforce(flags & Flags.fin, "Fragmented close frame");
						if (next.state == ConnectionState.connected)
						{
							sendFrame(flags, fragment);
							super.disconnect("Received close frame");
						}
						stop = true;
						return;

					case Flags.opPing:
						enforce(flags & Flags.fin, "Fragmented ping frame");
						if (next.state == ConnectionState.connected)
							sendFrame(cast(Flags)(Flags.opPong | Flags.fin), fragment);
						break;

					case Flags.opPong:
						enforce(flags & Flags.fin, "Fragmented pong frame");
						// Pongs may be unsolicited (RFC 6455 section 5.5.3).
						// Liveness is tracked by `keepalive` on any incoming data.
						break;

					default:
						throw new Exception("Unknown opcode");
				}
			});
		}
	}

	override void onDisconnect(string reason, DisconnectType type)
	{
		super.onDisconnect(reason, type);
		inBuffer.clear();
		outBuffer = null;
		outBufferSize = 0;
		fragmentedMessageOpen = false;
		deflater = inflater = null;
	}
}

import ae.net.http.common : HttpRequest, HttpResponse, HttpStatusCode;
import ae.net.http.server : HttpServerConnection;
import ae.net.ietf.headers : HeaderElement, HeaderListException, HeaderParameter, parseHeaderList;
import std.algorithm.iteration : splitter;
import std.algorithm.searching : any;
import std.base64 : Base64;
import std.digest.sha : sha1Of;
import std.string : strip;

private enum wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Validates permessage-deflate extension elements (RFC 7692).
private struct DeflateParameters
{
	enum Param : ubyte
	{
		serverNoContextTakeover = 1,
		clientNoContextTakeover = 2,
		serverMaxWindowBits = 4,
		clientMaxWindowBits = 8,
	}

	ubyte seen;

	bool has(Param param) const
	{
		return (seen & param) != 0;
	}

	/// Parses Sec-WebSocket-Extensions header fields.
	/// Returns null if they are malformed, so that nothing is negotiated.
	static HeaderElement[] parseList(string[] fields)
	{
		try
			return parseHeaderList(fields);
		catch (HeaderListException)
			return null;
	}

	/// Whether a Sec-WebSocket-Extensions request header offers permessage-deflate.
	static bool offered(string[] fields)
	{
		return parseList(fields).any!(element => element.value == "permessage-deflate");
	}

	/// Validate an extension element, recording its parameters.
	/// `offer` selects the rules for a client offer (as opposed to a server response).
	bool parse(HeaderElement element, bool offer)
	{
		if (element.value != "permessage-deflate")
			return false;

		foreach (parameter; element.parameters)
		{
			Param param;
			switch (parameter.name)
			{
				case "server_no_context_takeover":
					param = Param.serverNoContextTakeover;
					if (parameter.hasValue)
						return false;
					break;

				case "client_no_context_takeover":
					param = Param.clientNoContextTakeover;
					if (parameter.hasValue)
						return false;
					break;

				case "server_max_window_bits":
					param = Param.serverMaxWindowBits;
					auto bits = parseWindowBits(parameter);
					if (bits == 0 || (offer && bits != 15))
						return false;
					break;

				case "client_max_window_bits":
					param = Param.clientMaxWindowBits;
					// The client offer omits this parameter because our deflater uses 15 bits.
					if (!offer || (parameter.hasValue && parseWindowBits(parameter) == 0))
						return false;
					break;

				default:
					return false;
			}

			if (has(param))
				return false;
			seen |= param;
		}

		return true;
	}

	// RFC 7692 §7.1.2.1: a decimal number from 8 to 15, without leading zeros.
	// Returns 0 if the parameter is not one.
	private static uint parseWindowBits(HeaderParameter parameter)
	{
		if (!parameter.hasValue)
			return 0;

		uint bits;
		foreach (digit; parameter.value)
		{
			if (digit < '0' || digit > '9' || (bits == 0 && digit == '0'))
				return 0;
			bits = bits * 10 + digit - '0';
			if (bits > 15)
				return 0;
		}
		return bits >= 8 ? bits : 0;
	}
}

/// Accept a WebSocket upgrade request on the server side.
WebSocketAdapter accept(
	HttpRequest request,
	HttpServerConnection conn,
	PerMessageDeflate deflateMode = PerMessageDeflate.negotiate,
	int compressionLevel = -1,
	Duration pingInterval = 1.minutes,
	Duration pongTimeout = 1.minutes,
	size_t maxMessageSize = size_t.max,
)
{
	if (deflateMode == PerMessageDeflate.force)
		compressionCodec("raw-deflate");

	enforce(request.method == "GET", "WebSocket request method is not GET");
	enforce(request.protocolVersion >= "1.1", "WebSocket request HTTP version < 1.1");
	enforce(request.headers.get("Upgrade", null).icmp("websocket") == 0, "WebSocket request missing 'Upgrade: websocket' header");
	enforce(request.headers.get("Connection", null).splitter(",").any!(t => t.strip.icmp("Upgrade") == 0), "WebSocket request missing 'Connection: Upgrade' header");
	enforce("Sec-WebSocket-Key" in request.headers, "WebSocket request missing Sec-WebSocket-Key header");
	enforce(request.headers.get("Sec-WebSocket-Version", null) == "13", "WebSocket request Sec-WebSocket-Version is not 13");

	auto response = new HttpResponse();
	response.status = HttpStatusCode.SwitchingProtocols;
	response.headers["Upgrade"] = "websocket";
	response.headers["Connection"] = "Upgrade";
	response.headers["Sec-WebSocket-Accept"] = Base64.encode(sha1Of(
		request.headers["Sec-WebSocket-Key"] ~ wsGUID
	));

	bool useDeflate = false;
	bool serverNoContextTakeover = false;
	bool clientNoContextTakeover = false;
	if (deflateMode != PerMessageDeflate.disable && !compressionRegistry("raw-deflate").empty)
	{
		foreach (extension; DeflateParameters.parseList(request.headers.getAll("Sec-WebSocket-Extensions")))
		{
			DeflateParameters params;
			if (!params.parse(extension, true))
				continue;

			useDeflate = true;
			serverNoContextTakeover = params.has(DeflateParameters.Param.serverNoContextTakeover);
			clientNoContextTakeover = params.has(DeflateParameters.Param.clientNoContextTakeover);

			string responseExt = "permessage-deflate";
			if (serverNoContextTakeover)
				responseExt ~= "; server_no_context_takeover";
			if (clientNoContextTakeover)
				responseExt ~= "; client_no_context_takeover";
			if (params.has(DeflateParameters.Param.serverMaxWindowBits))
				responseExt ~= "; server_max_window_bits=15";
			response.headers["Sec-WebSocket-Extensions"] = responseExt;
			break;
		}
		if (deflateMode == PerMessageDeflate.force)
			enforce(useDeflate, "Client did not offer permessage-deflate");
	}

	auto streams = useDeflate ? PerMessageDeflateStreams(compressionLevel, maxMessageSize) : PerMessageDeflateStreams.init;
	auto upgrade = conn.upgrade(response);
	if (upgrade.initialData.bytes.length)
	{
		// The connection is ours now, so nobody else will close it.
		upgrade.conn.disconnect("WebSocket data before handshake", DisconnectType.error);
		throw new Exception("WebSocket data before handshake");
	}

	return new WebSocketAdapter(
		upgrade.conn,
		false, // useMask
		true, // requireMask
		true, // sendBinary
		pingInterval,
		pongTimeout,
		streams,
		serverNoContextTakeover, // noDeflateContextTakeover (server's deflater)
		clientNoContextTakeover, // noInflateContextTakeover (client's inflater = server's inflater for client msgs)
		maxMessageSize,
	);
}

import ae.net.asockets : TimeoutAdapter;
import ae.net.http.client : HttpClient, Connector, TcpConnector;
import ae.net.ssl : ssl, SSLContext, SSLAdapter;
import std.algorithm.mutation : move;
import std.algorithm.searching : skipOver;
import std.exception : assumeUnique;

/// Connect to a WebSocket server.
///
/// Performs the client-side opening handshake (RFC 6455 Section 4)
/// and, on success, calls `handler` with a ready-to-use `WebSocketAdapter`.
/// On failure, calls `errorHandler` with an error message.
void connectWebSocket(
	string url,
	void delegate(WebSocketAdapter) handler,
	void delegate(string) errorHandler,
	PerMessageDeflate deflateMode = PerMessageDeflate.negotiate,
	int compressionLevel = -1,
	Duration pingInterval = 1.minutes,
	Duration pongTimeout = 1.minutes,
	size_t maxMessageSize = size_t.max,
)
{
	if (deflateMode == PerMessageDeflate.force)
		compressionCodec("raw-deflate");

	auto resource = url;
	bool secure;
	if (resource.skipOver("wss://"))
	{
		resource = "https://" ~ resource;
		secure = true;
	}
	else if (resource.skipOver("ws://"))
		resource = "http://" ~ resource;

	SSLContext sslCtx;
	if (secure)
		sslCtx = ssl.createContext(SSLContext.Kind.client);

	auto client = sslCtx ? new WebSocketClient(sslCtx) : new WebSocketClient;

	client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse /*response*/) {
		handler(ws);
	};

	client.handleResponse = (HttpResponse response, string reason) {
		if (errorHandler)
			errorHandler(response
				? "WebSocket upgrade failed: HTTP " ~ response.status.to!string
				: reason);
	};

	auto req = new HttpRequest(resource);
	client.upgradeRequest(req, deflateMode, compressionLevel, pingInterval, pongTimeout, maxMessageSize);
}

/// WebSocket client that performs the HTTP upgrade handshake.
///
/// Subclasses `HttpClient` to handle the WebSocket opening handshake
/// (RFC 6455 Section 4). For simple use cases, see `connectWebSocket`.
///
/// Usage with custom headers:
/// ---
/// auto client = new WebSocketClient;
/// client.handleWebSocketConnect = (ws, response) { /* ... */ };
/// client.handleResponse = (response, reason) { /* error */ };
/// auto req = new HttpRequest("http://example.com/ws");
/// req.headers["Authorization"] = "Bearer token";
/// client.upgradeRequest(req);
/// ---
///
/// Usage with custom TLS:
/// ---
/// auto ctx = ssl.createContext(SSLContext.Kind.client);
/// ctx.setCertificate("/path/to/cert.pem");
/// auto client = new WebSocketClient(ctx);
/// client.handleWebSocketConnect = (ws, response) { /* ... */ };
/// auto req = new HttpRequest("https://example.com/ws");
/// client.upgradeRequest(req);
/// ---
class WebSocketClient : HttpClient
{
	/// Called on successful WebSocket upgrade.
	/// The `HttpResponse` is provided so the caller can read
	/// `Sec-WebSocket-Protocol`, `Sec-WebSocket-Extensions`, etc.
	void delegate(WebSocketAdapter, HttpResponse) handleWebSocketConnect;

	/// Constructor for plain `ws://` connections.
	this(Duration timeout = 30.seconds, Connector connector = new TcpConnector)
	{
		super(timeout, connector);
	}

	/// Constructor with custom SSL context for `wss://` connections.
	/// Allows configuring client certificates, custom CA, etc.
	this(SSLContext sslContext, Duration timeout = 30.seconds, Connector connector = new TcpConnector)
	{
		sslCtx = sslContext;
		super(timeout, connector);
	}

	/// Send a WebSocket upgrade request.
	/// Adds required headers (`Upgrade`, `Connection`, `Sec-WebSocket-Key`,
	/// `Sec-WebSocket-Version`). Custom headers should be set on the
	/// request before calling this method.
	void upgradeRequest(
		HttpRequest req,
		PerMessageDeflate deflateMode = PerMessageDeflate.negotiate,
		int compressionLevel = -1,
		Duration pingInterval = 1.minutes,
		Duration pongTimeout = 1.minutes,
		size_t maxMessageSize = size_t.max,
	)
	{
		if (deflateMode == PerMessageDeflate.force)
			compressionCodec("raw-deflate");

		ubyte[16] keyBytes;
		genRandom(keyBytes);
		wsKey = Base64.encode(keyBytes[]).assumeUnique;

		req.headers["Upgrade"] = "websocket";
		req.headers["Connection"] = "Upgrade";
		req.headers["Sec-WebSocket-Key"] = wsKey;
		req.headers["Sec-WebSocket-Version"] = "13";

		if (deflateMode != PerMessageDeflate.disable && !compressionRegistry("raw-deflate").empty)
			req.headers["Sec-WebSocket-Extensions"] = "permessage-deflate";

		deflateMode_ = deflateMode;
		compressionLevel_ = compressionLevel;
		pingInterval_ = pingInterval;
		pongTimeout_ = pongTimeout;
		maxMessageSize_ = maxMessageSize;

		this.request(req, false);
	}

private:
	string wsKey;
	SSLContext sslCtx;
	SSLAdapter sslAdapter;
	PerMessageDeflate deflateMode_;
	bool offeredDeflate_;
	int compressionLevel_;
	Duration pingInterval_, pongTimeout_;
	size_t maxMessageSize_;

protected:
	override IConnection adaptConnection(IConnection conn)
	{
		if (sslCtx)
		{
			sslAdapter = ssl.createAdapter(sslCtx, conn);
			return sslAdapter;
		}
		return conn;
	}

	override void connect(HttpRequest request)
	{
		super.connect(request);
		if (sslAdapter && conn.state == ConnectionState.connecting)
			sslAdapter.setHostName(request.host);
	}

	override void sendRequest(HttpRequest request)
	{
		// RFC 6455 §4.1: the response may only use extensions the request offered.
		offeredDeflate_ = DeflateParameters.offered(request.headers.getAll("Sec-WebSocket-Extensions"));
		super.sendRequest(request);
	}

	override void onHeadersReceived()
	{
		if (currentResponse.status != HttpStatusCode.SwitchingProtocols)
		{
			super.onHeadersReceived();
			return;
		}

		auto expectedAccept = Base64.encode(sha1Of(wsKey ~ wsGUID));

		enforce(
			currentResponse.headers.get("Sec-WebSocket-Accept", null) == expectedAccept,
			"Invalid Sec-WebSocket-Accept in WebSocket handshake response"
		);

		bool useDeflate = false;
		bool serverNoContextTakeover = false;
		bool clientNoContextTakeover = false;
		auto extensions = currentResponse.headers.getAll("Sec-WebSocket-Extensions");
		if (extensions.length)
		{
			DeflateParameters params;
			auto elements = DeflateParameters.parseList(extensions);
			enforce(offeredDeflate_ &&
				deflateMode_ != PerMessageDeflate.disable &&
				!compressionRegistry("raw-deflate").empty &&
				elements.length == 1 && params.parse(elements[0], false),
				"Invalid Sec-WebSocket-Extensions in WebSocket handshake response");
			useDeflate = true;
			serverNoContextTakeover = params.has(DeflateParameters.Param.serverNoContextTakeover);
			clientNoContextTakeover = params.has(DeflateParameters.Param.clientNoContextTakeover);
		}
		if (deflateMode_ == PerMessageDeflate.force)
			enforce(useDeflate, "Server did not accept permessage-deflate");

		auto streams = useDeflate ? PerMessageDeflateStreams(compressionLevel_, maxMessageSize_) : PerMessageDeflateStreams.init;
		auto response = currentResponse;
		auto rest = move(headerBuffer);

		assert(inFlight.length == 1);
		inFlight = null;
		currentResponse = null;

		// If we unwrap the timer, its setter also clears the reader below it.
		conn.handleReadData = null;
		IConnection baseConn;
		if (timer)
		{
			timer.cancelIdleTimeout();
			baseConn = timer.next;
		}
		else
			baseConn = conn;

		conn = null;

		auto ws = new WebSocketAdapter(
			baseConn,
			true,  // useMask (client must mask)
			false, // requireMask
			true,  // sendBinary
			pingInterval_,
			pongTimeout_,
			streams,
			clientNoContextTakeover, // noDeflateContextTakeover (client's deflater)
			serverNoContextTakeover, // noInflateContextTakeover (server's inflater = client's inflater for server msgs)
			maxMessageSize_,
		);

		if (handleWebSocketConnect)
			handleWebSocketConnect(ws, response);

		if (rest.bytes.length)
			ws.onReadData(rest.joinData);
	}
}

debug(ae_unittest) unittest
{
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.net.asockets : socketManager;

	auto s = new HttpServer;
	s.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		auto ws = accept(request, serverConn);
		ws.handleReadData = (Data data) {
			ws.send(data); // echo
		};
	};
	auto port = s.listen(0, "127.0.0.1");

	bool ok;
	connectWebSocket(
		"ws://127.0.0.1:" ~ port.to!string ~ "/",
		(WebSocketAdapter ws) {
			ws.handleReadData = (Data data) {
				assert(data.toGC() == "Hello WebSocket");
				ok = true;
				ws.disconnect("Test complete");
				s.close();
			};
			ws.send(Data("Hello WebSocket".asBytes));
		},
		(string error) {
			assert(false, "WebSocket connection failed: " ~ error);
		},
	);

	socketManager.loop();
	assert(ok);
}

debug(ae_unittest) unittest // Data before the handshake closes the connection
{
	import ae.net.asockets : loopWithWatchdog, TcpConnection;
	import ae.net.http.server : HttpServer;
	import std.exception : collectException;

	auto server = new HttpServer;
	string error;
	server.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		error = collectException(accept(request, serverConn)).msg;
		server.close();
	};
	auto port = server.listen(0, "127.0.0.1");

	auto client = new TcpConnection;
	bool disconnected;
	client.handleConnect = {
		client.send(Data(("GET / HTTP/1.1\r\n" ~
			"Host: localhost\r\n" ~
			"Upgrade: websocket\r\n" ~
			"Connection: Upgrade\r\n" ~
			"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ~
			"Sec-WebSocket-Version: 13\r\n" ~
			"\r\n" ~
			"early").asBytes));
	};
	client.handleReadData = (Data data) {};
	client.handleDisconnect = (string reason, DisconnectType type) { disconnected = true; };
	client.connect("127.0.0.1", port);
	loopWithWatchdog("The connection was not closed");
	assert(error == "WebSocket data before handshake", error);
	assert(disconnected);
}

debug(ae_unittest) unittest // The upgraded reader replaces the HTTP reader
{
	import ae.net.asockets : loopWithWatchdog;
	import ae.net.http.client : HandoffTestConnector;
	import ae.net.http.server : HttpServer;

	auto server = new HttpServer;
	WebSocketAdapter peer;
	server.handleRequest = (HttpRequest request, HttpServerConnection serverConn) {
		peer = accept(request, serverConn);
		server.close();
	};
	auto port = server.listen(0, "127.0.0.1");

	auto connector = new HandoffTestConnector;
	auto client = new WebSocketClient(5.seconds, connector);
	string[] messages;
	int disconnects;
	client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
		assert(connector.clearedReadHandler, "The HTTP read handler survived WebSocket hand-off");
		ws.handleReadData = (Data data) { messages ~= cast(string) data.toGC(); };
		ws.handleDisconnect = (string reason, DisconnectType type) {
			assert(type == DisconnectType.requested && reason == "Received close frame", reason);
			++disconnects;
		};
		peer.send(Data("hello".asBytes));
		peer.disconnect();
	};
	client.handleResponse = (HttpResponse response, string reason) { assert(false, reason); };
	client.upgradeRequest(new HttpRequest("http://127.0.0.1:" ~ port.to!string ~ "/"));
	loopWithWatchdog("WebSocket hand-off stalled");
	assert(messages == ["hello"] && disconnects == 1);
}

debug(ae_unittest) unittest
{
	import ae.utils.compression : CompressionRegistryOverride;
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = CompressionRegistryOverride(true);
	enum missingCodec = `No implementation of the "raw-deflate" compression format is registered`;
	enum url = "http://127.0.0.1/";
	auto client = new WebSocketClient(Duration.zero);

	auto upgradeError = collectException(client.upgradeRequest(new HttpRequest(url), PerMessageDeflate.force));
	assert(upgradeError && upgradeError.msg.canFind(missingCodec));

	auto connectError = collectException(connectWebSocket(url, null, null, PerMessageDeflate.force));
	assert(connectError && connectError.msg.canFind(missingCodec));

	// Force must report the missing codec before validating the request.
	auto acceptError = collectException(accept(new HttpRequest(url), null, PerMessageDeflate.force));
	assert(acceptError && acceptError.msg.canFind(missingCodec));
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : TcpConnection;
	import ae.sys.timing : mainTimer;
	import ae.utils.compression : CompressionRegistryOverride;
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = CompressionRegistryOverride(true);
	assert(!mainTimer.hasNonDaemonTasks());

	auto error = collectException(new WebSocketAdapter(new TcpConnection, false, false, true,
		1.minutes, 1.minutes, true));
	assert(error && error.msg.canFind(`No implementation of the "raw-deflate" compression format is registered`));
	assert(!mainTimer.hasNonDaemonTasks());
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.net.http.server : HttpServer;
	import ae.utils.compression : CompressionRegistryOverride, TestCodec;
	import std.algorithm.searching : canFind;

	foreach (rejectOnServer; [true, false])
	{
		auto isolation = CompressionRegistryOverride(true);
		compressionRegistry("raw-deflate").register("first", () => new TestCodec);

		auto server = new HttpServer;
		server.handleRequest = (HttpRequest request, HttpServerConnection serverConn)
		{
			assert("Sec-WebSocket-Extensions" in request.headers);
			if (rejectOnServer)
				compressionRegistry("raw-deflate").register("second", () => new TestCodec);

			auto ws = accept(request, serverConn);
			assert(!rejectOnServer, "Ambiguous server codec accepted the upgrade");
			ws.handleReadData = (Data data)
			{
				assert(false, "Client sent WebSocket frames after the failed upgrade");
			};
			compressionRegistry("raw-deflate").register("second", () => new TestCodec);
		};
		auto port = server.listen(0, "127.0.0.1");

		bool rejected;
		auto client = new WebSocketClient;
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response)
		{
			assert(false, "Client completed the WebSocket upgrade");
		};
		client.handleResponse = (HttpResponse response, string reason)
		{
			enum message = `More than one implementation of the "raw-deflate" compression format is registered`;
			if (rejectOnServer)
			{
				assert(response && response.status == HttpStatusCode.InternalServerError);
				debug assert(response.getContent().toGC().canFind(message.asBytes));
			}
			else
			{
				assert(!response);
				assert(reason.canFind(message), reason);
			}
			rejected = true;
			server.close();
		};
		client.upgradeRequest(new HttpRequest("http://127.0.0.1:" ~ port.to!string ~ "/"));

		socketManager.loop();
		assert(rejected);
	}
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.net.http.server : HttpServer;
	import ae.utils.compression : CompressionRegistryOverride, TestCodec;

	foreach (withCodec; [false, true])
	{
		auto isolation = CompressionRegistryOverride(true);
		if (withCodec)
			compressionRegistry("raw-deflate").register("test", () => new TestCodec);

		enum extension = "Sec-WebSocket-Extensions";
		auto server = new HttpServer;
		server.handleRequest = (HttpRequest request, HttpServerConnection serverConn)
		{
			assert(((extension in request.headers) !is null) == withCodec);
			auto ws = accept(request, serverConn, PerMessageDeflate.negotiate);
			assert(ws.deflateEnabled == withCodec);
			ws.handleReadData = (Data data)
			{
				ws.send(data);
			};
		};
		auto port = server.listen(0, "127.0.0.1");

		enum messages = ["Message one", "Message two", "Message three"];
		size_t received;
		auto client = new WebSocketClient;
		client.handleResponse = (HttpResponse response, string reason)
		{
			assert(false, "WebSocket upgrade failed: " ~ reason);
		};
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response)
		{
			assert(response.status == HttpStatusCode.SwitchingProtocols);
			assert(((extension in response.headers) !is null) == withCodec);
			assert(ws.deflateEnabled == withCodec);
			ws.handleReadData = (Data data)
			{
				assert(data.toGC() == messages[received]);
				received++;
				if (received < messages.length)
					ws.send(Data(messages[received].asBytes));
				else
				{
					ws.disconnect("Test complete");
					server.close();
				}
			};
			ws.send(Data(messages[0].asBytes));
		};
		auto request = new HttpRequest("http://127.0.0.1:" ~ port.to!string ~ "/");
		client.upgradeRequest(request, PerMessageDeflate.negotiate);

		socketManager.loop();
		assert(received == messages.length);
	}
}

debug(ae_unittest) unittest
{
	// Unsolicited pongs are allowed (RFC 6455 section 5.5.3):
	// they must not disconnect the adapter or disturb later frames.
	import ae.net.asockets : TcpConnection, TcpServer, socketManager;

	auto server = new TcpServer;
	auto port = server.listen(0, "127.0.0.1");

	TcpConnection peer;
	server.handleAccept = (TcpConnection c) {
		peer = c;
		// Unmasked pong (FIN|opPong, length 0), then an unmasked binary frame.
		c.send(Data(cast(ubyte[]) [0x8A, 0x00, 0x82, 0x02, 'h', 'i']));
	};

	string received;
	string disconnectReason;
	auto client = new TcpConnection;
	client.handleConnect = () {
		auto ws = new WebSocketAdapter(client);
		ws.handleReadData = (Data data) {
			received = cast(string) data.toGC().idup;
			ws.disconnect("Test complete");
		};
		ws.handleDisconnect = (string reason, DisconnectType) {
			disconnectReason = reason;
			server.close();
			peer.disconnect("Test complete");
		};
	};
	client.connect("127.0.0.1", port);

	socketManager.loop();
	assert(received == "hi", "Data frame after unsolicited pong not received");
	assert(disconnectReason == "Test complete", "Unexpected disconnect: " ~ disconnectReason);
}

debug(ae_unittest) unittest
{
	// Test that pingInterval and pongTimeout are independent.
	import core.time : msecs, MonoTime;
	import ae.net.asockets : TcpConnection, TcpServer, socketManager, now;

	// Runs a WebSocketAdapter against a raw TCP peer which reads the
	// adapter's (unmasked, empty) ping frames, and optionally answers them.
	// Returns: the ping reception times, the adapter's time-out
	// (MonoTime.init if it did not time out), and the construction time.
	static void run(
		Duration pingInterval, Duration pongTimeout, bool answer, size_t stopAfterPings,
		out MonoTime[] pingTimes, out MonoTime disconnectTime, out string disconnectReason, out MonoTime start,
	)
	{
		auto server = new TcpServer;
		auto port = server.listen(0, "127.0.0.1");

		TcpConnection peer;
		WebSocketAdapter ws;
		MonoTime[] times;
		MonoTime disconnected;
		string reason;
		MonoTime constructed;

		server.handleAccept = (TcpConnection c) {
			peer = c;
			c.handleReadData = (Data data) {
				// Each ping is exactly two bytes: FIN|opPing, length 0.
				auto bytes = data.toGC();
				assert(bytes.length % 2 == 0);
				for (size_t i = 0; i < bytes.length; i += 2)
				{
					assert(bytes[i] == 0x89 && bytes[i + 1] == 0x00, "Unexpected frame from adapter");
					times ~= MonoTime.currTime();
					if (answer)
						c.send(Data(cast(ubyte[]) [0x8A, 0x00]));
					if (times.length == stopAfterPings)
						ws.disconnect("Test complete");
				}
			};
		};

		auto client = new TcpConnection;
		client.handleConnect = () {
			constructed = now;
			ws = new WebSocketAdapter(client, false, false, true, pingInterval, pongTimeout);
			ws.handleReadData = (Data) { assert(false, "Unexpected data frame"); }; // Enables reading
			ws.handleDisconnect = (string r, DisconnectType) {
				disconnected = MonoTime.currTime();
				reason = r;
				server.close();
				peer.disconnect("Test complete");
			};
		};
		client.connect("127.0.0.1", port);

		socketManager.loop();

		pingTimes = times;
		disconnectTime = disconnected;
		disconnectReason = reason;
		start = constructed;
	}

	MonoTime[] pings;
	MonoTime end, start;
	string reason;

	// Peer does not answer: ping after pingInterval, time-out only after pongTimeout.
	{
		enum pingInterval = 50.msecs;
		enum pongTimeout = 500.msecs;
		run(pingInterval, pongTimeout, false, size_t.max, pings, end, reason, start);
		assert(reason == "Time-out", "Unexpected disconnect reason: " ~ reason);
		assert(pings.length == 1, "Expected exactly one ping");
		assert(pings[0] - start >= pingInterval, "Ping sent too early");
		assert(end - start >= pingInterval + pongTimeout, "Disconnected before the pong time-out elapsed");
		assert(end - pings[0] >= pongTimeout / 2, "Disconnected too soon after the ping");
	}

	// Peer answers: pings keep coming at pingInterval cadence, no time-out.
	{
		enum pingInterval = 100.msecs;
		enum pongTimeout = 30.seconds;
		run(pingInterval, pongTimeout, true, 4, pings, end, reason, start);
		assert(reason == "Test complete", "Unexpected disconnect reason: " ~ reason);
		assert(pings.length == 4);
		assert(pings[0] - start >= pingInterval);
		foreach (i; 1 .. pings.length)
			assert(pings[i] - pings[i - 1] >= pingInterval - 20.msecs, "Pings too close together");
		assert(end - start < pongTimeout);
	}
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : TcpConnection;

	auto ws = new WebSocketAdapter(new TcpConnection, false, false, true,
		1.minutes, 1.minutes);
	scope(exit) (cast(TimeoutAdapter)ws.keepalive.next).cancelIdleTimeout();
	ubyte[][] received;
	ws.handleReadData = (Data data) { received ~= data.toGC; };

	ws.onReadData(Data(cast(ubyte[])[0x02, 0]));
	foreach (i; 0 .. 64)
		ws.onReadData(Data(cast(ubyte[])[0x00, 0]));
	assert(ws.outBuffer.length == 0, "Empty fragments must not consume reassembly entries");

	ws.onReadData(Data(cast(ubyte[])[0x00, 1, 'a', 0x80, 0, 0x82, 0]));
	assert(received == [cast(ubyte[])['a'], cast(ubyte[])[]]);
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown, assertNotThrown;
	import ae.net.asockets : TcpConnection;

	void check(ubyte[] header, bool valid)
	{
		auto ws = new WebSocketAdapter(new TcpConnection, false, false, true,
			1.minutes, 1.minutes);
		scope(exit) (cast(TimeoutAdapter)ws.keepalive.next).cancelIdleTimeout();
		ws.handleReadData = (Data) {};
		// Only the header is sent, so a valid frame just waits for its payload.
		if (valid)
			assertNotThrown(ws.onReadData(Data(header)));
		else
			assertThrown(ws.onReadData(Data(header)));
	}

	check([0x82, 126, 0x00, 125], false); // fits in 7 bits
	check([0x82, 126, 0x00, 126], true);
	check([0x82, 127, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF], false); // fits in 16 bits
	check([0x82, 127, 0, 0, 0, 0, 0, 1, 0x00, 0x00], true);
	check([0x82, 127, 0x80, 0, 0, 0, 0, 1, 0x00, 0x00], false); // most significant bit set
}

debug(ae_unittest)
package(ae) void testMessageSize(size_t limit, const(ubyte)[] frames, string expectedMessage = null, bool deflate = false)
{
	import ae.net.asockets : TcpConnection, TcpServer, socketManager;
	import ae.sys.timing : setTimeout;

	auto server = new TcpServer;
	auto port = server.listen(0, "127.0.0.1");

	ubyte[] reply;
	server.handleAccept = (TcpConnection peer) {
		peer.handleReadData = (Data data) { reply ~= data.toGC(); };
		peer.send(Data(frames));
	};

	string received;
	string disconnectReason;
	DisconnectType disconnectType;
	auto client = new TcpConnection;
	client.handleConnect = () {
		auto ws = new WebSocketAdapter(client, false, false, true,
			1.minutes, 1.minutes, deflate, -1, false, false, limit);
		ws.handleReadData = (Data data) {
			assert(expectedMessage !is null, "Oversized message reached the application");
			received = cast(string) data.toGC().idup;
			ws.disconnect("Test complete");
		};
		ws.handleDisconnect = (string reason, DisconnectType type) {
			disconnectReason = reason;
			disconnectType = type;
			server.close();
		};
	};
	client.connect("127.0.0.1", port);

	auto watchdog = setTimeout({
		assert(false, "Timed out waiting for WebSocket message or Close");
	}, 5.seconds);
	watchdog.daemon = true;
	scope(exit) if (watchdog.isWaiting()) watchdog.cancel();
	socketManager.loop();

	if (expectedMessage is null)
	{
		assert(reply == [0x88, 0x02, 0x03, 0xF1], "Expected an unmasked Close with status 1009");
		assert(disconnectReason == "WebSocket message exceeds maxMessageSize", disconnectReason);
		assert(disconnectType == DisconnectType.requested);
	}
	else
	{
		assert(disconnectReason == "Test complete", disconnectReason);
		assert(received == expectedMessage);
	}
}

debug(ae_unittest) unittest
{
	// Each fragment fits by itself. Their combined payload exceeds the limit.
	testMessageSize(5, [0x02, 3, 'a', 'b', 'c', 0x80, 3, 'd', 'e', 'f']);
}

debug(ae_unittest) unittest
{
	testMessageSize(6, [0x02, 3, 'a', 'b', 'c', 0x80, 3, 'd', 'e', 'f'], "abcdef");
}

debug(ae_unittest) unittest
{
	// An extended length of 256 exceeds the limit without sending a payload.
	testMessageSize(255, [0x82, 126, 0x01, 0x00]);
}

debug(ae_unittest) unittest
{
	// A 64-bit length of 2^32 exceeds the limit, even with no payload bytes.
	testMessageSize(65535, [0x82, 127, 0, 0, 0, 1, 0, 0, 0, 0]);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.utils.compression : CompressionRegistryOverride, TestCodec;

	static class OfferClient : WebSocketClient
	{
		string offer;

		override void sendRequest(HttpRequest request)
		{
			request.headers["Sec-WebSocket-Extensions"] = offer;
			super.sendRequest(request);
		}
	}

	static void check(string offer, string expected)
	{
		auto isolation = CompressionRegistryOverride(true);
		compressionRegistry("raw-deflate").register("test", () => new TestCodec);

		auto server = new HttpServer;
		bool serverDeflate;
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			auto ws = accept(request, conn);
			serverDeflate = ws.deflateEnabled;
			ws.handleReadData = (Data) {};
		};
		auto port = server.listen(0, "127.0.0.1");

		bool upgraded, clientDeflate;
		string negotiatedExtension;
		auto client = new OfferClient;
		client.offer = offer;
		client.handleResponse = (HttpResponse, string error) { assert(false, error); };
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response) {
			negotiatedExtension = response.headers.get("Sec-WebSocket-Extensions", null);
			clientDeflate = ws.deflateEnabled;
			upgraded = true;
			ws.disconnect("Test complete");
			server.close();
		};
		client.upgradeRequest(new HttpRequest("http://127.0.0.1:" ~ port.to!string ~ "/"));
		socketManager.loop();
		assert(upgraded, offer);
		assert(negotiatedExtension == expected, offer);
		assert(serverDeflate == (expected !is null), offer);
		assert(clientDeflate == serverDeflate, offer);
	}

	enum deflate = "permessage-deflate";
	enum supportedWindow = deflate ~ "; server_max_window_bits=15";
	check(deflate ~ "; server_max_window_bits=14", null);
	check(supportedWindow, supportedWindow);
	check(deflate ~ `; server_max_window_bits="1\5"`, supportedWindow);
	check(deflate ~ `; server_max_window_bits="1, permessage-deflate, 5"`, null);
	check(deflate ~ `; server_max_window_bits="1\5`, null);
	check(deflate ~ `; server_max_window_bits="1\;"`, null);
	check(deflate ~ "; unknown", null);
	check(supportedWindow ~ "; server_max_window_bits=15", null);
	check(deflate ~ "; client_max_window_bits=7", null);
	check(deflate ~ "; server_no_context_takeover=1", null);
	check(deflate ~ "; server_max_window_bits=14, " ~ supportedWindow, supportedWindow);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.net.http.server : HttpServer, HttpServerConnection;
	import ae.utils.compression : CompressionRegistryOverride, TestCodec;

	static class NoOfferClient : WebSocketClient
	{
		override void sendRequest(HttpRequest request)
		{
			request.headers["Sec-WebSocket-Extensions"] = "x-other-extension";
			super.sendRequest(request);
		}
	}

	static void check(string extension, bool expected, bool withCodec = true,
		PerMessageDeflate mode = PerMessageDeflate.negotiate, bool offered = true)
	{
		auto isolation = CompressionRegistryOverride(true);
		if (withCodec)
			compressionRegistry("raw-deflate").register("test", () => new TestCodec);

		auto server = new HttpServer;
		string offer;
		server.handleRequest = (HttpRequest request, HttpServerConnection conn) {
			offer = request.headers.get("Sec-WebSocket-Extensions", null);
			auto response = new HttpResponse;
			response.status = HttpStatusCode.SwitchingProtocols;
			response.headers["Upgrade"] = "websocket";
			response.headers["Connection"] = "Upgrade";
			response.headers["Sec-WebSocket-Accept"] =
				Base64.encode(sha1Of(request.headers["Sec-WebSocket-Key"] ~ wsGUID));
			response.headers["Sec-WebSocket-Extensions"] = extension;
			auto upgrade = conn.upgrade(response);
			upgrade.conn.handleReadData = (Data) {};
		};
		auto port = server.listen(0, "127.0.0.1");

		bool upgraded;
		string failure;
		auto client = offered ? new WebSocketClient : new NoOfferClient;
		client.handleWebSocketConnect = (WebSocketAdapter ws, HttpResponse response)
		{
			assert(ws.deflateEnabled);
			upgraded = true;
			ws.disconnect("Test complete");
			server.close();
		};
		client.handleResponse = (HttpResponse response, string error)
		{
			assert(!response);
			failure = error;
			server.close();
		};
		auto request = new HttpRequest("http://127.0.0.1:" ~ port.to!string ~ "/");
		if (!withCodec || mode == PerMessageDeflate.disable)
			request.headers["Sec-WebSocket-Extensions"] = "permessage-deflate";
		client.upgradeRequest(request, mode);
		socketManager.loop();
		assert(upgraded == expected, extension);
		assert(offer == (offered ? "permessage-deflate" : "x-other-extension"), offer);
		if (!expected)
			assert(failure == "Invalid Sec-WebSocket-Extensions in WebSocket handshake response", failure);
	}

	check("permessage-deflate; client_max_window_bits=15", false);
	check("permessage-deflate; client_max_window_bits=14", false);
	check(`permessage-deflate; server_max_window_bits="1\5"`, true);
	check(`permessage-deflate; server_max_window_bits="1\5`, false);
	check(`permessage-deflate; server_max_window_bits="1\;"`, false);
	check("permessage-deflate", false, false);
	check("permessage-deflate", false, true, PerMessageDeflate.disable);
	// The server must not accept an extension the client did not offer.
	check("permessage-deflate", false, true, PerMessageDeflate.negotiate, false);
}
