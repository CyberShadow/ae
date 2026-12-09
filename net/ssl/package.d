/**
 * SSL support.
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

module ae.net.ssl;

import ae.net.asockets : IConnection, ConnectionAdapter, ConnectionState;
import ae.utils.registry;

/// Abstract interface for an SSL context provider.
class SSLProvider
{
	/// Create an SSL context of the given kind (client or server).
	abstract SSLContext createContext(SSLContext.Kind kind);

	/// Create a connection adapter using the given context.
	abstract SSLAdapter createAdapter(SSLContext context, IConnection next);

	/// Create a client connection adapter, indicating `hostName` for
	/// SNI and peer verification.
	///
	/// Unlike calling `createAdapter` followed by `SSLAdapter.setHostName`,
	/// this also works when `next` is already connected (e.g. when
	/// upgrading a plain-text connection to TLS after a STARTTLS-style
	/// negotiation): adapters start the handshake immediately when
	/// wrapping a connected transport, which would otherwise happen
	/// before the host name could be configured.
	///
	/// `setup`, if specified, is called with the adapter before the
	/// handshake begins, and should be used to install the adapter's
	/// event handlers, as the handshake may fail (and disconnect)
	/// synchronously.
	final SSLAdapter startTLS(SSLContext context, IConnection next, string hostName,
		scope void delegate(SSLAdapter) setup = null)
	{
		if (next.state != ConnectionState.connected)
		{
			auto adapter = createAdapter(context, next);
			adapter.setHostName(hostName);
			if (setup)
				setup(adapter);
			return adapter;
		}

		// Hide the fact that `next` is connected until the adapter is configured.
		auto gate = new HandshakeGate(next);
		auto adapter = createAdapter(context, gate);
		adapter.setHostName(hostName);
		if (setup)
			setup(adapter);
		gate.release();
		return adapter;
	}
}

/// Pass-through adapter which reports a connected transport as still
/// connecting until `release` is called. Used by `SSLProvider.startTLS`.
private final class HandshakeGate : ConnectionAdapter
{
	private bool held = true;

	this(IConnection next) { super(next); }

	override @property ConnectionState state()
	{
		auto s = next.state;
		return held && s == ConnectionState.connected ? ConnectionState.connecting : s;
	}

	void release()
	{
		held = false;
		if (next.state == ConnectionState.connected)
			onConnect();
	}
}

enum SSLVersion
{
	unspecified,
	ssl3,
	tls1,
	tls11,
	tls12,
	tls13,
}

/// Abstract interface for an SSL context.
abstract class SSLContext
{
	/// Context kind.
	enum Kind
	{
		client, ///
		server,	///
	}

	/// Whether to verify the peer certificate.
	enum Verify
	{
		none,    /// Do not verify or require.
		verify,  /// Verify the certificate if one is specified.
		require, /// Require a certificate and verify it.
	}

	// deprecated("Use setOpenSSLCipherList on OpenSSLContext, or setCipherSuites for a portable alternative")
	void setCipherList(string[] ciphers) { assert(false, "setCipherList is not implemented by this SSL provider"); } /// Configure OpenSSL-like cipher list.
	// deprecated("enableDH is OpenSSL-specific; cast to OpenSSLContext and call enableDH there")
	void enableDH(int bits) { assert(false, "enableDH is not implemented by this SSL provider"); } /// Enable Diffie-Hellman key exchange with the specified key size.
	// deprecated("enableECDH is OpenSSL-specific; cast to OpenSSLContext and call enableECDH there")
	void enableECDH() { assert(false, "enableECDH is not implemented by this SSL provider"); } /// Enable elliptic-curve DH key exchange.
	abstract void setCertificate(string path);                    /// Load and use a local certificate from the given file.
	abstract void setPrivateKey(string path);                     /// Load and use the certificate private key from the given file.
	// deprecated("setPreSharedKey is OpenSSL-specific; cast to OpenSSLContext and call setPreSharedKey there")
	void setPreSharedKey(string id, const(ubyte)[] key) { assert(false, "setPreSharedKey is not implemented by this SSL provider"); } /// Use a pre-shared key instead of using certificate-based peer verification.
	abstract void setPeerVerify(Verify verify);                   /// Configure peer certificate verification.
	abstract void setPeerRootCertificate(string path);            /// Require that peer certificates are signed by the specified root certificate.
	abstract void setFlags(int);                                  /// Configure provider-specific flags.
	abstract void setMinimumVersion(SSLVersion);                  /// Set the minimum protocol version.
	abstract void setMaximumVersion(SSLVersion);                  /// Set the maximum protocol version.

	/// Configure the allowed cipher suites by IANA name (RFC 8447).
	/// Cipher selection is security-relevant; backends that cannot
	/// meaningfully implement per-suite control must override this method
	/// and throw a clearer message rather than silently no-op.
	void setCipherSuites(string[] ianaNames)
	{
		throw new Exception("setCipherSuites is not implemented by this SSL provider");
	}

	/// Load a certificate + private key bundle from a PKCS#12 (PFX) file.
	/// Use this instead of `setCertificate` + `setPrivateKey` when targeting
	/// SSL providers that do not natively read PEM (e.g. SChannel).
	void setIdentityFromPKCS12(string path, string password)
	{
		assert(false, "setIdentityFromPKCS12 is not implemented by this SSL provider");
	}

	/// In-memory variant of `setIdentityFromPKCS12`.
	void setIdentityFromPKCS12(const(ubyte)[] data, string password)
	{
		assert(false, "setIdentityFromPKCS12 is not implemented by this SSL provider");
	}
}

/// Base class for a connection adapter with TLS encryption.
abstract class SSLAdapter : ConnectionAdapter
{
	this(IConnection next) { super(next); } ///

	/// Specifies the expected host name (used for peer verification).
	abstract void setHostName(string hostname, ushort port = 0, string service = null);

	/// Retrieves the SNI hostname, if one was indicated.
	abstract string getSNIHostname();

	/// Retrieves the host (local) certificate.
	abstract SSLCertificate getHostCertificate();

	/// Retrieves the peer (remote) certificate.
	abstract SSLCertificate getPeerCertificate();
}

/// Abstract interface for an SSL certificate.
abstract class SSLCertificate
{
	/// Returns the full certificate subject name.
	abstract string getSubjectName();
}

/// Registered providers: "openssl" (ae.net.ssl.openssl) and "schannel" (ae.net.ssl.schannel).
Registry!SSLProvider sslProviderRegistry = Registry!SSLProvider(
	"ae.net.ssl SSL provider",
	"With Dub, depend on ae:openssl; otherwise import ae.net.ssl.openssl (or ae.net.ssl.schannel on Windows). " ~
	"Link only one of them, or assign the provider to use explicitly, e.g. `ssl = sslProviderRegistry.get(\"openssl\");`.");

private SSLProvider sslOverride;

/// The assigned provider or the single registered provider, constructed on
/// first use in this thread. Throws if no override is set and zero or several
/// providers are registered.
@property SSLProvider ssl()
{
	return sslOverride ? sslOverride : sslProviderRegistry.the;
}

/// Override the provider for this thread. `null` clears the override.
/// Saving and assigning back the value of `ssl` pins the resolved instance.
/// Reading `ssl` to save it requires a resolvable provider.
@property void ssl(SSLProvider value)
{
	sslOverride = value;
}

/// True if a provider is assigned or registered. Never throws or constructs a provider.
/// With several registered providers, `ssl` requires an explicit override.
@property bool sslAvailable()
{
	return sslOverride !is null || !sslProviderRegistry.empty;
}

debug(ae_unittest) package(ae) struct SSLProviderIsolation
{
	private Registry!SSLProvider savedRegistry;
	private SSLProvider savedOverride;

	this(bool)
	{
		savedRegistry = sslProviderRegistry;
		savedOverride = sslOverride;
		sslProviderRegistry = Registry!SSLProvider(savedRegistry.what, savedRegistry.hint);
		sslOverride = null;
	}

	@disable this();
	@disable this(this);

	~this()
	{
		sslProviderRegistry = savedRegistry;
		sslOverride = savedOverride;
	}
}

debug(ae_unittest) private final class TestSSLProvider : SSLProvider
{
	override SSLContext createContext(SSLContext.Kind kind)
	{
		assert(false);
	}

	override SSLAdapter createAdapter(SSLContext context, IConnection next)
	{
		assert(false);
	}
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = SSLProviderIsolation(true);
	assert(!sslAvailable);
	auto error = collectException(ssl);
	assert(error && error.msg.canFind("ae:openssl"));
}

debug(ae_unittest) unittest
{
	auto isolation = SSLProviderIsolation(true);
	int constructions;
	TestSSLProvider provider;

	SSLProvider construct()
	{
		constructions++;
		provider = new TestSSLProvider;
		return provider;
	}

	sslProviderRegistry.register("test", &construct);
	assert(sslAvailable);
	assert(constructions == 0);
	auto selected = ssl;
	assert(constructions == 1);
	assert(selected is provider);
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto isolation = SSLProviderIsolation(true);
	sslProviderRegistry.register("x", () => new TestSSLProvider);
	sslProviderRegistry.register("y", () => new TestSSLProvider);
	assert(sslAvailable);
	auto error = collectException(ssl);
	assert(error && error.msg.canFind("More than one"));
}

debug(ae_unittest) unittest
{
	import std.exception : assertThrown;

	auto isolation = SSLProviderIsolation(true);
	auto provider = new TestSSLProvider;
	ssl = provider;
	assert(sslAvailable);
	assert(ssl is provider);

	ssl = null;
	assert(!sslAvailable);
	assertThrown(ssl);
}

debug(ae_unittest) unittest
{
	auto isolation = SSLProviderIsolation(true);
	sslProviderRegistry.register("x", () => new TestSSLProvider);
	auto saved = ssl;
	auto replacement = new TestSSLProvider;
	ssl = replacement;
	assert(ssl is replacement);
	ssl = saved;

	// The saved provider stays selected if another provider registers.
	sslProviderRegistry.register("y", () => new TestSSLProvider);
	assert(ssl is saved);
}
