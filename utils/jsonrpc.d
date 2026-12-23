/**
 * JSON-RPC 2.0 protocol implementation.
 *
 * Provides data structures and utilities for JSON-RPC 2.0 messages.
 * Supports both single requests and batch requests.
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

module ae.utils.jsonrpc;

import std.algorithm.iteration : map;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.typecons : Nullable;

import ae.utils.serialization.json;
import ae.utils.serialization.serialization : Exclude, SerializerOptions;
import ae.utils.serialization.store : SerializedObject;

alias SO = SerializedObject!(immutable(char));

// ************************************************************************

/// JSON-RPC 2.0 version string
enum JSONRPC_VERSION = "2.0";

/// Standard JSON-RPC 2.0 error codes
enum JsonRpcErrorCode : int
{
	/// Parse error - Invalid JSON was received
	parseError = -32700,

	/// Invalid Request - The JSON sent is not a valid Request object
	invalidRequest = -32600,

	/// Method not found - The method does not exist / is not available
	methodNotFound = -32601,

	/// Invalid params - Invalid method parameter(s)
	invalidParams = -32602,

	/// Internal error - Internal JSON-RPC error
	internalError = -32603,

	// -32000 to -32099 are reserved for implementation-defined server errors
}

/// Returns the default error message for a standard error code
string getDefaultErrorMessage(int code)
{
	switch (code)
	{
		case JsonRpcErrorCode.parseError: return "Parse error";
		case JsonRpcErrorCode.invalidRequest: return "Invalid Request";
		case JsonRpcErrorCode.methodNotFound: return "Method not found";
		case JsonRpcErrorCode.invalidParams: return "Invalid params";
		case JsonRpcErrorCode.internalError: return "Internal error";
		default:
			if (code >= -32099 && code <= -32000)
				return "Server error";
			return "Unknown error";
	}
}

private string orDefaultErrorMessage(string message, int code)
{
	return message.length ? message : getDefaultErrorMessage(code);
}

// ************************************************************************

/// JSON-RPC 2.0 Error object
@JSONPartial
struct JsonRpcError
{
	/// Error code
	int code;

	/// Human-readable error message
	string message;

	/// Additional error data (optional)
	@JSONOptional
	SO data;

	/// Create an error; an empty message is replaced with the default one for the code
	static JsonRpcError fromCode(int code, string message = null)
	{
		JsonRpcError err;
		err.code = code;
		err.message = orDefaultErrorMessage(message, code);
		return err;
	}

	/// Create an error with additional data
	static JsonRpcError fromCode(T)(int code, string message, T data)
	{
		JsonRpcError err;
		err.code = code;
		err.message = orDefaultErrorMessage(message, code);
		err.data = SO.from(data);
		return err;
	}
}

/// Exception representing a JSON-RPC error
class JsonRpcException : Exception
{
	JsonRpcError error;

	this(JsonRpcError error, string file = __FILE__, size_t line = __LINE__)
	{
		this.error = error;
		super(error.message, file, line);
	}

	this(int code, string message = null, string file = __FILE__, size_t line = __LINE__)
	{
		this(JsonRpcError.fromCode(code, message), file, line);
	}
}

// ************************************************************************

/// JSON-RPC 2.0 Request object
@JSONPartial
struct JsonRpcRequest
{
	/// Protocol version (always "2.0")
	string jsonrpc = JSONRPC_VERSION;

	/// Method name to invoke
	string method;

	/// Parameters - can be array (positional) or object (named)
	@JSONOptional
	SO params;

	/// Request ID - omit for notifications
	@JSONOptional
	SO id;

	/// The JSON text this message was decoded from, as received; null for a message constructed locally.
	@Exclude
	string source;

	/// Returns true if this is a notification (no response expected)
	@property bool isNotification() const
	{
		return !id;
	}

	/// Create a request with positional parameters
	/// Null strings are sent as `""`; use an empty `Nullable`, a null pointer
	/// or `SO(null)` to send null.
	static JsonRpcRequest create(T...)(string method, SO id, T params)
	{
		JsonRpcRequest req;
		req.method = method;
		req.id = id;
		static if (T.length > 0)
			req.params = SO.from([params]);
		return req;
	}

	/// Create a notification (request without id)
	static JsonRpcRequest notification(T...)(string method, T params)
	{
		JsonRpcRequest req;
		req.method = method;
		static if (T.length > 0)
			req.params = SO.from([params]);
		return req;
	}
}

/// JSON-RPC 2.0 Response object
@JSONPartial
struct JsonRpcResponse
{
	/// Protocol version (always "2.0")
	string jsonrpc = JSONRPC_VERSION;

	/// Result on success (mutually exclusive with error)
	@JSONOptional
	SO result;

	/// Error on failure (mutually exclusive with result)
	@JSONOptional
	Nullable!JsonRpcError error;

	/// Request ID this response corresponds to
	@JSONOptional
	SO id;

	/// The JSON text this message was decoded from, as received; null for a message constructed locally.
	@Exclude
	string source;

	/// Create a success response.
	/// A missing (`none`) id or result is sent as null.
	/// Null strings are sent as `""`; use an empty `Nullable`, a null pointer
	/// or `SO(null)` to send null.
	static JsonRpcResponse success(T)(SO id, T result)
	{
		static if (is(T == SO))
			if (!result)
				return success(id); // SO.from can't replay `none`
		JsonRpcResponse r;
		r.id = orNull(id);
		r.result = orNull(SO.from(result));
		return r;
	}

	/// Create a success response with a null result (for void methods)
	static JsonRpcResponse success(SO id)
	{
		JsonRpcResponse r;
		r.id = orNull(id);
		r.result = SO(null);
		return r;
	}

	/// Create an error response.
	/// An empty error message is replaced with the default one for the code,
	/// and a missing (`none`) id is sent as null.
	static JsonRpcResponse failure(SO id, JsonRpcError error)
	{
		error.message = orDefaultErrorMessage(error.message, error.code);
		JsonRpcResponse r;
		r.id = orNull(id);
		r.error = error;
		return r;
	}

	/// Create an error response with a standard error code
	static JsonRpcResponse failure(SO id, JsonRpcErrorCode code, string message = null)
	{
		return failure(id, JsonRpcError.fromCode(code, message));
	}

	/// Check if this is an error response
	@property bool isError() const
	{
		return !error.isNull;
	}

	/// Get the result deserialized to type T
	/// Throws JsonRpcException if this is an error response
	T getResult(T)()
	{
		if (isError)
			throw new JsonRpcException(error.get);
		return result.deserializeTo!T;
	}

	// Annotated, and without `SO(null)`, so as not to strip attributes from `success`
	private static SO orNull(SO value) pure nothrow @nogc
	{
		if (!value)
			value.type = SO.Type.null_;
		return value;
	}
}

// ************************************************************************

/// Result of parsing JSON-RPC message(s)
struct JsonRpcParsedRequests
{
	/// Parsed requests
	JsonRpcRequest[] requests;

	/// Whether the original message was a batch
	bool isBatch;
}

/// Parse JSON-RPC request(s) from a JSON string.
/// Handles both single requests and batch requests (arrays).
JsonRpcParsedRequests parseRequests(C)(C[] json)
{
	JsonRpcParsedRequests result;

	// Check for batch (array) vs single request
	size_t i = 0;
	while (i < json.length && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r'))
		i++;

	if (i < json.length && json[i] == '[')
	{
		result.isBatch = true;
		result.requests = json.jsonParse!(JsonRpcRequest[]);
	}
	else
	{
		result.isBatch = false;
		result.requests = [json.jsonParse!JsonRpcRequest];
	}

	return result;
}

/// Parse a single JSON-RPC request
JsonRpcRequest parseRequest(C)(C[] json)
{
	return json.jsonParse!JsonRpcRequest;
}

/// Result of parsing JSON-RPC response(s)
struct JsonRpcParsedResponses
{
	/// Parsed responses
	JsonRpcResponse[] responses;

	/// Whether the original message was a batch
	bool isBatch;
}

/// Parse JSON-RPC response(s) from a JSON string.
/// Handles both single responses and batch responses (arrays).
JsonRpcParsedResponses parseResponses(C)(C[] json)
{
	JsonRpcParsedResponses result;

	// Check for batch (array) vs single response
	size_t i = 0;
	while (i < json.length && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r'))
		i++;

	if (i < json.length && json[i] == '[')
	{
		result.isBatch = true;
		result.responses = json.jsonParse!(JsonRpcResponse[]);
	}
	else
	{
		result.isBatch = false;
		result.responses = [json.jsonParse!JsonRpcResponse];
	}

	return result;
}

/// Parse a single JSON-RPC response
JsonRpcResponse parseResponse(C)(C[] json)
{
	return json.jsonParse!JsonRpcResponse;
}

/// Format an outgoing request or response as JSON.
/// `jsonrpc` is always written as `JSONRPC_VERSION`, whatever the message holds,
/// and no string member of the envelope is written as null.
/// Payloads (`params`, `result` and error `data`) are written as they are.
/// Throws if a request has no `method`, or if a response has no `id`
/// or does not have exactly one of `result` and `error`.
string formatMessage(T)(T message) if (is(T == JsonRpcRequest) || is(T == JsonRpcResponse))
{
	static if (is(T == JsonRpcRequest))
		enforce(message.method !is null, "JSON-RPC request has no method");
	else
	{
		enforce(!!message.result != !message.error.isNull,
			"JSON-RPC response must have exactly one of result and error");
		enforce(!!message.id, "JSON-RPC response has no id");
	}
	message.jsonrpc = JSONRPC_VERSION;
	enum options = SerializerOptions(SerializerOptions.NullHandling.asEmpty); // nullStringHandling
	return message.toJson!(JsonOptions.init, options);
}

/// Format a batch of requests or responses as JSON.
/// Throws if `formatMessage` refuses any item.
string formatBatch(T)(T[] items) if (is(T == JsonRpcRequest) || is(T == JsonRpcResponse))
{
	return joinBatch(items.map!(item => formatMessage(item)).array);
}

/// Assemble a batch from already formatted messages
package(ae) string joinBatch(string[] messages)
{
	return "[" ~ messages.join(",") ~ "]";
}

// ************************************************************************

debug(ae_unittest) unittest
{
	// Test request creation and serialization
	auto req = JsonRpcRequest.create("add", SO(1), 2, 3);
	assert(req.method == "add");
	assert(!req.isNotification);
	auto json = req.toJson();
	assert(json.jsonParse!JsonRpcRequest.method == "add");

	// Test notification
	auto notif = JsonRpcRequest.notification("log", "hello");
	assert(notif.isNotification);
	assert(notif.method == "log");
}

debug(ae_unittest) unittest
{
	// Test request parsing
	auto req = `{"jsonrpc":"2.0","method":"subtract","params":[42,23],"id":1}`.parseRequest();
	assert(req.method == "subtract");
	assert(!req.isNotification);
	assert(req.params.toJson() == "[42,23]");

	// Test notification parsing
	auto notif = `{"jsonrpc":"2.0","method":"update","params":[1,2,3]}`.parseRequest();
	assert(notif.isNotification);
	assert(notif.method == "update");
}

debug(ae_unittest) unittest
{
	// Test response parsing - success
	auto resp = `{"jsonrpc":"2.0","result":19,"id":1}`.parseResponse();
	assert(!resp.isError);
	assert(resp.getResult!int == 19);

	// Test response parsing - error
	auto errResp = `{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}`.parseResponse();
	assert(errResp.isError);
	assert(errResp.error.get.code == JsonRpcErrorCode.invalidRequest);
}

debug(ae_unittest) unittest
{
	// Test batch parsing
	auto parsed = parseRequests(`[{"jsonrpc":"2.0","method":"a","id":1},{"jsonrpc":"2.0","method":"b","id":2}]`);
	assert(parsed.isBatch);
	assert(parsed.requests.length == 2);
	assert(parsed.requests[0].method == "a");
	assert(parsed.requests[1].method == "b");
}

debug(ae_unittest) unittest
{
	// Test response creation
	auto resp = JsonRpcResponse.success(SO(1), 42);
	assert(!resp.isError);
	assert(resp.result.toJson() == "42");

	auto errResp = JsonRpcResponse.failure(SO(1), JsonRpcErrorCode.methodNotFound);
	assert(errResp.isError);
	assert(errResp.error.get.code == JsonRpcErrorCode.methodNotFound);
}

debug(ae_unittest) unittest
{
	// Test error with data
	auto err = JsonRpcError.fromCode(JsonRpcErrorCode.invalidParams, "Missing required field", ["field": "name"]);
	assert(err.code == JsonRpcErrorCode.invalidParams);
	assert(err.data);
}

debug(ae_unittest) unittest
{
	// An integer code without a message gets the default message
	assert(JsonRpcError.fromCode(-32001).message == "Server error");
	assert(JsonRpcError.fromCode(5, "", 1).message == "Unknown error");
	auto exception = new JsonRpcException(-32001, null);
	assert(exception.msg == "Server error");
	assert(exception.error.message == "Server error");
}

debug(ae_unittest) unittest
{
	// The result is a snapshot of the value, not a view of its storage
	auto payload = SO(["value": SO(1)]);
	auto response = JsonRpcResponse.success(SO(1), payload);
	payload["value"] = SO(2);
	assert(response.result.toJson() == `{"value":1}`);
}

debug(ae_unittest) pure nothrow unittest
{
	// success keeps the attributes which are inferred for the value's type
	auto number = JsonRpcResponse.success(SO.init, 1);
	assert(number.id.type == SO.Type.null_);
	() @nogc { auto text = JsonRpcResponse.success(SO.init, "text"); }();
}

debug(ae_unittest) unittest
{
	auto request = jsonParse!JsonRpcRequest(`{"method":"m","source":"peer supplied"}`);
	auto response = jsonParse!JsonRpcResponse(`{"id":1,"result":0,"source":"peer supplied"}`);
	assert(request.source is null);
	assert(response.source is null);
}

debug(ae_unittest) unittest
{
	auto request = JsonRpcRequest.notification("m");
	auto response = JsonRpcResponse.success(SO(1), 0);
	request.source = response.source = "received frame";
	assert("source" !in jsonParse!SO(request.toJson()));
	assert("source" !in jsonParse!SO(response.toJson()));
}
