/**
 * Concepts shared between HTTP clients and servers.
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
 *   Simon Arlott
 */

module ae.net.http.common;

import core.time;

import std.algorithm;
import std.array;
import std.base64;
import std.string;
import std.conv;
import std.ascii;
import std.exception;
import std.datetime;
import std.typecons : Nullable, tuple;

import ae.net.asockets : ConnectionAdapter, ConnectionState, DisconnectType, IConnection;
import ae.net.ietf.headers;
import ae.sys.data;
import ae.sys.dataset;
import ae.utils.array : amap, afilter, auniq, asBytes, asSlice, as;
import ae.utils.compression;
import ae.utils.text;
import ae.utils.time;

/// Maps a lower-case HTTP content-coding token to a compression format.
struct HttpContentCoding
{
	string token; /// HTTP content-coding token.
	string format; /// Registered compression format.
	bool advertise; /// Whether HttpClient advertises this token.
}

/// Standard compression codings in Accept-Encoding preference order.
static immutable HttpContentCoding[] standardHttpContentCodings = [
	HttpContentCoding("gzip", "gzip", true),
	HttpContentCoding("deflate", "zlib", true),
	HttpContentCoding("br", "br", true),
	HttpContentCoding("zstd", "zstd", true),
	HttpContentCoding("compress", "compress", true),
	HttpContentCoding("x-gzip", "gzip", false),
	HttpContentCoding("x-compress", "compress", false),
];

private HttpContentCoding[] extraHttpContentCodings;

private const(HttpContentCoding)* findHttpContentCoding(string token)
{
	foreach (ref coding; standardHttpContentCodings)
		if (token.icmp(coding.token) == 0)
			return &coding;
	foreach (ref coding; extraHttpContentCodings)
		if (token.icmp(coding.token) == 0)
			return &coding;
	return null;
}

/// Register a content coding from a module constructor. Identical mappings
/// are allowed and conflicting mappings throw. Callers are responsible for
/// the semantics of any excluded or non-standard coding they register.
void registerHttpContentCoding(string token, string format, bool advertise = true)
{
	if (auto coding = findHttpContentCoding(token))
		enforce(coding.format == format && coding.advertise == advertise,
			"Conflicting HTTP content coding mapping for \"%s\"".format(token));
	else
		extraHttpContentCodings ~= HttpContentCoding(token.toLower(), format, advertise);
}

/// Advertised tokens whose formats have registered implementations.
package(ae.net.http) string[] availableContentCodings()
{
	string[] tokens;
	foreach (table; [standardHttpContentCodings, extraHttpContentCodings])
		foreach (ref coding; table)
			if (coding.advertise && !compressionRegistry(coding.format).empty)
				tokens ~= coding.token;
	return tokens;
}

/// Base HTTP message class
private abstract class HttpMessage
{
public:
	string protocol = "http";
	string protocolVersion = "1.0";
	Headers headers;
	DataVec data;
	SysTime creationTime;

	this()
	{
		creationTime = Clock.currTime();
	}

	@property Duration age()
	{
		return Clock.currTime() - creationTime;
	}

	/// For `dup`.
	protected void copyTo(typeof(this) other)
	{
		other.protocol = protocol;
		other.protocolVersion = protocolVersion;
		other.headers = headers.dup;
		other.data = data.dup;
		other.creationTime = creationTime;
	}
}

// TODO: Separate this from an URL type

/// HTTP request class
class HttpRequest : HttpMessage
{
public:
	/// HTTP method, e.g., "GET".
	string method = "GET";

	/// If this request is going through a HTTP proxy server, this
	/// should be set to its address.
	string proxy;

	this()
	{
	} ///

	this(string url)
	{
		this.resource = url;
	} ///

	/// For `dup`.
	protected void copyTo(typeof(this) other)
	{
		super.copyTo(other);
		other.method = method;
		other.proxy = proxy;
		other._resource = _resource;
		other._port = _port;
	}
	alias copyTo = typeof(super).copyTo;

	final typeof(this) dup()
	{
		auto result = new typeof(this);
		copyTo(result);
		return result;
	} ///

	/// Resource part of URL (everything after the hostname)
	@property string resource() const pure nothrow @nogc
	{
		return _resource;
	}

	/// Set the resource part of the URL, or the entire URL.
	/// Setting the resource to a full URL will fill in the Host header, as well.
	@property void resource(string value) pure
	{
		_resource = value;

		// applies to both Client/Server as some clients put a full URL in the GET line instead of using a "Host" header
		string protocol;
		if (_resource.asciiStartsWith("http://"))
			protocol = "http";
		else
		if (_resource.asciiStartsWith("https://"))
			protocol = "https";

		if (protocol)
		{
			this.protocol = protocol;

			value = value[protocol.length+3..$];
			auto pathstart = value.indexOf('/');
			string _host;
			if (pathstart == -1)
			{
				_host = value;
				_resource = "/";
			}
			else
			{
				_host = value[0..pathstart];
				_resource = value[pathstart..$];
			}

			auto authEnd = _host.indexOf('@');
			if (authEnd != -1)
			{
				// Assume HTTP Basic auth
				import ae.utils.array : asBytes;
				headers["Authorization"] = "Basic " ~ Base64.encode(_host[0 .. authEnd].asBytes).assumeUnique;
				_host = _host[authEnd + 1 .. $];
			}

			auto portstart = _host.indexOf(':');
			if (portstart != -1)
			{
				port = to!ushort(_host[portstart+1..$]);
				_host = _host[0..portstart];
			}
			host = _host;
		}
	}

	/// The hostname, without the port number
	@property string host() const pure nothrow @nogc
	{
		string _host = headers.get("Host", null);
		// auto colon = _host.lastIndexOf(':'); // https://issues.dlang.org/show_bug.cgi?id=24008
		sizediff_t colon = -1; foreach_reverse (i, c; _host) if (c == ':') { colon = i; break; }
		return colon < 0 ? _host : _host[0 .. colon];
	}

	/// Sets the hostname (and the `"Host"` header).
	/// Must not include a port number.
	/// Does not change the previously-set port number.
	@property void host(string _host) pure
	{
		auto _port = this.port;
		headers["Host"] = _port==protocolDefaultPort ? _host : _host ~ ":" ~ text(_port);
	}

	/// Retrieves the default port number for the currently set `protocol`.
	@property ushort protocolDefaultPort() const pure
	{
		switch (protocol)
		{
			case "http":
				return 80;
			case "https":
				return 443;
			default:
				throw new Exception("Unknown protocol: " ~ protocol);
		}
	}

	/// Port number, from `"Host"` header.
	/// Defaults to `protocolDefaultPort`.
	@property ushort port() const pure
	{
		if ("Host" in headers)
		{
			string _host = headers["Host"];
			auto colon = _host.lastIndexOf(":");
			return colon<0 ? protocolDefaultPort : to!ushort(_host[colon+1..$]);
		}
		else
			return _port ? _port : protocolDefaultPort;
	}

