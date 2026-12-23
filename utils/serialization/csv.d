/**
 * CSV/TSV serialization source and sink.
 *
 * Source/sink protocol adapters for CSV (Comma-Separated Values) and
 * TSV (Tab-Separated Values) data. The parser (source) reads CSV text
 * and emits events into any sink; the writer (sink) accepts events and
 * produces CSV text.
 *
 * With a header row, data rows are emitted as objects (field names from
 * the header). Without, rows are emitted as arrays of strings.
 *
 * Cells are emitted as untyped text and fill string, numeric, bool and enum
 * fields directly. Use `TypeCoercer` to produce typed events for typed sinks
 * such as JSON output.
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

module ae.utils.serialization.csv;

import std.exception;
import std.traits;

import ae.utils.array : nonNull;
import ae.utils.serialization.serialization;

/// Options controlling CSV parsing/writing behavior.
struct CsvOptions
{
	/// Field delimiter character.
	char delimiter = ',';

	/// Whether the first row contains field names.
	bool hasHeader = true;
}

// ---------------------------------------------------------------------------
// CsvParser — source that reads CSV text
// ---------------------------------------------------------------------------

/// CSV source that parses CSV text and emits events into a sink.
///
/// With `hasHeader`, the first row provides field names and subsequent
/// rows become objects. Without, the output is an array of arrays of
/// strings.
struct CsvParser(C = immutable(char), CsvOptions csvOptions = CsvOptions.init)
{
	C[] s;
	size_t p;

	/// Read one field, leaving the following delimiter, if any, unconsumed.
	C[] readField()
	{
		if (p < s.length && s[p] == '"')
		{
			// Quoted field (RFC 4180)
			p++; // skip opening quote
			size_t start = p;
			C[] buf;
			while (p < s.length)
			{
				if (s[p] == '"')
				{
					if (p + 1 < s.length && s[p + 1] == '"')
					{
						// Escaped quote
						buf ~= s[start .. p];
						buf ~= '"';
						p += 2;
						start = p;
					}
					else
					{
						buf ~= s[start .. p];
						p++; // skip closing quote
						return isSomeString!(C[]) ? buf.nonNull : buf;
					}
				}
				else
					p++;
			}
			buf ~= s[start .. p];
			return isSomeString!(C[]) ? buf.nonNull : buf;
		}
		else
		{
			size_t start = p;
			while (p < s.length && s[p] != csvOptions.delimiter && s[p] != '\n' && s[p] != '\r')
				p++;
			return s[start .. p];
		}
	}

	void skipNewline()
	{
		while (p < s.length && (s[p] == '\n' || s[p] == '\r'))
			p++;
	}

	bool atEndOfLine()
	{
		return p >= s.length || s[p] == '\n' || s[p] == '\r';
	}

	C[][] readRow()
	{
		C[][] fields;
		if (!atEndOfLine())
			while (true)
			{
				fields ~= readField();
				if (p < s.length && s[p] == csvOptions.delimiter)
					p++; // a field always follows, even if empty
				else if (atEndOfLine())
					break;
				// else: text after a closing quote starts another field
			}
		skipNewline();
		return fields;
	}

	/// Parse and emit events into sink.
	void read(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Array, DrainSink;

		bool consumed;
		static if (csvOptions.hasHeader)
		{
			auto headers = readRow();
			OuterReaderWithHeaders!(typeof(this)) outerReader = {headers: headers, parser: &this, consumed: &consumed};
		}
		else
		{
			OuterReaderNoHeaders!(typeof(this)) outerReader = {parser: &this, consumed: &consumed};
		}
		sink.handle(Array!(typeof(outerReader))(outerReader));
		if (!consumed)
		{
			DrainSink ds;
			outerReader(&ds);
		}
	}
}

private struct OuterReaderWithHeaders(Parser)
{
	typeof(Parser.s)[] headers;
	Parser* parser;
	bool* consumed;

	void opCall(Sink)(Sink sink)
	{
		assert(!*consumed);
		*consumed = true;
		import ae.utils.serialization.serialization : Map;

		while (parser.p < parser.s.length)
		{
			auto row = parser.readRow();
			if (row.length == 0) continue;
			RowObjectReader!(typeof(Parser.s)) rowReader = {row: row, headers: headers};
			sink.handle(Map!(typeof(rowReader))(rowReader));
		}
	}
}

private struct OuterReaderNoHeaders(Parser)
{
	Parser* parser;
	bool* consumed;

	void opCall(Sink)(Sink sink)
	{
		assert(!*consumed);
		*consumed = true;
		import ae.utils.serialization.serialization : Array;

		while (parser.p < parser.s.length)
		{
			auto row = parser.readRow();
			if (row.length == 0) continue;
			RowArrayReader!(typeof(Parser.s)) rowReader = {row: row};
			sink.handle(Array!(typeof(rowReader))(rowReader));
		}
	}
}

private struct RowObjectReader(S)
{
	S[] row;
	S[] headers;

	void opCall(Sink)(Sink sink)
	{
		import ae.utils.serialization.serialization : Field;

		foreach (i, header; headers)
		{
			if (i >= row.length) break;
			auto value = row[i];
			CsvStringReader!(String, S) nr = {s: header};
			CsvStringReader!(UntypedString, S) vr = {s: value};
			sink.handle(Field!(typeof(nr), typeof(vr))(nr, vr));
		}
	}
}

private struct RowArrayReader(S)
{
	S[] row;

	void opCall(Sink)(Sink sink)
	{
		foreach (field; row)
			sink.handle(UntypedString!(typeof(field))(field));
	}
}

private struct CsvStringReader(alias Text, S)
{
	S s;
	void opCall(Sink)(Sink sink)
	{
		sink.handle(Text!(typeof(s))(s));
	}
}

// ---------------------------------------------------------------------------
// CsvWriter — sink that produces CSV text
// ---------------------------------------------------------------------------

/// CSV sink that writes CSV text from serialization events.
///
/// Expects an array of objects (with header) or an array of arrays
/// (without header) at the top level.
struct CsvWriter(Output, CsvOptions csvOptions = CsvOptions.init)
{
	Output output;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray;

		static if (isProtocolArray!V)
		{
			static if (csvOptions.hasHeader)
			{
				CsvRowCollector collector = {csvOptions: csvOptions};
				v.reader(&collector);

				// Write header
				if (collector.headerNames.length > 0)
					writeRow(collector.headerNames);

				// Write rows
				foreach (row; collector.rows)
					writeRow(row);
			}
			else
			{
				CsvArrayCollector ac;
				v.reader(&ac);
				foreach (row; ac.rows)
					writeRow(row);
			}
		}
		else
			static assert(false, "CsvWriter: expected Array at top level, got " ~ V.stringof);
	}

	private void writeRow(const string[] row)
	{
		// A lone empty field must be quoted, as blank lines are skipped.
		if (row.length == 1 && row[0].length == 0)
			output.put(`""`);
		else
			foreach (i, val; row)
			{
				if (i > 0) output.put(csvOptions.delimiter);
				writeField(val);
			}
		output.put('\n');
	}

	private void writeField(const(char)[] field)
	{
		bool needsQuoting = false;
		foreach (c; field)
			if (c == csvOptions.delimiter || c == '"' || c == '\n' || c == '\r')
			{
				needsQuoting = true;
				break;
			}

		if (needsQuoting)
		{
			output.put('"');
			foreach (c; field)
			{
				if (c == '"') output.put(`""`);
				else output.put(c);
			}
			output.put('"');
		}
		else
			output.put(field);
	}

}

/// Collects rows from an array-of-objects stream for header-mode CSV.
private struct CsvRowCollector
{
	import std.conv : to;

	CsvOptions csvOptions;
	string[] headerNames;
	string[][] rows;
	bool headersCollected;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolMap;

		static if (isProtocolMap!V)
		{
			CsvFieldCollector fc;
			v.reader(&fc);

			if (!headersCollected)
			{
				headerNames = fc.names;
				headersCollected = true;
			}

			// Build row aligned to header order
			string[] row;
			row.length = headerNames.length;
			foreach (i, ref h; headerNames)
			{
				foreach (j, ref n; fc.names)
					if (n == h)
					{
						row[i] = fc.values[j];
						break;
					}
			}
			rows ~= row;
		}
		// Ignore non-object elements
	}
}

/// Collects rows from an array-of-arrays stream for headerless CSV.
private struct CsvArrayCollector
{
	string[][] rows;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolArray;

		static if (isProtocolArray!V)
		{
			CsvElementCollector ec;
			v.reader(&ec);
			rows ~= ec.values;
		}
		else
			static assert(false, "CsvArrayCollector: expected Array, got " ~ V.stringof);
	}
}

private struct CsvElementCollector
{
	string[] values;

	void handle(V)(V v)
	{
		CsvValueCapture vc;
		vc.handle(v);
		values ~= vc.value;
	}
}

private struct CsvFieldCollector
{
	import std.conv : to;

	string[] names;
	string[] values;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolField;

		static if (isProtocolField!V)
		{
			import ae.utils.serialization.filter : NameCaptureSink;

			NameCaptureSink nc;
			v.nameReader(&nc);
			names ~= nc.name;

			CsvValueCapture vc;
			v.valueReader(&vc);
			values ~= vc.value;
		}
		else
			static assert(false, "CsvFieldCollector: expected Field, got " ~ V.stringof);
	}
}

private struct CsvValueCapture
{
	import std.conv : to;

	string value;

	void handle(V)(V v)
	{
		import ae.utils.serialization.serialization : isProtocolNull, isProtocolBoolean,
			isProtocolNumeric, isProtocolString, isProtocolArray, isProtocolMap;

		static if (isProtocolNull!V)
			value = "";
		else static if (isProtocolBoolean!V)
			value = v.value ? "true" : "false";
		else static if (isProtocolNumeric!V || isProtocolString!V)
			value = retainText!string(v.text);
		else static if (isProtocolArray!V)
			value = "";
		else static if (isProtocolMap!V)
			value = "";
		else
			static assert(false, "CsvValueCapture: unsupported type " ~ V.stringof);
	}
}

// ---------------------------------------------------------------------------
// Convenience functions
// ---------------------------------------------------------------------------

/// Parse CSV text into a D value.
T parseCsv(T, CsvOptions csvOptions = CsvOptions.init, C = immutable(char))(C[] text)
{
	auto parser = CsvParser!(C, csvOptions)(text, 0);
	T result;
	auto sink = deserializer(&result);
	parser.read(sink);
	return result;
}

/// Serialize a D value to CSV text.
string toCsv(CsvOptions csvOptions = CsvOptions.init, T)(auto ref T value)
{
	import ae.utils.textout : StringBuilder;
	CsvWriter!(StringBuilder, csvOptions) writer;
	Serializer.Impl!Object.read(&writer, value);
	return writer.output.finish();
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------


// CSV with header -> array of structs
debug(ae_unittest) unittest
{
	auto csv = "name,age,city\nJohn,30,NYC\nJane,25,LA\n";

	static struct Person
	{
		string name;
		string age;
		string city;
	}

	auto result = parseCsv!(Person[])(csv);
	assert(result.length == 2);
	assert(result[0].name == "John");
	assert(result[0].age == "30");
	assert(result[0].city == "NYC");
	assert(result[1].name == "Jane");
}

// CSV without header -> array of arrays
debug(ae_unittest) unittest
{
	enum opts = CsvOptions(',', false);
	auto csv = "John,30,NYC\nJane,25,LA\n";
	auto result = parseCsv!(string[][], opts)(csv);

	assert(result.length == 2);
	assert(result[0] == ["John", "30", "NYC"]);
	assert(result[1] == ["Jane", "25", "LA"]);
}

// Quoted fields
debug(ae_unittest) unittest
{
	auto csv = "name,value\n\"hello, world\",42\n\"has \"\"quotes\"\"\",7\n";
	auto result = parseCsv!(string[string][])(csv);

	assert(result.length == 2);
	assert(result[0]["name"] == "hello, world");
	assert(result[1]["name"] == `has "quotes"`);
}

// TSV (tab-delimited)
debug(ae_unittest) unittest
{
	enum opts = CsvOptions('\t');
	auto tsv = "name\tage\nJohn\t30\n";
	auto result = parseCsv!(string[string][], opts)(tsv);

	assert(result.length == 1);
	assert(result[0]["name"] == "John");
	assert(result[0]["age"] == "30");
}

// CSV with TypeCoercer for type conversion
debug(ae_unittest) unittest
{
	import ae.utils.serialization.filter : typeCoercer;

	auto csv = "name,age,active\nJohn,30,true\nJane,25,false\n";
	auto parser = CsvParser!(immutable(char))(csv, 0);

	static struct Person
	{
		string name;
		int age;
		bool active;
	}

	Person[] result;
	auto sink = deserializer(&result);
	auto coercer = typeCoercer(sink, true, true, false);
	parser.read(&coercer);

	assert(result.length == 2);
	assert(result[0].name == "John");
	assert(result[0].age == 30);
	assert(result[0].active == true);
	assert(result[1].name == "Jane");
	assert(result[1].age == 25);
	assert(result[1].active == false);
}

// Round-trip: D struct array -> CSV -> D struct array
debug(ae_unittest) unittest
{
	static struct Item
	{
		string name;
		string value;
	}

	Item[] original = [Item("hello", "world"), Item("foo", "bar")];
	auto csv = toCsv(original);
	auto result = parseCsv!(string[string][])(csv);

	assert(result.length == 2);
	assert(result[0]["name"] == "hello");
	assert(result[0]["value"] == "world");
	assert(result[1]["name"] == "foo");
	assert(result[1]["value"] == "bar");
}

// CSV writer: quoting fields with special characters
debug(ae_unittest) unittest
{
	static struct Item
	{
		string name;
		string desc;
	}

	Item[] original = [Item("hello", "has, comma"), Item("test", `has "quotes"`)];
	auto csv = toCsv(original);

	// Verify it round-trips
	auto result = parseCsv!(string[string][])(csv);
	assert(result[0]["desc"] == "has, comma");
	assert(result[1]["desc"] == `has "quotes"`);
}

// Empty CSV
debug(ae_unittest) unittest
{
	auto csv = "name,age\n";
	auto result = parseCsv!(string[string][])(csv);
	assert(result.length == 0);
}

debug(ae_unittest) unittest
{
	static struct Row
	{
		string skipped;
		string nameOnly;
		string valueOnly;
		string kept;
		string after;
	}

	static struct ReadRows(Sink)
	{
		Sink sink;

		void handle(V)(V v)
		{
			static if (isProtocolArray!V)
				v.reader(sink);
			else
				assert(0, "Expected outer array");
		}
	}

	static void readInto(Sink)(Sink sink)
	{
		auto csv = toCsv([Row("skip, this", `"name only"`, "v", "k", "a")]);
		auto parser = CsvParser!()(csv);
		auto rows = ReadRows!Sink(sink);
		parser.read(&rows);
		assert(parser.p == csv.length);
	}

	testFieldSkipping!readInto();
}

debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;

	static struct Row { string text; }

	static struct IgnoreRows
	{
		size_t arrays;

		void handle(V)(V v)
		{
			static if (isProtocolArray!V)
				++arrays;
			else
				assert(false, "Expected the root array");
		}
	}

	foreach (hasHeader; AliasSeq!(true, false))
	{
		enum options = CsvOptions(',', hasHeader);
		static if (hasHeader)
			auto csv = toCsv!options([Row("first"), Row("second")]);
		else
			auto csv = "first\nsecond\n";

		auto parser = CsvParser!(immutable(char), options)(csv);
		IgnoreRows sink;
		parser.read(&sink);
		assert(sink.arrays == 1);
		assert(parser.p == csv.length);
	}
}

// Round-trip without header: array of arrays -> CSV -> array of arrays
debug(ae_unittest) unittest
{
	enum opts = CsvOptions(',', false);
	string[][] rows = [["John", "30", "NYC"], ["a,b", "", "say \"hi\""]];
	auto csv = toCsv!opts(rows);
	assert(csv == "John,30,NYC\n\"a,b\",,\"say \"\"hi\"\"\"\n");
	assert(parseCsv!(string[][], opts)(csv) == rows);
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;

	StringMarkerProbe probe;
	auto parser = CsvParser!()("count\n42\n");
	parser.read(&probe);
	assert(probe.events == [tuple("count", false), tuple("42", true)]);
}

debug(ae_unittest) unittest
{
	import std.typecons : tuple;

	enum options = CsvOptions(',', false);
	StringMarkerProbe probe;
	auto parser = CsvParser!(immutable(char), options)("42,true\n");
	parser.read(&probe);
	assert(probe.events == [tuple("42", true), tuple("true", true)]);
}

debug(ae_unittest) unittest
{
	static struct Row { int count; bool enabled; }
	assert(parseCsv!(Row[])("count,enabled\n42,true\n7,false\n") == [Row(42, true), Row(7, false)]);

	import std.typecons : tuple, Tuple;
	enum opts = CsvOptions(',', false);
	assert(parseCsv!(Tuple!(int, bool)[], opts)("42,true\n") == [tuple(42, true)]);
}

debug(ae_unittest) unittest
{
	auto rows = parseCsv!(string[string][])("a,b\n,x\n\"\",x\n");
	assert(rows[0]["a"] !is null);
	assert(rows[1]["a"] !is null);
	auto parser = CsvParser!()("\"");
	assert(parser.readField() !is null);

	// Compatibility control for non-character code units.
	int[] quoted = ['"', '"'];
	foreach (length; 1 .. quoted.length + 1)
	{
		auto numericParser = CsvParser!int(quoted[0 .. length]);
		assert(numericParser.readField().length == 0);
	}
}

debug(ae_unittest) unittest
{
	static struct S { string s; string e = ""; int x; }
	auto result = toCsv([S()]);
	assert(result == "s,e,x\n,,0\n", result);
}

debug(ae_unittest) unittest
{
	enum opts = CsvOptions(',', false);
	static void check(string csv, string[][] expected)
	{
		auto rows = parseCsv!(string[][], opts)(csv);
		assert(rows == expected, csv);
		foreach (row; rows)
			foreach (field; row)
				assert(field !is null, csv);
	}

	check("a,b,\n", [["a", "b", ""]]);
	check("a,b,", [["a", "b", ""]]);
	check("a,b,\r\nc,\r\n", [["a", "b", ""], ["c", ""]]);
	check(",\n", [["", ""]]);
	check(",", [["", ""]]);
	check(",,\n", [["", "", ""]]);
	check("a,,c\n", [["a", "", "c"]]);
	check(`a,""` ~ "\n", [["a", ""]]);
	check(`"a",` ~ "\n", [["a", ""]]);
	check(`"",`, [["", ""]]);
	check(`""` ~ "\n", [[""]]);
	check("\na\n\n\r\nb\n\n", [["a"], ["b"]]);
	check(`"a"b,c` ~ "\n", [["a", "b", "c"]]);
	check(`"a"b`, [["a", "b"]]);
	check(`"a,`, [["a,"]]);
}

debug(ae_unittest) unittest
{
	enum opts = CsvOptions('\t', false);
	assert(parseCsv!(string[][], opts)("a\t\n\t\r\nb\t") == [["a", ""], ["", ""], ["b", ""]]);
}

debug(ae_unittest) unittest
{
	static struct S { string a = "unset", b = "unset"; }
	assert(parseCsv!(S[])("a,b\n1,\n") == [S("1", "")]);

	// A trailing delimiter in the header names one more, empty, column.
	assert(parseCsv!(string[string][])("a,\n1,2\n") == [["a": "1", "": "2"]]);
}

// The writer can represent every row which has at least one field.
debug(ae_unittest) unittest
{
	enum opts = CsvOptions(',', false);
	string[][] rows = [[""], ["a", ""], ["", ""], [""]];
	auto csv = toCsv!opts(rows);
	assert(csv == "\"\"\na,\n,\n\"\"\n", csv);
	assert(parseCsv!(string[][], opts)(csv) == rows);

	static struct One { string a; }
	auto objects = [One(""), One("x"), One("")];
	auto objectCsv = toCsv(objects);
	assert(objectCsv == "a\n\"\"\nx\n\"\"\n", objectCsv);
	assert(parseCsv!(One[])(objectCsv) == objects);

	// Empty header name
	auto unnamed = [["": "x"]];
	auto unnamedCsv = toCsv(unnamed);
	assert(unnamedCsv == "\"\"\nx\n", unnamedCsv);
	assert(parseCsv!(string[string][])(unnamedCsv) == unnamed);
}

// Mutable and const input; retained text must not alias the input.
debug(ae_unittest) unittest
{
	import std.meta : AliasSeq;
	import ae.utils.textout : StringBuilder;

	static struct Row { string a, b, c; }

	static C[] makeText(C)(string s)
	{
		static if (is(C == immutable))
			return s;
		else
			return s.dup;
	}

	static void overwrite(C)(C[] text)
	{
		static if (!is(C == immutable))
			(cast(char[]) text)[] = 'x';
	}

	foreach (C; AliasSeq!(char, const(char), immutable(char)))
	{
		{
			enum csv = "a,b,c\nplain,\"quo\"\"ted\",\n";
			auto text = makeText!C(csv);
			auto structs = parseCsv!(Row[], CsvOptions.init, C)(text);
			auto maps = parseCsv!(string[string][], CsvOptions.init, C)(text);
			CsvWriter!StringBuilder writer;
			auto parser = CsvParser!C(text);
			parser.read(&writer);
			overwrite(text);

			assert(structs == [Row("plain", `quo"ted`, "")]);
			assert(structs[0].c !is null);
			assert(maps == [["a": "plain", "b": `quo"ted`, "c": ""]]);
			assert(writer.output.finish() == csv);
		}
		{
			enum opts = CsvOptions(',', false);
			enum csv = "plain,\"quo\"\"ted\",\n";
			auto text = makeText!C(csv);
			auto rows = parseCsv!(string[][], opts, C)(text);
			CsvWriter!(StringBuilder, opts) writer;
			auto parser = CsvParser!(C, opts)(text);
			parser.read(&writer);
			overwrite(text);

			assert(rows == [["plain", `quo"ted`, ""]]);
			assert(rows[0][2] !is null);
			assert(writer.output.finish() == csv);
		}
	}
}
