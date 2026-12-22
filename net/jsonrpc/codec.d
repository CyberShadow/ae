/**
 * JSON-RPC codec layer.
 *
 * Handles encoding and decoding between Data (bytes) and JSON-RPC
 * request/response structures. This is the middle layer between
 * transport/framing (IConnection) and binding (D interface wrappers).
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

module ae.net.jsonrpc.codec;

import std.exception : assumeUnique, enforce;

import ae.net.asockets : IConnection, DisconnectType;
debug(ae_unittest) import ae.net.asockets : ConnectionState;
import ae.sys.data : Data;
import ae.utils.array : asBytes;
import ae.utils.serialization.json;
import ae.utils.serialization.store : SerializedObject;
import ae.utils.jsonrpc;
import ae.utils.promise : Promise, all, resolve;
import ae.utils.text : asText;

private alias SO = SerializedObject!(immutable(char));

/// Normalize a JSON-RPC ID value to a canonical JSON string for use as
/// an associative array key. Handles differences in number formatting
/// (1 vs 1.0) and string encoding ("A" vs "\u0041").
private string normalizeJsonId(ref SO id)
{
	if (!id) return null;
	return toJson(id);
}

// ************************************************************************

/// Bidirectional JSON-RPC codec.
///
/// Wraps an IConnection and handles encoding/decoding of JSON-RPC messages.
/// Supports both client and server roles simultaneously, enabling bidirectional
/// RPC on transports like TCP or stdio.
///
/// Incoming messages are automatically distinguished by the presence of the
/// `method` field (requests) vs `result`/`error` fields (responses).
///
/// Example (server only):
/// ---
/// auto codec = new JsonRpcCodec(conn);
/// codec.handleRequest = &dispatcher.dispatch;
/// ---
///
/// Example (client only):
/// ---
/// auto codec = new JsonRpcCodec(conn);
/// codec.sendRequest(request).then((response) { ... });
/// ---
///
/// Example (bidirectional):
/// ---
/// auto codec = new JsonRpcCodec(conn);
/// codec.handleRequest = &dispatcher.dispatch;  // Handle incoming requests
/// codec.sendRequest(request);  // Send outgoing requests
/// ---
///
/// Malformed messages are answered with an error if they can only be requests,
/// i.e. there is a `handleRequest` and no request is awaiting a response.
/// Otherwise, they close the connection.
///
/// When the connection is closed (by the peer, or by the codec itself
/// due to a protocol error), all requests still awaiting a response are
/// rejected.
///
/// Received messages are parsed from a const view into an immutable
/// SerializedObject, so retained strings are copied. The request and response
/// `.source` fields retain the fresh per-message allocation.
///
/// The codec takes over the connection's `handleReadData` and
/// `handleDisconnect`. Owners that wish to be notified of disconnections
/// must set `handleDisconnect` on the codec, not on the underlying connection.
class JsonRpcCodec
{
	private IConnection conn;
	private Promise!JsonRpcResponse[string] pendingRequests;
	private uint nextId = 1;

	/// Handler for incoming requests.
	/// Returns a promise that resolves to the response.
	/// Called once per request (multiple times for batches).
	/// A handler which fails (throws, returns a rejected promise, or
	/// returns a response which `formatMessage` refuses) affects only its
	/// own request, which is answered with an error: a `JsonRpcException`
	/// sends its `error`, anything else an internal error with its message.
	/// Notifications get no response.
	Promise!JsonRpcResponse delegate(JsonRpcRequest request) handleRequest;

	/// Create a codec wrapping the given connection.
	this(IConnection conn)
	{
		this.conn = conn;
		conn.handleReadData = &onReadData;
		conn.handleDisconnect = &onDisconnect;
	}

	/// Callback setter for when the connection was closed.
	/// Called after all pending requests have been rejected.
	@property void handleDisconnect(IConnection.DisconnectHandler value) { disconnectHandler = value; }
	private IConnection.DisconnectHandler disconnectHandler;

	/// Send a request and return a promise for the response.
	/// Automatically assigns a request ID for correlation.
	/// Throws if `formatMessage` refuses the request.
	Promise!JsonRpcResponse sendRequest(JsonRpcRequest request)
	{
		request.id = SO(nextId);
		auto message = formatMessage(request); // may throw; register nothing before this
		nextId++;

		auto responsePromise = new Promise!JsonRpcResponse;
		pendingRequests[toJson(request.id)] = responsePromise;
		conn.send(Data(message.asBytes));

		return responsePromise;
	}

	/// Send a notification (no response expected).
	/// Throws if `formatMessage` refuses the request.
	void sendNotification(JsonRpcRequest request)
	{
		if (request.id)
			assert(false, "Notification must not have an ID");
		conn.send(Data(formatMessage(request).asBytes));
	}

private:
	/// The response for a request whose handler failed
	static JsonRpcResponse errorResponse(SO requestId, Exception e)
	{
		if (auto rpcException = cast(JsonRpcException) e)
			return JsonRpcResponse.failure(requestId, rpcException.error);
		return JsonRpcResponse.failure(requestId, JsonRpcErrorCode.internalError, e.msg);
	}

	Promise!JsonRpcResponse callHandler(JsonRpcRequest request)
	{
		try
			return handleRequest(request).except((Exception e) => errorResponse(request.id, e));
		catch (Exception e)
			return resolve(errorResponse(request.id, e));
	}

	/// Format a handler's response, substituting an internal error for one which can't be sent.
	static string formatResponse(SO requestId, JsonRpcResponse response)
	{
		try
			return formatMessage(response);
		catch (Exception e)
			return formatMessage(errorResponse(requestId, e));
	}

	void onDisconnect(string reason, DisconnectType type)
	{
		auto pending = pendingRequests;
		pendingRequests = null;
		foreach (promise; pending)
			promise.reject(new Exception("JSON-RPC connection closed: " ~ reason));

		if (disconnectHandler)
			disconnectHandler(reason, type);
	}

	void onReadData(Data data) nothrow
	{
		string message;
		try
			message = data.toGC.asText.assumeUnique;
		catch (Exception e)
			return doDisconnect(e.msg);

		processMessage(message);
	}

	/// Whether a malformed message can only be a bad request, to be answered with an error.
	/// While awaiting a response, it could be that response, which then would never arrive.
	bool canAnswerMalformed() const nothrow
	{
		return handleRequest !is null && pendingRequests.length == 0;
	}

	void processMessage(string message) nothrow
	{
		try
		{
			SO so;
			try
			{
				const(char)[] text = message;
				so = text.jsonParse!SO;
			}
			catch (Exception e)
			{
				if (!canAnswerMalformed)
					throw e;
				auto response = JsonRpcResponse.failure(SO(null), JsonRpcErrorCode.parseError, "Parse error: " ~ e.msg);
				conn.send(Data(formatMessage(response).asBytes));
				return;
			}

			// An empty array is not a batch, but a single invalid request
			bool isBatch = so.type == SO.Type.array && so.length > 0;

			// Peek at the first element to distinguish request from response
			SO* first = isBatch ? &so[0] : &so;
			bool has(string key) { return first.type == SO.Type.object && key in *first; }

			if (has("method") || (canAnswerMalformed && !has("result") && !has("error")))
				processRequests(so, isBatch, message);
			else
				processResponse(so, message);
		}
		catch (Exception e)
			return doDisconnect("Malformed message: " ~ e.msg);
	}

	void processRequests(ref SO so, bool isBatch, string message) nothrow
	{
		try
		{
			if (handleRequest is null)
				return;

			JsonRpcRequest[] requests;
			Promise!JsonRpcResponse[] responsePromises;

			void processRequest(ref SO so, string source)
			{
				JsonRpcRequest request;
				try
				{
					request = so.deserializeTo!JsonRpcRequest;
					enforce(request.method !is null, "No method");
				}
				catch (Exception e)
				{
					// Always answered: without a valid request, a missing id doesn't mean a notification
					JsonRpcRequest invalid;
					invalid.id = so.type == SO.Type.object && "id" in so ? so["id"] : SO(null);
					requests ~= invalid;
					responsePromises ~= resolve(JsonRpcResponse.failure(invalid.id,
						JsonRpcErrorCode.invalidRequest, "Invalid Request: " ~ e.msg));
					return;
				}
				request.source = source;
				requests ~= request;
				responsePromises ~= callHandler(request);
			}

			if (isBatch)
			{
				auto fragments = message.jsonParse!(JSONFragment[]);
				foreach (i; 0 .. so.length)
					processRequest(so[i], fragments[i].json);
			}
			else
				processRequest(so, message);

			// Wait for all responses, then send
			all(responsePromises).then((JsonRpcResponse[] responses) {
				// Notifications get no response
				string[] messages;
				foreach (i, response; responses)
					if (!requests[i].isNotification)
						messages ~= formatResponse(requests[i].id, response);

				if (messages.length > 0)
				{
					string responseJson;
					if (isBatch)
						responseJson = joinBatch(messages);
					else
					{
						assert(messages.length == 1);
						responseJson = messages[0];
					}
					conn.send(Data(responseJson.asBytes));
				}
			});
		}
		catch (Exception e)
			assert(false, "Unexpected exception in processRequests: " ~ e.msg);
	}

	void processResponse(ref SO so, string message)
	{
		auto response = so.deserializeTo!JsonRpcResponse;
		response.source = message;

		if (!response.id || response.id.type == SO.Type.null_)
		{
			// Response with a null or missing ID indicates peer couldn't parse request
			string reason = "Peer error without request ID";
			if (response.isError)
				reason = response.error.get.message;
			return doDisconnect(reason);
		}

		auto idKey = normalizeJsonId(response.id);

		if (auto pending = idKey in pendingRequests)
		{
			pending.fulfill(response);
			pendingRequests.remove(idKey);
		}
		else
			return doDisconnect("Unexpected response ID: " ~ toJson(response.id));
	}

	void doDisconnect(string reason) nothrow
	{
		try
			conn.disconnect(reason, DisconnectType.error);
		catch (Exception e)
			assert(false, e.msg);
	}
}

debug(ae_unittest) private class MockConnection : IConnection
{
	ReadDataHandler readHandler;
	DisconnectHandler disconnectHandler;
	string disconnectReason;
	bool disconnected;
	string[] sent;

	@property ConnectionState state() { return ConnectionState.connected; }

	void send(scope Data[] data, int priority = DEFAULT_PRIORITY)
	{
		string message;
		foreach (datum; data)
			message ~= datum.toGC.asText;
		sent ~= message;
	}
	alias send = IConnection.send;

	void disconnect(string reason = defaultDisconnectReason, DisconnectType type = DisconnectType.requested)
	{
		disconnected = true;
		disconnectReason = reason;
		disconnectHandler(reason, type);
	}
	@property void handleConnect(ConnectHandler value) {}
	@property void handleReadData(ReadDataHandler value) { readHandler = value; }
	@property void handleDisconnect(DisconnectHandler value) { disconnectHandler = value; }
	@property void handleBufferFlushed(BufferFlushedHandler value) {}
}

debug(ae_unittest) unittest
{
	import ae.utils.promise : resolve;

	// A peer may add members to the request object as its protocol
	// evolves. JSON-RPC 2.0 specifies the member set but does not oblige
	// implementations to reject extra members, and a codec that fails on
	// them cannot interoperate across peer versions.
	string[] dispatched;
	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = (JsonRpcRequest request) {
		dispatched ~= request.method;
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	// Unknown top-level member, and no "jsonrpc" member at all.
	conn.readHandler(Data(
		`{"method":"peer/notify","params":{},"emittedAtMs":1}`.asBytes));
	assert(dispatched == ["peer/notify"], dispatched.length ? dispatched[0] : "(none)");
	assert(!conn.disconnected, conn.disconnectReason);

	// Same, in a batch.
	dispatched = null;
	conn.readHandler(Data(
		`[{"method":"a","extra":1},{"method":"b","extra":2}]`.asBytes));
	assert(dispatched == ["a", "b"]);
	assert(!conn.disconnected, conn.disconnectReason);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;

	static JsonRpcRequest makeRequest() { JsonRpcRequest r; r.method = "m"; return r; }

	// Peer disconnect: answered requests keep their response, the rest are rejected.
	{
		auto conn = new MockConnection;
		auto codec = new JsonRpcCodec(conn);
		string ownerReason;
		DisconnectType ownerType;
		codec.handleDisconnect = (string reason, DisconnectType type) { ownerReason = reason; ownerType = type; };

		bool answered, rejected;
		string rejectMessage;
		codec.sendRequest(makeRequest()).then((JsonRpcResponse r) { answered = true; });
		codec.sendRequest(makeRequest()).then((JsonRpcResponse r) { assert(false); },
			(Exception e) { rejected = true; rejectMessage = e.msg; });

		conn.readHandler(Data(`{"jsonrpc":"2.0","id":1,"result":0}`.asBytes));
		conn.disconnectHandler("peer went away", DisconnectType.error);

		socketManager.loop();
		assert(answered);
		assert(rejected);
		import std.algorithm.searching : canFind;
		assert(rejectMessage.canFind("peer went away"), rejectMessage);
		assert(ownerReason == "peer went away");
		assert(ownerType == DisconnectType.error);
	}

	// Codec-initiated disconnect (unexpected response ID) rejects pending requests.
	{
		auto conn = new MockConnection;
		auto codec = new JsonRpcCodec(conn);
		bool rejected;
		string rejectMessage;
		codec.sendRequest(makeRequest()).then((JsonRpcResponse r) { assert(false); },
			(Exception e) { rejected = true; rejectMessage = e.msg; });

		conn.readHandler(Data(`{"jsonrpc":"2.0","id":99,"result":0}`.asBytes));

		socketManager.loop();
		assert(rejected);
		import std.algorithm.searching : canFind;
		assert(rejectMessage.canFind("Unexpected response ID"), rejectMessage);
	}
}

/// Convenience alias for server-only usage.
alias JsonRpcServerCodec = JsonRpcCodec;

/// Convenience alias for client-only usage.
alias JsonRpcClientCodec = JsonRpcCodec;

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	string[] sources;
	codec.handleRequest = (JsonRpcRequest request) {
		sources ~= request.source;
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	enum line = `  { "method" : "peer/notify", "params" : {}, "emittedAtMs":1 }  `;
	conn.readHandler(Data(line.asBytes));
	socketManager.loop();
	assert(sources == [line]);

	sources = null;
	enum first = `{ "method" : "a", "extra" : [1,  2] }`;
	enum second = `{"method":"b","params":["\u0061"]}`;
	enum batch = "[  " ~ first ~ "  ,  " ~ second ~ "  ]";
	conn.readHandler(Data(batch.asBytes));
	socketManager.loop();
	assert(sources == [first, second]);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	JsonRpcRequest request;
	request.method = "m";
	string source;
	codec.sendRequest(request).then((JsonRpcResponse response) { source = response.source; });

	enum line = `  { "jsonrpc" : "2.0", "id" : 1, "result" : [1,  2] }  `;
	conn.readHandler(Data(line.asBytes));
	socketManager.loop();
	assert(source == line);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	auto message = `  {"method":"lookup","params":["hello"],"id":"request-1"}  `.idup;
	auto messageBlock = GC.addrOf(message.ptr);
	assert(messageBlock !is null);

	bool dispatched;
	codec.handleRequest = (JsonRpcRequest request) {
		dispatched = true;
		assert(request.source is message);
		auto param = request.params[0].deserializeTo!string;
		auto id = request.id.deserializeTo!string;
		assert(param == "hello" && id == "request-1");
		assert(GC.addrOf(request.method.ptr) !is messageBlock);
		assert(GC.addrOf(param.ptr) !is messageBlock);
		assert(GC.addrOf(id.ptr) !is messageBlock);
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	codec.processMessage(message);
	socketManager.loop();
	assert(dispatched);
	assert(!conn.disconnected, conn.disconnectReason);
}

debug(ae_unittest) unittest
{
	import core.memory : GC;
	import ae.net.asockets : socketManager;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	auto message = `  {"jsonrpc":"2.0","id":"request-1","result":"hello"}  `.idup;
	auto messageBlock = GC.addrOf(message.ptr);
	assert(messageBlock !is null);

	auto pending = new Promise!JsonRpcResponse;
	codec.pendingRequests[`"request-1"`] = pending;
	bool fulfilled;
	pending.then((JsonRpcResponse response) {
		fulfilled = true;
		assert(response.source is message);
		auto result = response.result.deserializeTo!string;
		auto id = response.id.deserializeTo!string;
		assert(result == "hello" && id == "request-1");
		assert(GC.addrOf(result.ptr) !is messageBlock);
		assert(GC.addrOf(id.ptr) !is messageBlock);
	});

	codec.processMessage(message);
	socketManager.loop();
	assert(fulfilled);
	assert(!conn.disconnected, conn.disconnectReason);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	string param;
	bool dispatched;
	codec.handleRequest = (JsonRpcRequest request)
	{
		dispatched = true;
		param = request.params["s"].deserializeTo!string;
		return resolve(JsonRpcResponse.success(request.id, 0));
	};
	conn.readHandler(Data(`{"method":"m","params":{"s":""}}`.asBytes));
	socketManager.loop();
	assert(dispatched && !conn.disconnected, conn.disconnectReason);
	assert(param !is null && param.length == 0, "JSON-RPC lost empty param");
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.net.jsonrpc.binding : jsonRpcDispatcher;
	import ae.utils.promise : reject;

	interface Api
	{
		Promise!int thrown();
		Promise!int rejected();
		Promise!int direct();
		Promise!int relayed();
	}

	static class Impl : Api
	{
		Promise!int thrown() { throw new JsonRpcException(-32001, null); }
		Promise!int rejected() { return reject!int(cast(Exception) new JsonRpcException(JsonRpcError(-32002))); }
		Promise!int direct() { throw new JsonRpcException(JsonRpcError(5)); }
		Promise!int relayed()
		{
			auto peer = parseResponse(`{"id":1,"error":{"code":-32700,"message":null}}`);
			throw new JsonRpcException(peer.error.get);
		}
	}

	auto dispatcher = jsonRpcDispatcher!Api(new Impl);
	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = &dispatcher.dispatch;

	foreach (method; ["thrown", "rejected", "direct", "relayed"])
	{
		conn.readHandler(Data((`{"jsonrpc":"2.0","method":"` ~ method ~ `","id":1}`).asBytes));
		socketManager.loop();
	}
	assert(conn.sent == [
		`{"jsonrpc":"2.0","error":{"code":-32001,"message":"Server error"},"id":1}`,
		`{"jsonrpc":"2.0","error":{"code":-32002,"message":"Server error"},"id":1}`,
		`{"jsonrpc":"2.0","error":{"code":5,"message":"Unknown error"},"id":1}`,
		`{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":1}`,
	], conn.sent.toJson());

	conn.sent = null;
	conn.readHandler(Data((`[{"jsonrpc":"2.0","method":"thrown","id":1},`
		~ `{"jsonrpc":"2.0","method":"rejected","id":2},`
		~ `{"jsonrpc":"2.0","method":"direct","id":3},`
		~ `{"jsonrpc":"2.0","method":"relayed","id":4}]`).asBytes));
	socketManager.loop();
	assert(conn.sent == [
		`[{"jsonrpc":"2.0","error":{"code":-32001,"message":"Server error"},"id":1},`
		~ `{"jsonrpc":"2.0","error":{"code":-32002,"message":"Server error"},"id":2},`
		~ `{"jsonrpc":"2.0","error":{"code":5,"message":"Unknown error"},"id":3},`
		~ `{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":4}]`,
	], conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import std.array : join;
	import std.typecons : tuple;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = (JsonRpcRequest request) {
		switch (request.method)
		{
			case "emptyTuple": return resolve(JsonRpcResponse.success(request.id, tuple()));
			case "noResult": return resolve(JsonRpcResponse.success(request.id, SO.init));
			case "successNoId": return resolve(JsonRpcResponse.success(SO.init, 1));
			case "voidNoId": return resolve(JsonRpcResponse.success(SO.init));
			case "failureNoId": return resolve(JsonRpcResponse.failure(SO.init, JsonRpcErrorCode.parseError));
			default: assert(false);
		}
	};

	static immutable methods = ["emptyTuple", "noResult", "successNoId", "voidNoId", "failureNoId"];
	static immutable expected = [
		`{"jsonrpc":"2.0","result":null,"id":1}`,
		`{"jsonrpc":"2.0","result":null,"id":1}`,
		`{"jsonrpc":"2.0","result":1,"id":null}`,
		`{"jsonrpc":"2.0","result":null,"id":null}`,
		`{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":null}`,
	];

	string[] batch;
	foreach (i, method; methods)
	{
		auto request = `{"jsonrpc":"2.0","method":"` ~ method ~ `","id":1}`;
		batch ~= request;
		conn.sent = null;
		conn.readHandler(Data(request.asBytes));
		socketManager.loop();
		assert(conn.sent == [expected[i]], conn.sent.toJson());
	}

	conn.sent = null;
	conn.readHandler(Data(("[" ~ batch.join(",") ~ "]").asBytes));
	socketManager.loop();
	assert(conn.sent == ["[" ~ expected.join(",") ~ "]"], conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import std.typecons : Nullable;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	static struct Payload { string s; Nullable!string n; }

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);

	// Relayed requests are sent as JSON-RPC 2.0; nulls in payloads stay null
	codec.sendRequest(parseRequest(`{"jsonrpc":"1.0","method":"m","params":[null,{"s":null}],"id":7}`));
	codec.sendNotification(parseRequest(`{"jsonrpc":null,"method":"n"}`));
	assert(conn.sent == [
		`{"jsonrpc":"2.0","method":"m","params":[null,{"s":null}],"id":1}`,
		`{"jsonrpc":"2.0","method":"n"}`,
	], conn.sent.toJson());

	auto batch = [parseRequest(`{"jsonrpc":"1.0","method":"a"}`), parseRequest(`{"jsonrpc":null,"method":"b"}`)];
	assert(formatBatch(batch) == `[{"jsonrpc":"2.0","method":"a"},{"jsonrpc":"2.0","method":"b"}]`,
		formatBatch(batch));

	// So are relayed and constructed responses
	codec.handleRequest = (JsonRpcRequest request) {
		if (request.method == "relay")
		{
			auto response = parseResponse(
				`{"jsonrpc":null,"error":{"code":1,"message":null,"data":{"d":null}},"id":9}`);
			response.id = request.id;
			return resolve(response);
		}
		return resolve(JsonRpcResponse.success(request.id, Payload()));
	};
	enum relay = `{"jsonrpc":"2.0","method":"relay","id":1}`;
	enum payload = `{"jsonrpc":"2.0","method":"payload","id":2}`;
	enum relayed = `{"jsonrpc":"2.0","error":{"code":1,"message":"","data":{"d":null}},"id":1}`;
	enum constructed = `{"jsonrpc":"2.0","result":{"s":null,"n":null},"id":2}`;

	conn.sent = null;
	conn.readHandler(Data(relay.asBytes));
	socketManager.loop();
	conn.readHandler(Data(payload.asBytes));
	socketManager.loop();
	conn.readHandler(Data(("[" ~ relay ~ "," ~ payload ~ "]").asBytes));
	socketManager.loop();
	assert(conn.sent == [relayed, constructed, "[" ~ relayed ~ "," ~ constructed ~ "]"], conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = (JsonRpcRequest request) {
		if (request.method == "throw")
			throw new Exception("boom");
		if (request.method == "throwRpc")
			throw new JsonRpcException(-32001, "custom");
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	void receive(string message)
	{
		conn.sent = null;
		conn.readHandler(Data(message.asBytes));
		socketManager.loop();
	}

	enum thrown = `{"jsonrpc":"2.0","error":{"code":-32603,"message":"boom"},"id":1}`;
	enum thrownRpc = `{"jsonrpc":"2.0","error":{"code":-32001,"message":"custom"},"id":2}`;
	enum good = `{"jsonrpc":"2.0","result":0,"id":3}`;

	receive(`{"jsonrpc":"2.0","method":"throw","id":1}`);
	assert(conn.sent == [thrown], conn.sent.toJson());
	receive(`{"jsonrpc":"2.0","method":"throwRpc","id":2}`);
	assert(conn.sent == [thrownRpc], conn.sent.toJson());
	receive(`[{"jsonrpc":"2.0","method":"throw","id":1},`
		~ `{"jsonrpc":"2.0","method":"throwRpc","id":2},`
		~ `{"jsonrpc":"2.0","method":"good","id":3}]`);
	assert(conn.sent == ["[" ~ thrown ~ "," ~ thrownRpc ~ "," ~ good ~ "]"], conn.sent.toJson());

	receive(`{"jsonrpc":"2.0","method":"throw"}`);
	assert(conn.sent.length == 0, conn.sent.toJson());
	receive(`[{"jsonrpc":"2.0","method":"throwRpc"}]`);
	assert(conn.sent.length == 0, conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : reject, resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = (JsonRpcRequest request) {
		if (request.method == "reject")
			return reject!JsonRpcResponse(new Exception("boom"));
		if (request.method == "rejectRpc")
			return reject!JsonRpcResponse(cast(Exception) new JsonRpcException(-32001, "custom"));
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	void receive(string message)
	{
		conn.sent = null;
		conn.readHandler(Data(message.asBytes));
		socketManager.loop();
	}

	enum rejected = `{"jsonrpc":"2.0","error":{"code":-32603,"message":"boom"},"id":1}`;
	enum rejectedRpc = `{"jsonrpc":"2.0","error":{"code":-32001,"message":"custom"},"id":2}`;
	enum good = `{"jsonrpc":"2.0","result":0,"id":3}`;

	receive(`{"jsonrpc":"2.0","method":"reject","id":1}`);
	assert(conn.sent == [rejected], conn.sent.toJson());
	receive(`{"jsonrpc":"2.0","method":"rejectRpc","id":2}`);
	assert(conn.sent == [rejectedRpc], conn.sent.toJson());
	receive(`[{"jsonrpc":"2.0","method":"reject","id":1},`
		~ `{"jsonrpc":"2.0","method":"rejectRpc","id":2},`
		~ `{"jsonrpc":"2.0","method":"good","id":3}]`);
	assert(conn.sent == ["[" ~ rejected ~ "," ~ rejectedRpc ~ "," ~ good ~ "]"], conn.sent.toJson());

	receive(`{"jsonrpc":"2.0","method":"reject"}`);
	assert(conn.sent.length == 0, conn.sent.toJson());
	receive(`[{"jsonrpc":"2.0","method":"rejectRpc"}]`);
	assert(conn.sent.length == 0, conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);

	// A request without a method is not sent, and leaves nothing pending
	auto request = parseRequest(`{"jsonrpc":"2.0","method":null,"id":7}`);
	assertThrown(codec.sendRequest(request));
	assert(codec.pendingRequests.length == 0);
	request.id = SO.init;
	assertThrown(codec.sendNotification(request));
	assertThrown(formatBatch([request]));
	assert(conn.sent.length == 0, conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import std.array : join;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	codec.handleRequest = (JsonRpcRequest request) {
		auto response = JsonRpcResponse.success(request.id, 0);
		switch (request.method)
		{
			case "good": break;
			case "both": response.error = JsonRpcError(1, "x"); break;
			case "neither": response.result = SO.init; break;
			case "noId": response.id = SO.init; break;
			case "init": response = JsonRpcResponse.init; break;
			default: assert(false);
		}
		return resolve(response);
	};

	enum good = `{"jsonrpc":"2.0","result":0,"id":1}`;
	enum notOne = `"error":{"code":-32603,"message":"JSON-RPC response must have exactly one of result and error"}`;
	static immutable methods = ["both", "neither", "noId", "init"];
	static immutable expected = [
		`{"jsonrpc":"2.0",` ~ notOne ~ `,"id":2}`,
		`{"jsonrpc":"2.0",` ~ notOne ~ `,"id":3}`,
		`{"jsonrpc":"2.0","error":{"code":-32603,"message":"JSON-RPC response has no id"},"id":4}`,
		`{"jsonrpc":"2.0",` ~ notOne ~ `,"id":5}`,
	];

	string[] batch = [`{"jsonrpc":"2.0","method":"good","id":1}`];
	foreach (i, method; methods)
	{
		auto request = `{"jsonrpc":"2.0","method":"` ~ method ~ `","id":` ~ toJson(i + 2) ~ `}`;
		batch ~= request;
		conn.sent = null;
		conn.readHandler(Data(request.asBytes));
		socketManager.loop();
		assert(conn.sent == [expected[i]], conn.sent.toJson());
	}

	// In a batch, only the bad responses are replaced
	conn.sent = null;
	conn.readHandler(Data(("[" ~ batch.join(",") ~ "]").asBytes));
	socketManager.loop();
	assert(conn.sent == ["[" ~ good ~ "," ~ expected.join(",") ~ "]"], conn.sent.toJson());

	// Notifications get no response, even from a handler returning an invalid one
	conn.sent = null;
	conn.readHandler(Data(`{"jsonrpc":"2.0","method":"init"}`.asBytes));
	socketManager.loop();
	conn.readHandler(Data(`[{"jsonrpc":"2.0","method":"init"}]`.asBytes));
	socketManager.loop();
	assert(conn.sent.length == 0, conn.sent.toJson());
}

debug(ae_unittest) unittest
{
	import std.array : join;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	// Invalid requests are answered, and don't reach the handler
	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	string[] dispatched;
	codec.handleRequest = (JsonRpcRequest request) {
		dispatched ~= request.method;
		return resolve(JsonRpcResponse.success(request.id, 0));
	};

	static string invalid(string reason, string id)
	{
		return `{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request: ` ~ reason ~ `"},"id":` ~ id ~ `}`;
	}

	static immutable requests = [
		`{"jsonrpc":"2.0","method":1,"id":1}`,
		`{"jsonrpc":"2.0","method":{"a":[]},"id":"x"}`,
		`{"jsonrpc":"2.0","method":1,"params":"bar"}`,
		`{"jsonrpc":2,"method":"m","id":2}`,
		`{"jsonrpc":"2.0","method":null,"id":4}`,
		`{"jsonrpc":"2.0","method":null}`,
	];
	static immutable numeric = "Can't parse string from numeric";
	static immutable string[] expected = [
		invalid(numeric, "1"),
		invalid("Can't parse string from object", `"x"`),
		invalid(numeric, "null"),
		invalid(numeric, "2"),
		invalid("No method", "4"),
		invalid("No method", "null"),
	];

	foreach (i, request; requests)
	{
		conn.sent = null;
		conn.readHandler(Data(request.asBytes));
		socketManager.loop();
		assert(conn.sent == [expected[i]], conn.sent.toJson());
	}
	assert(dispatched.length == 0);

	// In a batch, the valid requests are still dispatched
	conn.sent = null;
	conn.readHandler(Data(("[" ~ requests.join(",")
		~ `,{"jsonrpc":"2.0","method":"good","id":3},{"jsonrpc":"2.0","method":"notify"},7]`).asBytes));
	socketManager.loop();
	assert(dispatched == ["good", "notify"]);
	assert(conn.sent == ["[" ~ expected.join(",") ~ `,{"jsonrpc":"2.0","result":0,"id":3},`
		~ invalid("Can't parse JsonRpcRequest from numeric", "null") ~ "]"], conn.sent.toJson());
	assert(!conn.disconnected, conn.disconnectReason);
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;

	// A peer which couldn't parse a request sends its error with a null id
	auto conn = new MockConnection;
	auto codec = new JsonRpcCodec(conn);
	conn.readHandler(Data(`{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":null}`.asBytes));
	assert(conn.disconnected && conn.disconnectReason.canFind("Parse error"), conn.disconnectReason);
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;

	static immutable malformed = [`{bad`, ``, `[]`, `1`, `{}`, `[1]`, `[1,{"method":"good","id":3}]`];
	enum error = `{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request: `;
	enum noId = `"},"id":null}`;
	enum numeric = error ~ "Can't parse JsonRpcRequest from numeric" ~ noId;

	Promise!JsonRpcResponse handler(JsonRpcRequest request)
	{
		assert(request.method == "good");
		return resolve(JsonRpcResponse.success(request.id, 0));
	}

	// A server answers malformed messages, and keeps the connection
	{
		auto conn = new MockConnection;
		auto codec = new JsonRpcCodec(conn);
		codec.handleRequest = &handler;
		foreach (message; malformed)
		{
			conn.readHandler(Data(message.asBytes));
			socketManager.loop();
		}
		assert(!conn.disconnected, conn.disconnectReason);
		assert(conn.sent.length == malformed.length, conn.sent.toJson());
		foreach (sent; conn.sent[0 .. 2])
		{
			auto response = parseResponse(sent);
			assert(response.error.get.code == JsonRpcErrorCode.parseError, sent);
			assert(response.id.type == SO.Type.null_, sent);
		}
		assert(conn.sent[2 .. $] == [
			error ~ "Can't parse JsonRpcRequest from array" ~ noId,
			numeric,
			error ~ "No method" ~ noId,
			"[" ~ numeric ~ "]",
			"[" ~ numeric ~ `,{"jsonrpc":"2.0","result":0,"id":3}]`,
		], conn.sent.toJson());

		// Responses are never answered
		conn.sent = null;
		conn.readHandler(Data(`[{"jsonrpc":"2.0","result":0,"id":1}]`.asBytes));
		assert(conn.disconnected && conn.sent.length == 0, conn.sent.toJson());
	}

	// When it could be an awaited response, the connection is closed
	foreach (message; malformed)
	{
		auto conn = new MockConnection;
		auto codec = new JsonRpcCodec(conn);
		codec.handleRequest = &handler;
		JsonRpcRequest request;
		request.method = "m";
		bool rejected;
		codec.sendRequest(request).then((JsonRpcResponse r) { assert(false); }, (Exception e) { rejected = true; });
		conn.sent = null;
		conn.readHandler(Data(message.asBytes));
		socketManager.loop();
		assert(conn.disconnected && rejected, message);
		assert(conn.sent.length == 0, conn.sent.toJson());
	}
}
