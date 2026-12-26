// Written in the D programming language.

/// License: $(HTTP mozilla.org/MPL/2.0/, Mozilla Public License 2.0).
module ae.utils.text.jsonnumber;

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