	/// Sets the port number.
	/// If it is equal to `protocolDefaultPort`, then it is not
	/// included in the `"Host"` header.
	@property void port(ushort _port) pure
	{
		if ("Host" in headers)
		{
			if (_port == protocolDefaultPort)
				headers["Host"] = this.host;
			else
				headers["Host"] = this.host ~ ":" ~ text(_port);
		}
		else
			this._port = _port;
	}

	/// Path part of request (until the `'?'`).
	@property string path() const pure nothrow @nogc
	{
		auto p = resource.indexOf('?');
		if (p >= 0)
			return resource[0..p];
		else
			return resource;
	}

	/// Query string part of request (atfer the `'?'`).
	@property string queryString() const pure nothrow @nogc
	{
		auto p = resource.indexOf('?');
		if (p >= 0)
			return resource[p+1..$];
		else
			return null;
	}

	/// ditto
	@property void queryString(string value) pure
	{
		auto p = resource.indexOf('?');
		if (p >= 0)
			resource = resource[0..p];
		if (value)
			resource = resource ~ '?' ~ value;
	}

	/// The query string parameters.
	@property UrlParameters urlParameters()
	{
		return decodeUrlParameters(queryString);
	}

	/// ditto
	@property void urlParameters(UrlParameters parameters)
	{
		queryString = encodeUrlParameters(parameters);
	}

	/// URL without resource (protocol, host and port).
	@property string root()
	{
		return protocol ~ "://" ~ host ~ (port==protocolDefaultPort ? null : ":" ~ to!string(port));
	}

	/// Full URL.
	@property string url()
	{
		return root ~ resource;
	}

	/// Full URL without query parameters or fragment.
	@property string baseURL()
	{
		return root ~ resource.findSplit("?")[0];
	}

	/// The hostname part of the proxy address, if any.
	@property string proxyHost()
	{
		auto portstart = proxy.indexOf(':');
		if (portstart != -1)
			return proxy[0..portstart];
		return proxy;
	}

	/// The port number of the proxy address if it specified, otherwise `80`.
	@property ushort proxyPort()
	{
		auto portstart = proxy.indexOf(':');
		if (portstart != -1)
			return to!ushort(proxy[portstart+1..$]);
		return 80;
	}

	/// Parse the first line in a HTTP request ("METHOD /resource HTTP/1.x").
	void parseRequestLine(string reqLine)
	{
		enforce(reqLine.length > 10, "Request line too short");
		auto methodEnd = reqLine.indexOf(' ');
		enforce(methodEnd > 0, "Malformed request line");
		method = reqLine[0 .. methodEnd];
		reqLine = reqLine[methodEnd + 1 .. reqLine.length];

		auto resourceEnd = reqLine.lastIndexOf(' ');
		enforce(resourceEnd > 0, "Malformed request line");
		resource = reqLine[0 .. resourceEnd];

		string protocol = reqLine[resourceEnd+1..$];
		enforce(protocol.startsWith("HTTP/"));
		protocolVersion = protocol[5..$];
	}

	/// Decodes submitted form data, and returns an AA of values.
	UrlParameters decodePostData()
	{
		auto contentType = headers.getAll("Content-Type").extractMimeType;

		switch (contentType.value)
		{
			case "application/x-www-form-urlencoded":
				return decodeUrlParameters(data.joinToGC().as!string);
			case "multipart/form-data":
				auto boundary = contentType.properties.get("boundary", null);
				enforce(boundary.length, "multipart/form-data without boundary");
				return decodeMultipart(data.joinData(), boundary)
					.map!((ref part) => tuple(
						part.headers.get("Content-Disposition", null).parseFormDataName,
						part.data.asDataOf!char.toGC().assumeUnique,
					))
					.array // https://issues.dlang.org/show_bug.cgi?id=24050
					.UrlParameters;
			case "":
				throw new Exception("No Content-Type");
			default:
				throw new Exception("Unknown Content-Type: " ~ contentType.value);
		}
	}

	/// Get list of hosts as specified in headers (e.g. X-Forwarded-For).
	/// First item in returned array is the node furthest away.
	/// Duplicates are removed.
	/// Specify socket remote address in remoteHost to add it to the list.
	deprecated("Insecure, use HttpServer.remoteIPHeader")
	string[] remoteHosts(string remoteHost = null)
	{
		return
			(headers.get("X-Forwarded-For", null).split(",").amap!(std.string.strip)() ~
			 headers.get("X-Forwarded-Host", null) ~
			 remoteHost)
			.afilter!`a && a != "unknown"`()
			.auniq();
	}

	debug(ae_unittest) deprecated unittest
	{
		auto req = new HttpRequest();
		assert(req.remoteHosts() == []);
		assert(req.remoteHosts("3.3.3.3") == ["3.3.3.3"]);

		req.headers["X-Forwarded-For"] = "1.1.1.1, 2.2.2.2";
		req.headers["X-Forwarded-Host"] = "2.2.2.2";
		assert(req.remoteHosts("3.3.3.3") == ["1.1.1.1", "2.2.2.2", "3.3.3.3"]);
	}

	/// Basic cookie parsing
	string[string] getCookies()
	{
		string[string] cookies;
		foreach (segment; headers.get("Cookie", null).split(";"))
		{
			segment = segment.strip();
			auto p = segment.indexOf('=');
			if (p > 0)
				cookies[segment[0..p]] = segment[p+1..$];
		}
		return cookies;
	}

private:
	string _resource;
	ushort _port = 0; // used only when no "Host" in headers; otherwise, taken from there
}

/// HTTP response status codes
enum HttpStatusCode : ushort
{
	None                         =   0,  ///

	Continue                     = 100,  ///
	SwitchingProtocols           = 101,  ///

	OK                           = 200,  ///
	Created                      = 201,  ///
	Accepted                     = 202,  ///
	NonAuthoritativeInformation  = 203,  ///
	NoContent                    = 204,  ///
	ResetContent                 = 205,  ///
	PartialContent               = 206,  ///

	MultipleChoices              = 300,  ///
	MovedPermanently             = 301,  ///
	Found                        = 302,  ///
	SeeOther                     = 303,  ///
	NotModified                  = 304,  ///
	UseProxy                     = 305,  ///
	//(Unused)                   = 306,  ///
	TemporaryRedirect            = 307,  ///

	BadRequest                   = 400,  ///
	Unauthorized                 = 401,  ///
	PaymentRequired              = 402,  ///
	Forbidden                    = 403,  ///
	NotFound                     = 404,  ///
	MethodNotAllowed             = 405,  ///
	NotAcceptable                = 406,  ///
	ProxyAuthenticationRequired  = 407,  ///
	RequestTimeout               = 408,  ///
	Conflict                     = 409,  ///
	Gone                         = 410,  ///
	LengthRequired               = 411,  ///
	PreconditionFailed           = 412,  ///
	RequestEntityTooLarge        = 413,  ///
	RequestUriTooLong            = 414,  ///
	UnsupportedMediaType         = 415,  ///
	RequestedRangeNotSatisfiable = 416,  ///
	ExpectationFailed            = 417,  ///
	MisdirectedRequest           = 421,  ///
	UnprocessableContent         = 422,  ///
	Locked                       = 423,  ///
	FailedDependency             = 424,  ///
	TooEarly                     = 425,  ///
	UpgradeRequired              = 426,  ///
	PreconditionRequired         = 428,  ///
	TooManyRequests              = 429,  ///
	RequestHeaderFieldsTooLarge  = 431,  ///
	UnavailableForLegalReasons   = 451,  ///

