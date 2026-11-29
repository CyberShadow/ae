/**
 * ae.sys.process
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

module ae.sys.process;

version (Posix)
{
	import core.sys.posix.unistd : getlogin;
	import std.process : environment;
	import std.string : fromStringz;
}
version (Windows)
{
	import core.sys.windows.lmcons : UNLEN;
	import core.sys.windows.winbase : GetUserNameW;
	import core.sys.windows.windef : DWORD;
	import core.sys.windows.winnt : WCHAR;
	import ae.sys.windows.exception : wenforce;
	import ae.sys.windows.text : fromWString;
}

/// Get the name of the user that the current process is running under.
// Note: Windows does not have numeric user IDs, which is why this
// cross-platform function always returns a string.
string getCurrentUser()
{
	version (Posix)
		return environment.get("LOGNAME", cast(string)getlogin().fromStringz);
	version (Windows)
	{
		WCHAR[UNLEN + 1] buf;
		DWORD len = buf.length;
		GetUserNameW(buf.ptr, &len).wenforce("GetUserNameW");
		return buf[].fromWString();
	}
}

version (Posix)
{
	import ae.net.sync;
	import ae.sys.signals;

	import std.process;

	/// Asynchronously wait for a process to terminate.
	void asyncWait(Pid pid, void delegate(int status) dg)
	{
		import std.typecons : No;
		auto anchor = new ThreadAnchor(No.daemon);
		bool removed;

		void handler() nothrow @nogc
		{
			{ import ae.utils.cidebug : dlog; import core.sys.posix.pthread : pthread_self; dlog("handler(pthread)", cast(long)pthread_self()); }
			anchor.runAsync(
				{
					if (removed)
					{
						// Race: another SIGCHLD fired before we could
						// call removeSignalHandler in the main thread
						return;
					}

					// Linux may coalesce multiple SIGCHLD into one, so
					// we need to explicitly check if our process exited.
					auto result = tryWait(pid);
					{ import ae.utils.cidebug : dlog; dlog("tryWait(terminated,status)", result.terminated, result.status); }
					if (result.terminated)
					{
						removed = true;
						removeSignalHandler(SIGCHLD, &handler);
						dg(result.status);
						anchor.close();
					}
				});
		}

		addSignalHandler(SIGCHLD, &handler);

		// The process may have exited before the handler was registered,
		// in which case we would never get a SIGCHLD for it.
		handler();
	}

	debug(ae_unittest) import ae.sys.timing, ae.net.asockets;

	debug(ae_unittest) unittest
	{
		import ae.utils.cidebug;
		import core.stdc.stdio : fprintf, stderr;
		import core.sys.posix.pthread : pthread_self;
		import core.sys.posix.sys.wait : waitpid, WNOHANG;

		enabled = true;
		scope(exit) enabled = false;
		int failures;
		foreach (iteration; 0 .. 20)
		{
			string order;
			dlogReset();
			dlog("main-thread", cast(long)pthread_self());

			auto pid = spawnProcess(["sleep", "1"]);
			dlog("spawned(pid)", pid.processID);
			asyncWait(pid, (int status) { assert(status == 0); order ~= "b"; dlog("b"); });
			setTimeout({ order ~= "a"; dlog("a"); },  500.msecs);
			setTimeout({ order ~= "c"; dlog("c"); }, 1500.msecs);
			dlog("loop-start");
			socketManager.loop();
			dlog("loop-returned");

			if (order != "abc")
			{
				failures++;
				int status;
				auto pidNum = pid.processID;
				auto r = waitpid(pidNum, &status, WNOHANG);
				fprintf(stderr, "CIDEBUG iteration %d: order=%.*s waitpid(WNOHANG)=%d status=%d\n",
					iteration, cast(int)order.length, order.ptr, r, status);
				dlogDump();
				if (r == 0)
					waitpid(pidNum, &status, 0);
			}
		}
		fprintf(stderr, "CIDEBUG asyncWait test: %d/20 failures\n", failures);
		assert(failures == 0);
	}

	// The process exits before asyncWait is called.
	debug(ae_unittest) unittest
	{
		import core.sys.posix.signal : siginfo_t;
		import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOWAIT;

		auto pid = spawnProcess(["true"]);

		// Wait for the process to exit, without reaping it.
		siginfo_t info;
		auto ret = waitid(idtype_t.P_PID, pid.processID, &info, WEXITED | WNOWAIT);
		assert(ret == 0);

		bool called;
		asyncWait(pid, (int status) { assert(status == 0); called = true; });
		socketManager.loop();

		assert(called);
	}
}

version (Windows)
{
	import std.process : Pid, spawnProcess;
	import ae.net.asockets : WindowsProcessExitWaiter;

	/// Asynchronously wait for a process to terminate.
	void asyncWait(Pid pid, void delegate(int status) dg)
	{
		new WindowsProcessExitWaiter(pid.osHandle, dg);
	}

	debug(ae_unittest) import ae.sys.timing, ae.net.asockets;

	debug(ae_unittest) unittest
	{
		import core.sys.windows.winbase : GetCurrentThreadId;

		auto loopThread = GetCurrentThreadId();
		int  gotCode    = -1;
		uint cbThread;

		// "exit 42" as a single /c arg — D quotes each arg, so ["exit","42"]
		// becomes "exit" "42" which cmd ignores; the single-arg form is correct.
		auto pid = spawnProcess(["cmd", "/c", "exit 42"]);
		asyncWait(pid, (int code) {
			gotCode  = code;
			cbThread = GetCurrentThreadId();
		});
		socketManager.loop();

		assert(gotCode == 42, "expected exit code 42");
		assert(cbThread == loopThread, "callback ran on wrong thread");
	}
}
