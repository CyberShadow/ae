/**
 * Converts validated JSON number text using a fixed C numeric locale.
 * Parsing directly to float avoids double rounding. For real, use the C
 * long double function when the formats agree, or the double function when
 * real has double precision. DMD on Windows has an extended-precision real
 * and the Microsoft CRT has a double-precision long double, so use std.conv
 * for that case. Runtimes without a suitable conversion also use std.conv.
 *
 * The C runtime behavior described here, including the overflow exception,
 * assumes the default round-to-nearest mode.
 *
 * On Windows, the Microsoft CRT fixes errors such as Phobos's conversion
 * of 0.00116 to double, but some exact fractional ties round to the upper
 * odd neighbor. For example, 65536.17578125 and 61367.822265625 as float,
 * and 35184372088832.17578125 as double, rounded correctly through the old
 * Phobos path on Windows and round incorrectly through the Microsoft CRT.
 * The CRT also ignores digits after the 768th significant digit, which can
 * round down a value whose first nonzero digit beyond a tie is past that
 * limit.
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

module ae.utils.text.jsonnumber;

import core.stdc.config : c_long_double;
import std.conv : ConvException, to;
import std.traits : Unqual, isFloatingPoint;

import ae.utils.meta : isVersion;

package(ae) string jsonNumberError(C)(scope const(C)[] number)
{
	import std.ascii : isDigit;

	size_t pos;

	bool consumeDigits()
	{
		auto start = pos;
		while (pos < number.length && isDigit(number[pos]))
			pos++;
		return pos > start;
	}

	if (pos < number.length && number[pos] == '-')
		pos++;

	if (pos < number.length && number[pos] == '0')
		pos++;
	else if (!consumeDigits())
		return "Expected a digit in JSON number";

	if (pos < number.length && number[pos] == '.')
	{
		pos++;
		if (!consumeDigits())
			return "Expected a digit in JSON number";
	}

	if (pos < number.length && (number[pos] == 'e' || number[pos] == 'E'))
	{
		pos++;
		if (pos < number.length && (number[pos] == '+' || number[pos] == '-'))
			pos++;
		if (!consumeDigits())
			return "Expected a digit in JSON number";
	}

	return pos == number.length ? null : "Invalid JSON number";
}

private enum hasLocaleConversion = isVersion!q{CRuntime_Microsoft}
	|| isVersion!q{CRuntime_Glibc} || isVersion!q{OSX} || isVersion!q{FreeBSD};
private enum hasRuntimeConversion = hasLocaleConversion || isVersion!q{CRuntime_Musl};

static if (hasLocaleConversion)
{
	version (CRuntime_Microsoft)
	{
		private struct __crt_locale_pointers;
		private alias _locale_t = __crt_locale_pointers*;

		private extern(C) nothrow @nogc
		{
			_locale_t _create_locale(int category, const char* locale);
			float _strtof_l(const char* text, char** end, _locale_t locale);
			double _strtod_l(const char* text, char** end, _locale_t locale);
		}

		private _locale_t createNumericLocale()
		{
			import core.stdc.locale : LC_NUMERIC;
			return _create_locale(LC_NUMERIC, "C");
		}
	}
	else
	{
		version (FreeBSD)
		{
			// Druntime uses Darwin's mask on FreeBSD.
			private enum LC_NUMERIC_MASK = 1 << 3;
		}
		else static if (isVersion!q{CRuntime_Glibc})
		{
			import core.stdc.locale : LC_NUMERIC;
			private enum LC_NUMERIC_MASK = 1 << LC_NUMERIC;
		}
		else
			private enum LC_NUMERIC_MASK = 1 << 4;

		static if (__traits(compiles, { import core.sys.posix.locale : locale_t, newlocale; }))
			private import core.sys.posix.locale : locale_t, newlocale;
		else
		{
			static if (isVersion!q{CRuntime_Glibc})
			{
				private struct __locale_struct;
				private alias locale_t = __locale_struct*;
			}
			else
			{
				private struct _xlocale;
				private alias locale_t = _xlocale*;
			}

			private extern(C) nothrow @nogc
				locale_t newlocale(int mask, const char* locale, locale_t base);
		}

		private extern(C) nothrow @nogc
		{
			float strtof_l(const char* text, char** end, locale_t locale);
			double strtod_l(const char* text, char** end, locale_t locale);
			c_long_double strtold_l(const char* text, char** end, locale_t locale);
		}

		private locale_t createNumericLocale()
		{
			return newlocale(LC_NUMERIC_MASK, "C", null);
		}
	}

	private auto numericLocale()
	{
		import std.concurrency : initOnce;
		import std.exception : enforce;

		// Keep the handle alive for other threads and destructors at shutdown.
		alias Locale = typeof(createNumericLocale());
		static shared Locale locale;
		return cast(Locale) initOnce!locale(cast(shared Locale)
			enforce(createNumericLocale(), "Cannot create C numeric locale"));
	}
}

/// Converts a complete, already validated JSON number to T.
/// The C runtime conversion throws ConvException on overflow of T. An
/// infinite result signals overflow because ERANGE can also indicate a
/// subnormal. Underflow returns a subnormal or signed zero without throwing.
/// See the module documentation for Microsoft CRT rounding limitations.
package(ae) T parseJsonFloat(T, C)(scope const(C)[] number) @safe pure
if (isFloatingPoint!T && !is(T == enum))
{
	alias U = Unqual!T;
	static if (hasRuntimeConversion)
	{
		static if (!is(U == real) || real.mant_dig == double.mant_dig || is(c_long_double == real))
		{
			// CTFE cannot call the C runtime.
			if (!__ctfe)
				return parseRuntime!U(number);
		}
	}
	return to!T(number);
}

static if (hasRuntimeConversion)
{
	private T parseRuntime(T, C)(scope const(C)[] number) @trusted pure
	{
		char[128] stack;
		auto buffer = number.length < stack.length
			? stack[0 .. number.length + 1]
			: new char[number.length + 1];
		foreach (i, c; number)
			buffer[i] = cast(char) c;
		buffer[$ - 1] = '\0';

		// The conversion depends only on the token and a fixed C numeric locale.
		// convert restores errno, and its end pointer never escapes this call.
		alias Convert = T function(scope char[] buffer) pure;
		return (cast(Convert) &convert!T)(buffer);
	}

	private T convert(T)(scope char[] buffer)
	{
		import core.stdc.errno : errno;
		import std.math : isInfinity;

		auto savedErrno = errno;
		scope(exit) errno = savedErrno;

		char* end;
		T value;
		static if (isVersion!q{CRuntime_Musl})
		{
			// musl's scanner hard-codes '.', so these functions do not
			// follow the process locale. The _l functions were not
			// verified for older musl versions, and D cannot detect
			// their availability at compile time.
			import core.stdc.stdlib : strtof, strtod, strtold;
			static if (is(T == float))
				value = strtof(buffer.ptr, &end);
			else static if (is(T == double) || real.mant_dig == double.mant_dig)
				value = strtod(buffer.ptr, &end);
			else
				value = strtold(buffer.ptr, &end);
		}
		else static if (isVersion!q{CRuntime_Microsoft})
		{
			auto locale = numericLocale();
			static if (is(T == float))
				value = _strtof_l(buffer.ptr, &end, locale);
			else
				value = _strtod_l(buffer.ptr, &end, locale);
		}
		else
		{
			auto locale = numericLocale();
			static if (is(T == float))
				value = strtof_l(buffer.ptr, &end, locale);
			else static if (is(T == double) || real.mant_dig == double.mant_dig)
				value = strtod_l(buffer.ptr, &end, locale);
			else
				value = strtold_l(buffer.ptr, &end, locale);
		}

		if (end != buffer.ptr + buffer.length - 1)
			throw new ConvException("Invalid JSON number");
		// ERANGE can also indicate underflow. Accept subnormals and signed zero.
		if (isInfinity(value))
			throw new ConvException("Range error");
		return value;
	}
}

static if (hasRuntimeConversion)
debug(ae_unittest) unittest
{
	import core.stdc.errno : errno;
	import std.array : replicate;
	import std.exception : assertThrown;

	static void check(T)(string text, T expected)
	{
		T actual = parseJsonFloat!T(text);
		assert(actual is expected, text);
	}

	check!double("1E+5", 100000);
	check!double("1e-7", 1e-7);
	check!double("-0", -0.0);
	check!double("4.9406564584124654e-324", 0x1p-1074);
	check!double("2.2250738585072009e-308", 0x0.fffffffffffffp-1022);
	check!double("2.2250738585072014e-308", double.min_normal);
	check!double("1.7976931348623157e308", double.max);

	// Halfway between 1 and its successor, then just above halfway.
	enum halfway = "1.00000000000000011102230246251565404236316680908203125";
	check!double(halfway, 1);
	check!double(halfway ~ "1", 0x1.0000000000001p0);
	check!double(halfway ~ "0".replicate(128) ~ "1", 0x1.0000000000001p0);

	// The double result would round to the exact float midpoint.
	check!float("1.0000000596046447753906251", 0x1.000002p0f);

	enum aboveOne = "1.0000000000000000001";
	static if (real.mant_dig == 64)
	{
		// Compilers may evaluate literals in the precision of their host's
		// real, which can be lower than the target's (e.g. LDC on ARM macOS
		// targeting x86_64). Compare with the bytes of 1 + real.epsilon.
		real actual = parseJsonFloat!real(aboveOne);
		static immutable ubyte[10] expected = [1, 0, 0, 0, 0, 0, 0, 0x80, 0xFF, 0x3F];
		assert((cast(const(ubyte)*) &actual)[0 .. 10] == expected, aboveOne);
	}
	else
		check!real(aboveOne, 1.0000000000000000001L);

	check!double("9007199254740993", 0x1p53);
	check!double("9007199254740995", 0x1.0000000000002p53);
	check!double("18014398509481986", 0x1p54);
	check!float("16777217", 0x1p24f);
	check!float("16777219", 0x1.000004p24f);
	check!float("33554434", 0x1p25f);

	static if (!isVersion!q{CRuntime_Microsoft})
	{
		// See the documented Microsoft CRT midpoint and digit limits.
		check!float("65536.17578125", 0x1.00002cp16f);
		check!float("61367.822265625", 0x1.df6fa4p15f);
		check!double("35184372088832.17578125", 0x1.0000000000016p45);
		check!double(halfway ~ "0".replicate(769 - halfway.length) ~ "1",
			0x1.0000000000001p0);
		enum floatHalfway = "1.000000059604644775390625";
		check!float(floatHalfway ~ "0".replicate(769 - floatHalfway.length) ~ "1",
			0x1.000002p0f);
	}

	foreach (sign; ["", "-"])
	{
		assertThrown!ConvException(parseJsonFloat!double(sign ~ "1e309"));
		assertThrown!ConvException(parseJsonFloat!float(sign ~ "1e39"));
		check!double(sign ~ "1e-5000", sign == "-" ? -0.0 : 0.0);
		check!float(sign ~ "1e-5000", sign == "-" ? -0.0f : 0.0f);
		check!double(sign ~ "4.9406564584124654e-324", sign == "-" ? -0x1p-1074 : 0x1p-1074);
		check!float(sign ~ "1.40129846e-45", sign == "-" ? -0x1p-149f : 0x1p-149f);
	}

	auto savedErrno = errno;
	scope(exit) errno = savedErrno;
	errno = 0;
	check!double("1e-5000", 0.0);
	assert(errno == 0);
}

static if (hasLocaleConversion)
debug(ae_unittest) unittest
{
	import core.stdc.locale : LC_NUMERIC, localeconv, setlocale;
	import std.stdio : writeln;
	import std.string : fromStringz;

	auto previous = setlocale(LC_NUMERIC, null).fromStringz ~ "\0";
	scope(exit)
	{
		auto restored = setlocale(LC_NUMERIC, previous.ptr);
		assert(restored);
	}

	foreach (name; ["de_DE.UTF-8", "de_DE.utf8", "de-DE", "German_Germany.1252", "French_France.1252"])
		if (setlocale(LC_NUMERIC, name.ptr) && localeconv().decimal_point.fromStringz == ",")
		{
			double actual = parseJsonFloat!double("0.00116");
			assert(actual is 0.00116);
			writeln("JSON decimal-comma locale test passed (", name, ")");
			return;
		}

	writeln("JSON decimal-comma locale test skipped");
}