	InternalServerError          = 500,  ///
	NotImplemented               = 501,  ///
	BadGateway                   = 502,  ///
	ServiceUnavailable           = 503,  ///
	GatewayTimeout               = 504,  ///
	HttpVersionNotSupported      = 505,  ///
}

/// One byte range of a `Range` request header, independent of the size
/// of the representation which it applies to.
/// Either `first-last`, `first-` or `-suffixLength`.
struct HttpByteRange
{
	/// The part of a representation selected by a range.
	struct Slice
	{
		ulong start; /// Offset of the first selected byte.
		ulong length; /// Number of selected bytes (never zero).
	}

	bool isSuffix; /// Whether this is a `-suffixLength` range.
	ulong first; /// First byte position. Unused if `isSuffix`.
	ulong last = ulong.max; /// Last byte position (inclusive), `ulong.max` if open-ended. Unused if `isSuffix`.
	ulong suffixLength; /// Number of trailing bytes. Used only if `isSuffix`.

	/// Apply the range to a representation of `size` bytes.
	/// Returns null if the range is unsatisfiable.
	Nullable!Slice resolve(ulong size) const @safe pure nothrow @nogc
	in (isSuffix || first <= last)
	{
		Nullable!Slice result;
		if (isSuffix)
		{
			auto length = min(suffixLength, size);
			if (length)
				result = Slice(size - length, length);
		}
		else
		if (first < size)
			result = Slice(first, min(last, size - 1) - first + 1);
		return result;
	}
}

/// Parse the value of a `Range` request header which asks for a single byte range.
/// Returns null if the header should be ignored: other range units,
/// malformed values, and requests for more than one range
/// (which RFC 9110 allows answering with the full representation).
/// Numbers which do not fit in a `ulong` saturate to `ulong.max`.
Nullable!HttpByteRange parseByteRange(string header) @safe pure nothrow @nogc
{
	static bool parsePosition(string s, out ulong value)
	{
		foreach (char c; s)
		{
			if (!std.ascii.isDigit(c))
				return false;
			uint digit = c - '0';
			value = value > (ulong.max - digit) / 10 ? ulong.max : value * 10 + digit;
		}
		return s.length > 0;
	}

	Nullable!HttpByteRange result;

	static immutable prefix = "bytes=";
	if (header.length < prefix.length)
		return result;
	foreach (i, char c; prefix)
		if (std.ascii.toLower(header[i]) != c)
			return result;
	auto spec = header[prefix.length .. $];

	size_t dash = 0;
	while (dash < spec.length && spec[dash] != '-')
		dash++;
	if (dash == spec.length)
		return result;
	auto firstText = spec[0 .. dash];
	auto lastText = spec[dash + 1 .. $];

	HttpByteRange range;
	if (!firstText.length)
	{
		range.isSuffix = true;
		if (!parsePosition(lastText, range.suffixLength))
			return result;
	}
	else
	{
		if (!parsePosition(firstText, range.first))
			return result;
		if (lastText.length && (!parsePosition(lastText, range.last) || range.first > range.last))
			return result;
	}
	result = range;
	return result;
}

/// HTTP reply class
class HttpResponse : HttpMessage
{
public:
	HttpStatusCode status; /// HTTP status code
	string statusMessage; /// HTTP status message, if one was supplied

	/// What Zlib compression level to use when compressing the reply.
	/// Set to a negative value to disable compression.
	int compressionLevel = 1;

	/// Returns the message corresponding to the given `HttpStatusCode`,
	/// or `null` if the code is unknown.
	static string getStatusMessage(HttpStatusCode code)
	{
		switch(code)
		{
			case 100: return "Continue";
			case 101: return "Switching Protocols";

			case 200: return "OK";
			case 201: return "Created";
			case 202: return "Accepted";
			case 203: return "Non-Authoritative Information";
			case 204: return "No Content";
			case 205: return "Reset Content";
			case 206: return "Partial Content";
			case 300: return "Multiple Choices";
			case 301: return "Moved Permanently";
			case 302: return "Found";
			case 303: return "See Other";
			case 304: return "Not Modified";
			case 305: return "Use Proxy";
			case 306: return "(Unused)";
			case 307: return "Temporary Redirect";

			case 400: return "Bad Request";
			case 401: return "Unauthorized";
			case 402: return "Payment Required";
			case 403: return "Forbidden";
			case 404: return "Not Found";
			case 405: return "Method Not Allowed";
			case 406: return "Not Acceptable";
			case 407: return "Proxy Authentication Required";
			case 408: return "Request Timeout";
			case 409: return "Conflict";
			case 410: return "Gone";
			case 411: return "Length Required";
			case 412: return "Precondition Failed";
			case 413: return "Request Entity Too Large";
			case 414: return "Request-URI Too Long";
			case 415: return "Unsupported Media Type";
			case 416: return "Requested Range Not Satisfiable";
			case 417: return "Expectation Failed";

			case 500: return "Internal Server Error";
			case 501: return "Not Implemented";
			case 502: return "Bad Gateway";
			case 503: return "Service Unavailable";
			case 504: return "Gateway Timeout";
			case 505: return "HTTP Version Not Supported";
			default: return null;
		}
	}

	/// Set the response status code and message
	void setStatus(HttpStatusCode code)
	{
		status = code;
		statusMessage = getStatusMessage(code);
	}

	/// Initializes this `HttpResponse` with the given `statusLine`.
	final void parseStatusLine(string statusLine)
	{
		auto versionEnd = statusLine.indexOf(' ');
		if (versionEnd == -1)
			throw new Exception("Malformed status line");
		protocolVersion = statusLine[0..versionEnd];
		statusLine = statusLine[versionEnd+1..statusLine.length];

		auto statusEnd = statusLine.indexOf(' ');
		string statusCode;
		if (statusEnd >= 0)
		{
			statusCode = statusLine[0 .. statusEnd];
			statusMessage = statusLine[statusEnd+1..statusLine.length];
		}
		else
		{
			statusCode = statusLine;
			statusMessage = null;
		}
		status = cast(HttpStatusCode)to!ushort(statusCode);
	}

	/// If the data is compressed, return the decompressed data
	// this is not a property on purpose - to avoid using it multiple times as it will unpack the data on every access
	// TODO: there is no reason for above limitation
	Data getContent()
	{
		auto encodings = headers.getAll("Content-Encoding");
		if (!encodings.length)
			return data.joinData();

		auto encoding = encodings.join(", ");
		auto decoded = data.dup;
		foreach_reverse (item; encoding.split(','))
		{
			auto token = item.strip();
			if (token.icmp("identity") == 0)
				continue;
			auto coding = findHttpContentCoding(token);
			if (!coding || compressionRegistry(coding.format).empty)
			{
				auto message = "Can't decode \"Content-Encoding: %s\" content".format(encoding);
				if (coding)
					message ~= " (no implementation of the \"%s\" compression format is registered)".format(coding.format);
				throw new Exception(message);
			}
			decoded = decompress(coding.format, decoded[]);
		}
		return decoded.joinData();
	}

