/**
 * ae.net.sync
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

module ae.net.sync;

import core.atomic;
import core.sync.semaphore;
import core.thread;

import std.exception;
import std.socket;
import std.typecons : Flag, Yes;

import ae.net.asockets;

/**
	An object which allows calling a function in a different thread.
	Create ThreadAnchor in the main thread (the thread in which the
	code will run in), and then call runWait or runAsync from a
	different thread.

	The main thread must be running an unblocked ae.net.asockets
	event loop.

	Example:
	---
	void onConnect(TcpConnection socket)
	{
		auto mainThread = thisThread;
		new Thread({
			string s = readln();
			mainThread.runAsync({
				socket.send(s);
				socket.disconnect();
			});
		}).start();
	}
	---
**/

final class ThreadAnchor : TcpConnection
{
private:
	alias Dg = void delegate();

	static struct Command
	{
		Dg dg;
		Semaphore* semaphore;
	}

	enum queueSize = 1024;

	final static class AnchorSocket : TcpConnection
	{
		Socket pinger;

		// Ensure the GC can reach delegates
		// Must be preallocated - can't allocate in signal handlers
		static struct Slot
		{
			Command command;
			shared bool ready;
		}

		Slot[queueSize] queue;
		// Absolute indices wrap safely because queueSize is a power of two.
		shared size_t writeIndex;
		shared size_t readIndex;

		// Best-effort attempt at keeping `AnchorSocket` alive
		// (non-daemon) when there are in-flight submissions,
		// even when `daemon==true`.
		// For this to work reliably, the target thread's event loop
		// must have some reason to not exit (other than this
		// `ThreadAnchor`) up until `runAsync` (in the sender thread)
		// returns.
		shared size_t numPending;
		bool daemon;

		this(bool daemon)
		{
			auto pair = tcpSocketPair();
			super(pair[0]);
			pinger = pair[1];
			this.handleReadData = &onReadData;
			this.daemon = daemon;
			this.daemonRead = daemon;
		}

		void onReadData(Data data)
		{
			while (true)
			{
				auto index = atomicLoad!(MemoryOrder.raw)(readIndex);
				auto slot = &queue[index % queueSize];
				if (!atomicLoad!(MemoryOrder.acq)(slot.ready))
					break;

				auto command = slot.command;
				slot.command = Command.init;
				atomicStore!(MemoryOrder.raw)(slot.ready, false);
				atomicStore!(MemoryOrder.rel)(readIndex, index + 1);

				command.dg();
				if (command.semaphore)
					command.semaphore.notify();
				auto remaining = atomicOp!"-="(numPending, 1);
				daemonRead = daemon && remaining == 0;
			}
		}
	}

	AnchorSocket socket;

	void sendCommand() nothrow @nogc
	{
		// https://github.com/dlang/phobos/pull/4273
		(cast(void delegate() nothrow @nogc)&sendCommandImpl)();
	}

	void sendCommandImpl()
	{
		static immutable ubyte[1] ping;
		socket.pinger.send(ping[]);
	}

	size_t reserve() nothrow @nogc
	{
		auto index = atomicOp!"+="(socket.writeIndex, 1) - 1;
		if (index - atomicLoad!(MemoryOrder.acq)(socket.readIndex) >= queueSize)
			assert(false, "ThreadAnchor queue overrun");
		return index;
	}

	void publish(size_t index, Command command) nothrow @nogc
	{
		auto slot = &socket.queue[index % queueSize];
		slot.command = command;
		atomicOp!"+="(socket.numPending, 1);
		socket.daemonRead = false;
		atomicStore!(MemoryOrder.rel)(slot.ready, true);
		sendCommand();
	}

	void runCommand(Command command) nothrow @nogc
	{
		assert(command.dg);
		publish(reserve(), command);
	}

public:
	/// Constructor.
	/// Params:
	///  daemon  = If `Yes.daemon` (the default), don't block the event
	///            loop from exiting until `close` is called.
	this(Flag!"daemon" daemon = Yes.daemon)
	{
		socket = new AnchorSocket(daemon);
	}

	/// Pre-signal that a pending operation will be submitted later
	/// via `runAsync`. Keeps the event loop alive (by temporarily
	/// making this a non-daemon socket) until the callback completes.
	/// Must be called from the event loop thread.
	void armPending() nothrow @nogc
	{
		socket.daemonRead = false;
	}

	/// Cancel a previous `armPending` call. Restores the daemon state
	/// so this socket no longer prevents the event loop from exiting.
	/// Must be called from the event loop thread.
	void disarmPending() nothrow @nogc
	{
		socket.daemonRead = socket.daemon;
	}

	/// Run the specified delegate in the origin thread,
	/// without waiting for it to finish.
	void runAsync(Dg dg) nothrow @nogc
	{
		runCommand(Command(dg));
	}

	/// Run the specified delegate in the origin thread,
	/// and wait for it to finish.
	void runWait(Dg dg)
	{
		scope semaphore = new Semaphore();
		runCommand(Command(dg, &semaphore));
		semaphore.wait();
	}

	/// Close the connection to the main thread.
	void close()
	{
		socket.pinger.close();
	}
}

debug(ae_unittest) unittest
{
	// keep socketManager running -
	// ThreadAnchor sockets are daemon
	auto dummy = new TcpServer();
	dummy.listen(0, "localhost");
	dummy.handleAccept = (TcpConnection incoming) {};

	import ae.sys.timing;

	int n = 0;
	Thread t;

	// Queue to run this as soon as event loop starts
	setTimeout({
		auto anchor = new ThreadAnchor;
		t = new Thread({
			anchor.runWait({
				assert(n==0); n++;
			});
			anchor.runAsync(&dummy.close);
			assert(n==1); n++;
		}).start();
	}, Duration.zero);

	socketManager.loop();
	t.join();
	assert(n==2);
}

