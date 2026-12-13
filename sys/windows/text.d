/**
 * Miscellaneous Windows utility code.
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

module ae.sys.windows.text;
version (Windows):

import core.sys.windows.windows;

import std.utf;

import ae.utils.array : mapNull, nonNull;

/// Convert from a potentially zero-terminated wide string.
string fromWString(in wchar[] buf)
{
	foreach (i, c; buf)
		if (!c)
			return buf[0..i].mapNull!toUTF8;
	return buf.mapNull!toUTF8;
}

/// Convert from a zero-terminated wide string.
string fromWString(in wchar* buf)
{
	if (!buf) return null;
	const(wchar)* p = buf;
	for (; *p; p++) {}
	return toUTF8(buf[0..p-buf]).nonNull;
}

/// Convert to a zero-terminated wide string.
LPCWSTR toWStringz(string s)
{
	return s is null ? null : toUTF16z(s);
}

debug(ae_unittest) unittest
{
	assert(fromWString(cast(const(wchar)[]) null) is null);
	assert(fromWString(cast(const(wchar)*) null) is null);
	assert(fromWString("x"w[0..0]) !is null);
	assert(fromWString("\0"w) !is null);
	assert(fromWString("\0"w.ptr) !is null);
	assert(fromWString("a\0b"w) == "a");
	assert(fromWString("a\0"w.ptr) == "a");
}