	protected void compressWith(string format)
	{
		assert(compressionLevel >= 0);
		data = compress(format, data[], compressionLevel);
	}

	/// Called by the server to compress content, if possible/appropriate
	final package void optimizeData(ref const Headers requestHeaders)
	{
		if (compressionLevel < 0)
			return;
		auto acceptEncoding = requestHeaders.getAll("Accept-Encoding");
		if (acceptEncoding.length && "Content-Encoding" !in headers && "Content-Length" !in headers)
		{
			auto contentType = headers.getAll("Content-Type").extractMimeType.value;
			if (contentType.startsWith("text/")
			 || contentType == "application/json"
			 || contentType == "image/vnd.microsoft.icon"
			 || contentType == "image/svg+xml")
			{
				WeightedElement[] supported;
				try
					supported = parseWeightedList(acceptEncoding);
				catch (HeaderListException)
					return;
				supported.sort!((a, b) => a.q > b.q, SwapStrategy.stable);
				foreach (item; supported)
				{
					if (item.q == 0 || item.value == "*" || item.value.icmp("identity") == 0)
						return;
					auto coding = findHttpContentCoding(item.value);
					if (coding && !compressionRegistry(coding.format).empty)
					{
						headers["Content-Encoding"] = coding.token;
						headers.add("Vary", "Accept-Encoding");
						compressWith(coding.format);
						return;
					}
				}
			}
		}
	}

	/// Called by the server to apply range request.
	final package void sliceData(string method, ref const Headers requestHeaders)
	{
		if (status == HttpStatusCode.OK &&
			"Content-Range" !in headers &&
			"Accept-Ranges" !in headers &&
			"Content-Length" !in headers)
		{
			if ("If-Modified-Since" in requestHeaders &&
				"Last-Modified" in headers)
			{
				auto lastModified = headers["Last-Modified"].parseTime!(TimeFormats.HTTP);
				SysTime since;
				bool haveSince = true;
				// A malformed value sent by the client is ignored.
				try
					since = requestHeaders["If-Modified-Since"].parseTime!(TimeFormats.HTTP);
				catch (Exception)
					haveSince = false;
				if (haveSince && lastModified <= since)
				{
					setStatus(HttpStatusCode.NotModified);
					data = null;
					return;
				}
			}

			headers["Accept-Ranges"] = "bytes";
			if (method != "GET")
				return;

			if (auto ifRange = "If-Range" in requestHeaders)
			{
				// Entity tags must match strongly (weak ones start with "W/"), dates exactly.
				auto validator = (*ifRange).startsWith(`"`) ? "ETag" : "Last-Modified";
				auto current = validator in headers;
				if (!current || *current != *ifRange)
					return;
			}

			auto range = parseByteRange(requestHeaders.getAll("Range").join(", "));
			if (range.isNull)
				return;

			auto datum = this.data.bytes;
			auto datumLength = datum.length;
			auto slice = range.get.resolve(datumLength);
			if (slice.isNull)
			{
				setStatus(HttpStatusCode.RequestedRangeNotSatisfiable);
				// The error body replaces the selected representation.
				headers.remove("Content-Encoding");
				headers["Content-Type"] = "text/plain";
				headers["Content-Range"] = "bytes */%d".format(datumLength);
				data = DataVec(Data(statusMessage.asBytes));
			}
			else
			{
				setStatus(HttpStatusCode.PartialContent);
				auto start = cast(size_t)slice.get.start;
				auto end = start + cast(size_t)slice.get.length;
				this.data = datum[start .. end];
				headers["Content-Range"] = "bytes %d-%d/%d".format(start, end - 1, datumLength);
			}
		}
	}

	protected void copyTo(typeof(this) other)
	{
		super.copyTo(other);
		other.status = status;
		other.statusMessage = statusMessage;
		other.compressionLevel = compressionLevel;
	}
	alias copyTo = typeof(super).copyTo;

	final typeof(this) dup()
	{
		auto result = new typeof(this);
		copyTo(result);
		return result;
	} ///
}

debug(ae_unittest) unittest
{
	// Ranges apply to the (possibly content-coded) stored representation.
	// Set Content-Encoding manually, as no compression backend is available here.
	HttpResponse makeResponse()
	{
		auto response = new HttpResponse;
		response.status = HttpStatusCode.OK;
		response.headers["Content-Type"] = "application/x-whatever";
		response.headers["Content-Encoding"] = "gzip";
		response.data = DataVec(Data("0123456789".representation));
		return response;
	}

	{
		auto response = makeResponse();
		Headers requestHeaders;
		requestHeaders["Range"] = "bytes=999999-";
		response.sliceData("GET", requestHeaders);
		assert(response.status == HttpStatusCode.RequestedRangeNotSatisfiable);
		assert("Content-Encoding" !in response.headers);
		assert(response.headers["Content-Type"] == "text/plain");
		assert(response.headers["Content-Range"] == "bytes */10");
		assert(response.data.joinToGC().as!string == response.statusMessage);
	}

	{
		auto response = makeResponse();
		Headers requestHeaders;
		requestHeaders["Range"] = "bytes=0-1";
		response.sliceData("GET", requestHeaders);
		assert(response.status == HttpStatusCode.PartialContent);
		assert(response.headers["Content-Encoding"] == "gzip");
		assert(response.headers["Content-Type"] == "application/x-whatever");
		assert(response.headers["Content-Range"] == "bytes 0-1/10");
		assert(response.data.joinToGC().as!string == "01");
	}
}

debug(ae_unittest) @safe pure nothrow @nogc unittest
{
	auto fromTo = parseByteRange("bytes=10-19").get;
	assert(!fromTo.isSuffix && fromTo.first == 10 && fromTo.last == 19);
	assert(fromTo.resolve(100).get == HttpByteRange.Slice(10, 10));
	assert(fromTo.resolve(15).get == HttpByteRange.Slice(10, 5));
	assert(fromTo.resolve(10).isNull);

	auto from = parseByteRange("BYTES=10-").get;
	assert(!from.isSuffix && from.first == 10 && from.last == ulong.max);
	assert(from.resolve(ulong.max).get == HttpByteRange.Slice(10, ulong.max - 10));

	auto suffix = parseByteRange("bytes=-500").get;
	assert(suffix.isSuffix && suffix.suffixLength == 500);
	assert(suffix.resolve(1000).get == HttpByteRange.Slice(500, 500));
	assert(suffix.resolve(100).get == HttpByteRange.Slice(0, 100));
	assert(suffix.resolve(0).isNull);
	assert(parseByteRange("bytes=-0").get.resolve(100).isNull);

	// Numbers which do not fit in a ulong saturate.
	assert(parseByteRange("bytes=18446744073709551615-").get.first == ulong.max);
	assert(parseByteRange("bytes=18446744073709551616-").get.first == ulong.max);
	assert(parseByteRange("bytes=0-99999999999999999999999").get.last == ulong.max);
	assert(parseByteRange("bytes=-99999999999999999999999").get.suffixLength == ulong.max);
	assert(parseByteRange("bytes=0-").get.resolve(ulong.max).get == HttpByteRange.Slice(0, ulong.max));
	assert(parseByteRange("bytes=-99999999999999999999999").get.resolve(ulong.max).get == HttpByteRange.Slice(0, ulong.max));
	assert(parseByteRange("bytes=99999999999999999999999-").get.resolve(ulong.max).isNull);

	static immutable ignored = [
		"bytes=5-2", "bytes=0-1,5-6", "bytes=abc-", "bytes=5", "bytes=1-2-3", "bytes= 0-5",
		"bytes=0-5 ", "bytes=+1-2", "bytes=1_0-", "bytes=", "bytes=-", "items=0-5", "bytes", "",
	];
	foreach (header; ignored)
		assert(parseByteRange(header).isNull);
}

