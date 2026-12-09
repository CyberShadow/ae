/**
 * Registries of named implementations (plug-ins); unrelated to the Windows registry.
 *
 * Threads attached via thread_attachThis without running TLS module
 * constructors see empty module-level registries.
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

module ae.utils.registry;

import std.algorithm : countUntil, filter, map;
import std.array : array, join;
import std.format : format;

/// Named implementations of T, registered by module constructors.
/// Conflicts are reported on access, with the names of the registering modules.
/// Use as a thread-local variable, filled by static this(). Each thread
/// constructs its own instances on first access.
struct Registry(T)
if (is(T == class) || is(T == interface))
{
	/// Constructs the implementation on first access and must return non-null.
	/// Called at most once per entry per thread unless it throws.
	alias Factory = T delegate();

	/// Noun phrase identifying the implementation in error messages.
	string what;

	/// Instructions for fixing a missing or ambiguous implementation.
	string hint;

	/// Initialize the registry with the description and hint used in diagnostics.
	this(string what, string hint)
	{
		this.what = what;
		this.hint = hint;
	}

	/// Register a factory. Conflicting registrations are recorded.
	void register(string name, Factory factory, string source = __MODULE__)
	{
		entries ~= Entry(name, source, factory);
	}

	/// True if nothing is registered.
	@property bool empty() const
	{
		return entries.length == 0;
	}

	/// List names in registration order without constructing implementations.
	@property const(string)[] names() const
	{
		return entries.map!(entry => entry.name).array;
	}

	/// Resolve the uniquely registered factory with this name.
	T get(string name)
	{
		auto index = entries.countUntil!(entry => entry.name == name);
		if (index < 0)
			throw new Exception(format!`No %s named "%s" is registered (registered: %s).`
				(what, name, describe(entries)));
		if (entries[index + 1 .. $].countUntil!(entry => entry.name == name) >= 0)
			throw new Exception(format!`More than one %s named "%s" is registered: %s.`
				(what, name, describe(entries.filter!(entry => entry.name == name))));
		return construct(index);
	}

	/// Resolve the sole registered factory.
	@property T the()
	{
		if (empty)
			throw new Exception(format!"No %s is registered. %s"(what, hint));
		if (entries.length > 1)
			throw new Exception(format!"More than one %s is registered: %s. %s"
				(what, describe(entries), hint));
		return construct(0);
	}

private:
	static struct Entry
	{
		string name, source;
		Factory factory;
		T instance;
	}

	Entry[] entries;

	static string describe(R)(R entries)
	{
		return entries.map!(entry => format!"%s (%s)"(entry.name, entry.source)).join(", ");
	}

	T construct(size_t index)
	{
		auto instance = entries[index].instance;
		if (instance is null)
		{
			instance = entries[index].factory();
			assert(instance !is null, "Registry factory returned null");
			// A factory may register more entries and relocate the array.
			entries[index].instance = instance;
		}
		return instance;
	}
}

debug(ae_unittest) unittest
{
	import std.algorithm.searching : canFind;
	import std.exception : collectException;

	auto r = Registry!Object("thing", "Fix it.");
	assert(r.empty);
	assert(collectException(r.the).msg == "No thing is registered. Fix it.");

	int constructions;

	Object construct()
	{
		constructions++;
		return new Object;
	}

	r.register("a", &construct);
	assert(!r.empty);
	assert(r.names == ["a"]);
	assert(constructions == 0);

	auto a = r.the;
	assert(a !is null);
	assert(constructions == 1);
	assert(r.the is a);
	assert(r.get("a") is a);
	assert(constructions == 1);

	r.register("b", &construct);
	auto ambiguous = collectException(r.the).msg;
	assert(ambiguous.canFind("More than one thing"));
	assert(ambiguous.canFind("a (" ~ __MODULE__ ~ ")"));
	assert(ambiguous.canFind("b (" ~ __MODULE__ ~ ")"));
	assert(constructions == 1);

	auto b = r.get("b");
	assert(b !is null && b !is a);
	assert(constructions == 2);
	assert(collectException(r.get("c")).msg.canFind(`named "c"`));

	r.register("a", &construct, "other.module");
	auto duplicate = collectException(r.get("a")).msg;
	assert(duplicate.canFind(`More than one thing named "a"`));
	assert(duplicate.canFind("a (" ~ __MODULE__ ~ ")"));
	assert(duplicate.canFind("a (other.module)"));
	assert(constructions == 2);
}

debug(ae_unittest) private Registry!Object testThreadRegistry;

debug(ae_unittest) unittest
{
	import core.thread : Thread;

	testThreadRegistry = Registry!Object("thing", "Fix it.");
	scope(exit) testThreadRegistry = Registry!Object.init;
	testThreadRegistry.register("a", () => new Object);
	auto mainInstance = testThreadRegistry.the;

	auto worker = new Thread({
		assert(testThreadRegistry.empty);
		testThreadRegistry = Registry!Object("thing", "Fix it.");
		testThreadRegistry.register("a", () => new Object);
		auto workerInstance = testThreadRegistry.the;
		assert(workerInstance !is null && workerInstance !is mainInstance);
		assert(testThreadRegistry.the is workerInstance);
	});
	worker.start();
	worker.join();
	assert(testThreadRegistry.the is mainInstance);
}

debug(ae_unittest) unittest
{
	auto registry = Registry!Object("thing", "Fix it.");
	int calls;
	registry.register("first", {
		calls++;
		foreach (i; 0 .. 256)
			registry.register("other", () => new Object);
		return new Object;
	});

	auto first = registry.the;
	assert(registry.get("first") is first);
	assert(calls == 1);
}
