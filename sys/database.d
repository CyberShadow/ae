/**
 * Higher-level wrapper around ae.sys.sqlite3.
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

module ae.sys.database;

import std.conv;
import std.exception;
import std.typecons;

import ae.sys.sqlite3;
public import ae.sys.sqlite3 : SQLiteException;
debug(DATABASE) import std.stdio : stderr;

/// A higher-level wrapper around `SQLite`,
/// providing automatic initialization,
/// cached prepared statements,
/// and schema migrations.
struct Database
{
	/// Database file name.
	string dbFileName;

	/// Schema definition, starting with the initial version, and followed by migration instructions.
	/// SQLite `user_version` is used to keep track of the current version.
	/// Successive versions of applications should only extend this array by adding new items at the end.
	string[] schema;

	/// Called with every newly opened connection, after any migrations.
	/// Use this for per-connection settings, such as most `PRAGMA`s.
	void delegate(SQLite db) onOpen;

	this(string dbFileName, string[] schema = null, void delegate(SQLite db) onOpen = null)
	{
		this.dbFileName = dbFileName;
		this.schema = schema;
		this.onOpen = onOpen;
	} ///

	/// Return an `SQLite.PreparedStatement`, caching it.
	/// The connection owns the statement. It is valid only while a
	/// `Database` sharing that connection remains alive.
	SQLite.PreparedStatement stmt(string sql)()
	{
		return stmt(sql);
	}

	/// ditto
	SQLite.PreparedStatement stmt(string sql)
	{
		debug(DATABASE) stderr.writeln(sql);
		auto connection = db;
		auto pstatement = sql.ptr in instance.cache;
		if (pstatement)
			return *pstatement;

		auto statement = connection.prepare(sql);
		enforce(statement, "Statement compilation failed: " ~ sql);
		return instance.cache[sql.ptr] = statement;
	}

	private struct SQLiteContainer
	{
		typeof(scoped!SQLite(null)) ptr;
		SQLite.PreparedStatement[const(void)*] cache;

		~this()
		{
			foreach (statement; cache)
				destroy(statement);
			cache = null;
		}
	}
	private RefCounted!(SQLiteContainer, RefCountedAutoInitialize.no) instance;

	/// Return a handle to the database, creating it first if necessary.
	@property SQLite db()
	{
		if (instance !is typeof(instance).init)
			return instance.ptr;

		instance = refCounted(SQLiteContainer(scoped!SQLite(dbFileName)));
		scope(failure) instance = typeof(instance).init;

		auto db = &instance.ptr;

		// Protect against locked database due to queries from command
		// line or cron
		db.exec("PRAGMA busy_timeout = 100;");

		if (schema !is null)
		{
			auto userVersion = stmt!"PRAGMA user_version".iterate().selectValue!int;
			if (userVersion != schema.length)
			{
				enforce(userVersion <= schema.length, "Database schema version newer than latest supported by this program!");
				while (userVersion < schema.length)
				{
					auto upgradeInstruction = schema[userVersion];
					db.exec("BEGIN TRANSACTION;");
					db.exec(upgradeInstruction);
					userVersion++;
					db.exec("PRAGMA user_version = " ~ text(userVersion));
					db.exec("COMMIT TRANSACTION;");
				}
			}
		}

		if (onOpen)
			onOpen(*db);

		return *db;
	}
}

debug(ae_unittest) unittest
{
	int opened;
	auto database = Database(":memory:", [
		"CREATE TABLE [Test] ([Value] INTEGER);",
	], (SQLite db) {
		opened++;
		// Runs after migrations
		db.exec("INSERT INTO [Test] VALUES (1);");
	});
	assert(opened == 0, "Connection should be opened lazily");
	assert(database.stmt!"SELECT COUNT(*) FROM [Test]".iterate().selectValue!int == 1);
	assert(database.stmt!"SELECT SUM([Value]) FROM [Test]".iterate().selectValue!int == 1);
	assert(opened == 1);
}

debug(ae_unittest) unittest
{
	auto escapedIterator()
	{
		auto database = Database(":memory:");
		return database.stmt!"SELECT 1".iterate();
	}

	auto iterator = escapedIterator();
	assertThrown(iterator.selectValue!int);
	assertThrown(iterator.stmt.iterate());
}

version (linux)
debug(ae_unittest) unittest
{
	import core.sys.posix.stdlib : mkstemp;
	import core.sys.posix.unistd : close;
	import std.algorithm.searching : count;
	import std.file : SpanMode, dirEntries, readLink, remove, tempDir;
	import std.path : buildPath;

	enum fdPath = "/proc/self/fd";
	auto templatePath = (buildPath(tempDir(), "ae-database-XXXXXX") ~ '\0').dup;
	auto fd = mkstemp(templatePath.ptr);
	enforce(fd >= 0, "Could not create temporary database file");
	auto path = templatePath[0 .. $ - 1].idup;
	scope(exit) remove(path);
	string target;
	{
		scope(exit) enforce(close(fd) == 0, "Could not close temporary file descriptor");
		target = readLink(buildPath(fdPath, to!string(fd)));
	}

	size_t countDatabaseDescriptors()
	{
		return dirEntries(fdPath, SpanMode.shallow).count!(entry => readLink(entry.name) == target);
	}

	{
		auto database = Database(path);
		assert(database.stmt!"SELECT 1".iterate().selectValue!int == 1);
		assert(countDatabaseDescriptors() > 0, "Expected an open database file descriptor");
	}
	assert(countDatabaseDescriptors() == 0, "Database file descriptor still open after scope exit");

	SQLite.PreparedStatement statement;
	{
		auto database = Database(path);
		statement = database.db.prepare("SELECT 1");
		assert(statement.iterate().selectValue!int == 1);
	}
	assert(countDatabaseDescriptors() > 0, "Expected the uncached statement to keep the database open");
	destroy(statement);
	assert(countDatabaseDescriptors() == 0, "Database file descriptor still open after statement destruction");
}

/// Return the first value of the given iterator.
/// Can be used to select the only value of an SQL query
/// (such as `"SELECT COUNT(*) FROM ..."`).
T selectValue(T, Iter)(Iter iter)
{
	foreach (T val; iter)
		return val;
	throw new Exception("No results for query");
}