debug(ae_unittest) unittest
{
	static string makeContent(size_t size)
	{
		auto content = new char[size];
		foreach (i, ref c; content)
			c = cast(char)('a' + i % 26);
		return content.idup;
	}

	static HttpResponse makeResponse(string content, string etag = `"v1"`)
	{
		auto response = new HttpResponse;
		response.status = HttpStatusCode.OK;
		response.headers["ETag"] = etag;
		response.headers["Last-Modified"] = "Tue, 15 Nov 1994 12:45:26 GMT";
		response.data = DataVec(Data(content.representation));
		return response;
	}

	static HttpResponse request(string content, Headers requestHeaders, string method = "GET")
	{
		auto response = makeResponse(content);
		response.sliceData(method, requestHeaders);
		return response;
	}

	static void checkFull(string content, HttpResponse response)
	{
		assert(response.status == HttpStatusCode.OK);
		assert(response.headers["Accept-Ranges"] == "bytes");
		assert("Content-Range" !in response.headers);
		assert(response.data.joinToGC().as!string == content);
	}

	static void checkPartial(string content, string range, size_t first, size_t last)
	{
		auto response = request(content, Headers(["Range" : range]));
		assert(response.status == HttpStatusCode.PartialContent, range);
		assert(response.headers["Content-Range"] == "bytes %d-%d/%d".format(first, last, content.length), range);
		assert(response.data.joinToGC().as!string == content[first .. last + 1], range);
	}

	static void checkUnsatisfiable(string content, string range)
	{
		auto response = request(content, Headers(["Range" : range]));
		assert(response.status == HttpStatusCode.RequestedRangeNotSatisfiable, range);
		assert(response.headers["Content-Range"] == "bytes */%d".format(content.length), range);
		assert(response.data.joinToGC().as!string == response.statusMessage, range);
	}

	auto content = makeContent(3000);

	checkPartial(content, "bytes=0-", 0, 2999);
	checkPartial(content, "bytes=0-1023", 0, 1023);
	checkPartial(content, "bytes=1000-1999", 1000, 1999);
	checkPartial(content, "bytes=0-2999", 0, 2999);
	checkPartial(content, "bytes=0-3000", 0, 2999);
	checkPartial(content, "bytes=2900-99999999999", 2900, 2999);
	checkPartial(content, "bytes=-500", 2500, 2999);
	checkPartial(makeContent(100), "bytes=-500", 0, 99);
	checkPartial(content, "Bytes=0-9", 0, 9);
	checkPartial(content, "bytes=0-99999999999999999999999", 0, 2999);
	checkPartial(content, "bytes=-99999999999999999999999", 0, 2999);

	checkUnsatisfiable(content, "bytes=3000-");
	checkUnsatisfiable(content, "bytes=-0");
	checkUnsatisfiable(content, "bytes=99999999999999999999999-");
	foreach (range; ["bytes=0-", "bytes=0-0", "bytes=-500"])
		checkUnsatisfiable("", range);

	foreach (range; ["bytes=5-2", "bytes=0-1,5-6", "bytes=abc-", "bytes=5", "bytes=1-2-3",
			"bytes= 0-5", "bytes=", "bytes=-", "items=0-5"])
		checkFull(content, request(content, Headers(["Range" : range])));

	// Repeated Range fields amount to more than one range.
	checkFull(content, request(content, Headers(["Range" : ["bytes=0-1", "bytes=5-6"]])));

	static Headers conditional(string ifRange)
	{
		return Headers(["Range" : "bytes=0-9", "If-Range" : ifRange]);
	}

	foreach (validator; [`"v1"`, "Tue, 15 Nov 1994 12:45:26 GMT"])
		assert(request(content, conditional(validator)).status == HttpStatusCode.PartialContent, validator);
	foreach (validator; [`"v0"`, `W/"v1"`, "Tue, 15 Nov 1994 12:45:27 GMT", ""])
		checkFull(content, request(content, conditional(validator)));

	{
		// Weak tags never match, not even each other.
		auto response = makeResponse(content, `W/"v1"`);
		auto requestHeaders = conditional(`W/"v1"`);
		response.sliceData("GET", requestHeaders);
		checkFull(content, response);
	}

	checkFull(content, request(content, Headers(["Range" : "bytes=0-9"]), "HEAD"));

	foreach (since; ["garbage", "Xxx, 99 Foo 1994 12:45:26 GMT, and more"])
		checkFull(content, request(content, Headers(["If-Modified-Since" : since])));
	auto notModified = request(content, Headers(["If-Modified-Since" : "Tue, 15 Nov 1994 12:45:26 GMT"]));
	assert(notModified.status == HttpStatusCode.NotModified);
	assert(!notModified.data.length);

	{
		// A malformed date set by the application is still an error.
		auto response = makeResponse(content);
		response.headers["Last-Modified"] = "garbage";
		auto requestHeaders = Headers(["If-Modified-Since" : "garbage"]);
		assert(collectException(response.sliceData("GET", requestHeaders)));
	}
}

