/**
 * Abstract interface for basic network operations.
 * Depend on an ae:sys-net-* package or import ae.sys.net.<backend>; see `net`.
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

module ae.sys.net;

import std.functional;
import std.path;

import ae.net.http.common;
import ae.net.ietf.url;
import ae.sys.file;
import ae.utils.registry;

/// Base interface for basic network operations.
class Network
{
	/// Download file located at the indicated URL,
	/// unless the target file already exists.
	void downloadFile(string url, string target)
	{
		notImplemented();
	}

	// TODO: use Data instead of ubyte[]?

	/// Get resource located at the indicated URL.
	ubyte[] getFile(string url)
	{
		notImplemented();
		assert(false);
	}

	/// Post data to the specified URL.
	// TODO: Content-Type?
	ubyte[] post(string url, const(ubyte)[] data)
	{
		notImplemented();
		assert(false);
	}

	/// Check if the resource exists and is downloadable.
	/// E.g. the HTTP status code for a HEAD request should be 200.
	bool urlOK(string url)
	{
		notImplemented();
		assert(false);
	}

	/// Get the destination of an HTTP redirect.
	string resolveRedirect(string url)
	{
		notImplemented();
		assert(false);
	}

	/// Perform a HTTP request.
	HttpResponse httpRequest(HttpRequest request)
	{
		notImplemented();
		assert(false);
	}

	private final void notImplemented()
	{
		assert(false, "Not implemented by this Network implementation");
	}
}

/// Registered backends: "ae", "curl", "cachedcurl", and "wininet".
Registry!Network networkRegistry = Registry!Network(
	"ae.sys.net Network implementation",
	"With Dub, depend on exactly one ae:sys-net-* package; otherwise import exactly one ae.sys.net.<backend> module. " ~
	"To use one of several linked backends, assign it explicitly, e.g. `net = networkRegistry.get(\"curl\");`.");

private Network netOverride;

/// The assigned implementation or the single registered backend,
/// constructed on first use in this thread. Throws if no override is set
/// and zero or several backends are registered.
@property Network net()
{
	return netOverride ? netOverride : networkRegistry.the;
}

/// Override the implementation for this thread. `null` clears the override.
/// Saving and assigning back the value of `net` pins the resolved instance.
/// Reading `net` to save it requires a resolvable implementation.
@property void net(Network value)
{
	netOverride = value;
}

debug(ae_unittest) package(ae) struct NetworkIsolation
{
	private Registry!Network savedRegistry;
	private Network savedOverride;

	this(bool)
	{
		savedRegistry = networkRegistry;
		savedOverride = netOverride;
		networkRegistry = Registry!Network(savedRegistry.what, savedRegistry.hint);
		netOverride = null;
	}

	@disable this();
	@disable this(this);

	~this()
	{
		networkRegistry = savedRegistry;
		netOverride = savedOverride;
	}
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = NetworkIsolation(true);
	auto error = collectException(net);
	assert(error && error.msg.canFind("ae:sys-net-"));
}

debug(ae_unittest) unittest
{
	class TestNetwork : Network {}

	auto isolation = NetworkIsolation(true);
	networkRegistry.register("x", () => new TestNetwork);
	auto selected = net;
	assert(cast(TestNetwork) selected);
	assert(net is selected);
}

debug(ae_unittest) unittest
{
	auto isolation = NetworkIsolation(true);
	networkRegistry.register("x", () => new Network);
	auto saved = net;
	auto replacement = new Network;
	net = replacement;
	assert(net is replacement);
	net = saved;

	// A restored value stays selected even if the registry becomes ambiguous.
	networkRegistry.register("y", () => new Network);
	assert(net is saved);
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = NetworkIsolation(true);
	networkRegistry.register("x", () => new Network);
	networkRegistry.register("y", () => new Network);
	auto error = collectException(net);
	assert(error && error.msg.canFind("More than one"));

	auto selected = networkRegistry.get("x");
	net = selected;
	assert(net is selected);

	net = null;
	error = collectException(net);
	assert(error && error.msg.canFind("More than one"));
}

/// UFCS-able global synonym functions.
void downloadFile(string url, string target) { net.downloadFile(url, target); }
ubyte[] getFile(string url) { return net.getFile(url); } /// ditto
ubyte[] post(string url, const(ubyte)[] data) { return net.post(url, data); } /// ditto
bool urlOK(string url) { return net.urlOK(url); } /// ditto
string resolveRedirect(string url) { return net.resolveRedirect(url); } /// ditto
