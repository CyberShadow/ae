/**
 * Windows directory change notifications.
 *
 * License:
 *   This Source Code Form is subject to the terms of
 *   the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 *   distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module ae.sys.windows.dirwatch;

version (Windows):

import core.sys.windows.windows;
import std.utf : toUTF16z;

import ae.net.asockets : IocpOp, IocpOpKind, IocpParticipant, isIocpEventLoop, socketManager;
import ae.sys.windows.exception : WindowsException, wenforce;
import ae.sys.windows.iocp : CancelIoEx, ERROR_NOTIFY_ENUM_DIR;

static assert(isIocpEventLoop,
	"ae.sys.windows.dirwatch requires the IOCP event loop (version=IOCP, the default).");

/// Watches one directory with ReadDirectoryChangesW on the IOCP event loop,
/// delivering the change records of each completed read on the loop thread.
/// Construct, start and close the watcher on the same event-loop thread,
/// because the directory handle is associated with that thread's port.
final class DirectoryWatcher : IocpParticipant
{
	/// FILE_NOTIFY_CHANGE_* flags.
	enum Filter : DWORD
	{
		fileName = FILE_NOTIFY_CHANGE_FILE_NAME,
		dirName = FILE_NOTIFY_CHANGE_DIR_NAME,
		attributes = FILE_NOTIFY_CHANGE_ATTRIBUTES,
		size = FILE_NOTIFY_CHANGE_SIZE,
		lastWrite = FILE_NOTIFY_CHANGE_LAST_WRITE,
		lastAccess = FILE_NOTIFY_CHANGE_LAST_ACCESS,
		creation = FILE_NOTIFY_CHANGE_CREATION,
		security = FILE_NOTIFY_CHANGE_SECURITY,
	}

	/// FILE_ACTION_* values.
	enum Action : DWORD { added = 1, removed, modified, renamedOldName, renamedNewName }

	/// One record. name is relative to the watched directory, raw UTF-16 as
	/// reported (it may be a short 8.3 name, and contains backslashes when
	/// watching a subtree). It points into the watcher's buffer and is valid
	/// only during the handler call.
	static struct Change
	{
		Action action; ///
		const(wchar)[] name; ///
	}

	/// Records of one completed read, in order. Never empty.
	void delegate(scope const(Change)[] changes) handleChanges;
	/// The system discarded records. The watch continues; re-examine the directory.
	void delegate() handleOverflow;
	/// The system ended the watch (e.g. deletion reports ERROR_ACCESS_DENIED).
	/// The handle is already closed and no further handlers are called.
	void delegate(uint win32Error) handleEnd;

	/// Open path and associate it with the event loop.
	/// Throws WindowsException on failure.
	this(string path, Filter filter, bool subtree = false, size_t bufferSize = 64 * 1024)
	{
		auto directory = CreateFileW(path.toUTF16z, FILE_LIST_DIRECTORY,
			FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null,
			OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, null);
		if (directory == INVALID_HANDLE_VALUE)
		{
			auto error = GetLastError();
			throw new WindowsException(error, "CreateFileW failed for directory: " ~ path);
		}
		this(directory, filter, subtree, bufferSize);
	}

	/// Adopt an open directory handle (FILE_LIST_DIRECTORY, FILE_FLAG_OVERLAPPED,
	/// FILE_FLAG_BACKUP_SEMANTICS). The watcher owns and closes it.
	/// bufferSize must be a positive multiple of DWORD.sizeof and fit in a DWORD.
	this(HANDLE directory, Filter filter, bool subtree = false, size_t bufferSize = 64 * 1024)
	{
		scope (failure) CloseHandle(directory);
		assert(bufferSize && bufferSize <= DWORD.max && bufferSize % DWORD.sizeof == 0);
		_buffer = new uint[bufferSize / DWORD.sizeof];
		_filter = filter;
		_subtree = subtree;
		_directory = directory;
		_op.kind = IocpOpKind.dirChange;

		auto port = socketManager.getIocpPort();
		auto associated = CreateIoCompletionPort(directory, port, cast(ULONG_PTR)cast(void*)this, 0);
		wenforce(associated == port, "CreateIoCompletionPort failed for directory watch");
	}

	/// Issue the first read. All handlers must be set.
	/// Throws WindowsException if ReadDirectoryChangesW fails.
	void start()
	{
		assert(!_started && _directory !is null);
		assert(handleChanges && handleOverflow && handleEnd);
		_started = true;
		socketManager.addParticipant(this);
		if (auto error = _armRead())
		{
			_teardown();
			throw new WindowsException(error, "ReadDirectoryChangesW failed");
		}
	}

	/// Stop watching. No handler is called after this returns. May be called
	/// from a handler. Must not be called before start() or after handleEnd.
	void close()
	{
		assert(_started && !_closing && _directory !is null);
		_closing = true;
		socketManager.retireIocpOps(this);
		if (!CancelIoEx(_directory, &_op.overlapped))
		{
			auto error = GetLastError();
			if (error != ERROR_NOT_FOUND)
				throw new WindowsException(error, "CancelIoEx failed for directory watch");
		}
	}

	/// The directory handle, valid until close() or handleEnd.
	HANDLE handle()
	{
		return _directory;
	}

	override bool iocpHasNonDaemonWork()
	{
		return _started;
	}

	override void iocpOnComplete(IocpOp*, DWORD bytes, uint status)
	{
		if (_closing)
		{
			_teardown();
			return;
		}

		if (status == ERROR_NOTIFY_ENUM_DIR || (status == 0 && bytes == 0))
			handleOverflow();
		else if (status != 0)
		{
			_end(status);
			return;
		}
		else
		{
			_changes.length = 0;
			_changes.assumeSafeAppend();
			for (size_t offset = 0; ;)
			{
				auto info = cast(FILE_NOTIFY_INFORMATION*)(cast(ubyte*)_buffer.ptr + offset);
				auto name = info.FileName()[0 .. info.FileNameLength / wchar.sizeof];
				_changes ~= Change(cast(Action)info.Action, name);
				if (!info.NextEntryOffset)
					break;
				offset += info.NextEntryOffset;
			}
			handleChanges(_changes);
		}

		if (_closing)
			_teardown();
		else if (auto error = _armRead())
			_end(error);
	}

	override void iocpUserPost(DWORD) { assert(false); }

private:
	HANDLE _directory;
	IocpOp _op;
	uint[] _buffer;
	Change[] _changes;
	Filter _filter;
	bool _subtree;
	bool _started;
	bool _closing;

	uint _armRead()
	{
		_op.overlapped = OVERLAPPED.init;
		socketManager.retainIocpOp(&_op, this);
		DWORD got;
		if (ReadDirectoryChangesW(_directory, _buffer.ptr, cast(DWORD)(_buffer.length * uint.sizeof),
			_subtree, _filter, &got, &_op.overlapped, null))
			return 0;
		auto error = GetLastError();
		if (error == ERROR_IO_PENDING)
			return 0;
		socketManager.rollbackIocpSubmission(&_op, this);
		return error;
	}

	void _teardown()
	{
		CloseHandle(_directory);
		_directory = null;
		_started = false;
		socketManager.removeParticipant(this);
	}

	void _end(uint error)
	{
		_teardown();
		handleEnd(error);
	}
}

// Windows directory notifications are exercised through the real filesystem.
debug(ae_unittest) private string makeDirWatchTestDirectory(string testName)
{
	import core.sys.windows.windows : GetCurrentProcessId;
	import std.file : mkdir, tempDir;
	import std.format : format;
	import std.path : buildPath;

	auto path = buildPath(tempDir(), format("ae-dirwatch-%s-%s",
		GetCurrentProcessId(), testName));
	mkdir(path);
	return path;
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog;
	import core.sys.windows.windows : MoveFileExW, MOVEFILE_REPLACE_EXISTING;
	import std.file : append, mkdir, rmdirRecurse, rename, rmdir, write;
	import std.path : buildPath;
	import std.utf : toUTF16z;

	alias Action = DirectoryWatcher.Action;
	alias Change = DirectoryWatcher.Change;
	alias Filter = DirectoryWatcher.Filter;
	auto root = makeDirWatchTestDirectory("records");
	scope(exit) rmdirRecurse(root);
	auto watched = buildPath(root, "watched");
	mkdir(watched);
	auto a = buildPath(watched, "a");
	auto replacement = buildPath(watched, "tmp");
	auto child = buildPath(watched, "child");
	auto outside = buildPath(root, "moved");
	auto inside = buildPath(watched, "moved");
	write(replacement, "replacement");
	write(outside, "incoming");

	const Change[] expected = [
		Change(Action.added, "b"w),
		Change(Action.added, "c"w),
		Change(Action.added, "d"w),
		Change(Action.added, "a"w),
		Change(Action.modified, "a"w),
		Change(Action.removed, "a"w),
		Change(Action.renamedOldName, "tmp"w),
		Change(Action.renamedNewName, "a"w),
		Change(Action.added, "child"w),
		Change(Action.removed, "child"w),
		Change(Action.added, "moved"w),
		Change(Action.removed, "moved"w),
	];
	void delegate()[] next = [
		null,
		null,
		{ write(a, ""); },
		{ append(a, "another write"); },
		{ assert(MoveFileExW(replacement.toUTF16z, a.toUTF16z, MOVEFILE_REPLACE_EXISTING)); },
		null, // The replace operation produces three ordered records.
		null,
		{ mkdir(child); },
		{ rmdir(child); },
		{ rename(outside, inside); },
		{ rename(inside, outside); },
		null,
	];

	auto watcher = new DirectoryWatcher(watched,
		cast(Filter)(Filter.fileName | Filter.dirName | Filter.size | Filter.lastWrite));
	size_t received;
	bool sawQueuedBatch;
	watcher.handleChanges = (scope const(Change)[] changes) {
		assert(changes.length != 0, "change batches must contain records");
		auto before = received;
		foreach (ref const change; changes)
		{
			if (received == expected.length)
				break;
			if (change.action == expected[received].action && change.name == expected[received].name)
			{
				received++;
				if (next[received - 1] !is null)
					break;
			}
		}

		if (before < 3 && received - before >= 2)
			sawQueuedBatch = true;

		if (received == expected.length)
			watcher.close();
		else if (received != before && next[received - 1] !is null)
			next[received - 1]();
	};
	watcher.handleOverflow = { assert(false, "unexpected overflow during record sequence"); };
	watcher.handleEnd = (uint) { assert(false, "watch ended during record sequence"); };

	watcher.start();
	// The outstanding read can complete on the first change. Remaining
	// changes queue together before the event loop submits its next read.
	write(buildPath(watched, "b"), "");
	write(buildPath(watched, "c"), "");
	write(buildPath(watched, "d"), "");
	loopWithWatchdog("directory change records did not arrive in order");
	assert(received == expected.length);
	assert(sawQueuedBatch, "queued directory records were not delivered together");
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog;
	import core.sys.windows.windows : Sleep;
	import std.conv : to;
	import std.file : rmdirRecurse, write;
	import std.path : buildPath;

	alias Action = DirectoryWatcher.Action;
	alias Change = DirectoryWatcher.Change;
	alias Filter = DirectoryWatcher.Filter;
	auto path = makeDirWatchTestDirectory("overflow");
	scope(exit) rmdirRecurse(path);
	auto watcher = new DirectoryWatcher(path, Filter.fileName, false, 4096);

	int overflows;
	bool sawLaterChange;
	watcher.handleChanges = (scope const(Change)[] changes) {
		foreach (ref const change; changes)
			if (change.action == Action.added && change.name == "after-overflow"w)
			{
				assert(overflows == 1);
				sawLaterChange = true;
				watcher.close();
				break;
			}
	};
	watcher.handleOverflow = {
		assert(++overflows == 1, "expected one overflow");
		write(buildPath(path, "after-overflow"), "");
	};
	watcher.handleEnd = (uint error) {
		assert(false, "overflow ended the watch with error " ~ error.to!string);
	};

	watcher.start();
	// Let the first read complete. Subsequent changes fill the kernel
	// buffer while the event loop has yet to consume that completion.
	write(buildPath(path, "prime"), "");
	Sleep(100);
	foreach (i; 0 .. 2000)
		write(buildPath(path, "noise-" ~ i.to!string), "");
	Sleep(100);

	loopWithWatchdog("watch did not deliver a new change after overflow");
	assert(overflows == 1 && sawLaterChange);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog;
	import core.sys.windows.windows : ERROR_ACCESS_DENIED, RemoveDirectoryW;
	import std.utf : toUTF16z;

	auto path = makeDirWatchTestDirectory("end");
	auto watcher = new DirectoryWatcher(path, DirectoryWatcher.Filter.fileName);
	int ends;
	watcher.handleChanges = (scope const(DirectoryWatcher.Change)[]) {
		assert(false, "directory deletion unexpectedly produced child records");
	};
	watcher.handleOverflow = { assert(false, "directory deletion caused overflow"); };
	watcher.handleEnd = (uint error) {
		assert(error == ERROR_ACCESS_DENIED);
		assert(watcher.handle is null, "end callback ran before the handle closed");
		ends++;
	};

	watcher.start();
	assert(RemoveDirectoryW(path.toUTF16z), "could not delete the watched directory");
	loopWithWatchdog("deleting the directory did not end the watch");
	assert(ends == 1);
	assert(!watcher.iocpHasNonDaemonWork());
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog, socketManager;
	import std.file : rmdirRecurse, write;
	import std.path : buildPath;

	auto path = makeDirWatchTestDirectory("close-in-handler");
	scope(exit) rmdirRecurse(path);
	auto watcher = new DirectoryWatcher(path, DirectoryWatcher.Filter.fileName);
	int batches;
	watcher.handleChanges = (scope const(DirectoryWatcher.Change)[] changes) {
		assert(++batches == 1, "change callback ran after close");
		assert(changes.length && changes[0].name == "first"w);
		watcher.close();
		write(buildPath(path, "after-close"), "");
	};
	watcher.handleOverflow = { assert(false, "unexpected overflow around close"); };
	watcher.handleEnd = (uint) { assert(false, "close delivered an end callback"); };

	watcher.start();
	write(buildPath(path, "first"), "");
	loopWithWatchdog("closing in a change handler left the loop active");
	assert(batches == 1);
	assert(!socketManager.hasIocpOps(watcher));
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog;
	import core.sys.windows.windows;
	import std.conv : to;
	import std.file : rmdir;
	import std.stdio : stderr;
	import std.utf : toUTF16, toUTF16z;

	auto path = makeDirWatchTestDirectory("raw-name");
	scope(exit) rmdir(path);
	// Construct the code unit directly. A Unicode escape would require
	// a scalar value, and UTF conversion must never touch this leaf.
	immutable wchar[2] leaf = ['x', cast(wchar)0xD800];
	auto nativeName = path.toUTF16 ~ "\\"w ~ leaf[] ~ cast(wchar)0;
	auto file = CreateFileW(nativeName.ptr, GENERIC_WRITE, 0,
		null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null);
	if (file == INVALID_HANDLE_VALUE)
	{
		auto error = GetLastError();
		assert(error == ERROR_INVALID_NAME || error == ERROR_NO_UNICODE_TRANSLATION,
			"CreateFileW failed for raw name with error " ~ error.to!string);
		stderr.writeln("Skipping raw UTF-16 name test. Filesystem rejected the name (", error, ").");
		return;
	}
	assert(CloseHandle(file));
	assert(DeleteFileW(nativeName.ptr));

	// Verify filesystem support before arming, then create the same
	// native name under the watch and delete it through the wide API.
	auto watcher = new DirectoryWatcher(path, DirectoryWatcher.Filter.fileName);
	bool sawRawName;
	watcher.handleChanges = (scope const(DirectoryWatcher.Change)[] changes) {
		assert(changes.length != 0);
		assert(changes[0].action == DirectoryWatcher.Action.added);
		assert(changes[0].name == leaf[], "watch changed the raw UTF-16 code units");
		sawRawName = true;
		watcher.close();
	};
	watcher.handleOverflow = { assert(false, "raw-name watch overflowed"); };
	watcher.handleEnd = (uint) { assert(false, "raw-name watch ended"); };

	watcher.start();
	file = CreateFileW(nativeName.ptr, GENERIC_WRITE, 0,
		null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, null);
	assert(file != INVALID_HANDLE_VALUE);
	scope(exit) assert(DeleteFileW(nativeName.ptr));
	assert(CloseHandle(file));
	loopWithWatchdog("watch did not deliver the raw UTF-16 name");
	assert(sawRawName);
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog, onNextTick, socketManager;
	import core.sys.windows.windows;
	import std.file : rmdirRecurse, write;
	import std.path : buildPath;
	import std.utf : toUTF16z;

	auto path = makeDirWatchTestDirectory("adopted-handle");
	scope(exit) rmdirRecurse(path);
	auto handle = CreateFileW(path.toUTF16z, FILE_LIST_DIRECTORY,
		FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null,
		OPEN_EXISTING, FILE_FLAG_OVERLAPPED | FILE_FLAG_BACKUP_SEMANTICS, null);
	assert(handle != INVALID_HANDLE_VALUE);
	auto watcher = new DirectoryWatcher(handle, DirectoryWatcher.Filter.fileName);
	assert(watcher.handle is handle);
	int batches;
	watcher.handleChanges = (scope const(DirectoryWatcher.Change)[] changes) {
		assert(++batches == 1);
		assert(changes.length && changes[0].action == DirectoryWatcher.Action.added
			&& changes[0].name == "adopted"w);
		// Close after the callback returns, when another read is pending.
		onNextTick(socketManager, { watcher.close(); });
	};
	watcher.handleOverflow = { assert(false, "adopted watch overflowed"); };
	watcher.handleEnd = (uint) { assert(false, "closing adopted watch delivered an end callback"); };

	watcher.start();
	write(buildPath(path, "adopted"), "");
	loopWithWatchdog("adopted directory handle did not deliver its event and drain");
	assert(batches == 1);
	assert(!socketManager.hasIocpOps(watcher));
	DWORD flags;
	auto valid = GetHandleInformation(handle, &flags);
	assert(!valid && GetLastError() == ERROR_INVALID_HANDLE, "watch leaked its adopted handle");
}

debug(ae_unittest) unittest
{
	import ae.sys.windows.exception : WindowsException;
	import core.sys.windows.windows : ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND;
	import std.exception : collectException;
	import std.file : rmdir;
	import std.path : buildPath;

	auto path = makeDirWatchTestDirectory("missing");
	scope(exit) rmdir(path);
	auto error = collectException!WindowsException(
		new DirectoryWatcher(buildPath(path, "missing"), DirectoryWatcher.Filter.fileName));
	assert(error !is null, "opening a missing directory must throw WindowsException");
	assert(error.code == ERROR_FILE_NOT_FOUND || error.code == ERROR_PATH_NOT_FOUND);
}