debug(ae_unittest) unittest
{
	// Test that HttpResponse.dup correctly copies the data field
	auto response = new HttpResponse;
	response.data ~= Data("Hello ".representation);
	response.data ~= Data("World".representation);
	response.data ~= Data("!".representation);
	response.status = HttpStatusCode.OK;

	assert(response.data.length == 3, "Original response should have 3 data items");

	auto duped = response.dup;

	assert(duped.data.length == 3, "Duplicated response should have 3 data items");
	assert(duped.status == HttpStatusCode.OK, "Duplicated response should have same status");
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	auto response = new HttpResponse;
	auto body = "Hello, world!".asBytes;
	response.data ~= Data(body);

	foreach (encoding; ["br", "aes128gcm", "gzip, br", "gzip"])
	{
		response.headers["Content-Encoding"] = encoding;
		auto error = collectException(response.getContent());
		assert(error && error.msg.startsWith(`Can't decode "Content-Encoding: ` ~ encoding ~ `" content`));
		if (encoding == "gzip")
			assert(error.msg.canFind(`"gzip" compression format`));
	}

	foreach (encoding; ["identity", "IDENTITY"])
	{
		response.headers["Content-Encoding"] = encoding;
		assert(response.getContent().toGC() == "Hello, world!");
	}

	response.headers["Content-Encoding"] = "identity";
	response.headers.add("Content-Encoding", "br");
	auto error = collectException(response.getContent());
	assert(error && error.msg.startsWith(`Can't decode "Content-Encoding: identity, br" content`));
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	enum original = "A response with a compressible MIME type.";
	Headers requestHeaders;
	requestHeaders["Accept-Encoding"] = "gzip";

	foreach (contentType; ["text/plain", "application/json; charset=utf-8"])
	{
		auto response = new HttpResponse;
		response.headers["Content-Type"] = contentType;
		response.data ~= Data(original.asBytes);

		response.optimizeData(requestHeaders);

		assert(response.headers.get("Content-Encoding", null) == "gzip",
			"Expected gzip for " ~ contentType);
		assert(response.data.joinToGC != original.asBytes);
		assert(response.getContent().toGC() == original);
	}
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	auto response = new HttpResponse;
	response.headers["Content-Type"] = "text/plain";
	enum original = "A response with no available compression codecs.";
	response.data ~= Data(original.asBytes);
	Headers requestHeaders;
	requestHeaders["Accept-Encoding"] = "gzip, deflate";

	response.optimizeData(requestHeaders);

	assert("Content-Encoding" !in response.headers);
	assert(response.data.joinToGC == original.asBytes);
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	enum original = "A response with a test compression codec.";
	foreach (accepted; ["gzip;q=0", "gzip;q=0.5, identity", "gzip;q=x"])
	{
		auto response = new HttpResponse;
		response.headers["Content-Type"] = "text/plain";
		response.data ~= Data(original.asBytes);
		Headers requestHeaders;
		requestHeaders.add("Accept-Encoding", accepted);

		response.optimizeData(requestHeaders);

		assert("Content-Encoding" !in response.headers, "Expected identity for " ~ accepted);
		assert(response.data.joinToGC == original.asBytes, "Expected an unchanged body for " ~ accepted);
	}
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	auto response = new HttpResponse;
	response.headers["Content-Type"] = "text/plain";
	enum original = "A response with a test compression codec.";
	response.data ~= Data(original.asBytes);
	Headers requestHeaders;
	requestHeaders.add("Accept-Encoding", "identity;q=0.1");
	requestHeaders.add("Accept-Encoding", "gzip");

	response.optimizeData(requestHeaders);

	assert(response.headers.get("Content-Encoding", null) == "gzip",
		"Expected gzip from the second Accept-Encoding field line to outrank identity");
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	enum original = "A response with a test compression codec.";
	foreach (accepted, encoding; ["deflate, gzip": "gzip", "x-gzip": "x-gzip"])
	{
		auto response = new HttpResponse;
		response.headers["Content-Type"] = "text/plain";
		response.data ~= Data(original.asBytes);
		Headers requestHeaders;
		requestHeaders["Accept-Encoding"] = accepted;

		response.optimizeData(requestHeaders);

		assert(response.headers["Content-Encoding"] == encoding);
		assert(response.headers["Vary"] == "Accept-Encoding");
		assert(response.data.joinToGC != original.asBytes);
		assert(response.getContent().toGC() == original);

		response.headers["Content-Encoding"] = encoding.toUpper();
		assert(response.getContent().toGC() == original);
	}
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	compressionRegistry("gzip").register("test", () => new TestCodec);

	enum original = "A response encoded twice.";
	auto encoded = compress("gzip", [Data(original.asBytes)]);
	auto response = new HttpResponse;
	response.data = compress("gzip", encoded[]);
	response.headers["Content-Encoding"] = "gzip, gzip";
	assert(response.getContent().toGC() == original);

	response.headers["Content-Encoding"] = "gzip";
	response.headers.add("Content-Encoding", "gzip");
	assert(response.getContent().toGC() == original);
}

debug(ae_unittest) unittest
{
	auto isolation = CompressionRegistryOverride(true);
	auto saved = extraHttpContentCodings;
	extraHttpContentCodings = null;
	scope(exit) extraHttpContentCodings = saved;

	compressionRegistry("test").register("test", () => new TestCodec);
	registerHttpContentCoding("x-test", "test");
	registerHttpContentCoding("x-test", "test");
	assertThrown(registerHttpContentCoding("x-test", "other"));
	registerHttpContentCoding("GZIP", "gzip", true);
	assert(availableContentCodings() == ["x-test"]);

	compressionRegistry("gzip").register("test", () => new TestCodec);
	assert(availableContentCodings() == ["gzip", "x-test"]);
}

/// Sets headers to request clients to not cache a response.
void disableCache(ref Headers headers)
{
	headers["Expires"] = "Mon, 26 Jul 1997 05:00:00 GMT";  // disable IE caching
	//headers["Last-Modified"] = "" . gmdate( "D, d M Y H:i:s" ) . " GMT";
	headers["Cache-Control"] = "no-cache, must-revalidate";
	headers["Pragma"] = "no-cache";
}

/// Sets headers to request clients to cache a response indefinitely.
void cacheForever(ref Headers headers)
{
	headers["Expires"] = httpTime(Clock.currTime().add!"years"(1));
	headers["Cache-Control"] = "public, max-age=31536000";
}

/// Formats a timestamp in the format used by HTTP (RFC 2822).
string httpTime(SysTime time)
{
	time.timezone = UTC();
	return time.formatTime!(TimeFormats.HTTP)();
}

/// Returns acceptable items in descending RFC 9110 §12.4.2 weight order.
/// Equal weights keep field order. Items with q=0 are omitted, and only
/// item values are returned. Resolving wildcard exclusions requires the
/// original weights. An absent, malformed, or entirely unacceptable
/// list yields an empty array, so callers can use their default.
string[] parseItemList(string s)
{
	WeightedElement[] items;
	try
		items = parseWeightedList([s]);
	catch (HeaderListException)
		return [];

	auto acceptable = items.afilter!(item => item.q != 0);
	acceptable.sort!((a, b) => a.q > b.q, SwapStrategy.stable);
	return acceptable.amap!(item => item.value);
}

debug(ae_unittest) unittest
{
	assert(parseItemList("a, b, c;q=0.5, d") == ["a", "b", "d", "c"]);
}

debug(ae_unittest) unittest
{
	assert(parseItemList("gzip;q=0, br") == ["br"], "Expected gzip with weight zero to be omitted");
}

debug(ae_unittest) unittest
{
	import std.array : join;

	string[] items;
	foreach (i; 0 .. 40)
		items ~= "item" ~ i.to!string;
	assert(parseItemList(items.join(", ")) == items, "Expected equal weights to preserve input order");
}

debug(ae_unittest) unittest
{
	assert(parseItemList("text/html;q=x").length == 0, "Expected no preferences for a malformed weight");
}

// TODO: optimize / move to HtmlWriter
deprecated("Use ae.utils.xml.entities")
string httpEscape(string str)
{
	string result;
	foreach(c;str)
		switch(c)
		{
			case '<':
				result ~= "&lt;";
				break;
			case '>':
				result ~= "&gt;";
				break;
			case '&':
				result ~= "&amp;";
				break;
			case '\xDF':  // the beta-like symbol
				result ~= "&szlig;";
				break;
			default:
				result ~= [c];
		}
	return result;
}