/// Return a `ThreadAnchor` for the current thread.
/// One instance is created and reused per thread.
@property ThreadAnchor thisThread()
{
	static ThreadAnchor instance;
	if (!instance)
		instance = new ThreadAnchor();
	return instance;
}

/// A version of `std.socket.socketPair` which always creates TCP sockets, like on Windows.
/// Used to work around https://stackoverflow.com/q/10899814/21501,
/// i.e. AF_UNIX socket pairs' limit of not being able
/// to enqueue more than 278 packets without blocking.
private Socket[2] tcpSocketPair() @trusted
{
	Socket[2] result;

	auto listener = new TcpSocket();
	scope(exit) listener.close();
	listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
	listener.bind(new InternetAddress(INADDR_LOOPBACK, InternetAddress.PORT_ANY));
	auto addr = listener.localAddress;
	listener.listen(1);

	result[0] = new TcpSocket();
	scope(failure) result[0].close();
	result[0].blocking = false;
	result[0].connect(addr);

	// Check connect completion before accepting: on failure nothing will
	// arrive at the listener. Winsock reports failed connects in exceptSet.
	auto writeSet = new SocketSet(1);
	auto exceptSet = new SocketSet(1);
	do
	{
		writeSet.reset();
		exceptSet.reset();
		writeSet.add(result[0]);
		exceptSet.add(result[0]);
	}
	while (Socket.select(null, writeSet, exceptSet) == -1);

	int error;
	result[0].getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, error);
	if (error)
		throw new SocketOSException("Unable to connect socket", __FILE__, __LINE__, null, error);

	result[1] = acceptRetryInterrupted(listener);
	return result;
}

private Socket acceptRetryInterrupted(Socket listener) @safe
{
	version (Windows)
		import core.sys.windows.winsock2 : interrupted = WSAEINTR;
	else version (Posix)
		import core.stdc.errno : interrupted = EINTR;
	else
		static assert(0);

	while (true)
		try
			return listener.accept();
		catch (SocketAcceptException e)
		{
			if (e.errorCode != interrupted)
				throw e;
		}
}

debug(ae_unittest) unittest
{
	auto pair = tcpSocketPair();
	scope(exit) foreach (socket; pair) socket.close();
	assert(!pair[0].blocking);
	assert(pair[1].blocking);
}

version (linux) version (X86_64)
{
	debug(ae_unittest) shared int acceptSignalHandled;

	debug(ae_unittest) extern(C) void onAcceptTestSignal(int) nothrow @nogc
	{
		atomicStore(acceptSignalHandled, 1);
	}

	debug(ae_unittest) unittest
	{
		import core.sys.posix.pthread : pthread_self;
		import core.sys.posix.signal;
		import core.time : MonoTime, msecs, seconds;
		import std.file : readLink, readText;
		import std.string : startsWith;

		auto listener = new TcpSocket();
		scope(exit) listener.close();
		listener.bind(new InternetAddress(INADDR_LOOPBACK, InternetAddress.PORT_ANY));
		listener.listen(1);
		auto address = listener.localAddress;

		enum signum = SIGUSR2;
		sigaction_t action, original;
		action.sa_handler = &onAcceptTestSignal;
		action.sa_flags = 0;
		errnoEnforce(sigemptyset(&action.sa_mask) == 0, "sigemptyset");
		errnoEnforce(sigaction(signum, &action, &original) == 0, "sigaction");
		scope(exit) errnoEnforce(sigaction(signum, &original, null) == 0, "restore sigaction");
		atomicStore(acceptSignalHandled, 0);

		auto target = pthread_self();
		auto syscallPath = "/proc/" ~ readLink("/proc/thread-self") ~ "/syscall";
		auto sender = new Thread({
			// Always release the listener, even if procfs inspection fails.
			scope(exit)
			{
				auto client = new TcpSocket(address);
				client.close();
			}

			auto deadline = MonoTime.currTime + 30.seconds;
			while (true)
			{
				auto state = readText(syscallPath);
				if (state.startsWith("43 ", "288 ")) // accept / accept4 on Linux x86-64
					break;
				enforce(MonoTime.currTime < deadline, "test thread never blocked in accept");
				Thread.sleep(1.msecs);
			}
			enforce(pthread_kill(target, signum) == 0, "pthread_kill");
			// A connection can only arrive after the signal ran, by which
			// time the kernel has already interrupted the original accept.
			while (!atomicLoad(acceptSignalHandled))
			{
				enforce(MonoTime.currTime < deadline, "accept signal was not delivered");
				Thread.sleep(1.msecs);
			}
		}).start();
		{
			scope(exit) sender.join();
			auto accepted = acceptRetryInterrupted(listener);
			scope(exit) accepted.close();
			assert(accepted.remoteAddress !is null);
			assert(atomicLoad(acceptSignalHandled) == 1);
		}
	}
}

debug(ae_unittest) unittest
{
	import ae.sys.timing : msecs, setTimeout;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	string order;
	auto a = anchor.reserve();
	anchor.runAsync({ order ~= "B"; });
	setTimeout({
		assert(order == "", "B ran before the preceding slot was published");
		anchor.publish(a, ThreadAnchor.Command({ order ~= "A"; }));
	}, 10.msecs);

	loopWithWatchdog("commands behind an unpublished slot did not drain");
	assert(order == "AB", "command dispatch order was " ~ order);
}