public import ae.net.ietf.url : UrlParameters, encodeUrlParameter, encodeUrlParameters, decodeUrlParameter, decodeUrlParameters;

private string decodeFormDataNameUtf8(string bytes)
{
	auto result = appender!string();
	size_t pos;
	while (pos < bytes.length)
	{
		auto start = pos;
		char lead = bytes[pos++];
		if (lead < 0x80)
		{
			result.put(lead);
			continue;
		}

		uint remaining;
		if (lead >= 0xC2 && lead <= 0xDF)
			remaining = 1;
		else if (lead >= 0xE0 && lead <= 0xEF)
			remaining = 2;
		else if (lead >= 0xF0 && lead <= 0xF4)
			remaining = 3;
		else
		{
			result.put("\uFFFD");
			continue;
		}

		uint lower = 0x80, upper = 0xBF;
		switch (lead)
		{
			case 0xE0: lower = 0xA0; break;
			case 0xED: upper = 0x9F; break;
			case 0xF0: lower = 0x90; break;
			case 0xF4: upper = 0x8F; break;
			default: break;
		}
		while (remaining && pos < bytes.length && bytes[pos] >= lower && bytes[pos] <= upper)
		{
			pos++;
			remaining--;
			lower = 0x80;
			upper = 0xBF;
		}
		// On error, pos still points at the offending byte or end of input.
		// Copy valid sequences verbatim, including an initial UTF-8 BOM.
		result.put(remaining ? "\uFFFD" : bytes[start..pos]);
	}
	return result.data;
}

private string parseFormDataName(string contentDisposition)
{
	enum prefix = `form-data; name="`;
	enum filenamePrefix = `; filename="`;
	enum error = "Malformed multipart/form-data part: ";
	enforce(contentDisposition.startsWith(prefix), error ~ "expected form-data name");
	contentDisposition = contentDisposition[prefix.length..$];

	string takeName()
	{
		size_t end;
		while (end < contentDisposition.length && contentDisposition[end] != '"'
			&& contentDisposition[end] != '\r' && contentDisposition[end] != '\n')
			end++;
		enforce(end < contentDisposition.length && contentDisposition[end] == '"',
			error ~ "unterminated name or filename");
		auto name = contentDisposition[0..end];
		contentDisposition = contentDisposition[end+1..$];
		return name;
	}

	auto name = takeName();
	if (contentDisposition.startsWith(filenamePrefix))
	{
		contentDisposition = contentDisposition[filenamePrefix.length..$];
		takeName();
	}
	enforce(!contentDisposition.length, error ~ "unexpected Content-Disposition suffix");
	auto decoded = appender!string();
	for (size_t i; i < name.length; i++)
	{
		char c = name[i];
		if (c == '%' && name.length - i >= 3)
		{
			switch (name[i+1..i+3])
			{
				case "0A": c = '\n'; break;
				case "0D": c = '\r'; break;
				case "22": c = '"'; break;
				default: break;
			}
			if (c != '%')
				i += 2;
		}
		decoded.put(c);
	}
	return decodeFormDataNameUtf8(decoded.data);
}

/// Represents a part from a multipart/* message.
struct MultipartPart
{
	/// The part's individual headers.
	Headers headers;

	/// The part's contents.
	Data data;
}

/// Encode a multipart body with the given parts and boundary.
Data encodeMultipart(MultipartPart[] parts, string boundary)
{
	TData!char data;
	foreach (ref part; parts)
	{
		data ~= "--" ~ boundary ~ "\r\n";
		foreach (name, value; part.headers)
			data ~= name ~ ": " ~ value ~ "\r\n";
		data ~= "\r\n";
		assert(part.data.asDataOf!char.indexOf(boundary) < 0);
		data ~= part.data.asDataOf!char;
		data ~= "\r\n";
	}
	data ~= "--" ~ boundary ~ "--\r\n";
	return data.asDataOf!ubyte;
}

/// Decode a multipart body using the given boundary.
MultipartPart[] decodeMultipart(Data data, string boundary)
{
	MultipartPart[] result;
	data.asDataOf!char.enter((scope s) {
		auto term = "\r\n--" ~ boundary ~ "--\r\n";
		enforce(s.endsWith(term), "Bad multipart terminator");
		s = s[0..$-term.length];
		auto delim = "--" ~ boundary ~ "\r\n";
		enforce(s.skipOver(delim), "Bad multipart start");
		delim = "\r\n" ~ delim;
		auto parts = s.split(delim);
		foreach (part; parts)
		{
			auto segs = part.findSplit("\r\n\r\n");
			enforce(segs[1], "Can't find headers in multipart part");
			MultipartPart p;
			foreach (line; segs[0].split("\r\n"))
			{
				auto hparts = line.findSplit(":");
				p.headers[hparts[0].strip.idup] = hparts[2].strip.idup;
			}
			p.data = Data(segs[2].asBytes);
			result ~= p;
		}
	});
	return result;
}

debug(ae_unittest) unittest
{
	auto request = new HttpRequest;
	request.headers["Content-Type"] = `Multipart/Form-Data; boundary="abc"`;
	request.data ~= Data(("--abc\r\nContent-Disposition: form-data; name=\"f\""
		~ "\r\n\r\nvalue\r\n--abc--\r\n").asBytes);
	assert(request.decodePostData()["f"] == "value");

	request.headers["Content-Type"] = "multipart/form-data";
	auto error = collectException(request.decodePostData());
	assert(error && error.msg.canFind("boundary"));

	request.headers["Content-Type"] = "application/x-www-form-urlencoded;charset=UTF-8";
	request.data = DataVec.init;
	request.data ~= Data("f=value".asBytes);
	assert(request.decodePostData()["f"] == "value");
}

debug(ae_unittest) unittest
{
	static UrlParameters decodePart(string partHeader)
	{
		auto request = new HttpRequest;
		request.headers["Content-Type"] = "multipart/form-data; boundary=abc";
		request.data ~= Data(("--abc\r\n" ~ partHeader ~
			"\r\n\r\nvalue\r\n--abc--\r\n").asBytes);
		return request.decodePostData();
	}

	foreach (test; [
		[`form-data; name="a%22b\c"`, `a"b\c`],
		[`form-data; name="f"; filename="x.txt"`, "f"],
		["form-data; name=\"\xFF\"", "\uFFFD"],
	])
	{
		auto form = decodePart("Content-Disposition: " ~ test[0]);
		assert(form.get(test[1], null) == "value", "Wrong field name for " ~ test[0]);
	}

	string utf8Errors;
	foreach (test; [
		["\xE2\x82A", "\uFFFDA", "reprocess offending ASCII"],
		["\xE0\x80\x80", "\uFFFD\uFFFD\uFFFD", "reject overlong sequence"],
		["\xED\xA0\x80", "\uFFFD\uFFFD\uFFFD", "reject surrogate"],
		["\xF0\x90\x80", "\uFFFD", "replace truncated sequence once"],
		["\xF4\x90\x80\x80", "\uFFFD\uFFFD\uFFFD\uFFFD", "reject out-of-range sequence"],
		["\xEF\xBB\xBF" ~ "name", "\uFEFFname", "preserve leading BOM"],
		["caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x8C\x8D", "café € 🌍", "preserve valid UTF-8"],
	])
	{
		auto form = decodePart("Content-Disposition: form-data; name=\"" ~ test[0] ~ "\"");
		if (form.get(test[1], null) != "value")
			utf8Errors ~= test[2] ~ "\n";
	}
	assert(!utf8Errors.length, utf8Errors);

	foreach (partHeader; [
		`Content-Disposition: name="a"`,
		`Content-Disposition: form-data; name="a"junk`,
		"Content-Type: text/plain",
	])
	{
		auto error = collectException(decodePart(partHeader));
		assert(error && error.msg.startsWith("Malformed multipart/form-data part:"),
			"Expected a malformed multipart part error for " ~ partHeader);
	}
}

debug(ae_unittest) unittest
{
	auto parts = [
		MultipartPart(Headers(["Foo" : "bar"]), Data.init),
		MultipartPart(Headers(["Baz" : "quux", "Frob" : "xyzzy"]), Data("Content goes here\xFF".asBytes)),
	];
	auto boundary = "abcde";
	auto parts2 = parts.encodeMultipart(boundary).decodeMultipart(boundary);
	assert(parts2.length == parts.length);
	foreach (p; 0..parts.length)
	{
		assert(parts[p].headers == parts2[p].headers);
		assert(parts[p].data.unsafeContents == parts2[p].data.unsafeContents);
	}
}

/// Adapter for a body with an explicit end.
abstract class BodyFramingAdapter : ConnectionAdapter
{
	this(IConnection next)
	{
		super(next);
	}

	/// Required callback at the end of the body, receiving any remaining data.
	void delegate(scope Data[] rest) handleFinished;

protected:
	bool finished;

	override void onDisconnect(string reason, DisconnectType type)
	{
		if (!finished && type == DisconnectType.graceful)
		{
			reason = "Connection closed before end of message body (" ~ reason ~ ")";
			type = DisconnectType.error;
		}
		super.onDisconnect(reason, type);
	}

	final void finish(scope Data[] rest)
	{
		assert(!finished);
		finished = true;
		assert(handleFinished);
		handleFinished(rest);
	}
}

/// Adapter which frames incoming data by Content-Length.
///
/// Passes through exactly `expected` bytes to `readDataHandler`,
/// then fires `handleFinished` with any remaining data.
class ContentLengthAdapter : BodyFramingAdapter
{
	this(IConnection next, size_t expected)
	{
		super(next);
		assert(expected > 0);
		this.remaining = expected;
	}

	public override void onReadData(Data data)
	{
		assert(!finished, "ContentLengthAdapter received data after body was complete");

		if (data.length <= remaining)
		{
			remaining -= data.length;
			super.onReadData(data);
			if (remaining == 0 && state == ConnectionState.connected)
				finish(null);
		}
		else
		{
			// Data straddles the boundary
			auto bodyPart = data[0 .. remaining];
			auto rest = data[remaining .. data.length];
			remaining = 0;
			super.onReadData(bodyPart);
			if (state == ConnectionState.connected)
				finish(rest.asSlice);
		}
	}

private:
	size_t remaining;
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : IConnection, ConnectionState, DisconnectType;
	import ae.sys.dataset : bytes, joinToGC;
	import ae.utils.array : as, asBytes;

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
		DisconnectHandler notifyDisconnect;

		ConnectionState connectionState = ConnectionState.connected;
		@property ConnectionState state() { return connectionState; }
		void send(scope Data[] data, int priority) {}
		void disconnect(string reason, DisconnectType type)
		{
			connectionState = ConnectionState.disconnected;
			notifyDisconnect(reason, type);
		}
		@property void handleConnect(ConnectHandler value) {}
		@property void handleReadData(ReadDataHandler value) { rdh = value; }
		@property void handleDisconnect(DisconnectHandler value) { notifyDisconnect = value; }
		@property void handleBufferFlushed(BufferFlushedHandler value) {}
	};

	auto setupCL(size_t len)
	{
		received = null;
		finished = false;
		remaining = null;
		auto adapter = new ContentLengthAdapter(inner, len);
		adapter.handleReadData = (Data d) { received ~= d; };
		adapter.handleFinished = (scope Data[] rest) { finished = true; remaining = rest.dup; inner.rdh = null; };
		return adapter;
	}

	foreach (input; ["Hello", "Hello!"])
	{
		auto adapter = setupCL(5);
		int disconnects;
		adapter.handleDisconnect = (reason, type) {
			assert(type == DisconnectType.requested);
			++disconnects;
		};
		adapter.handleReadData = (Data data) { adapter.disconnect(); };
		inner.rdh(Data(input.asBytes));
		assert(disconnects == 1);
		assert(!finished, "A body closed by its read handler must not finish");
		inner.connectionState = ConnectionState.connected;
	}

	// Exact-length body in one chunk.
	setupCL(5);
	inner.rdh(Data("Hello".asBytes));
	auto result = received.bytes[].joinToGC().as!string;
	assert(result == "Hello", result);
	assert(finished);
	assert(remaining.length == 0);

	// Body split across multiple chunks.
	setupCL(10);
	inner.rdh(Data("Hello".asBytes));
	assert(!finished);
	inner.rdh(Data("World".asBytes));
	result = received.bytes[].joinToGC().as!string;
	assert(result == "HelloWorld", result);
	assert(finished);

	// Body with remaining data (pipelining).
	setupCL(5);
	inner.rdh(Data("HelloGET / HTTP".asBytes));
	result = received.bytes[].joinToGC().as!string;
	assert(result == "Hello", result);
	assert(finished);
	auto restStr = remaining.bytes[].joinToGC().as!string;
	assert(restStr == "GET / HTTP", restStr);

	// Byte-by-byte feeding.
	setupCL(3);
	foreach (c; "abc")
	{
		ubyte[1] b = [cast(ubyte) c];
		inner.rdh(Data(b[]));
	}
	result = received.bytes[].joinToGC().as!string;
	assert(result == "abc", result);
	assert(finished);

	void testDisconnect(string body, DisconnectType sentType, DisconnectType expectedType, string expectedReason)
	{
		auto adapter = setupCL(5);
		DisconnectType[] types;
		string[] reasons;
		adapter.handleDisconnect = (string reason, DisconnectType type) {
			types ~= type;
			reasons ~= reason;
		};
		inner.rdh(Data(body.asBytes));
		inner.notifyDisconnect("Peer closed", sentType);
		assert(types == [expectedType], "Unexpected disconnect type for Content-Length body: " ~ body);
		assert(reasons == [expectedReason]);
	}

	testDisconnect("Hello", DisconnectType.graceful, DisconnectType.graceful, "Peer closed");
	testDisconnect("Hel", DisconnectType.requested, DisconnectType.requested, "Peer closed");
	testDisconnect("Hel", DisconnectType.graceful, DisconnectType.error,
		"Connection closed before end of message body (Peer closed)");
}

private bool asciiStartsWith(string s, string prefix) pure nothrow @nogc
{
	if (s.length < prefix.length)
		return false;
	import std.ascii;
	foreach (i, c; prefix)
		if (toLower(c) != toLower(s[i]))
			return false;
	return true;
}
